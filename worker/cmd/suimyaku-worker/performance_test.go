//go:build suimyaku_probe && darwin

package main

import (
	"bytes"
	"crypto/sha1"
	"errors"
	"fmt"
	"net"
	"net/netip"
	"os"
	"path/filepath"
	"runtime"
	"sync/atomic"
	"testing"
	"time"

	"github.com/anacrolix/torrent"
	"github.com/anacrolix/torrent/bencode"
	"github.com/anacrolix/torrent/metainfo"
)

// Opt in explicitly. Only loopback, generated payloads and disposable files.
// Same torrent, sender and transport for the file and FD receivers.
func TestEngineThroughput(t *testing.T) {
	if os.Getenv("SUIMYAKU_THROUGHPUT") != "1" {
		t.Skip("local throughput matrix")
	}
	for _, files := range []int{1, 96} {
		t.Run(fmt.Sprintf("files%d", files), func(t *testing.T) {
			dir, meta := engineFixture(t, files, 96<<20)
			for _, utp := range []bool{false, true} {
				if utp && files != 1 {
					continue
				}
				transport := "tcp"
				if utp {
					transport = "utp"
				}
				t.Run(transport, func(t *testing.T) {
					seed := engineSeed(t, dir, meta, utp)
					for _, name := range []string{"file", "current", "fresh", "fd64", "fd128", "hash4", "plain"} {
						if (utp && name != "file" && name != "fresh") || (files == 1 && (name == "fd64" || name == "fd128")) {
							continue
						}
						t.Run(name, func(t *testing.T) {
							measureEngine(t, seed, meta, utp, name)
						})
					}
				})
			}
		})
	}
}

func engineFixture(t *testing.T, files, size int) (string, *metainfo.MetaInfo) {
	dir := t.TempDir()
	path := filepath.Join(dir, "payload")
	if files > 1 {
		if err := os.Mkdir(path, 0700); err != nil {
			t.Fatal(err)
		}
	}

	data := make([]byte, size/files)
	for i := range files {
		for j := 0; j < len(data); j += 4096 {
			data[j] = byte(i + j/4096)
		}
		dst := path
		if files > 1 {
			dst = filepath.Join(path, fmt.Sprint(i))
		}
		if err := os.WriteFile(dst, data, 0600); err != nil {
			t.Fatal(err)
		}
	}
	info := metainfo.Info{PieceLength: 256 << 10}
	if err := info.BuildFromFilePath(path); err != nil {
		t.Fatal(err)
	}
	raw, err := bencode.Marshal(info)
	if err != nil {
		t.Fatal(err)
	}
	meta := &metainfo.MetaInfo{InfoBytes: raw}
	return dir, meta
}

func engineSeed(t *testing.T, dir string, meta *metainfo.MetaInfo, utp bool) *torrent.Client {
	cfg := fixtureConfig(dir, true)
	cfg.DisableTCP, cfg.DisableUTP = utp, !utp
	cfg.IPBlocklist = fixtureNetwork{}
	encryptionEnabled.configure(cfg)
	seed, err := torrent.NewClient(cfg)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { seed.Close() })
	src, err := seed.AddTorrent(meta)
	if err != nil {
		t.Fatal(err)
	}
	select {
	case <-src.Complete().On():
	case <-time.After(15 * time.Second):
		t.Fatal("seed check")
	}
	return seed
}

