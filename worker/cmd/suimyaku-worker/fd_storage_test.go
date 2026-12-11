//go:build suimyaku_probe && darwin

package main

import (
	"context"
	"encoding/binary"
	"errors"
	"io"
	"net"
	"os"
	"sort"
	"sync"
	"testing"
	"time"

	"github.com/anacrolix/torrent/metainfo"
	"github.com/anacrolix/torrent/storage"
	"golang.org/x/sys/unix"
)

// In-process experiment only. A dedicated socket is bound to one job and
// preapproved regular files. No path from the worker is used by the broker.
func serveFDs(socket *net.UnixConn, job uint32, approved []*os.File) {
	defer socket.Close()
	var req [8]byte
	for {
		if _, err := io.ReadFull(socket, req[:]); err != nil {
			return
		}
		id, index := binary.BigEndian.Uint32(req[:4]), binary.BigEndian.Uint32(req[4:])
		var rights []byte
		if id == job && int(index) < len(approved) && approved[index] != nil {
			rights = unix.UnixRights(int(approved[index].Fd()))
		}
		if _, _, err := socket.WriteMsgUnix([]byte{1}, rights, nil); err != nil {
			return
		}
	}
}

func requestFD(socket *net.UnixConn, job, index uint32) (*os.File, error) {
	var req [8]byte
	binary.BigEndian.PutUint32(req[:4], job)
	binary.BigEndian.PutUint32(req[4:], index)
	if _, err := socket.Write(req[:]); err != nil {
		return nil, err
	}
	control := make([]byte, unix.CmsgSpace(4))
	_, n, flags, _, err := socket.ReadMsgUnix(req[:1], control)
	if err != nil {
		return nil, err
	}
	messages, err := unix.ParseSocketControlMessage(control[:n])
	if err != nil || len(messages) != 1 {
		return nil, os.ErrPermission
	}
	fds, err := unix.ParseUnixRights(&messages[0])
	if err != nil || len(fds) != 1 || flags&unix.MSG_CTRUNC != 0 {
		for _, fd := range fds {
			unix.Close(fd)
		}
		return nil, os.ErrPermission
	}
	unix.CloseOnExec(fds[0])
	return os.NewFile(uintptr(fds[0]), "approved"), nil
}

type fdEntry struct {
	index int
	file  *os.File
}

type fdStore struct {
	socket *net.UnixConn
	job    uint32
	limit  int
	mu     sync.Mutex
	lru    []fdEntry // most recent first
	ends   []int64
	pieces []storage.Completion
	closed chan struct{}
}

var _ storage.ClientImpl = (*fdStore)(nil)

// Single torrent per worker. For this experiment the context is the whole
// job lifetime and input is the controller's validated v1 layout.
func (s *fdStore) OpenTorrent(ctx context.Context, info *metainfo.Info, _ metainfo.Hash) (storage.TorrentImpl, error) {
	if s.ends != nil || s.limit <= 0 || info.HasV2() {
		return storage.TorrentImpl{}, os.ErrInvalid
	}
	for file := range info.UpvertedV1Files() {
		s.ends = append(s.ends, file.TorrentOffset+file.Length)
	}
	s.pieces = make([]storage.Completion, info.NumPieces())
	stop := context.AfterFunc(ctx, s.close)
	return storage.TorrentImpl{
		Piece: func(p metainfo.Piece) storage.PieceImpl { return fdPiece{s, p} },
		Close: func() error { stop(); s.close(); return nil },
	}, nil
}

func (s *fdStore) close() {
	s.socket.Close() // interrupt a pending request before waiting on the lock
	s.mu.Lock()
	defer s.mu.Unlock()
	select {
	case <-s.closed:
		return
	default:
	}
	for _, entry := range s.lru {
		entry.file.Close()
	}
	s.lru = nil
	close(s.closed)
}

// Serialized with ReadAt/WriteAt so eviction cannot race in-flight I/O.
func (s *fdStore) file(index int) (*os.File, error) {
	for i, entry := range s.lru {
		if entry.index == index {
			copy(s.lru[1:i+1], s.lru[:i])
			s.lru[0] = entry
			return entry.file, nil
		}
	}
	if len(s.lru) == s.limit {
		s.lru[s.limit-1].file.Close()
		s.lru = s.lru[:s.limit-1]
	}
	file, err := requestFD(s.socket, s.job, uint32(index))
	if err != nil {
		return nil, err
	}
	s.lru = append(s.lru, fdEntry{})
	copy(s.lru[1:], s.lru)
	s.lru[0] = fdEntry{index, file}
	return file, nil
}

type fdPiece struct {
	s *fdStore
	p metainfo.Piece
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
	if off < 0 || int64(len(b)) > f.p.Length()-off {
		return 0, os.ErrInvalid
	}
	s := f.s
	s.mu.Lock()
	defer s.mu.Unlock()
	position := f.p.Offset() + off
	total := 0
	for len(b) > 0 {
		i := sort.Search(len(s.ends), func(i int) bool { return s.ends[i] > position })
		if i == len(s.ends) {
			return total, io.ErrUnexpectedEOF
		}
		file, err := s.file(i)
		if err != nil {
			return total, err
		}
		var start int64
		if i > 0 {
			start = s.ends[i-1]
		}
		chunk := b[:min(int64(len(b)), s.ends[i]-position)]
		op := file.ReadAt
		if write {
			op = file.WriteAt
		}
		n, err := op(chunk, position-start)
		total += n
		if err != nil {
			return total, err
		}
		b, position = b[n:], position+int64(n)
	}
	return total, nil
}

