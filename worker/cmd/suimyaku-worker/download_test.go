//go:build suimyaku_probe

package main

import (
	"bufio"
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/binary"
	"encoding/hex"
	"encoding/json"
	"io"
	"maps"
	"net"
	"net/http"
	"net/http/httptest"
	"net/netip"
	"net/url"
	"os"
	"path/filepath"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"github.com/anacrolix/torrent"
	"github.com/anacrolix/torrent/bencode"
	"github.com/anacrolix/torrent/iplist"
	"github.com/anacrolix/torrent/metainfo"
)

// Only the fixture transport admits loopback. No plan or user preference can select it.
type fixtureNetwork struct{}

func (fixtureNetwork) proxyOnly() bool           { return false }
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
	t.Run("v1", func(t *testing.T) { checkSwarm(t, "v1", false, false) })
	t.Run("hybrid", func(t *testing.T) { checkSwarm(t, "hybrid", false, false) })
	t.Run("v2", func(t *testing.T) { checkSwarm(t, "v2", false, false) })
}
func checkSwarm(t *testing.T, format string, proxied, public bool) {
	hybrid, pure := format == "hybrid", format == "v2"
	payload := bytes.Repeat([]byte("private fixture\n"), 2048)
	seedRoot := t.TempDir()
	info := metainfo.Info{PieceLength: 16384}
	requestedPath := fixtureName
	expectedPeerBytes := int64(len(payload))
	var layers map[string]string
	if hybrid || pure {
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
	if pure {
		info.Pieces, info.Length = nil, 0
	}
	private := !public
	info.Private = &private
	raw, err := bencode.Marshal(&info)
	if err != nil {
		t.Fatal(err)
	}
	mi := metainfo.MetaInfo{InfoBytes: raw, PieceLayers: layers}
	identity, wire := mi.HashInfoBytes().HexString(), string(mi.HashInfoBytes().Bytes())
	topic := "urn:btih:"
	if pure {
		hash := sha256.Sum256(raw)
		identity, wire, topic = hex.EncodeToString(hash[:]), string(hash[:20]), "urn:btmh:1220"
	}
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
		if r.URL.Query().Get("info_hash") != wire {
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
	privateURL := second.URL + "/announce?passkey=suimyaku-test-secret"
	firstURL := first.URL
	var policy transferNetwork = fixtureNetwork{}
	var relay *testRelay
	if proxied {
		relay = newTestRelay(t)
		policy = relay.network(t)
		firstURL = strings.Replace(firstURL, "127.0.0.1", "tracker.example.net", 1)
		privateURL = strings.Replace(privateURL, "127.0.0.1", "tracker.example.net", 1)
		relay.expectRoutes(t, first.URL, second.URL, int(binary.BigEndian.Uint16(peer[4:])))
	}
	mi.AnnounceList = [][]string{{firstURL, privateURL}}
	if proxied {
		mi.AnnounceList = append([][]string{{"udp://unused.test:80"}}, mi.AnnounceList...)
	}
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
			plan := downloadPlan{Socks5Port: new(uint16), PeerEncryption: encryptionRequired, Hash: identity, Discovery: true, Resume: true, Selected: []string{keyedPath(requestedPath)}}
			if magnet {
				plan.Magnet = "magnet:?xt=" + topic + plan.Hash + "&tr=" + url.QueryEscape(firstURL) + "&tr=" + url.QueryEscape(privateURL)
				encoded.Reset()
			}
			if proxied && magnet {
				plan.PublicMagnet = true
				plan.Magnet += "&tr=" + url.QueryEscape("udp://unused.test:80")
			}
			planBytes, err := json.Marshal(plan)
			if err != nil {
				t.Fatal(err)
			}
			dir := filepath.Join(job, "payload")
			if err := os.Mkdir(dir, 0700); err != nil {
				t.Fatal(err)
			}
			var approved []*os.File
			if !magnet {
				for f := range storageFiles(&info) {
					name := keyedPath(strings.Join(f.PathComponents(&info), "/"))
					file, err := os.Create(filepath.Join(dir, name))
					if err != nil {
						t.Fatal(err)
					}
					t.Cleanup(func() { file.Close() })
					approved = append(approved, file)
				}
			}
			broker := startFDStore(t, 1, approved, 2)
			input := transferInput{plan: planBytes, torrent: encoded.Bytes(), broker: broker.socket}
			server, controller := net.Pipe()
			ctx, cancel := context.WithTimeout(t.Context(), 20*time.Second)
			ops := make(chan request)
			exited := make(chan error, 1)
			go func() {
				defer server.Close()
				exited <- runTransfer(ctx, "job", job, ops, server, false, policy, input)
			}()
			defer func() {
				cancel()
				controller.Close()
				<-exited
				wantCompleted := int32(0)
				if (hybrid || pure) && !magnet {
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
			reader := bufio.NewReaderSize(controller, maxFrame)
			rotated := false
			delayedFinalPoll := false
			var lastSample int64
			for {
				var s jobStatus
				line, err := reader.ReadSlice('\n')
				if err != nil || json.Unmarshal(line, &s) != nil {
					t.Fatal("worker status", err)
				}
				if s.SampleNS <= lastSample {
					t.Fatal("missing or out-of-order counter timestamp")
				}
				lastSample = s.SampleNS
				if delayedFinalPoll {
					if s.Performance == nil || s.Performance.Down != 512*1024 || s.Performance.Up != 128*1024 {
						t.Fatal("missing applied rates on requested status")
					}
				} else if len(s.PeerAddresses) != 0 || s.Performance != nil {
					t.Fatal("unrequested peer detail")
				}
				files, err := os.ReadDir(job)
				if err != nil || len(files) != 1 || files[0].Name() != "payload" {
					t.Fatal("unexpected staging files", files, err)
				}
				switch s.Result {
				case "retryTracker":
					rotated = true
					lastSample = 0
				case "ready":
					data, err := os.ReadFile(filepath.Join(job, "payload", keyedPath(requestedPath)))
					if (hybrid || pure) && !delayedFinalPoll {
						t.Fatal("expected a failed completed event before the final poll")
					}
					if magnet || !rotated || err != nil || !bytes.Equal(data, payload) || s.Downloaded != expectedPeerBytes || s.Completed != int64(len(payload)) {
						t.Fatal("incorrect peer transfer", s, err)
					}
					return
				case "resolved":
					if s.TorrentBytes < 1 || s.TorrentBytes > maxTorrent {
						t.Fatal("missing IPC payload")
					}
					body := make([]byte, s.TorrentBytes)
					if _, err := io.ReadFull(reader, body); err != nil {
						t.Fatal(err)
					}
					resolved, err := metainfo.Load(bytes.NewReader(body))
					if !magnet || !rotated || err != nil || !bytes.Equal(resolved.InfoBytes, raw) || !bytes.Contains(body, []byte(privateURL)) {
						t.Fatal("incorrect metadata", err)
					}
					if pure && (len(layers) == 0 || !maps.Equal(resolved.PieceLayers, layers)) {
						t.Fatal("did not fetch the authenticated layer from the peer")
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
				if (hybrid || pure) && !magnet && rotated && s.Result == "receiving" && !delayedFinalPoll {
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
				case ops <- request{JobID: "job", Op: "status", IncludePeers: delayedFinalPoll, Limits: &bandwidth{512 * 1024, 128 * 1024}}:
				case <-ctx.Done():
					t.Fatal(ctx.Err())
				}
			}
		})
	}
	if !hybrid && !pure {
		for _, useBroker := range []bool{false, true} {
			key := "unwritable-payload"
			if useBroker {
				key += "-broker"
			}
			t.Run(key, func(t *testing.T) {
				// Preserve a directory occupying the selected file. The engine
				// must report a write error instead of polling "receiving" forever.
				job := t.TempDir()
				name := keyedPath(requestedPath)
				blocked := filepath.Join(job, "payload", name)
				var broker *net.UnixConn
				if useBroker {
					if err := os.Mkdir(filepath.Dir(blocked), 0700); err != nil {
						t.Fatal(err)
					}
					broker = startFDStore(t, 1, []*os.File{nil, nil, nil}, 2).socket
				}
				tracker := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
					// The initial file layout must be valid when storage opens.
					// Introduce the error before returning the seed address.
					if r.URL.Query().Get("event") == "started" {
						if err := os.Mkdir(blocked, 0700); err != nil {
							t.Error(err)
						}
					}
					body, _ := bencode.Marshal(map[string]any{"interval": 60, "peers": string(peer)})
					_, _ = w.Write(body)
				}))
				defer tracker.Close()
				if relay != nil {
					relay.mu.Lock()
					relay.routes[tracker.Listener.Addr().String()] = 0
					relay.mu.Unlock()
				}
				withTracker := mi
				withTracker.AnnounceList = [][]string{{tracker.URL}}
				var encoded bytes.Buffer
				if err := withTracker.Write(&encoded); err != nil {
					t.Fatal(err)
				}
				plan, err := json.Marshal(downloadPlan{Socks5Port: new(uint16), PeerEncryption: encryptionEnabled, Hash: mi.HashInfoBytes().HexString(), Selected: []string{name}})
				if err != nil {
					t.Fatal(err)
				}
				server, controller := net.Pipe()
				ctx, cancel := context.WithTimeout(t.Context(), 10*time.Second)
				ops := make(chan request)
				exited := make(chan error, 1)
				go func() {
					defer server.Close()
					exited <- runTransfer(ctx, "job", job, ops, server, false, policy, transferInput{plan: plan, torrent: encoded.Bytes(), broker: broker})
				}()
				defer func() { cancel(); controller.Close(); <-exited }()
				_ = controller.SetReadDeadline(time.Now().Add(10 * time.Second))
				reader := json.NewDecoder(controller)
				for {
					var status jobStatus
					if err := reader.Decode(&status); err != nil {
						t.Fatal(err)
					}
					if status.Result == "writeFailed" {
						st, err := os.Stat(blocked)
						if err != nil || !st.IsDir() {
							t.Fatal("existing directory changed")
						}
						return
					}
					if status.Result != "checking" && status.Result != "receiving" {
						t.Fatal(status.Result)
					}
					select {
					case <-ctx.Done():
						t.Fatal(ctx.Err())
					case <-time.After(50 * time.Millisecond):
					}
					select {
					case <-ctx.Done():
						t.Fatal(ctx.Err())
					case ops <- request{JobID: "job", Op: "status"}:
					}
				}
			})
		}
	}
}

