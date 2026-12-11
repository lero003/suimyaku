package main

import (
	"context"
	"errors"
	"net"
	"net/netip"
	"sync"
	"time"

	"github.com/anacrolix/torrent"
	"github.com/anacrolix/torrent/tracker"
	trackerHTTP "github.com/anacrolix/torrent/tracker/http"
)

var errRotateTracker = errors.New("private tracker announce failed")

// Each private tracker gets a separate client, peer cache and allow-list.
// Every outbound BitTorrent dial, including extension-initiated ones, goes here.
type privatePeers struct {
	policy transferNetwork
	mu     sync.RWMutex
	peers  map[netip.AddrPort]bool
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
	var dialer net.Dialer
	return dialer.DialContext(ctx, "tcp", target.String())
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

func announcePrivate(ctx context.Context, raw string, cl *torrent.Client, t *torrent.Torrent, p *privatePeers) error {
	c, err := tracker.NewClient(raw, tracker.NewClientOpts{Http: trackerHTTP.NewClientOpts{DialContext: p.policy.dial}, ListenPacket: p.policy.listen})
	if err != nil {
		return err
	}
	defer c.Close()
	var port uint16
	for _, a := range cl.ListenAddrs() {
		if tcp, ok := a.(*net.TCPAddr); ok {
			port = uint16(tcp.Port)
			break
		}
	}
	req := tracker.AnnounceRequest{InfoHash: t.InfoHash(), PeerId: cl.PeerID(), Port: port, NumWant: 50, Event: tracker.Started}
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
	defer func() {
		if started {
			req.Event = tracker.Stopped
			req.NumWant = 0
			_, _ = announce(context.Background(), 2*time.Second)
		}
	}()
	for {
		response, err := announce(ctx, 15*time.Second)
		if err != nil {
			return err
		}
		started = true
		t.AddPeers(p.admit(response.Peers))
		req.Event = tracker.None
		timer := time.NewTimer(max(30*time.Second, time.Duration(response.Interval)*time.Second))
		select {
		case <-ctx.Done():
			timer.Stop()
			return ctx.Err()
		case <-timer.C:
		}
		if req.Left > 0 && t.Info() != nil && t.BytesCompleted() == t.Length() {
			req.Event = tracker.Completed
		}
	}
}
