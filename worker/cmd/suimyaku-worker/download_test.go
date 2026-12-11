//go:build suimyaku_probe

package main

import (
	"bytes"
	"context"
	"encoding/binary"
	"encoding/json"
	"net"
	"net/http"
	"net/http/httptest"
	"net/netip"
	"net/url"
	"os"
	"path/filepath"
	"sync/atomic"
	"testing"
	"time"

	"github.com/anacrolix/torrent/bencode"
	"github.com/anacrolix/torrent/iplist"
	"github.com/anacrolix/torrent/metainfo"
)

// Only the fixture transport admits loopback. No plan or user preference can select it.
type fixtureNetwork struct{}

func (fixtureNetwork) allowed(a netip.Addr) bool { return a.IsLoopback() }
func (fixtureNetwork) NumRanges() int            { return 1 }
func (p fixtureNetwork) Lookup(ip net.IP) (iplist.Range, bool) {
	a, ok := netip.AddrFromSlice(ip)
	return iplist.Range{}, !ok || !p.allowed(a.Unmap())
}
func (fixtureNetwork) dial(ctx context.Context, network, addr string) (net.Conn, error) {
	a, err := netip.ParseAddrPort(addr)
	if err != nil || !a.Addr().IsLoopback() {
		return nil, deniedAddress
	}
	return (&net.Dialer{}).DialContext(ctx, network, addr)
}
func (fixtureNetwork) listen(network, addr string) (net.PacketConn, error) { return nil, deniedAddress }

