package main

import (
	"bytes"
	"context"
	"crypto/rand"
	"encoding/binary"
	"errors"
	"io"
	"mime"
	"net"
	"net/http"
	"net/netip"
	"strconv"
	"strings"
	"time"

	"golang.org/x/net/dns/dnsmessage"
	"golang.org/x/net/proxy"
)

// The only socket opened directly by this transport goes to the local proxy.
type socksNetwork struct {
	transferNetwork
	tunnel proxy.ContextDialer
	doh    []*http.Client
}

func defaultDoHResolvers() []netip.Addr {
	return []netip.Addr{netip.MustParseAddr("1.1.1.1"), netip.MustParseAddr("1.0.0.1")}
}

func newSocksNetwork(policy transferNetwork, endpoint netip.AddrPort, resolvers ...netip.Addr) (*socksNetwork, error) {
	if !endpoint.Addr().IsLoopback() || endpoint.Addr().Zone() != "" || endpoint.Port() == 0 || len(resolvers) == 0 {
		return nil, deniedAddress
	}
	for _, resolver := range resolvers {
		if !policy.allowed(resolver) {
			return nil, deniedAddress
		}
	}
	d, err := proxy.SOCKS5("tcp", endpoint.String(), nil, &net.Dialer{Timeout: 3 * time.Second})
	if err != nil {
		return nil, err
	}
	tunnel, ok := d.(proxy.ContextDialer)
	if !ok {
		return nil, deniedAddress
	}
	clients := make([]*http.Client, 0, len(resolvers))
	for _, resolver := range resolvers {
		dns := netip.AddrPortFrom(resolver.Unmap(), 443)
		transport := &http.Transport{
			Proxy: nil, DisableKeepAlives: true, DisableCompression: true,
			DialContext: func(ctx context.Context, network, address string) (net.Conn, error) {
				if address != "cloudflare-dns.com:443" || !policy.allowed(dns.Addr()) {
					return nil, deniedAddress
				}
				return tunnel.DialContext(ctx, "tcp", dns.String())
			},
			MaxResponseHeaderBytes: 16384,
		}
		clients = append(clients, &http.Client{
			Transport:     transport,
			CheckRedirect: func(*http.Request, []*http.Request) error { return deniedAddress },
		})
	}
	return &socksNetwork{policy, tunnel, clients}, nil
}

// Verify both local SOCKS5 reachability and TLS-verified DoH resolution over the proxy.
func (p *socksNetwork) probe(ctx context.Context) error {
	ctx, cancel := context.WithTimeout(ctx, 6*time.Second)
	defer cancel()
	ips, err := p.lookup(ctx, "cloudflare-dns.com", dnsmessage.TypeA)
	if err != nil {
		return err
	}
	if len(ips) == 0 {
		return unavailableDNS
	}
	for _, ip := range ips {
		if !p.allowed(ip) {
			return deniedAddress
		}
	}
	return nil
}

func (*socksNetwork) proxyOnly() bool                               { return true }
func (*socksNetwork) listen(string, string) (net.PacketConn, error) { return nil, deniedAddress }

type tunneledConn struct {
	net.Conn
	target netip.AddrPort
}

// Peer identity must refer to the checked endpoint, never the proxy.
func (c tunneledConn) RemoteAddr() net.Addr { return net.TCPAddrFromAddrPort(c.target) }