func measureEngine(t *testing.T, seed *torrent.Client, meta *metainfo.MetaInfo, utp bool, name string) {
	info, err := meta.UnmarshalInfo()
	if err != nil {
		t.Fatal(err)
	}
	files := max(1, len(info.Files))
	size := info.TotalLength()
	dest := t.TempDir()
	cfg := fixtureConfig(dest, false)
	cfg.DisableTCP, cfg.DisableUTP = utp, !utp
	cfg.IPBlocklist = fixtureNetwork{}
	encryptionEnabled.configure(cfg)
	if name == "plain" {
		encryptionDisabled.configure(cfg)
	}
	var c ioCounters
	var spec torrent.TorrentSpec
	spec.InfoHash, spec.InfoBytes = meta.HashInfoBytes(), meta.InfoBytes
	if name != "file" {
		cfg.EstablishedConnsPerTorrent, cfg.HalfOpenConnsPerTorrent, cfg.TotalHalfOpenConns, cfg.MaxPendingIncomingHandshakes = 64, 16, 16, 5

		if name == "hash4" {
			cfg.PieceHashersPerTorrent = 4
		}
		var approved []*os.File
		for range files {
			approved = append(approved, fixtureFD(t, dest, 0))
		}
		limit := 32
		if name == "fd64" {
			limit = 64
		}
		if name == "fd128" {
			limit = 128
		}
		store := startFDStore(t, 1, approved, limit)
		store.fresh = name != "current"
		store.diagnostics.Store(&c)
		cfg.DefaultStorage = store
	}
	var requests, peak atomic.Int64
	cfg.Callbacks.SentRequest = append(cfg.Callbacks.SentRequest, func(torrent.PeerRequestEvent) {
		n := requests.Add(1)
		for old := peak.Load(); old < n; old = peak.Load() {
			if peak.CompareAndSwap(old, n) {
				break
			}
		}
	})
	cfg.Callbacks.DeletedRequest = append(cfg.Callbacks.DeletedRequest, func(torrent.PeerRequestEvent) { requests.Add(-1) })
	destClient, err := torrent.NewClient(cfg)
	if err != nil {
		t.Fatal(err)
	}
	defer destClient.Close()
	var before, after runtime.MemStats
	runtime.ReadMemStats(&before)
	start := time.Now()
	download, _, err := destClient.AddTorrentSpec(&spec)
	if err != nil {
		t.Fatal(err)
	}
	if name == "delay" || name == "loss" {
		addr := relayUDP(t, seed, destClient, name == "loss")
		download.AddPeers([]torrent.PeerInfo{{Addr: addr, Source: torrent.PeerSourceTracker}})
	} else {
		download.AddClientPeer(seed)
	}
	download.DownloadAll()
	tick := time.NewTicker(5 * time.Millisecond)
	defer tick.Stop()
	timeout := time.After(60 * time.Second)
	queue, connections := 0, 0
	for {
		select {
		case <-tick.C:
			s := download.Stats()
			queue = max(queue, s.PiecesQueuedForHash)
			connections = max(connections, s.ActivePeers)
		case <-timeout:
			t.Fatal("transfer timeout")
		case <-download.Complete().On():
			elapsed := time.Since(start)
			runtime.ReadMemStats(&after)
			s := download.Stats()
			if s.PeerConns.BytesReadUsefulData.Int64() != size || s.PiecesComplete != info.NumPieces() {
				t.Fatal("incomplete")
			}
			var p performance
			c.report(&p)
			t.Logf("MiB/s=%.1f peers=%d initMissing=%d good=%d maxQueued=%d maxRequests=%d hits=%d misses=%d brokerUs=%d lockUs=%d readUs=%d writeUs=%d gcUs=%d", float64(size>>20)/elapsed.Seconds(), connections, s.PiecesHashedMissing.Int64(), s.PiecesHashedGood.Int64(), queue, peak.Load(), p.Hits, p.Misses, p.BrokerUS, p.LockUS, p.ReadUS, p.WriteUS, (after.PauseTotalNs-before.PauseTotalNs)/1000)
			return
		}
	}
}