func TestSavedSeed(t *testing.T) {
	t.Run("public", func(t *testing.T) { checkSavedSeed(t, false, false, false) })
	t.Run("private", func(t *testing.T) { checkSavedSeed(t, false, true, false) })
	t.Run("SOCKS5", func(t *testing.T) { checkSavedSeed(t, true, true, false) })
	t.Run("v2", func(t *testing.T) { checkSavedSeed(t, false, true, true) })
}

func checkSavedSeed(t *testing.T, proxy, private, pure bool) {
	dir := t.TempDir()
	data := bytes.Repeat([]byte("saved data"), 19055)
	path := filepath.Join(dir, fixtureName)
	if err := os.WriteFile(path, data, 0600); err != nil {
		t.Fatal(err)
	}
	info := metainfo.Info{Private: &private, PieceLength: 32768}
	var layers map[string]string
	if pure {
		var err error
		layers, err = info.BuildHybridFromFilePath(path)
		if err != nil {
			t.Fatal(err)
		}
		info.Pieces, info.Length = nil, 0
	} else if err := info.BuildFromFilePath(path); err != nil {
		t.Fatal(err)
	}
	raw, err := bencode.Marshal(&info)
	if err != nil {
		t.Fatal(err)
	}
	mi := metainfo.MetaInfo{InfoBytes: raw, PieceLayers: layers}
	hash := mi.HashInfoBytes().HexString()
	if pure {
		sum := sha256.Sum256(raw)
		hash = hex.EncodeToString(sum[:])
	}
	dest := t.TempDir()
	receiver, err := client(dest, false)
	if err != nil {
		t.Fatal(err)
	}
	defer receiver.Close()
	torrent, err := receiver.AddTorrent(&mi)
	if err != nil {
		t.Fatal(err)
	}
	torrent.DownloadAll()
	peer := []byte{127, 0, 0, 1, 0, 0}
	binary.BigEndian.PutUint16(peer[4:], uint16(receiver.ListenAddrs()[0].(*net.TCPAddr).Port))
	var starts, stops atomic.Int32
	tracker := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		q := r.URL.Query()
		if q.Get("left") != "0" || q.Get("downloaded") != "0" {
			t.Errorf("bad seed counters %v", q)
		}
		switch q.Get("event") {
		case "started":
			starts.Add(1)
		case "stopped":
			stops.Add(1)
		case "completed":
			t.Error("duplicate completed")
		}
		body, _ := bencode.Marshal(map[string]any{"interval": 60, "peers": string(peer)})
		_, _ = w.Write(body)
	}))
	defer tracker.Close()
	mi.Announce = tracker.URL
	var network transferNetwork = fixtureNetwork{}
	if proxy {
		trapLocalDNS(t)
		relay := newTestRelay(t)
		network = relay.network(t)
		trackerAddr, peerAddr := tracker.Listener.Addr().String(), receiver.ListenAddrs()[0].String()
		relay.mu.Lock()
		relay.routes[trackerAddr], relay.routes[peerAddr] = 0, 0
		relay.mu.Unlock()
		mi.Announce = strings.Replace(tracker.URL, "127.0.0.1", "tracker.example.net", 1)
		t.Cleanup(func() {
			relay.mu.Lock()
			defer relay.mu.Unlock()
			if relay.routes[trackerAddr] == 0 || relay.routes[peerAddr] == 0 || relay.dnsQueries == 0 || relay.unexpected != 0 {
				t.Fatal("missing or unexpected SOCKS5 seed traffic")
			}
		})
	}
	var encoded bytes.Buffer
	if err := mi.Write(&encoded); err != nil {
		t.Fatal(err)
	}
	plan, _ := json.Marshal(downloadPlan{Socks5Port: new(uint16), PeerEncryption: encryptionEnabled, Hash: hash, Selected: []string{keyedPath(fixtureName)}})
	broker, controller := socketPair(t)
	defer broker.Close()
	defer controller.Close()
	go func() {
		defer controller.Close()
		for {
			var q [16]byte
			if _, err := io.ReadFull(controller, q[:]); err != nil {
				return
			}
			get := func(i int) int { return int(binary.BigEndian.Uint32(q[i:])) }
			start, n := get(4)*int(info.PieceLength)+get(8), get(12)
			if get(0) != 2 || n == 0 || n > 65536 || start+n > len(data) {
				return
			}
			if _, err := controller.Write(data[start : start+n]); err != nil {
				return
			}
		}
	}()
	ctx, cancel := context.WithTimeout(context.Background(), 12*time.Second)
	defer cancel()
	control, worker := net.Pipe()
	defer control.Close()
	ops := make(chan request, 1)
	exited := make(chan error, 1)
	go func() {
		defer worker.Close()
		exited <- runTransfer(ctx, "job", dir, ops, worker, false, network, transferInput{seed: true, plan: plan, torrent: encoded.Bytes(), broker: broker})
	}()
	var status jobStatus
	if err := json.NewDecoder(control).Decode(&status); err != nil || status.Result != "seeding" {
		t.Fatalf("seed start %v %+v", err, status)
	}
	select {
	case <-torrent.Complete().On():
	case <-ctx.Done():
		t.Fatal("receiver timed out")
	}
	got, err := os.ReadFile(filepath.Join(dest, fixtureName))
	if err != nil || !bytes.Equal(got, data) {
		t.Fatal("seed content mismatch")
	}
	ops <- request{Op: "status", JobID: "job"}
	if err := json.NewDecoder(control).Decode(&status); err != nil || status.Uploaded < int64(len(data)) || status.Downloaded != 0 {
		t.Fatalf("seed stats %v %+v", err, status)
	}
	if private {
		cancel()
		<-exited
	} else {
		// The seed protocol must refuse a downstream limit on later polls too.
		ops <- request{Op: "status", JobID: "job", Limits: &bandwidth{Down: 1}}
		select {
		case err := <-exited:
			if err != errProtocol {
				t.Fatalf("unexpected status result %v", err)
			}
		case <-ctx.Done():
			t.Fatal("accepted download limit while seeding")
		}
	}
	// Private announces are synchronous. The public client closes without
	// waiting for its best-effort stopped event.
	if starts.Load() != 1 || (private && stops.Load() != 1) || stops.Load() > 1 {
		t.Fatalf("started=%d stopped=%d", starts.Load(), stops.Load())
	}
}