func (p *socksNetwork) dial(ctx context.Context, network, address string) (net.Conn, error) {
	if network != "tcp" && network != "tcp4" && network != "tcp6" {
		return nil, deniedAddress
	}
	host, service, err := net.SplitHostPort(address)
	if err != nil {
		return nil, deniedAddress
	}
	port, err := strconv.ParseUint(service, 10, 16)
	if err != nil || port == 0 {
		return nil, deniedAddress
	}
	ctx, cancel := context.WithTimeout(ctx, 12*time.Second)
	defer cancel()
	var ips []netip.Addr
	if ip, err := netip.ParseAddr(host); err == nil {
		ips = []netip.Addr{ip.Unmap()}
	} else {
		if !publicDNSName(host) {
			return nil, deniedAddress
		}
		type result struct {
			ips []netip.Addr
			err error
		}
		results := make(chan result, 2)
		for _, kind := range []dnsmessage.Type{dnsmessage.TypeA, dnsmessage.TypeAAAA} {
			go func() {
				lookupCtx, stop := context.WithTimeout(ctx, 4*time.Second)
				defer stop()
				addresses, err := p.lookup(lookupCtx, host, kind)
				results <- result{addresses, err}
			}()
		}
		for range 2 {
			answer := <-results
			// Transport errors and SERVFAIL on one family may leave a usable
			// answer on the other. Never ignore a forbidden/malformed answer.
			if errors.Is(answer.err, deniedAddress) {
				return nil, deniedAddress
			}
			if answer.err == nil {
				ips = append(ips, answer.ips...)
			}
		}
		ips = interleaveIPs(ips)
	}
	// Check the complete response before sending any CONNECT. A domain-based
	// CONNECT would allow the server to resolve a different (possibly LAN) IP.
	for _, ip := range ips {
		if !p.allowed(ip) {
			return nil, deniedAddress
		}
	}
	var last error = deniedAddress
	for _, ip := range ips {
		if network == "tcp4" && !ip.Is4() || network == "tcp6" && !ip.Is6() {
			continue
		}
		if ctx.Err() != nil {
			return nil, ctx.Err()
		}
		target := netip.AddrPortFrom(ip, uint16(port))
		attempt, stop := context.WithTimeout(ctx, 3*time.Second)
		c, err := p.tunnel.DialContext(attempt, "tcp", target.String())
		stop()
		if err == nil {
			return tunneledConn{c, target}, nil
		}
		last = err
	}
	return nil, last
}

// DNS responses race. Give each family a turn before a stalled proxy can
// spend the entire dial budget on a single family.
func interleaveIPs(ips []netip.Addr) []netip.Addr {
	var v4, v6 []netip.Addr
	for _, ip := range ips {
		if ip.Is4() {
			v4 = append(v4, ip)
		} else {
			v6 = append(v6, ip)
		}
	}
	ordered := make([]netip.Addr, 0, len(ips))
	for i := range max(len(v4), len(v6)) {
		if i < len(v4) {
			ordered = append(ordered, v4[i])
		}
		if i < len(v6) {
			ordered = append(ordered, v6[i])
		}
	}
	return ordered
}

func publicDNSName(host string) bool {
	host = strings.TrimSuffix(strings.ToLower(host), ".")
	lastDot := strings.LastIndexByte(host, '.')
	if len(host) > 253 || lastDot < 0 || strings.Trim(host[lastDot+1:], "0123456789") == "" {
		return false
	}
	for _, suffix := range []string{"local", "localhost", "home.arpa", "internal", "lan", "home", "localdomain", "invalid", "onion", "test", "alt", "arpa"} {
		if host == suffix || strings.HasSuffix(host, "."+suffix) {
			return false
		}
	}
	for _, label := range strings.Split(host, ".") {
		if len(label) == 0 || len(label) > 63 || label[0] == '-' || label[len(label)-1] == '-' {
			return false
		}
		for _, ch := range label {
			if (ch < 'a' || ch > 'z') && (ch < '0' || ch > '9') && ch != '-' {
				return false
			}
		}
	}
	return true
}

var unavailableDNS = errors.New("resolver unavailable")

