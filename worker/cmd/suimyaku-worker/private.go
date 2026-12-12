package main

import (
	"context"
	"errors"
	"net"
	"net/http"
	"net/netip"
	"sync"
	"sync/atomic"
	"time"

	"github.com/anacrolix/torrent"
	"github.com/anacrolix/torrent/tracker"
	trackerHTTP "github.com/anacrolix/torrent/tracker/http"
)

var errRotateTracker = errors.New("private tracker announce failed")

const (
	trackerIdle int32 = iota
	trackerWaiting
	trackerRetrying
)

// Each private tracker gets a separate client, peer cache and allow-list.
// Every outbound BitTorrent dial, including extension-initiated ones, goes here.
type privatePeers struct {
	policy   transferNetwork
	mu       sync.RWMutex
	peers    map[netip.AddrPort]bool
	tracking atomic.Int32
}

func (p *privatePeers) DialerNetwork() string { return "tcp" }
func (p *privatePeers) Dial(ctx context.Context, addr string) (net.Conn, error) {
	target, err := netip.ParseAddrPort(addr)
	if err != nil {
		return nil, deniedAddress
	}
	p.mu.RLock()
	allowed := p.peers[target]
	p.mu.RUnlock()
	if !allowed || !p.policy.allowed(target.Addr()) {
		return nil, deniedAddress
	}
	ctx, cancel := context.WithTimeout(ctx, 5*time.Second)
	defer cancel()
	return p.policy.dial(ctx, "tcp", target.String())
}
func (p *privatePeers) admit(peers []tracker.Peer) []torrent.PeerInfo {
	p.mu.Lock()
	defer p.mu.Unlock()
	var infos []torrent.PeerInfo
	p.peers = make(map[netip.AddrPort]bool)
	for _, peer := range peers {
		ip, ok := netip.AddrFromSlice(peer.IP)
		if !ok || !p.policy.allowed(ip) || peer.Port <= 0 || peer.Port > 65535 {
			continue
		}
		addr := netip.AddrPortFrom(ip.Unmap(), uint16(peer.Port))
		p.peers[addr] = true
		infos = append(infos, torrent.PeerInfo{Addr: net.TCPAddrFromAddrPort(addr), Source: torrent.PeerSourceTracker})
	}
	return infos
}

// Fast failover is useful only before establishing this tracker and when
// another candidate remains. Otherwise allow time for the network to recover.
func retryPrivateAnnounce(ctx context.Context, started, hasNext bool, announce func() (tracker.AnnounceResponse, error)) (tracker.AnnounceResponse, error) {
	retries := 6 // 1 + 2 + 4 + 8 + 16 + 32 seconds between attempts.
	if !started && hasNext {
		retries = 2
	}
	for attempt := 0; ; attempt++ {
		if err := ctx.Err(); err != nil {
			return tracker.AnnounceResponse{}, err
		}
		response, err := announce()
		if err == nil || attempt == retries {
			return response, err
		}
		select {
		case <-ctx.Done():
			return tracker.AnnounceResponse{}, ctx.Err()
		case <-time.After(time.Second << attempt):
		}
	}
}

func privateTrackerRedirect(req *http.Request, via []*http.Request) error {
	// The library checks the original scheme. Also protect HTTP -> HTTPS
	// upgrades from being downgraded later in the same redirect chain.
	if len(via) == 0 || (via[len(via)-1].URL.Scheme == "https" && req.URL.Scheme != "https") {
		return deniedAddress
	}
	return trackerHTTP.DefaultCheckRedirect(req, via)
}

func newPrivateTracker(raw string, policy transferNetwork) (tracker.Client, error) {
	if policy.proxyOnly() && !httpTracker(raw) {
		return nil, deniedAddress
	}
	return tracker.NewClient(raw, tracker.NewClientOpts{
		Http:         trackerHTTP.NewClientOpts{DialContext: policy.dial, CheckRedirect: privateTrackerRedirect},
		ListenPacket: policy.listen,
	})
}

func announcePrivate(ctx context.Context, raw string, cl *torrent.Client, t *torrent.Torrent, p *privatePeers, hasNext bool) error {
	c, err := newPrivateTracker(raw, p.policy)
	if err != nil {
		return err
	}
	defer c.Close()
	req := tracker.AnnounceRequest{InfoHash: t.InfoHash(), PeerId: cl.PeerID(), Port: 0, NumWant: 50, Event: tracker.Started}
	counters := func() {
		stats := t.Stats()
		req.Uploaded = stats.BytesWrittenData.Int64()
		req.Downloaded = stats.BytesReadUsefulData.Int64()
		req.Left = -1
		if t.Info() != nil {
			req.Left = t.Length() - t.BytesCompleted()
		}
	}
	announce := func(parent context.Context, timeout time.Duration) (tracker.AnnounceResponse, error) {
		child, cancel := context.WithTimeout(parent, timeout)
		defer cancel()
		counters()
		return c.Announce(child, req, tracker.AnnounceOpt{UserAgent: "Suimyaku"})
	}
	started := false
	// A partial file selection never advertises the entire torrent as complete.
	var completed <-chan struct{}
	notifyCompleted := func() {
		completed = nil
		req.Event = tracker.Completed
		// Closing IPC after ready cancels ctx; finish this notification within
		// the controller's teardown grace, even if its acknowledgement fails.
		_, _ = announce(context.Background(), time.Second)
	}
	defer func() {
		if !started {
			return
		}
		if completed != nil && t.Complete().Bool() {
			notifyCompleted()
		}
		req.Event = tracker.Stopped
		req.NumWant = 0
		_, _ = announce(context.Background(), 2*time.Second)
	}()
	for {
		p.tracking.Store(trackerWaiting)
		response, err := retryPrivateAnnounce(ctx, started, hasNext, func() (tracker.AnnounceResponse, error) {
			response, err := announce(ctx, 15*time.Second)
			if err != nil {
				p.tracking.Store(trackerRetrying)
			} else {
				p.tracking.Store(trackerIdle)
			}
			return response, err
		})
		if err != nil {
			return err
		}
		if !started && req.Left > 0 {
			completed = t.Complete().On()
		}
		started = true
		t.AddPeers(p.admit(response.Peers))
		req.Event = tracker.None
		timer := time.NewTimer(max(30*time.Second, time.Duration(response.Interval)*time.Second))
		select {
		case <-ctx.Done():
			timer.Stop()
			return ctx.Err()
		case <-completed:
			timer.Stop()
			notifyCompleted()
			// The entire torrent is complete. The controller's next poll releases
			// the client; no tracker failure should rotate it during this window.
			<-ctx.Done()
			return ctx.Err()
		case <-timer.C:
		}
	}
}
