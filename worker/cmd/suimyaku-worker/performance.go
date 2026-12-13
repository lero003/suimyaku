package main

import (
	"context"
	"errors"
	"expvar"
	"net"
	"net/netip"
	"sort"
	"strings"
	"sync/atomic"
	"time"

	"github.com/RoaringBitmap/roaring/v2"
	"github.com/anacrolix/torrent"
	"github.com/anacrolix/torrent/iplist"
)

// Enabled only for the selected, visible network inspector. Neither the
// wire report nor the counters contain network or file identifiers.
type ioCounters struct {
	hits, misses, lockNS, queueNS, brokerNS atomic.Int64
	readBytes, writeBytes, readNS, writeNS  atomic.Int64
}

type performance struct {
	Window                                  *receiveWindow `json:"Window,omitempty"`
	Down, Up                                int
	Pending, Dialing, Sending, TCP, UTP     int
	Tracker, DHT, PEX, Incoming, Other      int
	HashQueue, Hashing                      int
	Failures, Timeouts, Denied              int64
	Hits, Misses, LockUS, QueueUS, BrokerUS int64
	ReadBytes, WriteBytes, ReadUS, WriteUS  int64
}

type receiveWindow struct {
	Slots, Dirty, Requested int64
	Ready, Choked           int
}

func windowSnapshot(t *torrent.Torrent) *receiveWindow {
	var w receiveWindow
	w.Slots, w.Dirty, w.Requested, w.Ready, w.Choked = t.SuimyakuWindow()
	if w.Slots == 0 {
		return nil
	}
	return &w
}

func (c *ioCounters) report(out *performance) {
	out.Hits, out.Misses = c.hits.Load(), c.misses.Load()
	out.LockUS, out.QueueUS, out.BrokerUS = c.lockNS.Load()/1000, c.queueNS.Load()/1000, c.brokerNS.Load()/1000
	out.ReadBytes, out.WriteBytes = c.readBytes.Load(), c.writeBytes.Load()
	out.ReadUS, out.WriteUS = c.readNS.Load()/1000, c.writeNS.Load()/1000
}

type diagnostics struct {
	session          uint64
	io               ioCounters
	timeouts, denied atomic.Int64
	previous         map[*torrent.PeerConn]int64
	failedAtStart    int64
}

// v1.66.0 exposes this aggregate per process. Each worker handles one job.
func unsuccessfulDials() int64 {
	if m, ok := expvar.Get("torrent").(*expvar.Map); ok {
		if n, ok := m.Get("unsuccessful dials").(*expvar.Int); ok {
			return n.Value()
		}
	}
	return 0
}

// Count only dial errors observable at the policy boundary. Native peer
// dialers expose no breakdown by timeout in this engine version.
func (d *diagnostics) dialError(err error) {
	if d == nil || err == nil {
		return
	}
	var ne net.Error
	if errors.Is(err, deniedAddress) {
		d.denied.Add(1)
	} else if errors.Is(err, context.DeadlineExceeded) || (errors.As(err, &ne) && ne.Timeout()) {
		d.timeouts.Add(1)
	}
}

func (d *diagnostics) snapshot(stats torrent.TorrentStats, peers []*torrent.PeerConn, b bandwidth) *performance {
	p := &performance{Down: b.Down, Up: b.Up, Pending: stats.PendingPeers, Dialing: stats.HalfOpenPeers,
		HashQueue: stats.PiecesQueuedForHash, Hashing: stats.PiecesHashing, Failures: unsuccessfulDials() - d.failedAtStart,
		Denied: d.denied.Load(), Timeouts: d.timeouts.Load()}
	current := make(map[*torrent.PeerConn]int64, len(peers))
	for _, peer := range peers {
		s := peer.Stats()
		n := s.BytesReadUsefulData.Int64()
		if d.previous != nil && n > d.previous[peer] {
			p.Sending++
		}
		current[peer] = n
		if strings.HasPrefix(peer.Network, "tcp") {
			p.TCP++
		} else if strings.HasPrefix(peer.Network, "udp") || strings.HasPrefix(peer.Network, "utp") {
			p.UTP++
		}
		switch peer.Discovery {
		case torrent.PeerSourceTracker:
			p.Tracker++
		case torrent.PeerSourceDhtGetPeers, torrent.PeerSourceDhtAnnouncePeer:
			p.DHT++
		case torrent.PeerSourcePex:
			p.PEX++
		case torrent.PeerSourceIncoming:
			p.Incoming++
		default:
			p.Other++
		}
	}
	d.previous = current
	d.io.report(p)
	return p
}

