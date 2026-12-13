//go:build suimyaku_probe && darwin

package main

import (
	"bufio"
	"bytes"
	"crypto/sha1"
	"errors"
	"fmt"
	"io"
	"net"
	"os"
	"sync/atomic"
	"testing"
	"time"

	"github.com/anacrolix/torrent"
	"github.com/anacrolix/torrent/bencode"
	"github.com/anacrolix/torrent/metainfo"
	pp "github.com/anacrolix/torrent/peer_protocol"
)

const windowPiece = 1 << 20

// A real engine and real loopback TCP peers. No external discovery or DNS.
func windowReceiver(t *testing.T, pieces int) (*torrent.Torrent, *atomic.Int64, *atomic.Int64) {
	return loadReceiver(t, pieces, "standard", 0)
}

func loadReceiver(t *testing.T, pieces int, load string, down int) (*torrent.Torrent, *atomic.Int64, *atomic.Int64) {
	return configuredReceiver(t, fixtureConfig(t.TempDir(), false), pieces, load, down)
}

func configuredReceiver(t *testing.T, cfg *torrent.ClientConfig, pieces int, load string, down int) (*torrent.Torrent, *atomic.Int64, *atomic.Int64) {
	if !configureLoad(cfg, load, true) {
		t.Fatal(load)
	}
	var limits bandwidth
	limits.configure(cfg, 0, bandwidth{Down: down})
	cfg.IPBlocklist = fixtureNetwork{}
	encryptionDisabled.configure(cfg)
	var held, peak atomic.Int64
	// This fixture completes no piece until explicitly allowed to. Independently
	// count all useful bytes and every outstanding block at request time.
	account := func(delta int64) {
		v := held.Add(delta)
		for high := peak.Load(); v > high; high = peak.Load() {
			if peak.CompareAndSwap(high, v) {
				break
			}
		}
	}
	cfg.Callbacks.SentRequest = []func(torrent.PeerRequestEvent){func(e torrent.PeerRequestEvent) { account(int64(e.Length)) }}
	cfg.Callbacks.DeletedRequest = []func(torrent.PeerRequestEvent){func(e torrent.PeerRequestEvent) { account(-int64(e.Length)) }}
	cfg.Callbacks.ReceivedUsefulData = []func(torrent.ReceivedUsefulDataEvent){func(e torrent.ReceivedUsefulDataEvent) { account(int64(len(e.Message.Piece))) }}
	cl, err := torrent.NewClient(cfg)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { cl.Close() })
	sum := sha1.Sum(make([]byte, windowPiece))
	raw, err := bencode.Marshal(metainfo.Info{Name: "window", Length: int64(pieces * windowPiece),
		PieceLength: windowPiece, Pieces: bytes.Repeat(sum[:], pieces)})
	if err != nil {
		t.Fatal(err)
	}
	spec := torrent.TorrentSpec{InfoBytes: raw, InfoHash: metainfo.HashBytes(raw)}
	spec.DisableInitialPieceCheck = true
	tr, _, err := cl.AddTorrentSpec(&spec)
	if err != nil {
		t.Fatal(err)
	}
	return tr, &held, &peak
}

func windowPeer(t *testing.T, tr *torrent.Torrent, begin, end int, unchoke bool) (net.Conn, *pp.Decoder) {
	l, err := net.ListenTCP("tcp4", &net.TCPAddr{IP: net.IPv4(127, 0, 0, 1)})
	if err != nil {
		t.Fatal(err)
	}
	defer l.Close()
	l.SetDeadline(time.Now().Add(5 * time.Second))
	tr.AddPeers([]torrent.PeerInfo{{Addr: l.Addr(), Source: torrent.PeerSourceTracker}})
	c, err := l.Accept()
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { c.Close() })
	c.SetDeadline(time.Now().Add(15 * time.Second))
	var hello [68]byte
	if _, err := io.ReadFull(c, hello[:]); err != nil {
		t.Fatal(err)
	}
	clear(hello[20:28])
	for i := 48; i < len(hello); i++ {
		hello[i] = byte(begin + 1)
	}
	if _, err := c.Write(hello[:]); err != nil {
		t.Fatal(err)
	}
	bits := make([]bool, tr.NumPieces())
	for i := begin; i < end; i++ {
		bits[i] = true
	}
	if _, err := c.Write((pp.Message{Type: pp.Bitfield, Bitfield: bits}).MustMarshalBinary()); err != nil {
		t.Fatal(err)
	}
	if unchoke {
		if _, err := c.Write((pp.Message{Type: pp.Unchoke}).MustMarshalBinary()); err != nil {
			t.Fatal(err)
		}
	}
	return c, &pp.Decoder{R: bufio.NewReader(c), MaxLength: 1 << 20}
}