// Fixed loopback pair only. Delay each datagram by 2 ms in each direction.
// A single FIFO preserves ordering. For the loss variant drop every 500th
// datagram, including acknowledgements, rather than sleeping at the sender.
func relayUDP(t *testing.T, seed, receiver *torrent.Client, loss bool) net.Addr {
	endpoint := func(cl *torrent.Client) netip.AddrPort {
		addr, err := netip.ParseAddrPort(cl.ListenAddrs()[0].String())
		if err != nil || !addr.Addr().IsLoopback() {
			t.Fatal("not a fixture endpoint")
		}
		return addr
	}
	a, b := endpoint(seed), endpoint(receiver)
	conn, err := net.ListenUDP("udp4", &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1)})
	if err != nil {
		t.Fatal(err)
	}
	type packet struct {
		at   time.Time
		data []byte
		dest netip.AddrPort
	}
	queue := make(chan packet, 2048)
	finished := make(chan struct{})
	go func() {
		defer close(queue)
		var buf [65536]byte
		for i := 1; ; i++ {
			n, src, err := conn.ReadFromUDPAddrPort(buf[:])
			if err != nil {
				return
			}
			var dest netip.AddrPort
			switch src {
			case a:
				dest = b
			case b:
				dest = a
			default:
				continue
			}
			if loss && i%500 == 0 {
				continue
			}
			queue <- packet{time.Now().Add(2 * time.Millisecond), append([]byte(nil), buf[:n]...), dest}
		}
	}()
	go func() {
		defer close(finished)
		for p := range queue {
			time.Sleep(time.Until(p.at))
			conn.WriteToUDPAddrPort(p.data, p.dest)
		}
	}()
	t.Cleanup(func() { conn.Close(); <-finished })
	return conn.LocalAddr()
}

func TestUTPConditions(t *testing.T) {
	if os.Getenv("SUIMYAKU_THROUGHPUT") != "1" {
		t.Skip("local UDP matrix")
	}
	dir, meta := engineFixture(t, 1, 8<<20)
	for _, name := range []string{"fresh", "delay", "loss"} {
		t.Run(name, func(t *testing.T) { measureEngine(t, engineSeed(t, dir, meta, true), meta, true, name) })
	}
}

// Simulate a tracker batch with slow peers. The endpoints can only be
// listeners created here. Leave the default 10/s dial limiter intact.
func TestPeerRamp(t *testing.T) {
	if os.Getenv("SUIMYAKU_THROUGHPUT") != "1" {
		t.Skip("local connection matrix")
	}
	for _, v := range [][3]int{{32, 8, 5}, {64, 16, 5}, {100, 16, 5}, {128, 16, 5}, {64, 25, 5}, {64, 32, 5}, {64, 16, 16}, {64, 16, 32}, {100, 25, 16}} {
		t.Run(fmt.Sprintf("%d-%d-%d", v[0], v[1], v[2]), func(t *testing.T) {
			cfg := fixtureConfig(t.TempDir(), false)
			cfg.IPBlocklist = fixtureNetwork{}
			cfg.EstablishedConnsPerTorrent, cfg.HalfOpenConnsPerTorrent, cfg.TotalHalfOpenConns, cfg.MaxPendingIncomingHandshakes = v[0], v[1], v[1], v[2]
			cl, err := torrent.NewClient(cfg)
			if err != nil {
				t.Fatal(err)
			}
			defer cl.Close()
			raw, err := bencode.Marshal(metainfo.Info{Name: "sample", Length: 16384, PieceLength: 16384, Pieces: make([]byte, 20)})
			if err != nil {
				t.Fatal(err)
			}
			tr, err := cl.AddTorrent(&metainfo.MetaInfo{InfoBytes: raw})
			if err != nil {
				t.Fatal(err)
			}
			tr.DownloadAll()
			var arrived atomic.Int64
			var peers []torrent.PeerInfo
			for range 32 {
				l, err := net.Listen("tcp4", "127.0.0.1:0")
				if err != nil {
					t.Fatal(err)
				}
				defer l.Close()
				peers = append(peers, torrent.PeerInfo{Addr: l.Addr(), Source: torrent.PeerSourceTracker})
				go func() {
					conn, err := l.Accept()
					if err != nil {
						return
					}
					defer conn.Close()
					arrived.Add(1)
					<-t.Context().Done()
				}()
			}
			tr.AddPeers(peers)
			time.Sleep(2700 * time.Millisecond)
			s := tr.Stats()
			t.Logf("outbound at 2.7s=%d pending=%d dialing=%d", arrived.Load(), s.PendingPeers, s.HalfOpenPeers)
		})
	}
}

