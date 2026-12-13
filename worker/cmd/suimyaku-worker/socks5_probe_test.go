//go:build suimyaku_probe

package main

import (
	"context"
	"crypto/tls"
	"crypto/x509"
	"encoding/binary"
	"encoding/json"
	"errors"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"net/netip"
	"net/url"
	"slices"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"golang.org/x/net/dns/dnsmessage"
)

// A loopback SOCKS server with a synthetic resolver. It can only forward
// to the exact sockets created by checkSwarm.
type testRelay struct {
	bootstrap         atomic.Int32
	fallbackBootstrap atomic.Int32
	listener          net.Listener
	resolver          *httptest.Server
	workers           sync.WaitGroup
	mode              atomic.Int32
	mu                sync.Mutex
	routes            map[string]int
	dnsQueries        int
	unexpected        int
}

const (
	normal int32 = iota
	rejectAuth
	disconnect
	denyConnect
	mixedDNS
	stallDNS
	noAAAA
	stallAAAA
	cnameDNS
	cnameCycle
	failPrimaryDoH
)

func newTestRelay(t *testing.T) *testRelay {
	l, err := net.Listen("tcp4", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	r := &testRelay{listener: l, routes: map[string]int{}}
	r.resolver = httptest.NewTLSServer(http.HandlerFunc(r.resolve))
	t.Cleanup(r.resolver.Close)
	r.workers.Go(func() {
		for {
			c, err := l.Accept()
			if err != nil {
				return
			}
			r.workers.Go(func() { r.handle(c) })
		}
	})
	t.Cleanup(func() { l.Close(); r.workers.Wait() })
	return r
}
func (r *testRelay) network(t *testing.T) *socksNetwork {
	p, err := newSocksNetwork(fixtureNetwork{}, r.listener.Addr().(*net.TCPAddr).AddrPort(), netip.MustParseAddr("127.0.0.2"))
	if err != nil {
		t.Fatal(err)
	}
	r.trustFixture(p)
	return p
}

func (r *testRelay) trustFixture(p *socksNetwork) {
	roots := x509.NewCertPool()
	roots.AddCert(r.resolver.Certificate())
	for _, client := range p.doh {
		client.Transport.(*http.Transport).TLSClientConfig = &tls.Config{RootCAs: roots, ServerName: "example.com"}
	}
}

func (r *testRelay) resolve(w http.ResponseWriter, req *http.Request) {
	if req.Method != "POST" || req.URL.Path != "/dns-query" || req.Host != "cloudflare-dns.com" || req.Header.Get("Content-Type") != "application/dns-message" {
		http.Error(w, "invalid DoH", 400)
		return
	}
	data, err := io.ReadAll(req.Body)
	var msg dnsmessage.Message
	if err != nil || msg.Unpack(data) != nil || len(msg.Questions) != 1 {
		http.Error(w, "invalid", 400)
		return
	}
	q := msg.Questions[0]
	r.mu.Lock()
	r.dnsQueries++
	r.mu.Unlock()
	mode := r.mode.Load()
	if mode == stallDNS || mode == stallAAAA && q.Type == dnsmessage.TypeAAAA {
		<-req.Context().Done()
		return
	}
	if q.Name.String() != "tracker.example.net." && q.Name.String() != "example.com." && q.Name.String() != "mismatch.example.net." && q.Name.String() != "cloudflare-dns.com." {
		http.Error(w, "unexpected name", 400)
		return
	}
	msg.Response = true
	q.Name = dnsmessage.MustNewName(strings.ToUpper(q.Name.String()))
	msg.Questions[0] = q
	header := dnsmessage.ResourceHeader{Name: q.Name, Type: q.Type, Class: q.Class}
	if mode == cnameDNS || mode == cnameCycle {
		alias := dnsmessage.MustNewName("EDGE.example.net.")
		if mode == cnameCycle {
			alias = q.Name
		}
		msg.Answers = append(msg.Answers, dnsmessage.Resource{Header: header, Body: &dnsmessage.CNAMEResource{CNAME: alias}})
		header.Name = dnsmessage.MustNewName("edge.EXAMPLE.net.")
	}
	if q.Type == dnsmessage.TypeA {
		ip := [4]byte{127, 0, 0, 1}
		if strings.EqualFold(q.Name.String(), "cloudflare-dns.com.") {
			ip = [4]byte{104, 16, 248, 249}
		}
		msg.Answers = append(msg.Answers, dnsmessage.Resource{Header: header, Body: &dnsmessage.AResource{A: ip}})
	} else if mode == mixedDNS {
		msg.Answers = []dnsmessage.Resource{{Header: header, Body: &dnsmessage.AAAAResource{AAAA: netip.MustParseAddr("fd00::1").As16()}}}
	} else if mode == noAAAA {
		msg.RCode = dnsmessage.RCodeServerFailure
	}
	reply, err := msg.Pack()
	if err != nil {
		http.Error(w, "packing", 500)
		return
	}
	w.Header().Set("Content-Type", "application/dns-message")
	w.Write(reply)
}
func (r *testRelay) expectRoutes(t *testing.T, first, second string, peer int) {
	r.mu.Lock()
	defer r.mu.Unlock()
	for _, raw := range []string{first, second} {
		u, err := url.Parse(raw)
		if err != nil {
			t.Fatal(err)
		}
		r.routes[u.Host] = 0
	}
	r.routes[net.JoinHostPort("127.0.0.1", strconv.Itoa(peer))] = 0
	t.Cleanup(func() {
		r.mu.Lock()
		defer r.mu.Unlock()
		for addr, n := range r.routes {
			if n < 2 {
				t.Errorf("missing CONNECT for %s (%d)", addr, n)
			}
		}
		if r.dnsQueries < 4 || r.unexpected != 0 {
			t.Errorf("queries=%d unexpected=%d", r.dnsQueries, r.unexpected)
		}
	})
}
func (r *testRelay) handle(c net.Conn) {
	defer c.Close()
	c.SetDeadline(time.Now().Add(20 * time.Second))
	var greeting [3]byte
	if _, err := io.ReadFull(c, greeting[:]); err != nil || greeting != [3]byte{5, 1, 0} {
		return
	}
	mode := r.mode.Load()
	if mode == rejectAuth {
		c.Write([]byte{5, 255})
		return
	}
	c.Write([]byte{5, 0})
	var b [22]byte
	if _, err := io.ReadFull(c, b[:4]); err != nil {
		return
	}
	if b[0] != 5 || b[1] != 1 || b[2] != 0 || (b[3] != 1 && b[3] != 4) {
		r.mu.Lock()
		r.unexpected++
		r.mu.Unlock()
		return
	}
	end := 8
	if b[3] == 4 {
		end = 20
	}
	if _, err := io.ReadFull(c, b[4:end+2]); err != nil {
		return
	}
	if mode == disconnect {
		return
	}
	if mode == denyConnect {
		c.Write([]byte{5, 2, 0, 1, 0, 0, 0, 0, 0, 0})
		return
	}
	target := net.JoinHostPort(net.IP(b[4:end]).String(), strconv.Itoa(int(binary.BigEndian.Uint16(b[end:]))))
	okReply := []byte{5, 0, 0, 1, 127, 0, 0, 1, 0, 1}
	if target == "127.0.0.2:443" || target == "1.1.1.1:443" {
		r.bootstrap.Add(1)
		if mode == failPrimaryDoH && target == "1.1.1.1:443" {
			c.Write([]byte{5, 2, 0, 1, 0, 0, 0, 0, 0, 0})
			return
		}
		target = r.resolver.Listener.Addr().String()
	} else if target == "1.0.0.1:443" {
		r.fallbackBootstrap.Add(1)
		target = r.resolver.Listener.Addr().String()
	} else {
		r.mu.Lock()
		_, allowed := r.routes[target]
		if allowed {
			r.routes[target]++
		} else {
			r.unexpected++
		}
		r.mu.Unlock()
		if !allowed {
			return
		}
	}
	upstream, err := net.DialTimeout("tcp", target, time.Second)
	if err != nil {
		return
	}
	defer upstream.Close()
	c.Write(okReply)
	done := make(chan struct{})
	go func() { io.Copy(upstream, c); upstream.Close(); close(done) }()
	io.Copy(c, upstream)
	c.Close()
	<-done
}

func trapLocalDNS(t *testing.T) {
	var localDNS atomic.Int32
	old := net.DefaultResolver
	net.DefaultResolver = &net.Resolver{PreferGo: true, Dial: func(context.Context, string, string) (net.Conn, error) {
		localDNS.Add(1)
		return nil, deniedAddress
	}}
	t.Cleanup(func() {
		net.DefaultResolver = old
		if localDNS.Load() != 0 {
			t.Errorf("attempted %d system DNS calls", localDNS.Load())
		}
	})
}

func TestSOCKS5Swarm(t *testing.T) {
	trapLocalDNS(t)
	t.Run("private", func(t *testing.T) { checkSwarm(t, "v1", true, false) })
	t.Run("public", func(t *testing.T) { checkSwarm(t, "v1", true, true) })
	t.Run("v2", func(t *testing.T) { checkSwarm(t, "v2", true, true) })
}

func TestSOCKS5Failures(t *testing.T) {
	trapLocalDNS(t)
	r := newTestRelay(t)
	p := r.network(t)
	ctx := t.Context()
	if _, err := p.listen("udp", ""); err == nil {
		t.Fatal("UDP listener allowed")
	}
	if _, err := newPrivateTracker("udp://unused.test:80", p); err == nil {
		t.Fatal("UDP tracker allowed")
	}
	if _, err := p.dial(ctx, "udp", "127.0.0.1:80"); err == nil {
		t.Fatal("UDP dial allowed")
	}
	if _, err := p.dial(ctx, "tcp", "192.168.1.1:80"); err == nil {
		t.Fatal("LAN allowed")
	}
	// A direct connection would succeed, including after the proxy stops.
	trap, err := net.Listen("tcp4", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer trap.Close()
	addr := trap.Addr().(*net.TCPAddr).AddrPort()
	peers := privatePeers{policy: p, peers: map[netip.AddrPort]bool{addr: true}}
	for _, mode := range []int32{rejectAuth, disconnect, denyConnect} {
		r.mode.Store(mode)
		if _, err := peers.Dial(ctx, addr.String()); err == nil {
			t.Fatal("peer used direct fallback")
		}
		if _, err := p.dial(ctx, "tcp", addr.String()); err == nil {
			t.Fatal("numeric tracker used direct fallback")
		}
		if _, err := p.dial(ctx, "tcp", "tracker.example.net:80"); err == nil {
			t.Fatal("tracker bypassed failed proxy")
		}
	}
	r.mode.Store(mixedDNS)
	if _, err := p.dial(ctx, "tcp", "tracker.example.net:80"); !errors.Is(err, deniedAddress) {
		t.Fatal("mixed DNS answer", err)
	}
	r.mode.Store(stallDNS)
	child, cancel := context.WithTimeout(ctx, 200*time.Millisecond)
	defer cancel()
	if _, err := p.dial(child, "tcp", "tracker.example.net:80"); err == nil || child.Err() == nil {
		t.Fatal("DNS cancellation", err)
	}
	r.listener.Close()
	if _, err := peers.Dial(ctx, addr.String()); err == nil {
		t.Fatal("dead proxy fallback")
	}
	trap.(*net.TCPListener).SetDeadline(time.Now().Add(100 * time.Millisecond))
	if c, err := trap.Accept(); err == nil {
		c.Close()
		t.Fatal("direct socket detected")
	}
	r.mu.Lock()
	defer r.mu.Unlock()
	if r.unexpected != 0 {
		t.Fatal("unapproved SOCKS target")
	}
}

func TestSOCKS5DestinationPolicy(t *testing.T) {
	trapLocalDNS(t)
	policy, err := newPolicy()
	if err != nil {
		t.Fatal(err)
	}
	r := newTestRelay(t)
	endpoint := r.listener.Addr().(*net.TCPAddr).AddrPort()
	if _, err := newSocksNetwork(policy, endpoint, netip.MustParseAddr("127.0.0.1")); err == nil {
		t.Fatal("local resolver accepted")
	}
	// This is just an address inside SOCKS CONNECT. The relay answers
	// in-process, returning a loopback IP that must be rejected.
	p, err := newSocksNetwork(policy, endpoint, netip.MustParseAddr("1.1.1.1"))
	if err != nil {
		t.Fatal(err)
	}
	r.trustFixture(p)
	if _, err := p.dial(t.Context(), "tcp", "tracker.example.net:80"); !errors.Is(err, deniedAddress) {
		t.Fatal("loopback DNS response", err)
	}
	r.mu.Lock()
	defer r.mu.Unlock()
	if r.dnsQueries != 2 || r.unexpected != 0 {
		t.Fatal("DNS policy bypass")
	}
}

// Repeat the failure paths with a full v2-only pin. Public discovery
// requested by the caller must still yield to the proxy-only policy.
func proxyMagnetCases(t *testing.T, check func(*testing.T, string, string)) {
	t.Helper()
	for _, tc := range []struct{ name, topic, hash string }{
		{"v1", "btih:", strings.Repeat("01", 20)},
		{"v2", "btmh:1220", strings.Repeat("02", 32)},
	} {
		t.Run(tc.name, func(t *testing.T) {
			check(t, tc.hash, "magnet:?xt=urn:"+tc.topic+tc.hash)
		})
	}
}

func TestSOCKS5NoHTTPTracker(t *testing.T) {
	proxyMagnetCases(t, checkNoHTTPTracker)
}

func checkNoHTTPTracker(t *testing.T, hash, magnet string) {
	trapLocalDNS(t)
	p := newTestRelay(t).network(t)
	for _, suffix := range []string{"", "&tr=udp%3A%2F%2Funused.test%3A80"} {
		plan, err := json.Marshal(downloadPlan{Socks5Port: new(uint16), Hash: hash, Magnet: magnet + suffix, PublicMagnet: true, Discovery: true, PeerEncryption: encryptionEnabled})
		if err != nil {
			t.Fatal(err)
		}
		server, controller := net.Pipe()
		ctx, cancel := context.WithTimeout(t.Context(), 2*time.Second)
		exited := make(chan error, 1)
		dir := t.TempDir()
		go func() {
			defer server.Close()
			exited <- runTransfer(ctx, "job", dir, nil, server, false, p, transferInput{plan: plan})
		}()
		var status jobStatus
		controller.SetReadDeadline(time.Now().Add(time.Second))
		err = json.NewDecoder(controller).Decode(&status)
		cancel()
		controller.Close()
		if result := <-exited; result != nil || err != nil || status.Result != "noTracker" {
			t.Fatal("expected noTracker", result, err, status.Result)
		}
	}
}

func TestSOCKS5AddressOrder(t *testing.T) {
	a, b := netip.MustParseAddr("192.0.2.1"), netip.MustParseAddr("192.0.2.2")
	x, y := netip.MustParseAddr("2001:db8::1"), netip.MustParseAddr("2001:db8::2")
	z, w := netip.MustParseAddr("2001:db8::3"), netip.MustParseAddr("2001:db8::4")
	for _, tc := range []struct{ replies, want []netip.Addr }{
		{[]netip.Addr{x, y, z, w, a, b}, []netip.Addr{a, x, b, y, z, w}},
		{[]netip.Addr{a, b, x, y, z, w}, []netip.Addr{a, x, b, y, z, w}},
		{[]netip.Addr{x, a, b}, []netip.Addr{a, x, b}},
		{[]netip.Addr{x, y}, []netip.Addr{x, y}},
		{[]netip.Addr{a, b}, []netip.Addr{a, b}},
	} {
		if got := interleaveIPs(tc.replies); !slices.Equal(got, tc.want) {
			t.Errorf("got %v, want %v", got, tc.want)
		}
	}
}

func TestSOCKS5DNSCompatibility(t *testing.T) {
	trapLocalDNS(t)
	r := newTestRelay(t)
	p := r.network(t)
	for _, name := range []string{"localhost", "printer.local", "test.LOCALHOST.", "host.home.arpa", "nas.internal", "files.lan", "secret.onion", "x.invalid", "a..b", "0177.0.0.1", "127.1", "host.123."} {
		if _, err := p.dial(t.Context(), "tcp", name+":80"); !errors.Is(err, deniedAddress) {
			t.Fatal("invalid name accepted", name)
		}
	}
	r.mu.Lock()
	blocked := r.dnsQueries == 0
	r.mu.Unlock()
	if !blocked {
		t.Fatal("sent local name to resolver")
	}
	r.mode.Store(cnameDNS)
	if ips, err := p.lookup(t.Context(), "Tracker.Example.net.", dnsmessage.TypeA); err != nil || len(ips) != 1 || !ips[0].IsLoopback() {
		t.Fatal("mixed case CNAME", ips, err)
	}
	r.mode.Store(cnameCycle)
	if _, err := p.lookup(t.Context(), "tracker.example.net", dnsmessage.TypeA); !errors.Is(err, deniedAddress) {
		t.Fatal("alias cycle accepted")
	}
	l, err := net.Listen("tcp4", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer l.Close()
	r.mu.Lock()
	r.routes[l.Addr().String()] = 0
	r.mu.Unlock()
	for _, mode := range []int32{noAAAA, stallAAAA} {
		r.mode.Store(mode)
		c, err := p.dial(t.Context(), "tcp4", "tracker.example.net:"+strconv.Itoa(l.Addr().(*net.TCPAddr).Port))
		if err != nil {
			t.Fatal("lost valid A answer", err)
		}
		c.Close()
		accepted, err := l.Accept()
		if err != nil {
			t.Fatal(err)
		}
		accepted.Close()
	}
}

func TestSOCKS5IPv6AndTLS(t *testing.T) {
	trapLocalDNS(t)
	r := newTestRelay(t)
	p := r.network(t)
	listener, err := net.Listen("tcp6", "[::1]:0")
	if err != nil {
		t.Fatal(err)
	}
	defer listener.Close()
	r.mu.Lock()
	r.routes[listener.Addr().String()] = 0
	r.mu.Unlock()
	if _, err := p.dial(t.Context(), "tcp4", listener.Addr().String()); err == nil {
		t.Fatal("family mismatch")
	}
	c, err := p.dial(t.Context(), "tcp6", listener.Addr().String())
	if err != nil {
		t.Fatal(err)
	}
	c.Close()
	accepted, err := listener.Accept()
	if err != nil {
		t.Fatal(err)
	}
	accepted.Close()
	sni := make(chan string, 2)
	server := httptest.NewUnstartedServer(http.HandlerFunc(func(w http.ResponseWriter, req *http.Request) {
		if req.Host == "" || req.TLS.ServerName != "example.com" {
			t.Error("missing SNI")
		}
		w.WriteHeader(http.StatusOK)
	}))
	server.TLS = &tls.Config{GetConfigForClient: func(h *tls.ClientHelloInfo) (*tls.Config, error) { sni <- h.ServerName; return nil, nil }}
	server.StartTLS()
	defer server.Close()
	r.mu.Lock()
	r.routes[server.Listener.Addr().String()] = 0
	r.mu.Unlock()
	roots := x509.NewCertPool()
	roots.AddCert(server.Certificate())
	for _, host := range []string{"example.com", "mismatch.example.net"} {
		tr := &http.Transport{DialContext: p.dial, TLSClientConfig: &tls.Config{RootCAs: roots}, DisableKeepAlives: true}
		client := http.Client{Transport: tr, Timeout: 5 * time.Second}
		response, err := client.Get("https://" + host + ":" + strconv.Itoa(server.Listener.Addr().(*net.TCPAddr).Port) + "/announce")
		if response != nil {
			response.Body.Close()
		}
		if (err == nil) != (host == "example.com") {
			t.Fatalf("certificate check %s: %v", host, err)
		}
		select {
		case got := <-sni:
			if got != host {
				t.Fatal("SNI mismatch", got)
			}
		case <-time.After(time.Second):
			t.Fatal("no TLS handshake")
		}
	}
	r.mu.Lock()
	defer r.mu.Unlock()
	if r.routes[listener.Addr().String()] != 1 || r.routes[server.Listener.Addr().String()] != 2 {
		t.Fatal("unexpected CONNECT count")
	}
}

func TestSOCKS5WorkerPlan(t *testing.T) {
	proxyMagnetCases(t, checkSOCKS5WorkerPlan)
}

func checkSOCKS5WorkerPlan(t *testing.T, hash, magnet string) {
	trapLocalDNS(t)
	r := newTestRelay(t)
	port := r.listener.Addr().(*net.TCPAddr).AddrPort().Port()
	for _, proxyPort := range []*uint16{nil, &port} {
		plan, err := json.Marshal(downloadPlan{Socks5Port: proxyPort, Hash: hash, Magnet: magnet + "&tr=http%3A%2F%2Ftracker.example.net%2Fannounce", PublicMagnet: true, Discovery: true, PeerEncryption: encryptionEnabled})
		if err != nil {
			t.Fatal(err)
		}
		server, controller := net.Pipe()
		ctx, cancel := context.WithTimeout(t.Context(), 5*time.Second)
		ops := make(chan request)
		dir := t.TempDir()
		done := make(chan error, 1)
		go func() {
			defer server.Close()
			done <- downloadSession(ctx, "job", dir, ops, server, false, transferInput{plan: plan})
		}()
		var status jobStatus
		controller.SetReadDeadline(time.Now().Add(4 * time.Second))
		err = json.NewDecoder(controller).Decode(&status)
		if proxyPort != nil {
			// The mock resolver presents an untrusted certificate. The worker must
			// reach it via the configured CONNECT and stop before sending a query.
			for start := time.Now(); time.Since(start) < 2*time.Second && r.bootstrap.Load() == 0; {
				time.Sleep(10 * time.Millisecond)
			}
		}
		cancel()
		controller.Close()
		<-done
		if err != nil || (proxyPort == nil && status.Result != "invalid") || (proxyPort != nil && (status.Result != "metadata" || r.bootstrap.Load() == 0)) {
			t.Fatal(status.Result, err, r.bootstrap.Load())
		}
	}
	r.mu.Lock()
	defer r.mu.Unlock()
	if r.dnsQueries != 0 || r.unexpected != 0 {
		t.Fatal("untrusted server used")
	}
}

func TestSOCKS5DoHFailover(t *testing.T) {
	trapLocalDNS(t)
	policy, err := newPolicy()
	if err != nil {
		t.Fatal(err)
	}
	r := newTestRelay(t)
	endpoint := r.listener.Addr().(*net.TCPAddr).AddrPort()
	p, err := newSocksNetwork(policy, endpoint, defaultDoHResolvers()...)
	if err != nil {
		t.Fatal(err)
	}
	r.trustFixture(p)
	r.mode.Store(failPrimaryDoH)
	if err := p.probe(t.Context()); err != nil {
		t.Fatalf("expected failover to 1.0.0.1: %v", err)
	}
	if r.bootstrap.Load() == 0 || r.fallbackBootstrap.Load() == 0 {
		t.Fatalf("expected primary and fallback attempts, got primary=%d fallback=%d",
			r.bootstrap.Load(), r.fallbackBootstrap.Load())
	}
	// Policy violations on the primary resolver must not fail over to the secondary.
	r.bootstrap.Store(0)
	r.fallbackBootstrap.Store(0)
	r.mode.Store(cnameCycle)
	if _, err := p.lookup(t.Context(), "tracker.example.net", dnsmessage.TypeA); !errors.Is(err, deniedAddress) {
		t.Fatalf("expected deniedAddress on cycle, got %v", err)
	}
	if r.fallbackBootstrap.Load() != 0 {
		t.Fatalf("policy violation triggered fallback: %d", r.fallbackBootstrap.Load())
	}
}

func TestCheckProxySession(t *testing.T) {
	trapLocalDNS(t)
	policy, err := newPolicy()
	if err != nil {
		t.Fatal(err)
	}
	r := newTestRelay(t)
	endpoint := r.listener.Addr().(*net.TCPAddr).AddrPort()
	port := endpoint.Port()
	factory := func(requested uint16) (*socksNetwork, error) {
		if requested != port {
			t.Errorf("unexpected requested port %d != %d", requested, port)
		}
		p, err := newSocksNetwork(policy, endpoint, defaultDoHResolvers()...)
		if err != nil {
			return nil, err
		}
		r.trustFixture(p)
		return p, nil
	}
	run := func(raw string, f func(uint16) (*socksNetwork, error)) response {
		server, client := net.Pipe()
		done := make(chan error, 1)
		go func() {
			defer server.Close()
			done <- checkProxySession(t.Context(), "job", server, []byte(raw), f)
		}()
		var out response
		client.SetReadDeadline(time.Now().Add(4 * time.Second))
		if err := json.NewDecoder(client).Decode(&out); err != nil {
			t.Fatalf("decode reply for %s: %v", raw, err)
		}
		client.Close()
		if err := <-done; err != nil {
			t.Fatalf("checkProxySession(%s): %v", raw, err)
		}
		return out
	}

	valid := `{"socks5Port":` + strconv.Itoa(int(port)) + `}`
	if got := run(valid, factory); got.Version != 1 || got.JobID != "job" || got.Result != "proxyOK" {
		t.Fatalf("expected proxyOK, got %+v", got)
	}
	r.mode.Store(failPrimaryDoH)
	if got := run(valid, factory); got.Result != "proxyOK" {
		t.Fatalf("expected proxyOK on DoH failover, got %+v", got)
	}
	r.mode.Store(denyConnect)
	if got := run(valid, factory); got.Result != "proxyFailed" {
		t.Fatalf("expected proxyFailed on denied proxy, got %+v", got)
	}
	for _, bad := range []string{`{}`, `{"socks5Port":0}`, `{"socks5Port":1080,"extra":1}`, `not-json`} {
		if got := run(bad, factory); got.Result != "invalid" {
			t.Fatalf("expected invalid for %s, got %+v", bad, got)
		}
	}
}