func windowWait(t *testing.T, condition func() bool) {
	t.Helper()
	deadline := time.Now().Add(5 * time.Second)
	for !condition() {
		if time.Now().After(deadline) {
			t.Fatal("window condition not met")
		}
		time.Sleep(5 * time.Millisecond)
	}
}

// No status poll or recovery boost. Observe the first actual wire request.
func firstWindowRequest(t *testing.T, c net.Conn, reader *pp.Decoder) pp.Message {
	t.Helper()
	c.SetReadDeadline(time.Now().Add(time.Second))
	for {
		var m pp.Message
		if err := reader.Decode(&m); err != nil {
			t.Fatal(err)
		}
		if m.Type == pp.Request {
			if m.Length != 16<<10 {
				t.Fatal(m)
			}
			return m
		}
	}
}

func TestUnavailableWindow(t *testing.T) {
	t.Run("rare-selected", func(t *testing.T) {
		tr, _, _ := windowReceiver(t, 193)
		tr.DownloadPieces(0, 64)
		tr.DownloadPieces(65, 193)
		windowPeer(t, tr, 65, 129, false)
		windowWait(t, func() bool {
			h, _ := tr.SuimyakuAvailable()
			return h != nil && h.GetCardinality() == 64
		})
		// 0..63 absent, 64 unselected, 65..128 common, 129..192 rare.
		c, reader := windowPeer(t, tr, 64, 193, true)
		if m := firstWindowRequest(t, c, reader); m.Index < 129 || m.Index >= 193 {
			t.Fatal(m)
		}
	})
	t.Run("late-have", func(t *testing.T) {
		tr, _, _ := windowReceiver(t, 258)
		tr.DownloadPieces(0, 257)
		c, reader := windowPeer(t, tr, 257, 258, true)
		windowWait(t, func() bool {
			peers := tr.PeerConns()
			return len(peers) == 1 && peers[0].Stats().RemotePieceCount == 1
		})
		if _, err := c.Write((pp.Message{Type: pp.Have, Index: 256}).MustMarshalBinary()); err != nil {
			t.Fatal(err)
		}
		m := firstWindowRequest(t, c, reader)
		if m.Index != 256 {
			t.Fatal(m)
		}
		if _, err := c.Write((pp.Message{Type: pp.Piece, Index: m.Index, Begin: m.Begin, Piece: make([]byte, m.Length)}).MustMarshalBinary()); err != nil {
			t.Fatal(err)
		}
		windowWait(t, func() bool { s := tr.Stats(); return s.BytesReadUsefulData.Int64() == 16<<10 })
	})
	t.Run("seed", func(t *testing.T) {
		tr, _, _ := windowReceiver(t, 192)
		tr.DownloadPieces(0, 192)
		c, reader := windowPeer(t, tr, 0, 192, true)
		firstWindowRequest(t, c, reader)
	})
}

func TestPartialWindow(t *testing.T) {
	checkPartialWindow(t, false, 4032)
}

func TestSinglePeerWindowWake(t *testing.T) {
	// After verification, leave exactly one piece, one extra block,
	// or one block less than two pieces available for new requests.
	for _, blocks := range []int{4032, 4031, 4030, 4000, 3969} {
		t.Run(fmt.Sprintf("retained_%d", blocks), func(t *testing.T) {
			checkPartialWindow(t, true, blocks)
		})
	}
}