// The common path only tests a nil pointer. Keep one counter set for a
// complete I/O even if the inspector closes while a request is in flight.
func (s *fdStore) lockIO(c *ioCounters) {
	if c == nil {
		s.mu.Lock()
		return
	}
	start := time.Now()
	s.mu.Lock()
	c.lockNS.Add(time.Since(start).Nanoseconds())
}

// Keep discovery, encryption and all dial/listen policies independent of
// load. Values are per worker. The per-IP handshake ceiling stays intact.
func configureLoad(cfg *torrent.ClientConfig, load string, restricted bool) bool {
	cfg.EstablishedConnsPerTorrent = 64
	cfg.HalfOpenConnsPerTorrent = 16
	cfg.MaxPendingIncomingHandshakes = 5
	switch load {
	case "", "standard":
	case "low":
		if !restricted {
			cfg.EstablishedConnsPerTorrent = 32
			cfg.HalfOpenConnsPerTorrent = 8
		}
	case "high":
		cfg.SuimyakuPipeline = true
		if !restricted {
			cfg.HalfOpenConnsPerTorrent = 25
		}
	default:
		return false
	}
	cfg.TotalHalfOpenConns = cfg.HalfOpenConnsPerTorrent
	return true
}

// Delegate every decision, including SOCKS-only routing, to the existing
// policy. Only observe results while a diagnostics session is active.
type observedNetwork struct {
	transferNetwork
	active atomic.Pointer[diagnostics]
}

func (n *observedNetwork) Lookup(ip net.IP) (iplist.Range, bool) {
	r, blocked := n.transferNetwork.Lookup(ip)
	if blocked {
		n.active.Load().dialError(deniedAddress)
	}
	return r, blocked
}
func (n *observedNetwork) allowed(ip netip.Addr) bool {
	ok := n.transferNetwork.allowed(ip)
	if !ok {
		n.active.Load().dialError(deniedAddress)
	}
	return ok
}
func (n *observedNetwork) dial(ctx context.Context, network, address string) (net.Conn, error) {
	c, err := n.transferNetwork.dial(ctx, network, address)
	if err != nil {
		n.active.Load().dialError(err)
	}
	return c, err
}

// A burst of completed pieces needs one scan, not one per piece. The worker
// owns the timer. A status request can interrupt the wait without resetting
// it, and ending the attempt leaves no goroutine or callback behind.
type idleRefresh struct {
	signal         chan struct{}
	wake           <-chan struct{}
	due            <-chan time.Time
	last           time.Time
	polledComplete int
}

func (r *idleRefresh) enable(cfg *torrent.ClientConfig) {
	r.signal = make(chan struct{}, 1)
	cfg.SuimyakuIdle = r.signal
	r.wake = r.signal
}

func (r *idleRefresh) schedule() {
	r.wake = nil
	// Batch a short burst even after a quiet period. During sustained
	// verification, keep scans at least 50 ms apart. Further completions
	// cannot move a pending deadline.
	const batch, spacing = 5 * time.Millisecond, 50 * time.Millisecond
	r.due = time.After(max(batch, spacing-time.Since(r.last)))
}

// Clear just the current batch. A signal arriving after the drain is
// preserved, even if it races the start of a scan.
func (r *idleRefresh) reset() {
	select {
	case <-r.signal:
	default:
	}
	r.wake, r.due = r.signal, nil
}

func (r *idleRefresh) run(t *torrent.Torrent) {
	r.reset()
	r.last = time.Now()
	t.SuimyakuRefreshIdle()
}