func startFDStore(tb testing.TB, job uint32, approved []*os.File, limit int) *fdStore {
	tb.Helper()
	pair, err := unix.Socketpair(unix.AF_UNIX, unix.SOCK_STREAM, 0)
	if err != nil {
		tb.Fatal(err)
	}
	socket := func(fd int) *net.UnixConn {
		file := os.NewFile(uintptr(fd), "ipc")
		defer file.Close()
		conn, err := net.FileConn(file)
		if err != nil {
			tb.Fatal(err)
		}
		if err := conn.SetDeadline(time.Now().Add(2 * time.Minute)); err != nil {
			tb.Fatal(err)
		}
		return conn.(*net.UnixConn)
	}
	server := socket(pair[0])
	s := &fdStore{socket: socket(pair[1]), job: job, limit: limit, closed: make(chan struct{})}
	done := make(chan struct{})
	go func() {
		defer close(done)
		serveFDs(server, job, approved)
	}()
	tb.Cleanup(func() { s.close(); <-done })
	return s
}

func fixtureFD(tb testing.TB, dir string, size int64) *os.File {
	tb.Helper()
	file, err := os.CreateTemp(dir, "fixture")
	if err != nil {
		tb.Fatal(err)
	}
	tb.Cleanup(func() { file.Close() })
	if err := file.Truncate(size); err != nil {
		tb.Fatal(err)
	}
	return file
}

func TestFDStore(t *testing.T) {
	dir := t.TempDir()
	files := []*os.File{fixtureFD(t, dir, 3), fixtureFD(t, dir, 3), fixtureFD(t, dir, 2), nil}
	s := startFDStore(t, 1, files, 2)
	for _, req := range [][2]uint32{{2, 0}, {1, 3}, {1, 4}} {
		if fd, err := requestFD(s.socket, req[0], req[1]); !errors.Is(err, os.ErrPermission) || fd != nil {
			t.Fatal("unapproved descriptor granted", req)
		}
	}
	ctx, cancel := context.WithCancel(t.Context())
	defer cancel()
	info := metainfo.Info{PieceLength: 4, Pieces: make([]byte, 40),
		Files: []metainfo.FileInfo{{Length: 3}, {Length: 3}, {Length: 2}}}
	store, err := s.OpenTorrent(ctx, &info, metainfo.Hash{})
	if err != nil {
		t.Fatal(err)
	}
	defer store.Close()
	first, next := store.Piece(info.Piece(0)), store.Piece(info.Piece(1))
	if _, err := first.WriteAt([]byte("abcd"), 0); err != nil {
		t.Fatal(err)
	}
	oldest := s.lru[1].file
	if _, err := next.WriteAt([]byte("efgh"), 0); err != nil || len(s.lru) != 2 {
		t.Fatal("cache limit", err, len(s.lru))
	}
	if _, err := oldest.Stat(); !errors.Is(err, os.ErrClosed) {
		t.Fatal("evicted descriptor not released", err)
	}
	var data [4]byte
	if _, err := first.ReadAt(data[:], 0); err != nil || string(data[:]) != "abcd" {
		t.Fatal("cross-file readback", data, err)
	}
	if _, err := files[1].ReadAt(data[:3], 0); err != nil || string(data[:3]) != "def" {
		t.Fatal("cross-piece write", data, err)
	}
	// A cache hit on file 0 must protect it when file 2 is requested again.
	zero := s.lru[1].file
	if _, err := first.ReadAt(data[:1], 0); err != nil {
		t.Fatal(err)
	}
	if _, err := next.ReadAt(data[:2], 2); err != nil || s.lru[1].file != zero {
		t.Fatal("cache did not promote a hit", err)
	}
	remaining := s.lru
	cancel()
	select {
	case <-s.closed:
	case <-time.After(time.Second):
		t.Fatal("worker cleanup timeout")
	}
	for _, entry := range remaining {
		if _, err := entry.file.Stat(); !errors.Is(err, os.ErrClosed) {
			t.Fatal("descriptor retained after cancellation")
		}
	}
	if _, err := first.ReadAt(data[:1], 0); err == nil {
		t.Fatal("access after cancellation")
	}
}

// All 50k slots in each job deliberately alias one 4 KiB sparse test
// file. Measures IPC + descriptor churn, not filesystem or network speed.
func BenchmarkFDStore(b *testing.B) {
	const jobs, count, size, limit = 8, 50_000, 4096, 16
	info := metainfo.Info{PieceLength: size, Pieces: make([]byte, count*20), Files: make([]metainfo.FileInfo, count)}
	for i := range info.Files {
		info.Files[i].Length = size
	}
	dir := b.TempDir()
	var stores [jobs]*fdStore
	var torrents [jobs]storage.TorrentImpl
	for j := range stores {
		fixture := fixtureFD(b, dir, size)
		approved := make([]*os.File, count)
		for i := range approved {
			approved[i] = fixture
		}
		stores[j] = startFDStore(b, uint32(j+1), approved, limit)
		torrent, err := stores[j].OpenTorrent(b.Context(), &info, metainfo.Hash{})
		if err != nil {
			b.Fatal(err)
		}
		defer torrent.Close()
		torrents[j] = torrent
	}
	b.SetBytes(jobs * count * size)
	b.ResetTimer()
	for range b.N {
		var group sync.WaitGroup
		for _, torrent := range torrents {
			group.Go(func() {
				var data [size]byte
				for i := range count {
					if _, err := torrent.Piece(info.Piece(i)).ReadAt(data[:], 0); err != nil {
						b.Error(err)
						return
					}
				}
			})
		}
		group.Wait()
	}
	b.StopTimer()
	var cached int
	for _, s := range stores {
		cached += len(s.lru)
	}
	b.ReportMetric(float64(cached), "cached-FDs")
}