// The loopback fixture is a single IP. Measure this bound separately from
// the outbound queue, without changing the engine's per-address limit.
func TestIncomingCapacity(t *testing.T) {
	if os.Getenv("SUIMYAKU_THROUGHPUT") != "1" {
		t.Skip("local handshake matrix")
	}
	for _, limit := range []int{5, 16, 32} {
		t.Run(fmt.Sprint(limit), func(t *testing.T) {
			cfg := fixtureConfig(t.TempDir(), false)
			cfg.IPBlocklist = fixtureNetwork{}
			cfg.MaxPendingIncomingHandshakes = limit
			cl, err := torrent.NewClient(cfg)
			if err != nil {
				t.Fatal(err)
			}
			defer cl.Close()
			_, _ = cl.AddTorrentInfoHash(metainfo.Hash{1})
			var pending []net.Conn
			for range 12 {
				c, err := net.DialTimeout("tcp4", fmt.Sprintf("127.0.0.1:%d", cl.LocalPort()), time.Second)
				if err != nil {
					t.Fatal(err)
				}
				defer c.Close()
				pending = append(pending, c)
			}
			held := 0
			for _, c := range pending {
				c.SetReadDeadline(time.Now().Add(60 * time.Millisecond))
				_, err := c.Read(make([]byte, 1))
				if errors.Is(err, os.ErrDeadlineExceeded) {
					held++
				}
			}
			t.Logf("single IP held=%d", held)
			if held > min(limit, cfg.MaxPendingIncomingHandshakesPerIp) {
				t.Fatal("pending limit exceeded")
			}
		})
	}
}

func TestRequeueOnlyWanted(t *testing.T) {
	cfg := fixtureConfig(t.TempDir(), false)
	cfg.IPBlocklist = fixtureNetwork{}
	s := startFDStore(t, 1, []*os.File{fixtureFD(t, t.TempDir(), 0)}, 1)
	s.fresh = true
	cfg.DefaultStorage = s
	cl, err := torrent.NewClient(cfg)
	if err != nil {
		t.Fatal(err)
	}
	defer cl.Close()
	info := metainfo.Info{Name: "fixture", Length: 3 * 16384, PieceLength: 16384, Pieces: make([]byte, 60)}
	raw, err := bencode.Marshal(info)
	if err != nil {
		t.Fatal(err)
	}
	tr, err := cl.AddTorrent(&metainfo.MetaInfo{InfoBytes: raw})
	if err != nil {
		t.Fatal(err)
	}
	tr.DownloadPieces(1, 2)
	requeueWanted := func(tr *torrent.Torrent, begin, end int) bool {
		var r requestRecovery
		now := time.Now()
		spans := []pieceSpan{{begin, end}}
		r.poll(now, 1, 0, begin, spans, recoverySource{Torrent: tr}, allAdvertised)
		return r.poll(now.Add(6*time.Second), 1, 0, begin, spans, recoverySource{Torrent: tr}, allAdvertised) > 0
	}
	if requeueWanted(tr, 0, 1) || !requeueWanted(tr, 0, 3) || tr.PieceState(0).Priority != torrent.PiecePriorityNone ||
		tr.PieceState(1).Priority != torrent.PiecePriorityNormal || tr.PieceState(2).Priority != torrent.PiecePriorityNone {
		t.Fatal("recovery changed selection")
	}
	tr.DisallowDataDownload()
	if requeueWanted(tr, 0, 3) || tr.PieceState(1).Priority != torrent.PiecePriorityNone {
		t.Fatal("recovery bypassed disabled download")
	}
}

