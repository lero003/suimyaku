package main

import (
	"context"
	"errors"
	"net"
	"net/http"
	"net/netip"
	"testing"

	trackerHTTP "github.com/anacrolix/torrent/tracker/http"
)

func TestDestinationPolicy(t *testing.T) {
	p, err := newPolicy()
	if err != nil {
		t.Fatal(err)
	}
	for _, raw := range []string{"127.0.0.1", "::1", "::ffff:192.168.1.1", "169.254.1.1", "fe80::1", "fc00::1", "100.64.0.1", "2002:c0a8:101::", "64:ff9b::7f00:1"} {
		if p.allowed(netip.MustParseAddr(raw)) {
			t.Fatal("accepted reserved address", raw)
		}
	}
	if _, err := p.dial(t.Context(), "tcp", "localhost:80"); !errors.Is(err, deniedAddress) {
		t.Fatal(err)
	}
	gate := privatePeers{policy: p}
	if _, err := gate.Dial(t.Context(), "127.0.0.1:1234"); !errors.Is(err, deniedAddress) {
		t.Fatal("unannounced peer admitted", err)
	}
}

func TestResolvedDestinations(t *testing.T) {
	p, err := newPolicy()
	if err != nil {
		t.Fatal(err)
	}
	v4 := netip.MustParseAddr("93.184.216.34")
	v6 := netip.MustParseAddr("2001:4860:4860::8844")
	for _, local := range []string{"127.0.0.1", "10.0.0.4", "::1", "fe80::1%en0", "::ffff:192.168.1.1"} {
		// A public address followed by a local one must fail before any dial.
		ips := []netip.Addr{v4, v6, netip.MustParseAddr(local)}
		_, err := p.dialResolved(t.Context(), "tcp", "443", ips, func(context.Context, string, string) (net.Conn, error) {
			t.Fatal("dial attempted for a mixed DNS answer")
			return nil, deniedAddress
		})
		if !errors.Is(err, deniedAddress) {
			t.Fatal("allowed mixed DNS answer", local, err)
		}
	}
	for _, ip := range []netip.Addr{v4, v6} {
		a, b := net.Pipe()
		b.Close()
		conn, err := p.dialResolved(t.Context(), "tcp", "443", []netip.Addr{ip},
			func(_ context.Context, network, target string) (net.Conn, error) {
				if network != "tcp" || target != net.JoinHostPort(ip.String(), "443") {
					t.Fatalf("dial target changed: %s %s", network, target)
				}
				return a, nil
			})
		a.Close()
		if err != nil || conn != a {
			t.Fatal("valid literal destination rejected", ip, err)
		}
	}
}

func TestTrackerRedirectPolicy(t *testing.T) {
	request := func(url string) *http.Request {
		r, err := http.NewRequest(http.MethodGet, url, nil)
		if err != nil {
			t.Fatal(err)
		}
		return r
	}
	secure := request("https://tracker.invalid/announce")
	plain := request("http://tracker.invalid/announce")
	// Public trackers use the pinned dependency's default redirect check.
	for _, check := range []func(*http.Request, []*http.Request) error{
		trackerHTTP.DefaultCheckRedirect, privateTrackerRedirect,
	} {
		for _, target := range []*http.Request{
			plain, request("https://other.invalid/"), request("https://[::1]/"), request("https://127.0.0.1/"),
		} {
			if check(target, []*http.Request{secure}) == nil {
				t.Fatal("unsafe redirect accepted", target.URL)
			}
		}
		if err := check(request("https://TRACKER.invalid:443/next"), []*http.Request{secure}); err != nil {
			t.Fatal("same-host redirect rejected", err)
		}
	}
	if privateTrackerRedirect(plain, []*http.Request{plain, secure}) == nil {
		t.Fatal("private tracker downgraded after HTTPS upgrade")
	}
}
