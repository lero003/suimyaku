package main

import (
	"context"
	"encoding/binary"
	"io"
	"net"
	"os"
	"sort"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"github.com/anacrolix/torrent/metainfo"
	"github.com/anacrolix/torrent/storage"
	"golang.org/x/sys/unix"
)

func requestFD(socket *net.UnixConn, job, index uint32) (*os.File, error) {
	var req [8]byte
	binary.BigEndian.PutUint32(req[:4], job)
	binary.BigEndian.PutUint32(req[4:], index)
	if _, err := socket.Write(req[:]); err != nil {
		return nil, err
	}
	return receiveFD(socket)
}

func receiveFD(socket *net.UnixConn) (*os.File, error) {
	var marker [1]byte
	control := make([]byte, unix.CmsgSpace(16*4))
	rn, n, flags, _, err := socket.ReadMsgUnix(marker[:], control)
	if err != nil {
		return nil, err
	}
	if rn == 1 && marker[0] == 0 && n == 0 && flags&unix.MSG_CTRUNC == 0 {
		return nil, os.ErrPermission
	}
	messages, parseErr := unix.ParseSocketControlMessage(control[:n])
	var fds []int
	for _, m := range messages {
		rights, e := unix.ParseUnixRights(&m)
		if e != nil {
			parseErr = e
			continue
		}
		fds = append(fds, rights...)
	}
	if rn != 1 || marker[0] != 'F' || flags&unix.MSG_CTRUNC != 0 || parseErr != nil || len(messages) != 1 || len(fds) != 1 {
		for _, fd := range fds {
			unix.Close(fd)
		}
		return nil, errProtocol
	}
	unix.CloseOnExec(fds[0])
	return os.NewFile(uintptr(fds[0]), "approved"), nil
}

// Each authenticated worker receives a single socketpair endpoint. It is
// never shared with another job, including across private tracker retries.
func openBroker(c *net.UnixConn) (*net.UnixConn, error) {
	f, err := receiveFD(c)
	if err != nil {
		return nil, err
	}
	defer f.Close()
	conn, err := net.FileConn(f)
	if err != nil {
		return nil, err
	}
	u, ok := conn.(*net.UnixConn)
	if !ok {
		conn.Close()
		return nil, errProtocol
	}
	return u, nil
}

type fdEntry struct {
	users   int
	retired bool
	index   int
	file    *os.File
}

type fdStore struct {
	hashBuffers  chan []byte
	fresh        bool
	diagnostics  atomic.Pointer[ioCounters]
	seed         bool
	seedFailed   atomic.Bool
	brokerMu     sync.Mutex // one complete socket exchange; never lock while holding mu
	socket       *net.UnixConn
	job          uint32
	limit        int
	mu           sync.Mutex
	lru          []*fdEntry // most recent first
	starts       []int64
	ends         []int64
	padding      []bool
	borrowed     bool
	writable     bool
	metadataOnly bool
	readOnly     bool
	pieces       []storage.Completion
	closed       chan struct{}
}

var _ storage.ClientImpl = (*fdStore)(nil)

// Use v1 indices even for aligned hybrid pieces. Padding has no backing file.
func (s *fdStore) OpenTorrent(ctx context.Context, info *metainfo.Info, _ metainfo.Hash) (storage.TorrentImpl, error) {
	if s.ends != nil || s.limit <= 0 || !compatibleLayout(info) || len(info.Files) > 50000 {
		return storage.TorrentImpl{}, os.ErrInvalid
	}
	for file := range storageFiles(info) {
		if len(s.ends) >= 50000 {
			return storage.TorrentImpl{}, os.ErrInvalid
		}
		s.starts = append(s.starts, file.TorrentOffset)
		s.padding = append(s.padding, strings.Contains(file.Attr, "p"))
		s.ends = append(s.ends, file.TorrentOffset+file.Length)
	}
	s.writable = !s.readOnly && !s.seed
	s.pieces = make([]storage.Completion, info.NumPieces())
	if s.fresh {
		// The broker found no prior payload. A known incomplete piece can be
		// requested immediately. Unknown pieces would first be read and hashed.
		for i := range s.pieces {
			s.pieces[i].Ok = true
		}
	}
	if s.seed {
		// The controller already verified the complete saved output and
		// provides only blocks from the matching piece, never a descriptor.
		for i := range s.pieces {
			s.pieces[i] = storage.Completion{Ok: true, Complete: true}
		}
	}
	stop := context.AfterFunc(ctx, func() { s.socket.Close(); s.close() })
	return storage.TorrentImpl{
		Piece: func(p metainfo.Piece) storage.PieceImpl {
			f := fdPiece{s, p}
			if s.hashBuffers != nil && p.Length() > 32<<10 {
				return bufferedPiece{f}
			}
			return f
		},
		CloseWriters: func() error {
			s.mu.Lock()
			defer s.mu.Unlock()
			s.writable = false
			s.flush()
			return nil
		},
		Close: func() error { stop(); s.close(); return nil },
	}, nil
}

