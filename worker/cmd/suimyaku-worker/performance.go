package main

import (
	"context"
	"errors"
	"expvar"
	"net"
	"net/netip"
	"strings"
	"sync/atomic"
	"time"

	"github.com/anacrolix/torrent"
	"github.com/anacrolix/torrent/iplist"
)

// Enabled only for the selected, visible network inspector. Neither the
// wire report nor the counters contain network or file identifiers.
type ioCounters struct {
	hits, misses, lockNS, brokerNS         atomic.Int64
	readBytes, writeBytes, readNS, writeNS atomic.Int64
}

type performance struct {
	Down, Up                               int
	Pending, Dialing, Sending, TCP, UTP    int
	Tracker, DHT, PEX, Incoming, Other     int
	HashQueue, Hashing                     int
	Failures, Timeouts, Denied             int64
	Hits, Misses, LockUS, BrokerUS         int64
	ReadBytes, WriteBytes, ReadUS, WriteUS int64
}

func (c *ioCounters) report(out *performance) {
	out.Hits, out.Misses = c.hits.Load(), c.misses.Load()
	out.LockUS, out.BrokerUS = c.lockNS.Load()/1000, c.brokerNS.Load()/1000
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
type requestRecovery struct {
	lastBytes int64
	since     time.Time
	tried     bool
}

func (r *requestRecovery) stalled(now time.Time, bytes int64, eligible bool) bool {
	if !eligible || bytes == 0 || r.lastBytes != bytes {
		*r = requestRecovery{lastBytes: bytes, since: now}
		return false
	}
	if r.tried || now.Sub(r.since) < 6*time.Second {
		return false
	}
	r.tried = true
	return true
}

func requeueWanted(t *torrent.Torrent, begin, end int) bool {
	// Bound work under the torrent lock even for huge or sparse layouts.
	refreshed := 0
	for i := begin; i < min(end, begin+256) && refreshed < 8; i++ {
		s := t.PieceState(i)
		if !s.Ok || s.Complete || s.Partial || s.Marking || s.Hashing || s.QueuedForHash || s.Priority != torrent.PiecePriorityNormal {
			continue
		}
		t.CancelPieces(i, i+1)
		t.DownloadPieces(i, i+1)
		refreshed++
	}
	return refreshed != 0
}