// Use real piece states after hashing a complete prefix. Only the clock
// and the stalled byte counter are simulated; no peer traffic is needed.
func TestRequeueVerifiedPrefix(t *testing.T) {
	const size = 16 << 10
	dir := t.TempDir()
	prefix := fixtureFD(t, dir, 256*size)
	s := startFDStore(t, 1, []*os.File{prefix, nil, fixtureFD(t, dir, 0)}, 2)
	s.fresh = true
	cfg := fixtureConfig(dir, false)
	cfg.IPBlocklist = fixtureNetwork{}
	cfg.DefaultStorage = s
	cl, err := torrent.NewClient(cfg)
	if err != nil {
		t.Fatal(err)
	}
	defer cl.Close()
	sum := sha1.Sum(make([]byte, size))
	info := metainfo.Info{Name: "fixture", PieceLength: size, Pieces: bytes.Repeat(sum[:], 260),
		Files: []metainfo.FileInfo{
			{Length: 257 * size, Path: []string{"prefix"}},
			{Length: 2 * size, Path: []string{"skip"}},
			{Length: size, Path: []string{"tail"}},
		}}
	raw, err := bencode.Marshal(info)
	if err != nil {
		t.Fatal(err)
	}
	tr, err := cl.AddTorrent(&metainfo.MetaInfo{InfoBytes: raw})
	if err != nil {
		t.Fatal(err)
	}
	for i := range 256 {
		if err := tr.Piece(i).VerifyDataContext(t.Context()); err != nil || !tr.PieceState(i).Complete {
			t.Fatal("incomplete test prefix", i, err)
		}
	}
	spans := []pieceSpan{{0, 257}, {259, 260}}
	for _, span := range spans {
		tr.DownloadPieces(span.begin, span.end)
	}
	now := time.Now()
	var r requestRecovery
	at := func(seconds int) int {
		return r.poll(now.Add(time.Duration(seconds)*time.Second), 256*size, 0, 0, spans, recoverySource{Torrent: tr}, allAdvertised)
	}
	if at(0) != 0 || at(6) != 0 || r.attempts != 0 || at(7) != 2 || r.attempts != 1 ||
		tr.PieceState(256).Priority != torrent.PiecePriorityNormal ||
		tr.PieceState(257).Priority != torrent.PiecePriorityNone ||
		tr.PieceState(258).Priority != torrent.PiecePriorityNone ||
		tr.PieceState(259).Priority != torrent.PiecePriorityNormal {
		t.Fatal("failed to advance past the verified prefix or changed the selection")
	}
	// A resumed worker has no new payload yet. The production FD cache can
	// skip this entire verified prefix without spending a scan page.
	var resumed requestRecovery
	source := recoverySource{tr, s}
	if resumed.poll(now, 0, 0, 0, spans, source, allAdvertised) != 0 ||
		resumed.poll(now.Add(6*time.Second), 0, 0, 0, spans, source, allAdvertised) != 2 ||
		tr.PieceState(257).Priority != torrent.PiecePriorityNone ||
		tr.PieceState(258).Priority != torrent.PiecePriorityNone {
		t.Fatal("did not skip the verified prefix on resume")
	}
}

// Keep timing observations separate from correctness assertions. An idle
// connection may advertise a large bitfield even if it never sends data.
func TestBackoffCost(t *testing.T) {
	if os.Getenv("SUIMYAKU_THROUGHPUT") != "1" {
		t.Skip("local source probe measurements")
	}
	tr, _, _ := windowReceiver(t, 4096)
	tr.DownloadPieces(0, 4096)
	for i := range 16 {
		windowPeer(t, tr, i, 2048+i, true)
	}
	windowWait(t, func() bool { return len(tr.SuimyakuReadySources()) == 16 })
	full, all := tr.SuimyakuAvailable()
	ready := tr.SuimyakuReadySources()
	if full == nil || full.GetCardinality() != 2063 || len(all) != 16 || all.HasNew(ready) || ready.HasNew(all) {
		t.Fatal("source probe disagrees with the full scan")
	}
	measure := func(label string, f func()) {
		allocs := testing.AllocsPerRun(1000, f)
		start := time.Now()
		for range 5000 {
			f()
		}
		t.Log(label, time.Since(start)/5000, "allocs", allocs)
	}
	measure("probe", func() { _ = tr.SuimyakuReadySources() })
	measure("full", func() { _, _ = tr.SuimyakuAvailable() })
}