func TestPrivateTrackerTransferAndMagnet(t *testing.T) {
	t.Run("v1", func(t *testing.T) { checkPrivateSwarm(t, false) })
	t.Run("hybrid", func(t *testing.T) { checkPrivateSwarm(t, true) })
}
func checkPrivateSwarm(t *testing.T, hybrid bool) {
	payload := bytes.Repeat([]byte("private fixture\n"), 2048)
	seedRoot := t.TempDir()
	info := metainfo.Info{PieceLength: 16384}
	requestedPath := fixtureName
	expectedPeerBytes := int64(len(payload))
	var layers map[string]string
	if hybrid {
		path := filepath.Join(seedRoot, fixtureName)
		if err := os.WriteFile(path, payload, 0600); err != nil {
			t.Fatal(err)
		}
		var err error
		layers, err = info.BuildHybridFromFilePath(path)
		if err != nil {
			t.Fatal(err)
		}
		mismatch := info
		mismatch.NameUtf8 = "different-root"
		if compatibleLayout(&mismatch) {
			t.Fatal("accepted mismatched hybrid root")
		}
	} else {
		// The middle file needs three pieces, including bytes in both
		// neighbours. The first and last pieces of the torrent are unselected.
		dir := filepath.Join(seedRoot, "set")
		if err := os.Mkdir(dir, 0700); err != nil {
			t.Fatal(err)
		}
		for name, data := range map[string][]byte{"a": bytes.Repeat([]byte("a"), 20000), "middle": payload, "z": bytes.Repeat([]byte("z"), 33000)} {
			if err := os.WriteFile(filepath.Join(dir, name), data, 0600); err != nil {
				t.Fatal(err)
			}
		}
		if err := info.BuildFromFilePath(dir); err != nil {
			t.Fatal(err)
		}
		requestedPath = "set/middle"
		expectedPeerBytes = 3 * info.PieceLength
	}
	private := true
	info.Private = &private
	raw, err := bencode.Marshal(&info)
	if err != nil {
		t.Fatal(err)
	}
	mi := metainfo.MetaInfo{InfoBytes: raw, PieceLayers: layers}
	seed, err := client(seedRoot, true)
	if err != nil {
		t.Fatal(err)
	}
	defer seed.Close()
	source, err := seed.AddTorrent(&mi)
	if err != nil {
		t.Fatal(err)
	}
	select {
	case <-source.Complete().On():
	case <-time.After(5 * time.Second):
		t.Fatal("seed verification timed out")
	}
	peer := []byte{127, 0, 0, 1, 0, 0}
	binary.BigEndian.PutUint16(peer[4:], uint16(seed.ListenAddrs()[0].(*net.TCPAddr).Port))
	var failed, healthy, stopped, completed atomic.Int32
	completedRejected := make(chan struct{}, 2)
	first := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		failed.Add(1)
		http.Error(w, "temporarily unavailable", 503)
	}))
	defer first.Close()
	second := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Query().Get("info_hash") != string(mi.HashInfoBytes().Bytes()) {
			t.Error("incorrect announced hash")
		}
		if r.URL.Query().Get("port") != "0" {
			t.Error("outgoing-only tracker must advertise port zero")
		}
		if healthy.Add(1) == 1 {
			http.Error(w, "transient failure", http.StatusBadGateway)
			return
		}
		switch r.URL.Query().Get("event") {
		case "stopped":
			stopped.Add(1)
		case "completed":
			if r.URL.Query().Get("left") != "0" {
				t.Error("completed event with missing bytes")
			}
			completed.Add(1)
			http.Error(w, "terminal notification unavailable", http.StatusServiceUnavailable)
			select {
			case completedRejected <- struct{}{}:
			default:
			}
			return
		}
		body, _ := bencode.Marshal(map[string]any{"interval": 60, "peers": string(peer)})
		_, _ = w.Write(body)
	}))
	defer second.Close()
	mi.AnnounceList = [][]string{{first.URL, second.URL}}
	for _, magnet := range []bool{false, true} {
		name := "torrent"
		if magnet {
			name = "magnet"
		}
		t.Run(name, func(t *testing.T) {
			beforeFailed, beforeStopped, beforeCompleted := failed.Load(), stopped.Load(), completed.Load()
			job := t.TempDir()
			var encoded bytes.Buffer
			if err := mi.Write(&encoded); err != nil {
				t.Fatal(err)
			}
			plan := downloadPlan{Hash: mi.HashInfoBytes().HexString(), Discovery: true, Selected: []string{keyedPath(requestedPath)}}
			if magnet {
				plan.Magnet = "magnet:?xt=urn:btih:" + plan.Hash + "&tr=" + url.QueryEscape(first.URL) + "&tr=" + url.QueryEscape(second.URL)
			} else if err := os.WriteFile(filepath.Join(job, "input.torrent"), encoded.Bytes(), 0600); err != nil {
				t.Fatal(err)
			}
			planBytes, err := json.Marshal(plan)
			if err != nil {
				t.Fatal(err)
			}
			if err := os.WriteFile(filepath.Join(job, "plan.json"), planBytes, 0600); err != nil {
				t.Fatal(err)
			}
			server, controller := net.Pipe()
			ctx, cancel := context.WithTimeout(t.Context(), 20*time.Second)
			ops := make(chan request)
			exited := make(chan error, 1)
			go func() {
				defer server.Close()
				exited <- runTransfer(ctx, "job", job, ops, server, false, fixtureNetwork{})
			}()
			defer func() {
				cancel()
				controller.Close()
				<-exited
				wantCompleted := int32(0)
				if hybrid && !magnet {
					wantCompleted = 1
				}
				attempts := failed.Load() - beforeFailed
				final := completed.Load() - beforeCompleted
				closed := stopped.Load() - beforeStopped
				if attempts != 3 || final != wantCompleted || closed != 1 {
					t.Errorf("tracker lifecycle: %d failed attempts, %d completed, %d stopped", attempts, final, closed)
				}
			}()
			_ = controller.SetReadDeadline(time.Now().Add(20 * time.Second))
			decoder := json.NewDecoder(controller)
			rotated := false
			delayedFinalPoll := false
			for {
				var s jobStatus
				if err := decoder.Decode(&s); err != nil {
					t.Fatal("worker status", err)
				}
				switch s.Result {
				case "retryTracker":
					rotated = true
				case "ready":
					data, err := os.ReadFile(filepath.Join(job, "payload", keyedPath(requestedPath)))
					if hybrid && !delayedFinalPoll {
						t.Fatal("expected a failed completed event before the final poll")
					}
					if magnet || !rotated || err != nil || !bytes.Equal(data, payload) || s.Downloaded != expectedPeerBytes || s.Completed != int64(len(payload)) {
						t.Fatal("incorrect peer transfer", s, err)
					}
					return
				case "resolved":
					resolved, err := metainfo.LoadFromFile(filepath.Join(job, "resolved.torrent"))
					if !magnet || !rotated || err != nil || !bytes.Equal(resolved.InfoBytes, raw) {
						t.Fatal("incorrect metadata", err)
					}
					files, err := os.ReadDir(filepath.Join(job, "payload"))
					if err != nil || len(files) != 0 {
						t.Fatal("premature payload storage", files, err)
					}
					return
				case "receiving", "checking", "metadata":
				default:
					t.Fatal("unexpected status", s.Result)
				}
				if hybrid && !magnet && rotated && s.Result != "retryTracker" && !delayedFinalPoll {
					// The controller can stay busy even after every piece is on disk.
					// Keep it from asking for ready until the tracker has rejected
					// completed and the first normal retry would have occurred.
					select {
					case <-completedRejected:
					case <-ctx.Done():
						t.Fatal("no completed event while polling was paused")
					}
					select {
					case <-completedRejected:
						t.Fatal("retried a rejected terminal event")
					case <-time.After(1500 * time.Millisecond):
					}
					delayedFinalPoll = true
				}
				select {
				case <-ctx.Done():
					t.Fatal(ctx.Err())
				case <-time.After(35 * time.Millisecond):
				}
				select {
				case ops <- request{JobID: "job", Op: "status"}:
				case <-ctx.Done():
					t.Fatal(ctx.Err())
				}
			}
		})
	}
}
