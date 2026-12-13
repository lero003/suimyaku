package main

import (
	"bufio"
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"slices"
	"strings"
	"testing"
	"testing/synctest"
	"time"

	"github.com/RoaringBitmap/roaring/v2"
	"github.com/anacrolix/torrent"
	"github.com/anacrolix/torrent/storage"
	"golang.org/x/time/rate"
)

const ipcID = "2eea7ca8-f48f-4f66-9db3-668248f972b8"

func ipcHeader(op string, plan, torrent int) string {
	return fmt.Sprintf(`{"version":1,"op":%q,"jobID":%q,"planBytes":%d,"torrentBytes":%d}`+"\n", op, ipcID, plan, torrent)
}

func TestLayerTrackerRotation(t *testing.T) {
	ctx, cancel := context.WithCancel(t.Context())
	defer cancel()
	got, done := make(chan struct{}), make(chan struct{})
	close(got)
	if ready, err := metadataReady(ctx, done, got); !ready || err != nil {
		t.Fatal("metadata not ready", err)
	}
	s := jobStatus{Version: 1, JobID: ipcID, Result: "metadata", PendingLayers: 3}
	check := func(result string, pending bool) {
		t.Helper()
		s.Result = result
		line, err := s.frame()
		var response map[string]any
		if err != nil || json.Unmarshal(line, &response) != nil || response["result"] != result {
			t.Fatal("bad frame", err)
		}
		if count, ok := response["pendingLayers"]; ok != pending || (ok && count != float64(3)) {
			t.Fatalf("unexpected layer state: %s", line)
		}
	}
	check("metadata", true)
	close(done)
	if ready, err := metadataReady(ctx, done, got); ready || err != errRotateTracker {
		t.Fatal("missed rotation during layer wait", err)
	}
	for _, result := range []string{"retryTracker", "trackerFailed", "invalid", "resolved"} {
		check(result, false)
	}
	cancel()
	if ready, err := metadataReady(ctx, done, got); ready || err != context.Canceled {
		t.Fatal("missed cancellation", err)
	}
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

func TestIdleRefreshSpacing(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		var r idleRefresh
		cfg := &torrent.ClientConfig{}
		r.enable(cfg)
		for _, tc := range []struct{ quiet, wait time.Duration }{
			{0, 5}, {0, 50}, {17, 33}, {49, 5}, {50, 5}, {800, 5},
		} {
			time.Sleep(tc.quiet * time.Millisecond)
			start := time.Now()
			cfg.SuimyakuIdle <- struct{}{}
			<-r.wake
			r.schedule()
			cfg.SuimyakuIdle <- struct{}{}
			<-r.due
			if elapsed := time.Since(start); elapsed != tc.wait*time.Millisecond {
				t.Fatalf("after %d ms quiet waited %v", tc.quiet, elapsed)
			}
			r.reset()
			r.last = time.Now()
		}
	})
}

func TestIdleRefreshReset(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		var r idleRefresh
		cfg := &torrent.ClientConfig{}
		r.enable(cfg)
		cfg.SuimyakuIdle <- struct{}{}
		<-r.wake
		r.last = time.Now()
		r.schedule()
		time.Sleep(40 * time.Millisecond)
		cfg.SuimyakuIdle <- struct{}{}
		r.reset() // A download limit took effect with a second completion pending.
		if r.due != nil || r.wake == nil || len(r.signal) != 0 || time.Since(r.last) != 40*time.Millisecond {
			t.Fatal("cancelled batch left work pending or delayed the fallback")
		}
		cfg.SuimyakuIdle <- struct{}{}
		<-r.wake
		start := time.Now()
		r.last = start // A polling scan just ran.
		r.schedule()
		<-r.due
		if time.Since(start) != 50*time.Millisecond {
			t.Fatal("a stale timer fired in the new batch")
		}
	})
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
	for _, enabled := range []bool{false, true} {
		line := strings.Replace(ipcHeader("status", 0, 0), "{", fmt.Sprintf(`{"peerSession":8,"includePeers":%t,`, enabled), 1)
		req, err := readRequest(bufio.NewReader(strings.NewReader(line)))
		if (err == nil) != enabled || enabled && req.PeerSession != 8 {
			t.Fatal("peer session without opt-in or not decoded", req, err)
		}
	}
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
			cfg.SuimyakuPipeline != (test.load == "high") || cfg.MaxUnverifiedBytes != 64<<20 ||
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
	received                                int64
	canResume                               bool
	probes                                  int
	seen, cancelled, wanted, high, restored []int
	state                                   func(int) torrent.PieceState
}