func (r *idleRefresh) poll(t *torrent.Torrent, stats *torrent.TorrentStats, down int, startupGap bool) {
	if r.signal == nil || down != 0 || stats.ActivePeers < 2 {
		return
	}
	if stats.BytesReadUsefulData.Int64() == 0 {
		// When the prefix peer arrived first, the later bitfield can
		// unblock it without waking it. Try once before stall recovery.
		if startupGap && r.last.IsZero() {
			r.run(t)
		}
		return
	}
	// Fallback for peers becoming idle after verification or a cap
	// being lifted. Don't repeat a scan on every status request.
	if stats.PiecesComplete > r.polledComplete && time.Since(r.last) >= 750*time.Millisecond {
		r.run(t)
		r.polledComplete = stats.PiecesComplete
	}
}

// Selected file ranges, merged at shared pieces.
type pieceSpan struct{ begin, end int }

type requestRecovery struct {
	lastBytes             int64
	next, probe           time.Time
	span, piece, attempts int
	boosted               []int
	earlyMax              int
	early                 bool
	exhausted             *roaring.Bitmap
	sources               torrent.SuimyakuSources
}

type pieceRequests interface {
	SuimyakuCanResume(int64) bool
	SuimyakuReadySources() torrent.SuimyakuSources
	PieceState(int) torrent.PieceState
	CancelPieces(int, int)
	DownloadPieces(int, int)
	setHigh(int, bool)
	skipVerified(int, int) int
}

type recoverySource struct {
	*torrent.Torrent
	store *fdStore
}

// Skip long verified prefixes with one bounded cache read, never holding
// the FD lock across calls into the engine. Every candidate is still
// checked against the engine's current state.
func (s recoverySource) skipVerified(i, end int) int {
	if s.store == nil {
		return i
	}
	s.store.mu.Lock()
	defer s.store.mu.Unlock()
	end = min(end, len(s.store.pieces), i+8192)
	for i < end && s.store.pieces[i].Ok && s.store.pieces[i].Complete {
		i++
	}
	return i
}

func (s recoverySource) setHigh(i int, high bool) {
	p := torrent.PiecePriorityNormal
	if high {
		p = torrent.PiecePriorityHigh
	}
	s.Piece(i).SetPriority(p)
}

func (r *requestRecovery) restore(t pieceRequests) {
	for _, i := range r.boosted {
		t.setHigh(i, false)
	}
	r.boosted = nil
}

func (r *requestRecovery) batchComplete(t pieceRequests) bool {
	for i := len(r.boosted) - 1; i >= 0; i-- {
		if !t.PieceState(r.boosted[i]).Complete {
			return false
		}
	}
	return len(r.boosted) > 0
}

func (r *requestRecovery) rewind(first int, spans []pieceSpan) {
	r.piece = first
	r.span = sort.Search(len(spans), func(i int) bool { return spans[i].end > first })
}