func checkPartialWindow(t *testing.T, notify bool, blocks int) {
	cfg := fixtureConfig(t.TempDir(), false)
	var idle idleRefresh
	if notify {
		idle.enable(cfg)
	}
	tr, held, peak := configuredReceiver(t, cfg, 128, "standard", 0)
	tr.DownloadPieces(0, 64)
	// Use separate peers so their adaptive pipeline can't fill with
	// withheld requests before all prefix pieces are partially downloaded.
	zeros := make([]byte, 16<<10)
	partials := (blocks + 62) / 63
	for i := range partials {
		keep := min(63, blocks-i*63)
		front, decoder := windowPeer(t, tr, i, i+1, true)
		for range keep {
			var m pp.Message
			for m.Type != pp.Request {
				if err := decoder.Decode(&m); err != nil {
					t.Fatalf("prefix piece %d: %v", i, err)
				}
			}
			if int(m.Index) != i || m.Length != 16<<10 {
				t.Fatal(m)
			}
			if _, err := front.Write((pp.Message{Type: pp.Piece, Index: m.Index, Begin: m.Begin, Piece: zeros}).MustMarshalBinary()); err != nil {
				t.Fatal(err)
			}
		}
		windowWait(t, func() bool {
			stats := tr.Stats()
			return stats.BytesReadUsefulData.Int64() == int64((i*63+keep)*len(zeros))
		})
		front.Close()
		windowWait(t, func() bool { return tr.Stats().ActivePeers == 0 && held.Load() == int64((i*63+keep)*len(zeros)) })
	}
	for i := range partials {
		if !tr.PieceState(i).Partial {
			t.Fatal("not partial", i)
		}
	}
	t.Logf("%d partial pieces, retained %d bytes", partials, held.Load())
	tr.DownloadPieces(64, 128)
	back, decoder := windowPeer(t, tr, 64, 128, true)
	windowWait(t, func() bool {
		peers := tr.PeerConns()
		return len(peers) == 1 && peers[0].Stats().RemotePieceCount == 64
	})
	received := int64(blocks * len(zeros))
	var recovery requestRecovery
	at := func(sec int) {
		recovery.poll(time.Unix(int64(sec), 0), received, 0, 0, []pieceSpan{{0, 128}}, recoverySource{Torrent: tr}, tr.SuimyakuAvailable)
	}
	at(0)
	if !notify {
		at(6)
	}
	back.SetReadDeadline(time.Now().Add(4 * time.Second))
	var pending, withheld []pp.Message
	for len(pending) < 64 {
		var m pp.Message
		if err := decoder.Decode(&m); err != nil {
			t.Fatalf("tail requests %d: %v", len(pending), err)
		}
		if m.Type == pp.Request {
			if m.Index < 64 || m.Length != 16<<10 {
				t.Fatal(m)
			}
			pending = append(pending, m)
			if m.Begin+m.Length == windowPiece || len(pending) == 64 {
				withheld = append(withheld, m)
			} else {
				if _, err := back.Write((pp.Message{Type: pp.Piece, Index: m.Index, Begin: m.Begin, Piece: zeros}).MustMarshalBinary()); err != nil {
					t.Fatal(err)
				}
			}
		}
	}
	for _, sec := range []int{12, 18, 24, 60} {
		at(sec)
	}
	back.SetReadDeadline(time.Now().Add(250 * time.Millisecond))
	for {
		var m pp.Message
		if err := decoder.Decode(&m); err != nil {
			if errors.Is(err, os.ErrDeadlineExceeded) {
				break
			}
			t.Fatal(err)
		}
		if m.Type == pp.Request {
			t.Fatal("issued more than 1 MiB beyond retained data")
		}
	}
	if peak.Load() > 64<<20 || held.Load() != received+windowPiece {
		t.Fatalf("peak %d held %d", peak.Load(), held.Load())
	}
	t.Logf("peak useful + outstanding %d bytes", peak.Load())
	// Leave the accounting trial here: after a piece verifies, held
	// still counts its bytes. Now prove the last slot can be reused.
	released := time.Now()
	for _, m := range withheld {
		if _, err := back.Write((pp.Message{Type: pp.Piece, Index: m.Index, Begin: m.Begin, Piece: zeros}).MustMarshalBinary()); err != nil {
			t.Fatal(err)
		}
	}
	windowWait(t, func() bool { return tr.Stats().PiecesComplete == 1 })
	h, _ := tr.SuimyakuAvailable()
	if h == nil || h.GetCardinality() != 63 || h.Contains(uint32(pending[0].Index)) {
		t.Fatal("completed piece counted again on resume")
	}
	if notify {
		if tr.Stats().ActivePeers != 1 {
			t.Fatal("expected only the tail peer")
		}
		select {
		case <-idle.wake:
			idle.schedule()
		case <-time.After(time.Second):
			t.Fatal("verification did not wake the single remaining peer")
		}
		<-idle.due
		idle.run(tr)
		back.SetReadDeadline(released.Add(300 * time.Millisecond))
	} else {
		received += windowPiece
		at(61)
		at(67)
		back.SetReadDeadline(time.Now().Add(3 * time.Second))
	}
	for {
		var m pp.Message
		if err := decoder.Decode(&m); err != nil {
			t.Fatal("no new request after verification", err)
		}
		if m.Type == pp.Request {
			t.Logf("last blocks sent to next request: %v", time.Since(released))
			if m.Index < 64 || m.Index == pending[0].Index {
				t.Fatal(m)
			}
			break
		}
	}
}