func (p *socksNetwork) lookup(ctx context.Context, host string, kind dnsmessage.Type) ([]netip.Addr, error) {
	host = strings.ToLower(strings.TrimSuffix(host, "."))
	seen := map[string]bool{}
	for len(seen) < 9 {
		if seen[host] || !publicDNSName(host) {
			return nil, deniedAddress
		}
		msg, err := p.question(ctx, host, kind)
		if err != nil {
			return nil, err
		}
		// A recursive resolver can include the entire CNAME chain, or only
		// the alias. Follow only answer records rooted at the requested name.
		for {
			if seen[host] || len(seen) >= 9 || !publicDNSName(host) {
				return nil, deniedAddress
			}
			var ips []netip.Addr
			var next string
			matched := false
			for _, rr := range msg.Answers {
				if !strings.EqualFold(rr.Header.Name.String(), host+".") {
					continue
				}
				matched = true
				if rr.Header.Class != dnsmessage.ClassINET {
					return nil, deniedAddress
				}
				switch body := rr.Body.(type) {
				case *dnsmessage.CNAMEResource:
					if next != "" {
						return nil, deniedAddress
					}
					next = strings.TrimSuffix(strings.ToLower(body.CNAME.String()), ".")
					if !publicDNSName(next) {
						return nil, deniedAddress
					}
				case *dnsmessage.AResource:
					if kind != dnsmessage.TypeA {
						return nil, deniedAddress
					}
					ips = append(ips, netip.AddrFrom4(body.A))
				case *dnsmessage.AAAAResource:
					if kind != dnsmessage.TypeAAAA {
						return nil, deniedAddress
					}
					ips = append(ips, netip.AddrFrom16(body.AAAA).Unmap())
				default:
					return nil, deniedAddress
				}
			}
			if !matched && len(msg.Answers) > 0 {
				if strings.EqualFold(msg.Questions[0].Name.String(), host+".") {
					return nil, deniedAddress
				}
				break
			}
			if next == "" {
				return ips, nil
			}
			if len(ips) != 0 {
				return nil, deniedAddress
			}
			seen[host] = true
			host = next
		}
	}
	return nil, deniedAddress
}

func (p *socksNetwork) question(ctx context.Context, host string, kind dnsmessage.Type) (*dnsmessage.Message, error) {
	name, err := dnsmessage.NewName(host + ".")
	if err != nil {
		return nil, deniedAddress
	}
	var id [2]byte
	rand.Read(id[:])
	q := dnsmessage.Question{Name: name, Type: kind, Class: dnsmessage.ClassINET}
	req := dnsmessage.Message{Header: dnsmessage.Header{ID: binary.BigEndian.Uint16(id[:]), RecursionDesired: true}, Questions: []dnsmessage.Question{q}}
	data, err := req.Pack()
	if err != nil {
		return nil, deniedAddress
	}
	var last error = unavailableDNS
	for i, client := range p.doh {
		attemptCtx := ctx
		var cancel context.CancelFunc
		if i+1 < len(p.doh) {
			attemptCtx, cancel = context.WithTimeout(ctx, 2500*time.Millisecond)
		}
		msg, err := askDoH(attemptCtx, client, q, req.ID, data)
		if cancel != nil {
			cancel()
		}
		if err == nil {
			return msg, nil
		}
		if errors.Is(err, deniedAddress) {
			return nil, deniedAddress
		}
		last = err
		if ctx.Err() != nil {
			return nil, ctx.Err()
		}
	}
	return nil, last
}

func askDoH(ctx context.Context, client *http.Client, q dnsmessage.Question, id uint16, data []byte) (*dnsmessage.Message, error) {
	const mimeType = "application/dns-message"
	request, err := http.NewRequestWithContext(ctx, http.MethodPost, "https://cloudflare-dns.com/dns-query", bytes.NewReader(data))
	if err != nil {
		return nil, err
	}
	request.Header.Set("Content-Type", mimeType)
	request.Header.Set("Accept", mimeType)
	response, err := client.Do(request)
	if err != nil {
		return nil, err
	}
	defer response.Body.Close()
	if response.StatusCode != http.StatusOK {
		return nil, unavailableDNS
	}
	media, _, err := mime.ParseMediaType(response.Header.Get("Content-Type"))
	if err != nil || media != mimeType {
		return nil, deniedAddress
	}
	buf, err := io.ReadAll(io.LimitReader(response.Body, 65536))
	if err != nil {
		return nil, err
	}
	var msg dnsmessage.Message
	if len(buf) > 65535 || msg.Unpack(buf) != nil || !msg.Response || msg.Truncated || msg.ID != id || msg.OpCode != 0 || len(msg.Questions) != 1 || len(msg.Answers) > 64 {
		return nil, deniedAddress
	}
	reply := msg.Questions[0]
	if reply.Type != q.Type || reply.Class != q.Class || !strings.EqualFold(reply.Name.String(), q.Name.String()) {
		return nil, deniedAddress
	}
	if msg.RCode != dnsmessage.RCodeSuccess {
		return nil, unavailableDNS
	}
	return &msg, nil
}