// v1.66.0 orders zero-availability pieces first and charges them against
// MaxUnverifiedBytes even if this peer has no blocks to offer. On a stall,
// move a bounded batch of advertised pieces ahead of that gap. Keep the
// engine's unverified window, selection and download permission unchanged.
func (r *requestRecovery) poll(now time.Time, bytes int64, limit, first int, spans []pieceSpan, t pieceRequests, advertised func() (*roaring.Bitmap, torrent.SuimyakuSources)) int {
	if first < 0 || (limit > 0 && limit < 16<<10) {
		r.restore(t)
		*r = requestRecovery{}
		return 0
	}
	const stall, page, probeEvery = 6 * time.Second, 750 * time.Millisecond, 3 * time.Second
	if r.next.IsZero() || bytes != r.lastBytes {
		r.lastBytes, r.attempts, r.next = bytes, 0, now.Add(stall)
		r.probe = time.Time{}
		r.exhausted, r.sources = nil, nil
		r.early = r.earlyMax > 0 && (bytes == 0 || (limit == 0 && len(r.boosted) == 0))
		if r.early {
			r.next = now.Add(page)
		} else if r.batchComplete(t) {
			// A fast source may finish the entire promoted batch within
			// one poll. Retire it once instead of rechecking all those
			// pieces during every subsequent progress report.
			r.restore(t)
			r.next = now.Add(page)
		}
		r.rewind(first, spans)
		return 0
	}
	if now.Before(r.next) {
		// During the 30 s backoff only a new sender may trigger a full
		// scan. Don't push the original deadline out on a quiet probe.
		if r.probe.IsZero() || now.Before(r.probe) {
			return 0
		}
		r.probe = now.Add(probeEvery)
		ready := t.SuimyakuReadySources()
		if !ready.HasNew(r.sources) {
			r.sources = ready
			return 0
		}
	}
	r.probe = time.Time{}
	// After progress, inspect a blocked window at most once before the
	// normal stall deadline. Never postpone recovery on a late poll.
	if r.early && bytes > 0 {
		deadline := r.next.Add(stall - page)
		if !now.Before(deadline) {
			r.early = false
		} else if limit != 0 || !t.SuimyakuCanResume(bytes) {
			r.early, r.next = false, deadline
			return 0
		}
	}
	r.restore(t)
	if len(spans) == 0 {
		return 0
	}
	have, sources := advertised()
	if r.attempts >= 3 || r.span == len(spans) {
		// Don't continually retry an unchanged stall. Check the actual
		// ranges, not just the count: peers can swap equally sized sets.
		same := have == r.exhausted || (have != nil && r.exhausted != nil && have.Equals(r.exhausted))
		// A new sender may unblock the same range. Losing a sender alone
		// is not a reason to spend another three attempts.
		if same && !sources.HasNew(r.sources) {
			r.sources = sources
			r.next = now.Add(30 * time.Second)
			r.probe = now.Add(probeEvery)
			return 0
		}
		r.attempts, r.exhausted, r.sources = 0, nil, nil
		r.rewind(first, spans)
		if r.span == len(spans) {
			return 0
		}
	}
	if r.early {
		r.early = false
		// Aggregating peer bitmaps releases the engine lock. Recheck the
		// counter, pending requests, permission and limiter before promoting.
		if have == nil || have.IsEmpty() || int(have.GetCardinality()) > r.earlyMax ||
			(bytes > 0 && (len(sources) == 0 || !t.SuimyakuCanResume(bytes))) {
			r.next = r.next.Add(stall - page)
			return 0
		}
	}
	r.next = now.Add(page)
	span := spans[r.span]
	r.rewind(t.skipVerified(max(r.piece, span.begin), span.end), spans)
	refreshed := 0
	for examined := 0; examined < 256 && r.span < len(spans); examined++ {
		span := spans[r.span]
		i := max(r.piece, span.begin)
		if have != nil {
			i = int(have.NextValue(uint32(i)))
			if i < 0 {
				r.span = len(spans)
				break
			}
			if i >= span.end {
				r.rewind(i, spans)
				continue
			}
		}
		r.piece = i + 1
		if r.piece == span.end {
			r.span++
		}
		s := t.PieceState(i)
		if !s.Ok || s.Complete || s.Partial || s.Marking || s.Hashing || s.QueuedForHash || s.Priority != torrent.PiecePriorityNormal {
			continue
		}
		// Changing the priority of an already pending piece alone does
		// not wake idle peers. Requeue at most eight as in v0.9.2.
		if refreshed < 8 {
			t.CancelPieces(i, i+1)
		}
		if have != nil {
			t.setHigh(i, true)
			r.boosted = append(r.boosted, i)
		} else {
			t.DownloadPieces(i, i+1)
		}
		refreshed++
		if have == nil && refreshed == 8 {
			break
		}
	}
	if refreshed > 0 {
		r.attempts++
		r.next = now.Add(stall)
	}
	if have != nil && r.span == len(spans) {
		// A later bitfield/HAVE can expose a previously missing range.
		r.rewind(first, spans)
		r.next = now.Add(stall)
	}
	if r.attempts >= 3 || r.span == len(spans) {
		r.exhausted, r.sources = have, sources
	}
	return refreshed
}