// The first peer keeps the connection but never unchokes. A second one
// announces the disjoint half after all three retries. The union is full.
func TestLatePeerAfterChoke(t *testing.T) {
	tr, _, _ := windowReceiver(t, 128)
	tr.DownloadPieces(0, 128)
	windowPeer(t, tr, 0, 64, false)
	windowWait(t, func() bool {
		h, _ := tr.SuimyakuAvailable()
		return h != nil && h.GetCardinality() == 64 && h.Contains(0)
	})
	var r requestRecovery
	at := func(sec int) int {
		return r.poll(time.Unix(int64(sec), 0), 0, 0, 0, []pieceSpan{{0, 128}}, recoverySource{Torrent: tr}, tr.SuimyakuAvailable)
	}
	if at(0) != 0 || at(6) != 64 || at(12) != 64 || at(18) != 64 || at(24) != 0 || r.attempts != 3 {
		t.Fatal("unchanged stall exceeded retry policy", r.attempts)
	}
	c, decoder := windowPeer(t, tr, 64, 128, true)
	windowWait(t, func() bool {
		h, _ := tr.SuimyakuAvailable()
		return h != nil && h.GetCardinality() == 64 && h.Contains(64) && !h.Contains(0)
	})
	if at(26) != 0 || at(27) != 64 || r.attempts != 1 {
		t.Fatal("failed to refresh after availability change")
	}
	c.SetReadDeadline(time.Now().Add(3 * time.Second))
	for {
		var m pp.Message
		if err := decoder.Decode(&m); err != nil {
			t.Fatal(err)
		}
		if m.Type != pp.Request {
			continue
		}
		if m.Index < 64 || m.Length != 16<<10 {
			t.Fatal(m)
		}
		if _, err := c.Write((pp.Message{Type: pp.Piece, Index: m.Index, Begin: m.Begin, Piece: make([]byte, m.Length)}).MustMarshalBinary()); err != nil {
			t.Fatal(err)
		}
		break
	}
	windowWait(t, func() bool { stats := tr.Stats(); return stats.BytesReadUsefulData.Int64() > 0 })
}

// Unchoking can make a previously useless range actionable without changing
// its bitmap. Keep the same TCP connection through the retry limit.
func TestLateUnchokeSameRange(t *testing.T) {
	checkLateSource(t, false)
}