func (s *fdStore) close() {
	if !s.borrowed {
		s.socket.Close()
	}
	s.mu.Lock()
	select {
	case <-s.closed:
	default:
		s.flush()
		close(s.closed)
	}
	s.mu.Unlock()
	// A tracker retry borrows the same stream. Drain the previous reply
	// before returning the socket, even for concurrent Close calls.
	s.brokerMu.Lock()
	s.brokerMu.Unlock()
}

func (e *fdEntry) retire() {
	e.retired = true
	if e.users == 0 {
		e.file.Close()
	}
}
func (s *fdStore) flush() {
	for _, e := range s.lru {
		e.retire()
	}
	s.lru = nil
}

// Caller holds mu. An evicted descriptor stays live through its last user.
func (s *fdStore) cached(index int, write bool, c *ioCounters) (*fdEntry, error) {
	select {
	case <-s.closed:
		return nil, os.ErrClosed
	default:
	}
	if s.seed || s.metadataOnly || (write && !s.writable) {
		return nil, os.ErrPermission
	}
	for i, e := range s.lru {
		if e.index == index {
			if c != nil {
				c.hits.Add(1)
			}
			copy(s.lru[1:i+1], s.lru[:i])
			s.lru[0] = e
			e.users++
			return e, nil
		}
	}
	return nil, nil
}

func (s *fdStore) acquire(index int, write bool, c *ioCounters) (*fdEntry, error) {
	s.lockIO(c)
	hit, err := s.cached(index, write, c)
	s.mu.Unlock()
	if hit != nil || err != nil {
		return hit, err
	}

	// Hits, releases and piece state do not wait for the broker. Recheck
	// after queuing: another caller may have fetched this exact file.
	var start time.Time
	if c != nil {
		start = time.Now()
	}
	s.brokerMu.Lock()
	defer s.brokerMu.Unlock()
	if c != nil {
		c.queueNS.Add(time.Since(start).Nanoseconds())
	}
	s.lockIO(c)
	hit, err = s.cached(index, write, c)
	s.mu.Unlock()
	if hit != nil || err != nil {
		return hit, err
	}
	file, err := s.fetch(index, c)
	if err != nil {
		return nil, err
	}

	s.lockIO(c)
	defer s.mu.Unlock()
	select {
	case <-s.closed:
		file.Close()
		return nil, os.ErrClosed
	default:
	}
	if write && !s.writable {
		file.Close()
		return nil, os.ErrPermission
	}
	if len(s.lru) == s.limit {
		s.lru[s.limit-1].retire()
		s.lru = s.lru[:s.limit-1]
	}
	e := &fdEntry{index: index, file: file, users: 1}
	s.lru = append(s.lru, nil)
	copy(s.lru[1:], s.lru)
	s.lru[0] = e
	return e, nil
}

func (s *fdStore) fetch(index int, c *ioCounters) (*os.File, error) {
	if err := s.socket.SetDeadline(time.Now().Add(20 * time.Second)); err != nil {
		return nil, err
	}
	var start time.Time
	if c != nil {
		c.misses.Add(1)
		start = time.Now()
	}
	file, err := requestFD(s.socket, s.job, uint32(index))
	if c != nil {
		c.brokerNS.Add(time.Since(start).Nanoseconds())
	}
	if err != nil {
		if err != os.ErrPermission {
			s.socket.Close()
		} // Never reuse a desynchronized channel.
		return nil, err
	}
	return file, nil
}

func (s *fdStore) release(e *fdEntry, c *ioCounters) {
	s.lockIO(c)
	defer s.mu.Unlock()
	e.users--
	if e.retired && e.users == 0 {
		e.file.Close()
	}
}

type fdPiece struct {
	s *fdStore
	p metainfo.Piece
}

// Only change the read granularity for the engine's hash pass. Read back
// through the same FD grants, padding and file boundaries on every pass.
type bufferedPiece struct{ fdPiece }

