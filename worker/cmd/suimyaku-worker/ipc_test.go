package main

import (
	"bufio"
	"bytes"
	"fmt"
	"slices"
	"strings"
	"testing"
	"time"

	"github.com/anacrolix/torrent"
	"golang.org/x/time/rate"
)

const ipcID = "2eea7ca8-f48f-4f66-9db3-668248f972b8"

func ipcHeader(op string, plan, torrent int) string {
	return fmt.Sprintf(`{"version":1,"op":%q,"jobID":%q,"planBytes":%d,"torrentBytes":%d}`+"\n", op, ipcID, plan, torrent)
}

func TestTransferFrames(t *testing.T) {
	for _, invalid := range []string{
		ipcHeader("download", 0, 1), ipcHeader("download", -1, 1),
		ipcHeader("download", 1, -1), ipcHeader("download", maxPlan+1, 0),
		ipcHeader("download", 1, maxTorrent+1), ipcHeader("rehash", 1, 0), ipcHeader("seed", 1, 0),
		ipcHeader("status", 0, 1), ipcHeader("status", 4, 0),
		strings.Repeat(" ", maxFrame) + ipcHeader("status", 0, 0),
	} {
		if _, err := readRequest(bufio.NewReaderSize(strings.NewReader(invalid), maxFrame*2)); err == nil {
			t.Fatal("invalid lengths accepted")
		}
	}
	for _, n := range []int{0, 1, 4096, maxTorrent} {
		var wire bytes.Buffer
		plan := []byte("{\n}\n")
		wire.WriteString(ipcHeader("download", len(plan), n))
		wire.Write(plan)
		wire.Write(bytes.Repeat([]byte{'\n'}, n))
		wire.WriteString(ipcHeader("status", 0, 0))
		r := bufio.NewReaderSize(&wire, maxFrame)
		req, err := readRequest(r)
		if err != nil {
			t.Fatal(err)
		}
		input, err := readInput(r, req)
		if err != nil || !bytes.Equal(input.plan, plan) || len(input.torrent) != n {
			t.Fatal("lost input bytes")
		}
		poll, err := readRequest(r)
		if err != nil || poll.Op != "status" {
			t.Fatal("lost next poll")
		}
	}
	for _, body := range []string{"", "x", "{}short"} {
		if _, err := readInput(strings.NewReader(body), request{PlanBytes: 2, TorrentBytes: 6}); err == nil {
			t.Fatal("accepted truncated input")
		}
	}
}

func FuzzIPC(f *testing.F) {
	f.Add([]byte(ipcHeader("download", 2, 3) + "{}foo"))
	f.Add([]byte(ipcHeader("status", 0, 0)))
	f.Add([]byte(ipcHeader("download", maxPlan, maxTorrent+1)))
	f.Fuzz(func(t *testing.T, data []byte) {
		r := bufio.NewReaderSize(bytes.NewReader(data), maxFrame)
		req, err := readRequest(r)
		if err != nil {
			return
		}
		if req.PlanBytes < 0 || req.PlanBytes > maxPlan || req.TorrentBytes < 0 || req.TorrentBytes > maxTorrent {
			t.Fatal("unbounded body")
		}
		if req.PlanBytes > 0 && req.PlanBytes+req.TorrentBytes <= len(data) {
			_, _ = readInput(r, req)
		}
	})
}