// The first connection permits requests but sends no data. Its replacement
// advertises the same pieces and even uses the same wire peer ID.
func TestLateReplacementSameRange(t *testing.T) {
	checkLateSource(t, true)
}

func checkLateSource(t *testing.T, replacement bool) {
	t.Helper()
	tr, _, _ := windowReceiver(t, 128)
	tr.DownloadPieces(0, 128)
	conn, decoder := windowPeer(t, tr, 0, 64, replacement)
	waitPermission := func(want bool) {
		t.Helper()
		windowWait(t, func() bool {
			h, sources := tr.SuimyakuAvailable()
			return (len(sources) > 0) == want && h != nil && h.GetCardinality() == 64 && h.Contains(0)
		})
	}
	waitPermission(replacement)
	r := requestRecovery{earlyMax: 64}
	at := func(sec int) int {
		return r.poll(time.Unix(int64(sec), 0), 0, 0, 0, []pieceSpan{{0, 128}}, recoverySource{Torrent: tr}, tr.SuimyakuAvailable)
	}
	if at(0) != 0 || at(1) != 64 || at(7) != 64 || at(13) != 64 || at(19) != 0 || len(r.boosted) != 0 {
		t.Fatal("unexpected recovery before source change")
	}
	if replacement {
		conn.Close()
		windowWait(t, func() bool { return tr.Stats().ActivePeers == 0 })
		conn, decoder = windowPeer(t, tr, 0, 64, true)
	} else if _, err := conn.Write((pp.Message{Type: pp.Unchoke}).MustMarshalBinary()); err != nil {
		t.Fatal(err)
	}
	waitPermission(true)
	if at(21) != 0 || at(22) != 64 || r.attempts != 1 {
		t.Fatal("missed new source or skipped backoff")
	}
	conn.SetReadDeadline(time.Now().Add(3 * time.Second))
	for {
		var m pp.Message
		if err := decoder.Decode(&m); err != nil {
			t.Fatal(err)
		}
		if m.Type != pp.Request {
			continue
		}
		if m.Index >= 64 || m.Length != 16<<10 {
			t.Fatal(m)
		}
		if _, err := conn.Write((pp.Message{Type: pp.Piece, Index: m.Index, Begin: m.Begin, Piece: make([]byte, m.Length)}).MustMarshalBinary()); err != nil {
			t.Fatal(err)
		}
		break
	}
	windowWait(t, func() bool { s := tr.Stats(); return s.BytesReadUsefulData.Int64() == 16<<10 })
}

// A peer with only unselected pieces and a disappearing redundant source
// must not restart the exhausted scan. A fresh unchoke should.
func TestRecoverySourceLoss(t *testing.T) {
	tr, _, _ := windowReceiver(t, 192)
	tr.DownloadPieces(0, 128)
	windowPeer(t, tr, 0, 64, true)
	second, _ := windowPeer(t, tr, 16, 64, true)
	waitSources := func(n int) {
		t.Helper()
		windowWait(t, func() bool {
			h, sources := tr.SuimyakuAvailable()
			return len(sources) == n && h != nil && h.GetCardinality() == 64 && h.Contains(0)
		})
	}
	waitSources(2)
	var r requestRecovery
	at := func(sec int) int {
		return r.poll(time.Unix(int64(sec), 0), 0, 0, 0, []pieceSpan{{0, 128}}, recoverySource{Torrent: tr}, tr.SuimyakuAvailable)
	}
	if at(0) != 0 || at(6) != 64 || at(12) != 64 || at(18) != 64 || at(24) != 0 {
		t.Fatal("failed to exhaust recovery")
	}
	windowPeer(t, tr, 128, 192, true)
	windowWait(t, func() bool { return tr.Stats().ActivePeers == 3 })
	if _, err := second.Write((pp.Message{Type: pp.Choke}).MustMarshalBinary()); err != nil {
		t.Fatal(err)
	}
	waitSources(1)
	if at(27) != 0 || at(53) != 0 || at(54) != 0 || r.attempts != 3 {
		t.Fatal("retried without a new selected source")
	}
	if _, err := second.Write((pp.Message{Type: pp.Unchoke}).MustMarshalBinary()); err != nil {
		t.Fatal(err)
	}
	waitSources(2)
	if at(56) != 0 || at(57) != 64 || r.attempts != 1 {
		t.Fatal("missed returning source")
	}
}

