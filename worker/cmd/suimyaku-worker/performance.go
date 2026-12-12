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
	Down, Up                                int
	Pending, Dialing, Sending, TCP, UTP     int
	Tracker, DHT, PEX, Incoming, Other      int
	HashQueue, Hashing                      int
	Failures, Timeouts, Denied              int64
	Hits, Misses, LockUS, QueueUS, BrokerUS int64
	ReadBytes, WriteBytes, ReadUS, WriteUS  int64
}

func (c *ioCounters) report(out *performance) {
	out.Hits, out.Misses = c.hits.Load(), c.misses.Load()
	out.LockUS, out.QueueUS, out.BrokerUS = c.lockNS.Load()/1000, c.queueNS.Load()/1000, c.brokerNS.Load()/1000
	out.ReadBytes, out.WriteBytes = c.readBytes.Load(), c.writeBytes.Load()
	out.ReadUS, out.WriteUS = c.readNS.Load()/1000, c.writeNS.Load()/1000
}

type diagnostics struct {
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

// In v1.66.0 a peer with an empty request queue can miss its turn when
// other peers fill the unverified window. Its periodic update also skips
// low queues. Requeue a few pristine wanted pieces to wake independent sources.
// Never toggle the global download permission or touch partial data.
type pieceSpan struct{ begin, end int }

type requestRecovery struct {
	lastBytes             int64
	next                  time.Time
	span, piece, attempts int
}

type pieceRequests interface {
	PieceState(int) torrent.PieceState
	CancelPieces(int, int)
	DownloadPieces(int, int)
}

// Scan each selected piece at most once per stall. A page with no
// candidates costs no retry. Never let fast control polls accelerate scans.
func (r *requestRecovery) poll(now time.Time, bytes int64, limit, first int, spans []pieceSpan, t pieceRequests) int {
	// At very low caps a block may still be waiting on the rate limiter.
	if first < 0 || bytes == 0 || (limit > 0 && limit < 16<<10) {
		*r = requestRecovery{}
		return 0
	}
	if bytes != r.lastBytes {
		*r = requestRecovery{lastBytes: bytes, next: now.Add(6 * time.Second), piece: first}
		// The first unfinished file may be far into a sparse selection.
		r.span = sort.Search(len(spans), func(i int) bool { return spans[i].end > first })
		return 0
	}
	if now.Before(r.next) || r.attempts >= 3 || r.span == len(spans) {
		return 0
	}
	r.next = now.Add(750 * time.Millisecond)
	refreshed := 0
	for examined := 0; examined < 256 && refreshed < 8 && r.span < len(spans); examined++ {
		span := spans[r.span]
		i := max(r.piece, span.begin)
		r.piece = i + 1
		if r.piece == span.end {
			r.span++
		}
		s := t.PieceState(i)
		if !s.Ok || s.Complete || s.Partial || s.Marking || s.Hashing || s.QueuedForHash || s.Priority != torrent.PiecePriorityNormal {
			continue
		}
		t.CancelPieces(i, i+1)
		t.DownloadPieces(i, i+1)
		refreshed++
	}
	if refreshed > 0 {
		r.attempts++
		r.next = now.Add(6 * time.Second)
	}
	return refreshed
}
