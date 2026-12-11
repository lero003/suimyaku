package main

import (
	"context"
	"errors"
	"net"
	"net/netip"

	"github.com/anacrolix/torrent/iplist"
)

var deniedAddress = errors.New("non-public destination")
var specialNetworks = func() []netip.Prefix {
	var out []netip.Prefix
	for _, s := range []string{"0.0.0.0/8", "100.64.0.0/10", "192.0.0.0/24", "192.0.2.0/24", "192.88.99.0/24", "198.18.0.0/15", "198.51.100.0/24", "203.0.113.0/24", "240.0.0.0/4", "2001::/32", "2001:db8::/32", "2002::/16"} {
		out = append(out, netip.MustParsePrefix(s))
	}
	return out
}()

// Implementations validate literal endpoints and every address returned by DNS.
type transferNetwork interface {
	iplist.Ranger
	allowed(netip.Addr) bool
	dial(context.Context, string, string) (net.Conn, error)
	listen(string, string) (net.PacketConn, error)
}

type destinationPolicy struct{ local map[netip.Addr]bool }

func newPolicy() (*destinationPolicy, error) {
	ifaces, err := net.InterfaceAddrs()
	if err != nil {
		return nil, err
	}
	p := &destinationPolicy{local: make(map[netip.Addr]bool)}
	for _, iface := range ifaces {
		if addr, ok := iface.(*net.IPNet); ok {
			if ip, ok := netip.AddrFromSlice(addr.IP); ok {
				p.local[ip.Unmap()] = true
			}
		}
	}
	return p, nil
}
func (p *destinationPolicy) allowed(ip netip.Addr) bool {
	ip = ip.Unmap()
	if !ip.IsGlobalUnicast() || ip.IsPrivate() || ip.Zone() != "" || p.local[ip] {
		return false
	}
	if ip.Is6() && !netip.MustParsePrefix("2000::/3").Contains(ip) {
		return false
	}
	for _, prefix := range specialNetworks {
		if prefix.Contains(ip) {
			return false
		}
	}
	return true
}
func (p *destinationPolicy) NumRanges() int { return len(specialNetworks) + len(p.local) }
func (p *destinationPolicy) Lookup(ip net.IP) (iplist.Range, bool) {
	addr, ok := netip.AddrFromSlice(ip)
	return iplist.Range{Description: "non-public destination"}, !ok || !p.allowed(addr)
}
func (p *destinationPolicy) dial(ctx context.Context, network, address string) (net.Conn, error) {
	host, port, err := net.SplitHostPort(address)
	if err != nil {
		return nil, err
	}
	ips, err := net.DefaultResolver.LookupNetIP(ctx, "ip", host)
	if err != nil {
		return nil, err
	}
	var last error = deniedAddress
	for _, ip := range ips {
		if !p.allowed(ip) {
			return nil, deniedAddress
		}
	}
	for _, ip := range ips {
		var d net.Dialer
		c, err := d.DialContext(ctx, network, net.JoinHostPort(ip.String(), port))
		if err == nil {
			return c, nil
		}
		last = err
	}
	return nil, last
}

type publicPackets struct {
	net.PacketConn
	policy *destinationPolicy
}

func (p publicPackets) WriteTo(b []byte, dest net.Addr) (int, error) {
	udp, ok := dest.(*net.UDPAddr)
	if !ok || !p.policy.allowed(udp.AddrPort().Addr()) {
		return 0, deniedAddress
	}
	return p.PacketConn.WriteTo(b, dest)
}
func (p *destinationPolicy) listen(network, address string) (net.PacketConn, error) {
	c, err := net.ListenPacket(network, address)
	if err != nil {
		return nil, err
	}
	return publicPackets{c, p}, nil
}