func TestLiveBandwidth(t *testing.T) {
	cfg := torrent.NewDefaultClientConfig()
	var live bandwidth
	live.configure(cfg, 0, bandwidth{Up: 4000})
	down, up := cfg.DownloadRateLimiter, cfg.UploadRateLimiter
	for _, b := range []bandwidth{{5000, 0}, {999, 700}, {0, 0}} {
		frame := fmt.Sprintf(`{"version":1,"op":"status","jobID":%q,"limits":{"down":%d,"up":%d}}`+"\n", ipcID, b.Down, b.Up)
		req, err := readRequest(bufio.NewReader(strings.NewReader(frame)))
		if err != nil || req.Limits == nil || *req.Limits != b {
			t.Fatal("status did not convey both limits")
		}
		live.update(cfg, *req.Limits)
		if down.Limit() != bytesRate(b.Down) || up.Limit() != bytesRate(b.Up) {
			t.Fatal("existing limiters not updated")
		}
	}
	if down.Limit() != rate.Inf || up.Limit() != rate.Inf {
		t.Fatal("zero must remove both limits")
	}
	for _, frame := range []string{
		`"op":"status","limits":{"down":-1,"up":1}`,
		`"op":"status","limits":{"down":1,"up":1024000001}`,
		`"op":"download","planBytes":1,"limits":{"up":1,"down":1}`,
	} {
		wire := fmt.Sprintf(`{"version":1,"jobID":%q,%s}`+"\n", ipcID, frame)
		if _, err := readRequest(bufio.NewReader(strings.NewReader(wire))); err == nil {
			t.Fatal("invalid rate frame")
		}
	}
}

func TestLiveBandwidthPendingUpload(t *testing.T) {
	cfg := torrent.NewDefaultClientConfig()
	var live bandwidth
	live.configure(cfg, 0, bandwidth{})
	up := cfg.UploadRateLimiter
	// An unrestricted peer may already have a full request queued.
	pending := cfg.MaxAllocPeerRequestDataPerConn
	if up.Limit() != rate.Inf || pending <= 128*1024 {
		t.Fatal("expected large unrestricted request")
	}
	next := bandwidth{Down: 4096, Up: 1024}
	live.update(cfg, next)
	if up.Limit() != 1024 || !up.ReserveN(time.Now(), pending).OK() {
		t.Fatalf("cannot serve accepted %d-byte request after limiting upload (burst %d)", pending, up.Burst())
	}
	rotated := torrent.NewDefaultClientConfig()
	live.configure(rotated, 1, bandwidth{})
	if rotated.DownloadRateLimiter.Limit() != 4096 || rotated.UploadRateLimiter.Limit() != 1024 ||
		rotated.UploadRateLimiter.Burst() < rotated.MaxAllocPeerRequestDataPerConn {
		t.Fatal("tracker rotation lost the live limits or the upload burst")
	}
}

func TestPeerDetailOptIn(t *testing.T) {
	for _, op := range []string{"status", "download", "rehash", "seed"} {
		n := 0
		if op != "status" {
			n = 20
		}
		line := strings.Replace(ipcHeader(op, n, n), "{", "{\"includePeers\":true,", 1)
		req, err := readRequest(bufio.NewReader(strings.NewReader(line)))
		if (err == nil && req.IncludePeers) != (op == "status") {
			t.Fatal(op, err)
		}
	}
	var all []string
	for i := 20; i > 0; i-- {
		all = append(all, fmt.Sprintf("peer%02d", i))
	}
	got := displayPeers(all)
	if len(got) != 16 || got[0] != "peer01" || got[15] != "peer16" {
		t.Fatal(got)
	}
}

func TestPerWorkerConnectionLoad(t *testing.T) {
	for _, test := range []struct {
		load                  string
		restricted            bool
		established, attempts int
	}{{"", false, 64, 16}, {"low", false, 32, 8}, {"standard", false, 64, 16}, {"high", false, 64, 25}, {"high", true, 64, 16}, {"low", true, 64, 16}} {
		cfg := torrent.NewDefaultClientConfig()
		cfg.NoDHT, cfg.DisablePEX, cfg.DisableWebseeds, cfg.DisableWebtorrent, cfg.NoDefaultPortForwarding = true, true, true, true, true
		if !configureLoad(cfg, test.load, test.restricted) || cfg.EstablishedConnsPerTorrent != test.established ||
			cfg.HalfOpenConnsPerTorrent != test.attempts || cfg.TotalHalfOpenConns != test.attempts ||
			cfg.MaxPendingIncomingHandshakes != 5 || cfg.MaxPendingIncomingHandshakesPerIp != 8 ||
			!cfg.NoDHT || !cfg.DisablePEX || !cfg.DisableWebseeds || !cfg.DisableWebtorrent || !cfg.NoDefaultPortForwarding || cfg.PieceHashersPerTorrent != 2 {
			t.Fatalf("incorrect load %+v", test)
		}
	}
	if configureLoad(torrent.NewDefaultClientConfig(), "invalid", false) {
		t.Fatal("accepted invalid load")
	}
}

