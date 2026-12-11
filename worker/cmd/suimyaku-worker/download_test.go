package main

import (
	"bytes"
	"context"
	"crypto/sha1"
	"encoding/binary"
	"encoding/json"
	"errors"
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
	gate := privatePeers{policy: fixtureNetwork{}}
	if _, err := gate.Dial(t.Context(), "127.0.0.1:1234"); !errors.Is(err, deniedAddress) {
		t.Fatal("unannounced peer admitted", err)
	}
}

func TestPrivateTrackerTransferAndMagnet(t *testing.T) {
	t.Run("v1", func(t *testing.T) { checkPrivateSwarm(t, false) })
	t.Run("hybrid", func(t *testing.T) { checkPrivateSwarm(t, true) })
}
func checkPrivateSwarm(t *testing.T, hybrid bool) {
	payload := bytes.Repeat([]byte("private fixture\n"), 2048)
	seedRoot := t.TempDir()
	if err := os.WriteFile(filepath.Join(seedRoot, fixtureName), payload, 0600); err != nil {
		t.Fatal(err)
	}
	private := true
	info := metainfo.Info{Private: &private, Name: fixtureName, PieceLength: 16384, Length: int64(len(payload))}
	for i := 0; i < len(payload); i += 16384 {
		sum := sha1.Sum(payload[i:min(i+16384, len(payload))])
		info.Pieces = append(info.Pieces, sum[:]...)
	}
	var layers map[string]string
	if hybrid {
		var err error
		layers, err = info.BuildHybridFromFilePath(filepath.Join(seedRoot, fixtureName))
		if err != nil {
			t.Fatal(err)
		}
		info.Private = &private
	}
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
	var failed, healthy atomic.Int32
	first := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		failed.Add(1)
		http.Error(w, "temporarily unavailable", 503)
	}))
	defer first.Close()
	second := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Query().Get("info_hash") != string(mi.HashInfoBytes().Bytes()) {
			t.Error("incorrect announced hash")
		}
		healthy.Add(1)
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
			job := t.TempDir()
			var encoded bytes.Buffer
			if err := mi.Write(&encoded); err != nil {
				t.Fatal(err)
			}
			plan := downloadPlan{Hash: mi.HashInfoBytes().HexString(), Discovery: true, Selected: []string{keyedPath(fixtureName)}}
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
			defer func() { cancel(); controller.Close(); <-exited }()
			_ = controller.SetReadDeadline(time.Now().Add(20 * time.Second))
			decoder := json.NewDecoder(controller)
			rotated := false
			for {
				var s jobStatus
				if err := decoder.Decode(&s); err != nil {
					t.Fatal("worker status", err)
				}
				switch s.Result {
				case "retryTracker":
					rotated = true
				case "ready":
					data, err := os.ReadFile(filepath.Join(job, "payload", keyedPath(fixtureName)))
					if magnet || !rotated || err != nil || !bytes.Equal(data, payload) || s.Downloaded != int64(len(payload)) {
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
	if failed.Load() < 2 || healthy.Load() < 2 {
		t.Fatal("tracker failover missing")
	}
}