func (f bufferedPiece) WriteTo(w io.Writer) (int64, error) {
	var buf []byte
	select {
	case buf = <-f.s.hashBuffers:
	default:
		buf = make([]byte, 256<<10)
	}
	defer func() {
		select {
		case f.s.hashBuffers <- buf:
		default:
		}
	}()
	size := f.p.Length()
	n, err := io.CopyBuffer(w, io.NewSectionReader(f, 0, size), buf)
	if err == nil && n != size {
		err = io.ErrUnexpectedEOF
	}
	return n, err
}

func (f fdPiece) MarkComplete() error    { return f.mark(true) }
func (f fdPiece) MarkNotComplete() error { return f.mark(false) }
func (f fdPiece) mark(complete bool) error {
	f.s.mu.Lock()
	defer f.s.mu.Unlock()
	f.s.pieces[f.p.Index()] = storage.Completion{Ok: true, Complete: complete}
	return nil
}
func (f fdPiece) Completion() storage.Completion {
	f.s.mu.Lock()
	defer f.s.mu.Unlock()
	return f.s.pieces[f.p.Index()]
}
func (f fdPiece) ReadAt(b []byte, off int64) (int, error)  { return f.transfer(b, off, false) }
func (f fdPiece) WriteAt(b []byte, off int64) (int, error) { return f.transfer(b, off, true) }

func (f fdPiece) transfer(b []byte, off int64, write bool) (int, error) {
	if f.s.seed {
		if write {
			return 0, os.ErrPermission
		}
		return f.seedRead(b, off)
	}
	if off < 0 || int64(len(b)) > f.p.Length()-off {
		return 0, os.ErrInvalid
	}
	s := f.s
	position := f.p.Offset() + off
	total := 0
	for len(b) > 0 {
		i := sort.Search(len(s.ends), func(i int) bool { return s.ends[i] > position })
		if i == len(s.ends) {
			return total, io.ErrUnexpectedEOF
		}
		start := s.starts[i]
		if position < start {
			return total, os.ErrInvalid
		}
		chunk := b[:min(int64(len(b)), s.ends[i]-position)]
		if s.padding[i] {
			if !write {
				clear(chunk)
			}
			total += len(chunk)
			position += int64(len(chunk))
			b = b[len(chunk):]
			continue
		}
		c := s.diagnostics.Load()
		e, err := s.acquire(i, write, c)
		if err != nil {
			return total, err
		}
		op := e.file.ReadAt
		if write {
			op = e.file.WriteAt
		}
		var before time.Time
		if c != nil {
			before = time.Now()
		}
		n, err := op(chunk, position-start)
		if c != nil {
			ns := time.Since(before).Nanoseconds()
			if write {
				c.writeNS.Add(ns)
				c.writeBytes.Add(int64(n))
			} else {
				c.readNS.Add(ns)
				c.readBytes.Add(int64(n))
			}
		}
		s.release(e, c)
		total += n
		if err != nil {
			return total, err
		}
		b, position = b[n:], position+int64(n)
	}
	return total, nil
}

// The only seed operation is a bounded block read. Serialize the complete
// exchange separately from piece state so a slow volume cannot stall status.
func (f fdPiece) seedRead(b []byte, off int64) (int, error) {
	s := f.s
	if off < 0 || int64(len(b)) > f.p.Length()-off || f.p.Length() > 64<<20 {
		return 0, os.ErrInvalid
	}
	s.brokerMu.Lock()
	defer s.brokerMu.Unlock()
	select {
	case <-s.closed:
		return 0, os.ErrClosed
	default:
	}
	if s.seedFailed.Load() {
		return 0, os.ErrClosed
	}
	fail := func() (int, error) {
		s.seedFailed.Store(true)
		s.socket.Close()
		return 0, os.ErrClosed
	}
	for n := 0; n < len(b); {
		count := min(len(b)-n, 64<<10)
		var req [16]byte
		binary.BigEndian.PutUint32(req[:], 2)
		binary.BigEndian.PutUint32(req[4:], uint32(f.p.Index()))
		binary.BigEndian.PutUint32(req[8:], uint32(off+int64(n)))
		binary.BigEndian.PutUint32(req[12:], uint32(count))
		if s.socket.SetDeadline(time.Now().Add(20*time.Second)) != nil {
			return fail()
		}
		if _, err := s.socket.Write(req[:]); err != nil {
			return fail()
		}
		if _, err := io.ReadFull(s.socket, b[n:n+count]); err != nil {
			return fail()
		}
		n += count
	}
	return len(b), nil
}