func TestNumericNetworkDiagnostics(t *testing.T) {
	n := &observedNetwork{transferNetwork: fixtureNetwork{}}
	var d diagnostics
	d.failedAtStart = unsuccessfulDials()
	n.active.Store(&d)
	if _, denied := n.Lookup(net.IPv4(192, 0, 2, 1)); !denied {
		t.Fatal("observer changed policy")
	}
	if !n.allowed(netip.MustParseAddr("127.0.0.1")) {
		t.Fatal("observer blocked fixture")
	}
	d.dialError(context.DeadlineExceeded)
	n.active.Store(nil)
	_, _ = n.dial(t.Context(), "tcp", "192.0.2.1:1")
	s := torrent.TorrentStats{}
	s.HalfOpenPeers, s.PendingPeers, s.PiecesQueuedForHash = 3, 12, 4
	p := d.snapshot(s, nil, bandwidth{0, 1024})
	if p.Denied != 1 || p.Timeouts != 1 || p.Dialing != 3 || p.Pending != 12 || p.HashQueue != 4 || p.Down != 0 || p.Up != 1024 {
		t.Fatal("incorrect diagnostics")
	}
	raw, err := json.Marshal(p)
	var fields map[string]int64
	if err != nil || json.Unmarshal(raw, &fields) != nil || len(fields) == 0 {
		t.Fatal("diagnostics must contain only numeric fields")
	}
}