func TestLateSelectedPermission(t *testing.T) {
	tr, _, _ := windowReceiver(t, 192)
	tr.DownloadPieces(0, 192)
	windowPeer(t, tr, 0, 64, true)
	windowWait(t, func() bool {
		h, sources := tr.SuimyakuAvailable()
		return len(sources) == 1 && h != nil && h.GetCardinality() == 64
	})
	tr.CancelPieces(0, 64)
	conn, _ := windowPeer(t, tr, 64, 128, false)
	for _, unchoked := range []bool{false, true} {
		if unchoked {
			if _, err := conn.Write((pp.Message{Type: pp.Unchoke}).MustMarshalBinary()); err != nil {
				t.Fatal(err)
			}
		}
		windowWait(t, func() bool {
			have, sources := tr.SuimyakuAvailable()
			return (len(sources) > 0) == unchoked && have != nil && have.GetCardinality() == 64 &&
				have.Contains(64) && have.Contains(127) && !have.Contains(0)
		})
	}
}

// v1.66.0 starts with one request and doubles its next batch after each
// drained queue. At 128 outstanding the nominal ceiling reaches 250.
func TestPipeline(t *testing.T) {
	for _, tc := range []struct {
		load   string
		down   int
		refill bool
	}{
		{"standard", 0, false}, {"high", 0, true}, {"high", 128 << 20, false},
	} {
		tr, _, _ := loadReceiver(t, 32, tc.load, tc.down)
		tr.DownloadPieces(0, 32)
		conn, decoder := windowPeer(t, tr, 0, 32, true)
		request := func() (pp.Message, error) {
			for {
				var m pp.Message
				if err := decoder.Decode(&m); err != nil {
					return m, err
				}
				if m.Type == pp.Request {
					return m, nil
				}
			}
		}
		data := make([]byte, 16<<10)
		for batch := 1; batch <= 128; batch *= 2 {
			reqs := make([]pp.Message, batch)
			for i := range reqs {
				m, err := request()
				if err != nil || m.Length != 16<<10 {
					t.Fatal(tc, batch, i, err)
				}
				reqs[i] = m
			}
			if batch == 128 {
				reqs = reqs[:3]
			}
			for _, m := range reqs {
				if _, err := conn.Write((pp.Message{Type: pp.Piece, Index: m.Index, Begin: m.Begin, Piece: data}).MustMarshalBinary()); err != nil {
					t.Fatal(err)
				}
			}
		}
		windowWait(t, func() bool { s := tr.Stats(); return s.BytesReadUsefulData.Int64() == 130*(16<<10) })
		conn.SetReadDeadline(time.Now().Add(300 * time.Millisecond))
		_, err := request()
		if tc.refill && err != nil || !tc.refill && !errors.Is(err, os.ErrDeadlineExceeded) {
			t.Fatal(tc, err)
		}
		conn.Close()
	}
}

// The second half is initially outside the 64 MiB window. Verifying a piece
// in the first half makes piece 64 requestable without any new HAVE or Unchoke message.
func TestPipelineIdlePeer(t *testing.T) {
	for _, mode := range []string{"standard", "high"} {
		t.Run(mode, func(t *testing.T) { checkIdlePeer(t, mode, false) })
	}
	t.Run("limit-during-delay", func(t *testing.T) { checkIdlePeer(t, "high", true) })
}

