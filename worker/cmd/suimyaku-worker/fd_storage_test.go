//go:build suimyaku_probe && darwin

package main

import (
	"bytes"
	"context"
	"crypto/sha1"
	"encoding/binary"
	"errors"
	"io"
	"net"
	"os"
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
		marker := byte(0)
		if len(rights) > 0 {
			marker = 'F'
		}
		if _, _, err := socket.WriteMsgUnix([]byte{marker}, rights, nil); err != nil {
			return
		}
	}
}

func socketPair(tb testing.TB) (*net.UnixConn, *net.UnixConn) {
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
	return socket(pair[0]), socket(pair[1])
}
func startFDStore(tb testing.TB, job uint32, approved []*os.File, limit int) *fdStore {
	server, client := socketPair(tb)
	s := &fdStore{socket: client, job: job, limit: limit, closed: make(chan struct{})}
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

func TestPaddingAndBusyDescriptor(t *testing.T) {
	dir := t.TempDir()
	s := startFDStore(t, 1, []*os.File{fixtureFD(t, dir, 2), nil, fixtureFD(t, dir, 4)}, 1)
	info := metainfo.Info{PieceLength: 4, Pieces: make([]byte, 40),
		Files: []metainfo.FileInfo{{Length: 2}, {Length: 2}, {Length: 4}}}
	info.Files[1].Attr = "p"
	store, err := s.OpenTorrent(t.Context(), &info, metainfo.Hash{})
	if err != nil {
		t.Fatal(err)
	}
	defer store.Close()
	first, second := store.Piece(info.Piece(0)), store.Piece(info.Piece(1))
	if n, err := first.WriteAt([]byte("test"), 0); err != nil || n != 4 {
		t.Fatal(n, err)
	}
	var out [4]byte
	if _, err := first.ReadAt(out[:], 0); err != nil || string(out[:]) != "te\x00\x00" {
		t.Fatal("padding did not read as zero", out, err)
	}
	busy, err := s.acquire(0, false, nil)
	if err != nil {
		t.Fatal(err)
	}
	if _, err := second.WriteAt([]byte("next"), 0); err != nil {
		t.Fatal(err)
	}
	if _, err := busy.file.Stat(); err != nil {
		t.Fatal("busy FD closed on eviction", err)
	}
	s.release(busy, nil)
	if _, err := busy.file.Stat(); !errors.Is(err, os.ErrClosed) {
		t.Fatal("retired FD leaked", err)
	}
	if err := store.CloseWriters(); err != nil || len(s.lru) != 0 {
		t.Fatal("writer cache not drained", err)
	}
	if _, err := second.WriteAt([]byte("next"), 0); !errors.Is(err, os.ErrPermission) {
		t.Fatal("write after CloseWriters", err)
	}
}

func TestDescriptorFramesAndCancel(t *testing.T) {
	server, client := socketPair(t)
	defer server.Close()
	defer client.Close()
	f := fixtureFD(t, t.TempDir(), 4)
	for _, tc := range []struct {
		marker byte
		rights []byte
		want   error
	}{
		{0, nil, os.ErrPermission}, {1, nil, errProtocol}, {'F', nil, errProtocol},
		{0, unix.UnixRights(int(f.Fd())), errProtocol},
		{'F', unix.UnixRights(int(f.Fd()), int(f.Fd())), errProtocol},
	} {
		if _, _, err := server.WriteMsgUnix([]byte{tc.marker}, tc.rights, nil); err != nil {
			t.Fatal(err)
		}
		if file, err := receiveFD(client); file != nil || err != tc.want {
			t.Fatal("invalid frame", err)
		}
	}
	ctx, cancel := context.WithCancel(t.Context())
	defer cancel()
	s := &fdStore{socket: client, limit: 1, borrowed: true, closed: make(chan struct{})}
	info := metainfo.Info{PieceLength: 4, Length: 4, Pieces: make([]byte, 20)}
	store, err := s.OpenTorrent(ctx, &info, metainfo.Hash{})
	if err != nil {
		t.Fatal(err)
	}
	defer store.Close()
	done := make(chan error, 1)
	go func() { _, err := s.acquire(0, false, nil); done <- err }()
	var frame [8]byte
	if _, err := io.ReadFull(server, frame[:]); err != nil {
		t.Fatal(err)
	}
	cancel()
	select {
	case err := <-done:
		if err == nil {
			t.Fatal("unexpected grant")
		}
	case <-time.After(time.Second):
		t.Fatal("cancelled descriptor request still waiting")
	}
}

func TestFreshStorageAndDiagnostics(t *testing.T) {
	dir := t.TempDir()
	info := metainfo.Info{PieceLength: 4, Length: 4, Pieces: make([]byte, 20)}
	for _, fresh := range []bool{false, true} {
		s := startFDStore(t, 1, []*os.File{fixtureFD(t, dir, 0)}, 1)
		s.fresh = fresh
		store, err := s.OpenTorrent(t.Context(), &info, metainfo.Hash{})
		if err != nil {
			t.Fatal(err)
		}
		p := store.Piece(info.Piece(0))
		if got := p.Completion(); got.Complete || got.Ok != fresh || len(s.lru) != 0 {
			t.Fatal("unknown prior content or premature completion")
		}
		var c ioCounters
		s.diagnostics.Store(&c)
		if _, err = p.WriteAt([]byte("test"), 0); err != nil {
			t.Fatal(err)
		}
		var data [4]byte
		if _, err = p.ReadAt(data[:], 0); err != nil {
			t.Fatal(err)
		}
		s.diagnostics.Store(nil)
		if _, err = p.ReadAt(data[:], 0); err != nil {
			t.Fatal(err)
		}
		var out performance
		c.report(&out)
		if out.Misses != 1 || out.Hits != 1 || out.ReadBytes != 4 || out.WriteBytes != 4 || p.Completion().Complete {
			t.Fatal("incorrect I/O counters or bypassed hash")
		}
		store.Close()
	}
}

// Hold a real SCM_RIGHTS reply until cache hits and piece state have
// progressed. There is no ordering assumption about the I/O goroutines.
func TestFDDelayedGrant(t *testing.T) {
	for _, mode := range []string{"share", "writers", "rotate"} {
		t.Run(mode, func(t *testing.T) {
			server, client := socketPair(t)
			defer client.Close()
			defer server.Close()
			dir := t.TempDir()
			hot, cold := fixtureFD(t, dir, 4), fixtureFD(t, dir, 4)
			s := &fdStore{socket: client, borrowed: true, job: 1, limit: 2, closed: make(chan struct{})}
			info := metainfo.Info{PieceLength: 4, Pieces: make([]byte, 40), Files: []metainfo.FileInfo{{Length: 4}, {Length: 4}}}
			store, err := s.OpenTorrent(t.Context(), &info, metainfo.Hash{})
			if err != nil {
				t.Fatal(err)
			}
			defer func() { client.Close(); store.Close() }()
			p := store.Piece(info.Piece(0))
			var c ioCounters
			s.diagnostics.Store(&c)
			readRequest := func(index uint32) {
				t.Helper()
				var req [8]byte
				if _, err := io.ReadFull(server, req[:]); err != nil || binary.BigEndian.Uint32(req[4:]) != index {
					t.Fatal("wrong broker request", err)
				}
			}
			sendFile := func(f *os.File) {
				t.Helper()
				if _, _, err := server.WriteMsgUnix([]byte{'F'}, unix.UnixRights(int(f.Fd())), nil); err != nil {
					t.Fatal(err)
				}
			}
			wait := func(result <-chan error, want error) {
				t.Helper()
				select {
				case err := <-result:
					if !errors.Is(err, want) {
						t.Fatal(err, "want", want)
					}
				case <-time.After(2 * time.Second):
					t.Fatal("blocked on descriptor reply")
				}
			}
			result := make(chan error, 2)
			go func() { _, err := p.WriteAt([]byte("data"), 0); result <- err }()
			readRequest(0)
			sendFile(hot)
			wait(result, nil)
			q := store.Piece(info.Piece(1))
			go func() { _, err := q.WriteAt([]byte("late"), 0); result <- err }()
			readRequest(1)
			progress := make(chan error, 1)
			go func() {
				var data [4]byte
				if _, err := p.ReadAt(data[:], 0); err != nil {
					progress <- err
					return
				}
				if string(data[:]) != "data" || p.MarkComplete() != nil || !p.Completion().Complete {
					progress <- os.ErrInvalid
					return
				}
				progress <- nil
			}()
			wait(progress, nil)
			switch mode {
			case "share":
				go func() { var data [4]byte; _, err := q.ReadAt(data[:], 0); result <- err }()
				sendFile(cold)
				wait(result, nil)
				wait(result, nil)
				if c.misses.Load() != 2 || c.hits.Load() != 2 || len(s.lru) != 2 {
					t.Fatal("duplicate grant")
				}
			case "writers":
				go func() { progress <- store.CloseWriters() }()
				wait(progress, nil)
				sendFile(cold)
				wait(result, os.ErrPermission)
			case "rotate":
				go func() { progress <- store.Close() }()
				select {
				case <-s.closed:
				case <-time.After(2 * time.Second):
					t.Fatal("close did not revoke access")
				}
				select {
				case <-progress:
					t.Fatal("stream returned before reply")
				default:
				}
				sendFile(cold)
				wait(result, os.ErrClosed)
				wait(progress, nil)
				// A new attempt must consume its own reply on this socket.
				go func() {
					f, err := requestFD(client, 1, 0)
					if f != nil {
						f.Close()
					}
					result <- err
				}()
				readRequest(0)
				if _, err := server.Write([]byte{0}); err != nil {
					t.Fatal(err)
				}
				wait(result, os.ErrPermission)
			}
			if mode != "share" {
				var data [4]byte
				if _, err := cold.ReadAt(data[:], 0); err != nil || data != [4]byte{} || len(s.lru) != 0 {
					t.Fatal("late grant kept or written", err)
				}
			}
		})
	}
}

func TestBufferedHashRead(t *testing.T) {
	dir := t.TempDir()
	const size = 512 << 10
	last := fixtureFD(t, dir, size)
	s := startFDStore(t, 1, []*os.File{fixtureFD(t, dir, size-5), nil, last}, 1)
	s.hashBuffers = make(chan []byte, 2)
	info := metainfo.Info{PieceLength: size, Pieces: make([]byte, 40),
		Files: []metainfo.FileInfo{{Length: size - 5}, {Length: 3}, {Length: size}}}
	info.Files[1].Attr = "p"
	store, err := storage.NewClient(s).OpenTorrent(t.Context(), &info, metainfo.Hash{})
	if err != nil {
		t.Fatal(err)
	}
	defer store.Close()
	for i := range 2 {
		piece := store.Piece(info.Piece(i))
		data := bytes.Repeat([]byte{byte(1 + i)}, int(info.Piece(i).Length()))
		if _, err := piece.WriteAt(data, 0); err != nil {
			t.Fatal(err)
		}
		if i == 0 {
			clear(data[size-5 : size-2])
		}
		var out bytes.Buffer
		if n, err := piece.WriteTo(&out); err != nil || n != int64(len(data)) || !bytes.Equal(out.Bytes(), data) {
			t.Fatal(i, n, err)
		}
	}
	if len(s.hashBuffers) != 1 {
		t.Fatal("expected reuse")
	}
	if err := last.Truncate(3); err != nil {
		t.Fatal(err)
	}
	if n, err := store.Piece(info.Piece(1)).WriteTo(sha1.New()); n != 1 || !errors.Is(err, io.ErrUnexpectedEOF) {
		t.Fatal("short hash read", n, err)
	}
}

func BenchmarkFDHashRead(b *testing.B) {
	const size = 1 << 20
	for _, load := range []string{"standard", "high"} {
		b.Run(load, func(b *testing.B) {
			fd := fixtureFD(b, b.TempDir(), size)
			if _, err := fd.WriteAt(bytes.Repeat([]byte{1}, size), 0); err != nil {
				b.Fatal(err)
			}
			s := startFDStore(b, 1, []*os.File{fd}, 64)
			if load == "high" {
				s.hashBuffers = make(chan []byte, 2)
			}
			info := metainfo.Info{Name: "sample", Length: size, PieceLength: size, Pieces: make([]byte, 20)}
			store, err := storage.NewClient(s).OpenTorrent(b.Context(), &info, metainfo.Hash{})
			if err != nil {
				b.Fatal(err)
			}
			defer store.Close()
			piece := store.Piece(info.Piece(0))
			h := sha1.New()
			b.SetBytes(size)
			b.ReportAllocs()
			for b.Loop() {
				h.Reset()
				if n, err := piece.WriteTo(h); err != nil || n != size {
					b.Fatal(n, err)
				}
			}
		})
	}
}
