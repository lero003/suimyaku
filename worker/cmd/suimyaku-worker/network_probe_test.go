//go:build suimyaku_probe

package main

import (
	"context"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"sync/atomic"
	"testing"
	"time"

	"github.com/anacrolix/torrent/tracker"
)

type redirectNetwork struct {
	fixtureNetwork
	dials atomic.Int32
}

func (n *redirectNetwork) dial(ctx context.Context, network, addr string) (net.Conn, error) {
	n.dials.Add(1)
	return n.fixtureNetwork.dial(ctx, network, addr)
}

func TestPrivateTrackerRedirects(t *testing.T) {
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/same":
			http.Redirect(w, r, "/announce", http.StatusFound)
		case "/other":
			http.Redirect(w, r, "https://other.invalid/announce", http.StatusFound)
		case "/announce":
			_, _ = io.WriteString(w, "d8:intervali60e5:peers0:e")
		default:
			t.Errorf("unexpected path %q", r.URL.Path)
		}
	}))
	defer server.Close()
	for _, path := range []string{"/same", "/other"} {
		t.Run(path, func(t *testing.T) {
			policy := new(redirectNetwork)
			c, err := newPrivateTracker(server.URL+path, policy)
			if err != nil {
				t.Fatal(err)
			}
			defer c.Close()
			ctx, cancel := context.WithTimeout(t.Context(), 5*time.Second)
			defer cancel()
			reply, err := c.Announce(ctx, tracker.AnnounceRequest{}, tracker.AnnounceOpt{})
			if path == "/same" {
				if err != nil || reply.Interval != 60 {
					t.Fatal("same-host redirect failed", reply.Interval, err)
				}
			} else if err == nil || policy.dials.Load() != 1 {
				t.Fatalf("redirect should fail before a second dial, error=%v, dials=%d", err, policy.dials.Load())
			}
		})
	}
}
