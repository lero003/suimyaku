package main

import (
	"errors"
	"net/netip"
	"testing"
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