func checkIdlePeer(t *testing.T, mode string, limitDuringDelay bool) {
	cfg := fixtureConfig(t.TempDir(), false)
	var idle idleRefresh
	idle.enable(cfg)
	tr, _, _ := configuredReceiver(t, cfg, 128, mode, 0)
	tr.DownloadPieces(0, 128)
	// Advertise both halves before granting permission. Otherwise the back
	// peer can start immediately while the front half has no source.
	back, reader := windowPeer(t, tr, 64, 128, false)
	front, requests := windowPeer(t, tr, 0, 64, false)
	windowWait(t, func() bool {
		h, sources := tr.SuimyakuAvailable()
		return len(sources) == 0 && h == nil
	})
	if _, err := back.Write((pp.Message{Type: pp.Unchoke}).MustMarshalBinary()); err != nil {
		t.Fatal(err)
	}
	windowWait(t, func() bool {
		h, sources := tr.SuimyakuAvailable()
		return len(sources) == 1 && h != nil && h.GetCardinality() == 64
	})
	if _, err := front.Write((pp.Message{Type: pp.Unchoke}).MustMarshalBinary()); err != nil {
		t.Fatal(err)
	}
	data := make([]byte, 16<<10)
	var sent [64]int
	for {
		var m pp.Message
		if err := requests.Decode(&m); err != nil {
			t.Fatal(err)
		}
		if m.Type != pp.Request {
			continue
		}
		if m.Index >= 64 || m.Length != 16<<10 {
			t.Fatal(m)
		}
		if _, err := front.Write((pp.Message{Type: pp.Piece, Index: m.Index, Begin: m.Begin, Piece: data}).MustMarshalBinary()); err != nil {
			t.Fatal(err)
		}
		sent[m.Index]++
		if sent[m.Index] == 64 {
			break
		}
	}
	select {
	case <-idle.wake:
		idle.schedule()
	case <-time.After(3 * time.Second):
		t.Fatal("verification did not signal the idle peer")
	}
	start := time.Now()
	if tr.Stats().PiecesComplete != 1 || idle.wake != nil {
		t.Fatal("signal before completion or repeated wake during batch")
	}
	// Simulate another completion before the deadline.
	select {
	case cfg.SuimyakuIdle <- struct{}{}:
	default:
		t.Fatal("unexpected pending completion")
	}
	if limitDuringDelay {
		cfg.DownloadRateLimiter.SetLimit(bytesRate(1 << 20))
	}
	<-idle.due
	idle.run(tr)
	if idle.due != nil || idle.wake == nil || len(idle.signal) != 0 {
		t.Fatal("batch not drained or timer still armed")
	}
	if limitDuringDelay {
		back.SetReadDeadline(time.Now().Add(120 * time.Millisecond))
		for {
			var m pp.Message
			if err := reader.Decode(&m); errors.Is(err, os.ErrDeadlineExceeded) {
				break
			} else if err != nil {
				t.Fatal(err)
			}
			if m.Type == pp.Request {
				t.Fatal("refreshed a peer after a download cap was applied")
			}
		}
		cfg.DownloadRateLimiter.SetLimit(bytesRate(0))
		idle.run(tr) // Existing polling fallback after the cap is lifted.
	}
	back.SetReadDeadline(time.Now().Add(3 * time.Second))
	for {
		var m pp.Message
		if err := reader.Decode(&m); err != nil {
			t.Fatal(err)
		}
		if m.Type == pp.Request {
			if m.Index < 64 || m.Length != 16<<10 {
				t.Fatal(m)
			}
			t.Logf("completion signal to next TCP request: %.3f ms", time.Since(start).Seconds()*1000)
			break
		}
	}
}