type recoveryPieces struct {
	seen, cancelled, wanted []int
	state                   func(int) torrent.PieceState
}

func (p *recoveryPieces) PieceState(i int) torrent.PieceState {
	p.seen = append(p.seen, i)
	s := torrent.PieceState{Priority: torrent.PiecePriorityNormal}
	s.Ok = true
	if p.state != nil {
		return p.state(i)
	}
	return s
}

func (p *recoveryPieces) CancelPieces(i, end int)   { p.cancelled = append(p.cancelled, i) }
func (p *recoveryPieces) DownloadPieces(i, end int) { p.wanted = append(p.wanted, i) }

func TestRequestRecoveryDebounce(t *testing.T) {
	var r requestRecovery
	start := time.Now()
	at := func(seconds int, bytes int64, eligible bool) bool {
		first := -1
		if eligible {
			first = 0
		}
		return r.poll(start.Add(time.Duration(seconds)*time.Second), bytes, 0, first, []pieceSpan{{0, 1}}, &recoveryPieces{}) != 0
	}
	if at(0, 0, true) || at(10, 0, true) || at(11, 1, true) || at(16, 1, true) || !at(17, 1, true) || at(80, 1, true) {
		t.Fatal("early or repeated recovery")
	}
	if at(81, 2, true) || at(87, 2, false) || at(88, 2, true) || !at(94, 2, true) {
		t.Fatal("unexpected recovery during progress or hash work")
	}
}

func TestRequestRecoveryAfterPrefix(t *testing.T) {
	var r requestRecovery
	start := time.Now()
	spans := []pieceSpan{{1, 2}, {10, 268}, {400, 500}}
	p := &recoveryPieces{state: func(i int) torrent.PieceState {
		s := torrent.PieceState{Priority: torrent.PiecePriorityNormal}
		s.Ok = i != 400
		s.Complete = i < 266
		s.Partial = i == 266
		s.Marking = i == 401
		s.Hashing = i == 402
		s.QueuedForHash = i == 403
		if i == 404 {
			s.Priority = torrent.PiecePriorityNone
		}
		return s
	}}
	at := func(ms, limit int, bytes int64) int {
		return r.poll(start.Add(time.Duration(ms)*time.Millisecond), bytes, limit, 10, spans, p)
	}
	if at(0, 1, 1)+at(30000, 1, 1)+at(30100, 0, 1)+at(36099, 0, 1) != 0 || len(p.seen) != 0 {
		t.Fatal("early recovery after low limit")
	}
	if at(36100, 0, 1) != 0 || len(p.seen) != 256 || p.seen[0] != 10 || r.attempts != 0 || at(36200, 0, 1) != 0 {
		t.Fatal("empty prefix consumed a retry or exceeded scan budget")
	}
	if at(36900, 0, 1) != 8 || !slices.Equal(p.wanted, []int{267, 405, 406, 407, 408, 409, 410, 411}) ||
		!slices.Equal(p.wanted, p.cancelled) || len(p.seen) != 270 {
		t.Fatal("wrong selection after prefix", p.wanted, len(p.seen))
	}
	if at(42899, 0, 1) != 0 || at(42900, 0, 1) != 8 || at(48900, 0, 1) != 8 || at(70000, 0, 1) != 0 ||
		len(p.wanted) != 24 || p.wanted[23] != 427 {
		t.Fatal("retry spacing or cap", p.wanted)
	}
	if at(71000, 0, 2) != 0 || r.attempts != 0 || r.piece != 10 {
		t.Fatal("progress did not reset scan")
	}
}