func (p *recoveryPieces) SuimyakuCanResume(sample int64) bool {
	return p.canResume && (p.received == 0 || p.received == sample)
}

func (p *recoveryPieces) SuimyakuReadySources() torrent.SuimyakuSources {
	p.probes++
	return fixedSource()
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

func (p *recoveryPieces) skipVerified(i, end int) int { return i }
func (p *recoveryPieces) CancelPieces(i, end int)     { p.cancelled = append(p.cancelled, i) }
func (p *recoveryPieces) DownloadPieces(i, end int)   { p.wanted = append(p.wanted, i) }

func (p *recoveryPieces) setHigh(i int, high bool) {
	if high {
		p.high = append(p.high, i)
	} else {
		p.restored = append(p.restored, i)
	}
}

// One stable, synthetic connection across snapshots.
func fixedSource() torrent.SuimyakuSources { return torrent.SuimyakuSources{{}: {}} }

func allAdvertised() (*roaring.Bitmap, torrent.SuimyakuSources) {
	return nil, fixedSource()
}

func TestRequestRecoveryDebounce(t *testing.T) {
	var r requestRecovery
	start := time.Now()
	at := func(seconds int, bytes int64, eligible bool) bool {
		first := -1
		if eligible {
			first = 0
		}
		return r.poll(start.Add(time.Duration(seconds)*time.Second), bytes, 0, first, []pieceSpan{{0, 1}}, &recoveryPieces{}, allAdvertised) != 0
	}
	if at(0, 0, true) || at(5, 0, true) || !at(6, 0, true) || at(11, 1, true) || at(16, 1, true) || !at(17, 1, true) || at(80, 1, true) {
		t.Fatal("early or repeated recovery")
	}
	if at(81, 2, true) || at(87, 2, false) || at(88, 2, true) || !at(94, 2, true) {
		t.Fatal("unexpected recovery during progress or hash work")
	}
}

func TestQuietBackoffProbes(t *testing.T) {
	var r requestRecovery
	p := &recoveryPieces{}
	var scans int
	at := func(sec int, bytes int64) int {
		return r.poll(time.Unix(int64(sec), 0), bytes, 0, 0, []pieceSpan{{0, 128}}, p,
			func() (*roaring.Bitmap, torrent.SuimyakuSources) {
				scans++
				return allAdvertised()
			})
	}
	if at(0, 0) != 0 || at(6, 0) != 8 || at(12, 0) != 8 || at(18, 0) != 8 || at(24, 0) != 0 {
		t.Fatal("expected three retries followed by backoff")
	}
	for sec := 25; sec < 54; sec++ {
		if at(sec, 0) != 0 || p.probes != (sec-24)/3 || scans != 4 {
			t.Fatal("quiet probe restarted or rescanned", sec, p.probes, scans)
		}
	}
	if at(54, 0) != 0 || scans != 5 || at(55, 1) != 0 || at(59, 1) != 0 || p.probes != 9 {
		t.Fatal("probe moved deadline or persisted during progress")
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
		return r.poll(start.Add(time.Duration(ms)*time.Millisecond), bytes, limit, 10, spans, p, allAdvertised)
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

func TestRecoveryAdvertised(t *testing.T) {
	var r requestRecovery
	now := time.Now()
	have := roaring.New()
	count := 0
	p := &recoveryPieces{state: func(i int) torrent.PieceState {
		s := torrent.PieceState{Priority: torrent.PiecePriorityNormal}
		s.Ok = i != 520
		s.Complete = i == 521
		s.Partial = i == 522
		s.Marking = i == 523
		s.Hashing = i == 524
		s.QueuedForHash = i == 525
		if i == 526 {
			s.Priority = torrent.PiecePriorityNone
		}
		return s
	}}
	at := func(seconds, first int, bytes int64) int {
		return r.poll(now.Add(time.Duration(seconds)*time.Second), bytes, 0, first,
			[]pieceSpan{{0, 100}, {520, 900}, {1000, 1100}}, p, func() (*roaring.Bitmap, torrent.SuimyakuSources) {
				count++
				return have, fixedSource()
			})
	}
	if at(0, 0, 0)+at(5, 0, 0) != 0 || count != 0 {
		t.Fatal("queried peers during normal startup")
	}
	if at(6, 0, 0) != 0 || r.attempts != 0 || len(p.seen) != 0 {
		t.Fatal("no available pieces consumed a retry")
	}
	have.AddRange(501, 800)
	have.AddRange(900, 1001)
	if at(12, 0, 0) != 248 || p.seen[0] != 520 || p.high[0] != 527 ||
		len(p.cancelled) != 8 || !slices.Equal(p.cancelled, p.high[:8]) {
		t.Fatal("wrong advertised selection", len(p.high), p.cancelled)
	}
	if at(18, 0, 0) != 26 || p.high[len(p.high)-1] != 1000 ||
		!slices.Equal(p.restored, p.high[:248]) {
		t.Fatal("did not rotate advertised candidates")
	}
	if at(19, -1, 0) != 0 || !slices.Equal(p.restored, p.high) {
		t.Fatal("did not restore priorities")
	}
	if at(25, 0, 1)+at(30, 0, 2)+at(35, 0, 2) != 0 || count != 3 {
		t.Fatal("queried peer bitmaps on the transfer path")
	}
}

func TestEarlyWindow(t *testing.T) {
	now := time.Now()
	for _, n := range []int{0, 256, 385, 448} {
		have := roaring.New()
		have.AddRange(0, uint64(n))
		p := &recoveryPieces{}
		r := requestRecovery{earlyMax: 448 - 64}
		at := func(ms int) int {
			return r.poll(now.Add(time.Duration(ms)*time.Millisecond), 0, 0, 0,
				[]pieceSpan{{0, 448}}, p, func() (*roaring.Bitmap, torrent.SuimyakuSources) {
					if n == 448 {
						return nil, fixedSource()
					}
					return have, fixedSource()
				})
		}
		if at(0)+at(749) != 0 {
			t.Fatal("did not debounce early scan")
		}
		if n == 256 {
			if at(750) != 256 || at(1500) != 0 || len(p.cancelled) != 8 {
				t.Fatal("available window did not advance")
			}
			continue
		}
		if at(750)+at(5999) != 0 || len(p.seen) != 0 || r.attempts != 0 {
			t.Fatal("early scan without blocking gap", n)
		}
		if n > 0 && at(6000) == 0 {
			t.Fatal("normal recovery skipped", n)
		}
	}
}

func TestRecoveryRetiresCompletedBatch(t *testing.T) {
	start := time.Now()
	done := false
	p := &recoveryPieces{state: func(i int) torrent.PieceState {
		s := torrent.PieceState{Priority: torrent.PiecePriorityNormal}
		s.Ok, s.Complete = true, done
		return s
	}}
	have := roaring.BitmapOf(5, 7)
	r := requestRecovery{earlyMax: 2}
	at := func(ms int, n int64) int {
		return r.poll(start.Add(time.Duration(ms)*time.Millisecond), n, 0, 0, []pieceSpan{{0, 100}},
			p, func() (*roaring.Bitmap, torrent.SuimyakuSources) { return have, fixedSource() })
	}
	if at(0, 0) != 0 || at(800, 0) != 2 || at(1600, 1) != 0 || len(p.restored) != 0 {
		t.Fatal("premature restoration")
	}
	done = true
	if at(2400, 2) != 0 || !slices.Equal(p.restored, []int{5, 7}) {
		t.Fatal("did not retire finished batch")
	}
	n := len(p.seen)
	if at(3200, 3) != 0 || len(p.seen) != n {
		t.Fatal("inspected retired batch during normal progress")
	}
}

func TestSkipVerifiedSelectionGap(t *testing.T) {
	s := &fdStore{pieces: make([]storage.Completion, 11000)}
	for i := 100; i < 10000; i++ {
		s.pieces[i] = storage.Completion{Ok: true, Complete: true}
	}
	source := recoverySource{store: s}
	if source.skipVerified(100, 11000) != 8292 || source.skipVerified(100, 999) != 999 || source.skipVerified(10, 11000) != 10 {
		t.Fatal("FD scan exceeded its budget or crossed a missing piece")
	}
	p := &gapPieces{source: source}
	var r requestRecovery
	at := func(sec int) int {
		return r.poll(time.Unix(int64(sec), 0), 1, 0, 0, []pieceSpan{{0, 10}, {100, 5000}}, p, allAdvertised)
	}
	// Finish the first span exactly at the requeue limit. The cursor
	// now points into the unselected gap preceding the next span.
	p.state = func(i int) torrent.PieceState {
		return torrent.PieceState{Completion: storage.Completion{Ok: true, Complete: i < 2}, Priority: torrent.PiecePriorityNormal}
	}
	if at(0) != 0 || at(6) != 8 || r.span != 1 || r.piece != 10 || at(12) != 0 || len(p.seen) != 10 {
		t.Fatal("verified prefix after selection gap was not skipped", r.span, r.piece, len(p.seen))
	}
}

type gapPieces struct {
	recoveryPieces
	source recoverySource
}

func (p *gapPieces) skipVerified(i, end int) int { return p.source.skipVerified(i, end) }

func TestPostProgressWindowGuards(t *testing.T) {
	for _, tc := range []struct {
		name      string
		idle      bool
		limit     int
		available int
		ready     bool
		want      int
	}{
		{"idle-gap", true, 0, 64, true, 64},
		{"busy", false, 0, 64, true, 0},
		{"capped", true, 32 << 10, 64, true, 0},
		{"small-gap", true, 0, 65, true, 0},
		{"choked", true, 0, 64, false, 0},
	} {
		t.Run(tc.name, func(t *testing.T) {
			r := requestRecovery{earlyMax: 64}
			p := &recoveryPieces{canResume: tc.idle}
			reads := 0
			at := func(ms int) int {
				return r.poll(time.UnixMilli(int64(ms)), 1, tc.limit, 0, []pieceSpan{{0, 128}}, p,
					func() (*roaring.Bitmap, torrent.SuimyakuSources) {
						reads++
						h := roaring.New()
						h.AddRange(uint64(128-tc.available), 128)
						if tc.ready {
							return h, fixedSource()
						}
						return h, nil
					})
			}
			if at(0)+at(749) != 0 || reads != 0 || at(750) != tc.want || at(5999) != 0 {
				t.Fatal("unexpected early recovery", r.attempts, reads)
			}
			if (!tc.idle || tc.limit > 0) && reads != 0 {
				t.Fatal("merged bitmaps without an idle window")
			}
			if tc.want == 0 && (r.attempts != 0 || at(6000) != tc.available) {
				t.Fatal("normal recovery was postponed")
			}
		})
	}
}

func TestRecoveryWindowChangesDuringScan(t *testing.T) {
	for _, changed := range []string{"progress", "choke", "limit"} {
		t.Run(changed, func(t *testing.T) {
			p := &recoveryPieces{canResume: true}
			r := requestRecovery{earlyMax: 64}
			reads := 0
			at := func(ms int) int {
				return r.poll(time.UnixMilli(int64(ms)), 1, 0, 0, []pieceSpan{{0, 128}}, p, func() (*roaring.Bitmap, torrent.SuimyakuSources) {
					reads++
					h := roaring.BitmapOf(65)
					// Model an engine state change between the two lock acquisitions.
					switch changed {
					case "progress":
						p.received = 2
					case "limit":
						p.canResume = false
					case "choke":
						return h, nil
					}
					return h, fixedSource()
				})
			}
			if at(0) != 0 || at(750) != 0 || at(5999) != 0 || reads != 1 || len(p.cancelled)+len(p.high) != 0 ||
				r.attempts != 0 || !r.next.Equal(time.UnixMilli(6000)) {
				t.Fatal("stale promotion or missed deadline", p, r)
			}
		})
	}
}

func TestRecoveryPartialRestall(t *testing.T) {
	p := &recoveryPieces{canResume: true}
	r := requestRecovery{earlyMax: 64}
	at := func(ms int, received int64) int {
		return r.poll(time.UnixMilli(int64(ms)), received, 0, 0, []pieceSpan{{0, 128}}, p, func() (*roaring.Bitmap, torrent.SuimyakuSources) {
			if len(p.high) > 0 {
				return roaring.BitmapOf(66), fixedSource()
			}
			return roaring.BitmapOf(65), fixedSource()
		})
	}
	const partial = 1 + 16<<10
	if at(0, 1) != 0 || at(750, 1) != 1 || at(800, partial) != 0 || at(1550, partial) != 0 || at(6799, partial) != 0 ||
		len(p.restored) != 0 || at(6800, partial) != 1 || !slices.Equal(p.restored, []int{65}) || !slices.Equal(r.boosted, []int{66}) {
		t.Fatal("lost priority or unexpected retry after partial data", p, r)
	}
}