// A tail beyond the 256 extra candidates still fills the request window.
// The second bitfield changes the order but only wakes its owner.
func TestIdlePrefixFirst(t *testing.T) {
	cfg := fixtureConfig(t.TempDir(), false)
	var idle idleRefresh
	idle.enable(cfg)
	const pieces = 64 + 256 + 64
	tr, held, _ := configuredReceiver(t, cfg, pieces, "standard", 0)
	tr.DownloadPieces(0, pieces)
	front, reader := windowPeer(t, tr, 0, 64, true)
	windowWait(t, func() bool {
		h, sources := tr.SuimyakuAvailable()
		return len(sources) == 1 && h != nil && h.GetCardinality() == 64
	})
	windowPeer(t, tr, 64, pieces, true)
	windowWait(t, func() bool {
		h, sources := tr.SuimyakuAvailable()
		return len(sources) == 2 && h == nil
	})
	if held.Load() != 0 {
		t.Fatal("fixture did not reproduce idle prefix")
	}
	stats := tr.Stats()
	idle.poll(tr, &stats, 1024, true)
	idle.poll(tr, &stats, 0, false)
	if !idle.last.IsZero() {
		t.Fatal("early scan while capped or without a blocking gap")
	}
	idle.poll(tr, &stats, 0, true)
	first := idle.last
	idle.poll(tr, &stats, 0, true)
	if first.IsZero() || first != idle.last {
		t.Fatal("expected one startup scan")
	}
	front.SetReadDeadline(time.Now().Add(3 * time.Second))
	for {
		var m pp.Message
		if err := reader.Decode(&m); err != nil {
			t.Fatal(err)
		}
		if m.Type != pp.Request {
			continue
		}
		if m.Index >= 64 || m.Length != 16<<10 {
			t.Fatal(m)
		}
		if _, err := front.Write((pp.Message{Type: pp.Piece, Index: m.Index, Begin: m.Begin, Piece: make([]byte, m.Length)}).MustMarshalBinary()); err != nil {
			t.Fatal(err)
		}
		break
	}
	windowWait(t, func() bool { s := tr.Stats(); return s.BytesReadUsefulData.Int64() == 16<<10 })
}

func TestReceiveWindowSnapshot(t *testing.T) {
	cfg := fixtureConfig(t.TempDir(), false)
	var idle idleRefresh
	idle.enable(cfg)
	tr, _, _ := configuredReceiver(t, cfg, 129, "standard", 0)
	tr.DownloadPieces(0, 128)
	windowPeer(t, tr, 128, 129, true) // unselected
	windowPeer(t, tr, 64, 128, false)
	windowWait(t, func() bool {
		return tr.Stats().ActivePeers == 2 && windowSnapshot(tr).Choked == 1
	})
	if w := windowSnapshot(tr); *w != (receiveWindow{Slots: 4096, Choked: 1}) || tr.SuimyakuCanResume(0) {
		t.Fatal("included an unselected or choked sender", w)
	}
	conn, reader := windowPeer(t, tr, 0, 64, true)
	m := firstWindowRequest(t, conn, reader)
	if w := windowSnapshot(tr); w.Ready != 1 || w.Choked != 1 || w.Requested < 1 || w.Dirty != 0 || tr.SuimyakuCanResume(0) {
		t.Fatal("missing outstanding request", w)
	}
	if _, err := conn.Write((pp.Message{Type: pp.Piece, Index: m.Index, Begin: m.Begin, Piece: make([]byte, m.Length)}).MustMarshalBinary()); err != nil {
		t.Fatal(err)
	}
	windowWait(t, func() bool { return windowSnapshot(tr).Dirty == 1 })
	conn.Close()
	windowWait(t, func() bool { return tr.Stats().ActivePeers == 2 })
	if w := windowSnapshot(tr); w.Ready != 0 || w.Requested != 0 || w.Dirty != 1 || w.Choked != 1 {
		t.Fatal("stale requests or lost partial data", w)
	}
}

func TestWindowBeforeMetadata(t *testing.T) {
	cfg := fixtureConfig(t.TempDir(), false)
	var idle idleRefresh
	idle.enable(cfg)
	cfg.IPBlocklist = fixtureNetwork{}
	var limit bandwidth
	limit.configure(cfg, 0, bandwidth{})
	cl, err := torrent.NewClient(cfg)
	if err != nil {
		t.Fatal(err)
	}
	defer cl.Close()
	tr, _, err := cl.AddTorrentSpec(&torrent.TorrentSpec{InfoHash: metainfo.HashBytes([]byte("missing"))})
	if err != nil {
		t.Fatal(err)
	}
	if tr.SuimyakuCanResume(0) || windowSnapshot(tr) != nil {
		t.Fatal("window without metadata")
	}
}
