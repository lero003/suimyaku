//go:build darwin && suimyaku_probe

package main

import (
	"bytes"
	"crypto/sha1"
	"net"
	"os"
	"path/filepath"
	"sync/atomic"
	"testing"
	"time"

	"github.com/anacrolix/torrent"
	"github.com/anacrolix/torrent/bencode"
	"github.com/anacrolix/torrent/metainfo"
	pp "github.com/anacrolix/torrent/peer_protocol"
)

func TestStagingUpload(t *testing.T) {
	for _, format := range []string{"v1", "hybrid", "v2", "fallback"} {
		for _, mode := range []string{"overwrite", "truncate", "cached"} {
			t.Run(format+"/"+mode, func(t *testing.T) { checkStagingUpload(t, format, mode) })
		}
	}
}

// Keep one piece missing. One loopback peer supplies the first piece, and
// another asks for it. Inspect the wire before any receiving-side hash check.
func checkStagingUpload(t *testing.T, format, mode string) {
	const size = 16384
	data := bytes.Repeat([]byte{42}, size)
	info := metainfo.Info{PieceLength: size}
	dir := t.TempDir()
	var files []*os.File
	var layers map[string]string
	if format == "v1" {
		sum := sha1.Sum(data)
		info.Name = "set"
		info.Files = []metainfo.FileInfo{{Length: size / 2, Path: []string{"a"}}, {Length: 3 * size / 2, Path: []string{"b"}}}
		info.Pieces = bytes.Repeat(sum[:], 2)
		files = append(files, fixtureFD(t, dir, 0))
	} else {
		path := filepath.Join(dir, "source")
		if err := os.WriteFile(path, bytes.Repeat(data, 2), 0600); err != nil {
			t.Fatal(err)
		}
		var err error
		layers, err = info.BuildHybridFromFilePath(path)
		if err != nil {
			t.Fatal(err)
		}
		if format == "v2" {
			info.Pieces = nil
			info.Length = 0
		}
	}
	dest := fixtureFD(t, dir, 0)
	files = append(files, dest)
	raw, err := bencode.Marshal(&info)
	if err != nil {
		t.Fatal(err)
	}
	cfg := fixtureConfig(dir, true)
	cfg.IPBlocklist = fixtureNetwork{}
	encryptionDisabled.configure(cfg)
	s := startFDStore(t, 1, files, 4)
	s.fresh = true
	cfg.DefaultStorage = s
	var failed atomic.Bool
	cfg.SuimyakuUploadFailed = func() { failed.Store(true) }
	if format == "fallback" {
		layers = nil
		cfg.SuimyakuV1Only = true
	}
	if format == "hybrid" {
		cfg.SuimyakuHybridMismatch = func() { t.Error("unexpected hybrid mismatch") }
	}
	cl, err := torrent.NewClient(cfg)
	if err != nil {
		t.Fatal(err)
	}
	defer cl.Close()
	tr, err := cl.AddTorrent(&metainfo.MetaInfo{InfoBytes: raw, PieceLayers: layers})
	if err != nil {
		t.Fatal(err)
	}
	tr.DownloadAll()
	supply := func() {
		c, decoder := windowPeer(t, tr, 0, 1, true)
		req := firstWindowRequest(t, c, decoder)
		if req.Index != 0 {
			t.Fatal("wrong piece")
		}
		sendFixture(t, c, pp.Message{Type: pp.Piece, Index: req.Index, Begin: req.Begin, Piece: data})
		windowWait(t, func() bool { return tr.PieceState(0).Complete })
		c.Close()
	}
	supply()
	c, decoder := windowPeer(t, tr, 1, 2, false)
	sendFixture(t, c, pp.Message{Type: pp.Interested})
	c.SetReadDeadline(time.Now().Add(3 * time.Second))
	for {
		var m pp.Message
		if err := decoder.Decode(&m); err != nil {
			t.Fatal(err)
		}
		if m.Type == pp.Unchoke {
			break
		}
	}
	counters := new(ioCounters)
	s.diagnostics.Store(counters)
	request := func(begin, length int, reject bool) {
		t.Helper()
		sendFixture(t, c, pp.Message{Type: pp.Request, Begin: pp.Integer(begin), Length: pp.Integer(length)})
		for {
			var m pp.Message
			if err := decoder.Decode(&m); err != nil {
				t.Fatal(err)
			}
			switch m.Type {
			case pp.Piece:
				if reject || m.Index != 0 || m.Begin.Int() != begin || !bytes.Equal(data[begin:begin+length], m.Piece) {
					t.Fatal("unexpected wire payload")
				}
				return
			case pp.Choke, pp.Reject:
				if !reject || !failed.Load() {
					t.Fatal("unexpected rejection")
				}
				return
			}
		}
	}
	if mode == "cached" {
		request(0, size/2, false)
	}
	if mode == "truncate" {
		if err := dest.Truncate(0); err != nil {
			t.Fatal(err)
		}
	} else if _, err := dest.WriteAt([]byte{99}, 0); err != nil {
		t.Fatal(err)
	}
	request(0, size, mode != "cached")
	if mode == "cached" {
		if failed.Load() || counters.readBytes.Load() != size {
			t.Fatalf("expected one verified read, got %d bytes", counters.readBytes.Load())
		}
	} else {
		windowWait(t, func() bool { return !tr.PieceState(0).Complete })
	}
}

func sendFixture(t *testing.T, c net.Conn, m pp.Message) {
	t.Helper()
	if _, err := c.Write(m.MustMarshalBinary()); err != nil {
		t.Fatal(err)
	}
}

// Exercise the production FD path independently of network scheduling. In
// particular, measure the cost of interleaving requests beyond the cache capacity.
func BenchmarkStagingUpload(b *testing.B) {
	for _, mode := range []string{"hit", "alternating", "eviction"} {
		b.Run(mode, func(b *testing.B) {
			const size = 1 << 20
			dir := b.TempDir()
			path := filepath.Join(dir, "source")
			data := append(bytes.Repeat([]byte{1}, size), bytes.Repeat([]byte{2}, size)...)
			data = append(data, bytes.Repeat([]byte{3}, size)...)
			if err := os.WriteFile(path, data, 0600); err != nil {
				b.Fatal(err)
			}
			info := metainfo.Info{PieceLength: size}
			layers, err := info.BuildHybridFromFilePath(path)
			if err != nil {
				b.Fatal(err)
			}
			raw, err := bencode.Marshal(&info)
			if err != nil {
				b.Fatal(err)
			}
			file := fixtureFD(b, dir, 0)
			if _, err = file.Write(data); err != nil {
				b.Fatal(err)
			}
			store := startFDStore(b, 1, []*os.File{file}, 4)
			store.fresh = true
			cfg := fixtureConfig(dir, true)
			cfg.DefaultStorage = store
			cfg.SuimyakuHybridMismatch = func() { b.Error("hybrid mismatch") }
			cfg.SuimyakuUploadFailed = func() { b.Error("upload mismatch") }
			cl, err := torrent.NewClient(cfg)
			if err != nil {
				b.Fatal(err)
			}
			defer cl.Close()
			tr, err := cl.AddTorrent(&metainfo.MetaInfo{InfoBytes: raw, PieceLayers: layers})
			if err != nil {
				b.Fatal(err)
			}
			buf := make([]byte, 16384)
			if _, err := tr.SuimyakuProbeUpload(buf, 0, 0); err != nil {
				b.Fatal(err)
			}
			counters := new(ioCounters)
			store.diagnostics.Store(counters)
			b.ResetTimer()
			for i := 0; i < b.N; i++ {
				index := 0
				switch mode {
				case "alternating":
					index = (i + 1) % 2
				case "eviction":
					index = (i + 1) % 3
				}
				n, err := tr.SuimyakuProbeUpload(buf, index, 0)
				if n != len(buf) || err != nil || buf[0] != byte(index+1) {
					b.Fatal("wrong cached block", err)
				}
			}
			b.StopTimer()
			b.ReportMetric(float64(counters.readBytes.Load())/float64(b.N), "read-B/op")
		})
	}
}
