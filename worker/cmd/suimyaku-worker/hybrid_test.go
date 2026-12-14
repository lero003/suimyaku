//go:build suimyaku_probe && darwin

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
	"net"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/anacrolix/dht/v2"
	"github.com/anacrolix/torrent"
	"github.com/anacrolix/torrent/bencode"
	"github.com/anacrolix/torrent/metainfo"
	"github.com/anacrolix/torrent/mse"
	pp "github.com/anacrolix/torrent/peer_protocol"
)

// A tracker result alone doesn't prove that the client actually speaks to
// the corresponding swarm. This peer rejects a wrong initial wire hash.
func TestHybridSwarm(t *testing.T) {
	for _, route := range []string{"staging-edit", "v1", "v2", "both", "upgrade", "no-layers", "conflict", "reverse", "corrupt", "mse-enabled", "mse-required"} {
		t.Run(route, func(t *testing.T) { checkHybridSwarm(t, route) })
	}
}

func TestV2Swarm(t *testing.T) {
	for _, route := range []string{"pure", "pure-mse", "pure-corrupt"} {
		t.Run(route, func(t *testing.T) { checkHybridSwarm(t, route) })
	}
}

func TestHybridAlternate(t *testing.T) {
	for _, route := range []string{"v1-first", "v2-first", "mse-first", "both-reject", "single-reject"} {
		t.Run(route, func(t *testing.T) { checkHybridSwarm(t, route) })
	}
}

func checkHybridSwarm(t *testing.T, route string) {
	payload := append(bytes.Repeat([]byte("Suimyaku"), 8192), []byte("short tail")...)
	file := filepath.Join(t.TempDir(), fixtureName)
	if err := os.WriteFile(file, payload, 0600); err != nil {
		t.Fatal(err)
	}
	info := metainfo.Info{PieceLength: 32768}
	layers, err := info.BuildHybridFromFilePath(file)
	if err != nil {
		t.Fatal(err)
	}
	pure := route == "pure" || route == "pure-mse" || route == "pure-corrupt"
	if pure {
		info.Pieces, info.Length = nil, 0
	}
	if route == "no-layers" {
		layers = nil
	}
	conflict := route == "conflict" || route == "reverse"
	encryption := encryptionDisabled
	switch route {
	case "mse-required", "pure-mse", "mse-first":
		encryption = encryptionRequired
	case "mse-enabled":
		encryption = encryptionEnabled
	case "reverse":
		// The v2 root and piece layer still match, but v1 contradicts them.
		info.Pieces[len(info.Pieces)-1] ^= 1
	}
	alternate := route == "v1-first" || route == "v2-first" || route == "mse-first" || route == "both-reject"
	reject := route == "both-reject" || route == "single-reject"
	v2Only := pure || route == "v1-first" || route == "both-reject" || route == "v2" || conflict || encryption != encryptionDisabled
	if route == "conflict" {
		// Valid v1 payload and valid v2 layer, describing different bytes.
		other := bytes.Clone(payload)
		other[len(other)-1] ^= 1
		if err := os.WriteFile(file, other, 0600); err != nil {
			t.Fatal(err)
		}
		wrong := metainfo.Info{PieceLength: info.PieceLength}
		layers, err = wrong.BuildHybridFromFilePath(file)
		if err != nil {
			t.Fatal(err)
		}
		info.FileTree = wrong.FileTree
	}
	raw, err := bencode.Marshal(&info)
	if err != nil {
		t.Fatal(err)
	}
	mi := metainfo.MetaInfo{InfoBytes: raw, PieceLayers: layers}
	sha := sha256.Sum256(raw)
	v1, v2 := string(mi.HashInfoBytes().Bytes()), string(sha[:20])
	l, err := net.ListenTCP("tcp4", &net.TCPAddr{IP: net.IPv4(127, 0, 0, 1)})
	if err != nil {
		t.Fatal(err)
	}
	defer l.Close()
	peer := []byte{127, 0, 0, 1, 0, 0}
	binary.BigEndian.PutUint16(peer[4:], uint16(l.Addr().(*net.TCPAddr).Port))
	var one, two atomic.Bool
	firstConnected, secondAnnounced := make(chan struct{}), make(chan struct{})
	// Completion and shutdown can re-announce the same route. Only signal
	// its first response, and fail the test on any handler panic that the
	// standard HTTP server would otherwise recover and merely log.
	signalSecond := sync.OnceFunc(func() { close(secondAnnounced) })
	tr := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		defer func() {
			if err := recover(); err != nil {
				t.Errorf("tracker panic: %v", err)
			}
		}()
		ih := r.URL.Query().Get("info_hash")
		switch ih {
		case v1:
			one.Store(true)
		case v2:
			two.Store(true)
		default:
			t.Error("unknown hash")
			return
		}
		var peers string
		if alternate && (ih == v2) == v2Only {
			// Report the other route while the initial handshake is outstanding.
			select {
			case <-firstConnected:
			case <-time.After(3 * time.Second):
				t.Error("initial tracker response did not lead to a connection")
				return
			}
			defer signalSecond()
		}
		if alternate || route == "both" || (ih == v2) == v2Only {
			peers = string(peer)
		}
		reply, _ := bencode.Marshal(map[string]any{"interval": 60, "peers": peers})
		w.Write(reply)
	}))
	defer tr.Close()
	mi.AnnounceList = [][]string{{tr.URL + "/announce"}}
	var encoded bytes.Buffer
	if err := mi.Write(&encoded); err != nil {
		t.Fatal(err)
	}
	name := keyedPath(fixtureName)
	plan := downloadPlan{Socks5Port: new(uint16), PeerEncryption: encryption, Hash: mi.HashInfoBytes().HexString(), Selected: []string{name}, Resume: true}
	if pure {
		plan.Hash = hex.EncodeToString(sha[:])
	}
	planBytes, err := json.Marshal(plan)
	if err != nil {
		t.Fatal(err)
	}
	job := t.TempDir()
	out, err := os.Create(filepath.Join(job, name))
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { out.Close() }) // after the FD broker has drained
	// Only the final piece is missing. No other source exists.
	if _, err := out.Write(payload[:65536]); err != nil {
		t.Fatal(err)
	}
	if route == "corrupt" || route == "pure-corrupt" {
		// Existing bytes fail both hashes. Resume must fetch the tail again.
		tail := bytes.Clone(payload[65536:])
		tail[0] ^= 1
		if _, err := out.Write(tail); err != nil {
			t.Fatal(err)
		}
	}
	broker := startFDStore(t, 1, []*os.File{out}, 2)
	input := transferInput{plan: planBytes, torrent: encoded.Bytes(), broker: broker.socket}
	server, ctrl := net.Pipe()
	ctx, cancel := context.WithTimeout(t.Context(), 10*time.Second)
	ops := make(chan request)
	done := make(chan error, 1)
	go func() {
		defer server.Close()
		done <- runTransfer(ctx, "job", job, ops, server, false, fixtureNetwork{}, input)
	}()
	defer func() { cancel(); ctrl.Close(); <-done }()
	ctrl.SetReadDeadline(time.Now().Add(11 * time.Second))
	reader := bufio.NewReader(ctrl)
	var sent bool
	for {
		line, err := reader.ReadBytes('\n')
		if err != nil {
			t.Fatal(err)
		}
		var status jobStatus
		if err := json.Unmarshal(line, &status); err != nil {
			t.Fatal(err)
		}
		if route == "staging-edit" && sent {
			if status.Result != "stagingChanged" || status.Uploaded != 0 {
				t.Fatal("expected worker stop after rejection", status.Result, status.Uploaded)
			}
			return
		}
		if status.Result == "ready" || status.Result == "hybridMismatch" {
			if !sent || (status.Result == "hybridMismatch") != conflict {
				t.Fatal(status.Result)
			}
			data, err := os.ReadFile(out.Name())
			if err != nil || !bytes.Equal(data, payload) || status.Downloaded != int64(len(payload)-65536) {
				t.Fatal("mismatch", err, status.Downloaded)
			}
			if route == "both" || alternate {
				l.SetDeadline(time.Now().Add(100 * time.Millisecond))
				if extra, err := l.Accept(); err == nil {
					extra.Close()
					t.Fatal("extra connection after success")
				} else if !os.IsTimeout(err) {
					t.Fatal(err)
				}
			}
			if one.Load() == pure || two.Load() != (route != "no-layers") {
				t.Fatal("unexpected announcements", one.Load(), two.Load())
			}
			return
		}
		if status.Result != "receiving" && status.Result != "checking" {
			t.Fatal(status.Result)
		}
		if !sent && status.Result == "receiving" {
			l.SetDeadline(time.Now().Add(4 * time.Second))
			c, err := l.Accept()
			if err != nil {
				t.Fatal(err)
			}
			if alternate || reject {
				c.SetDeadline(time.Now().Add(3 * time.Second))
				var first [68]byte
				if _, err := io.ReadFull(c, first[:]); err != nil {
					t.Fatal(err)
				}
				wantFirst := v1
				if route == "v2-first" {
					wantFirst = v2
				}
				if encryption == encryptionDisabled && string(first[28:48]) != wantFirst {
					t.Fatal("did not start with the first discovery route")
				}
				close(firstConnected)
				if alternate {
					select {
					case <-secondAnnounced:
					case <-ctx.Done():
						t.Fatal(ctx.Err())
					}
					time.Sleep(100 * time.Millisecond)
				}
				c.Close()
				if alternate {
					l.SetDeadline(time.Now().Add(time.Second))
					c, err = l.Accept()
					if err != nil {
						t.Fatal("alternate route not tried", err)
					}
				}
				if reject {
					if alternate {
						c.SetDeadline(time.Now().Add(time.Second))
						if _, err := io.ReadFull(c, first[:]); err != nil || string(first[28:48]) != v2 {
							t.Fatal("wrong alternate")
						}
						c.Close()
					}
					l.SetDeadline(time.Now().Add(250 * time.Millisecond))
					if extra, err := l.Accept(); err == nil {
						extra.Close()
						t.Fatal("extra connection after rejection")
					} else if !os.IsTimeout(err) {
						t.Fatal(err)
					}
					return
				}
			}
			defer c.Close()
			c.SetDeadline(time.Now().Add(5 * time.Second))
			var wire io.ReadWriter = c
			if encryption != encryptionDisabled {
				// The receiver knows only the v2 secret. Require an encrypted
				// stream through the actual BitTorrent request and piece.
				var method mse.CryptoMethod
				wire, method, err = mse.ReceiveHandshake(ctx, c,
					func(yield func([]byte) bool) { yield(sha[:20]) },
					func(offered mse.CryptoMethod) mse.CryptoMethod { return offered & mse.CryptoMethodRC4 })
				if err != nil || method != mse.CryptoMethodRC4 {
					t.Fatal("v2 MSE handshake", method, err)
				}
			}
			var hello [68]byte
			if _, err := io.ReadFull(wire, hello[:]); err != nil {
				t.Fatal(err)
			}
			ih := string(hello[28:48])
			if (ih != v1 && ih != v2) || (route != "both" && (ih == v2) != v2Only) {
				t.Fatal("wrong handshake")
			}
			upgrade := hello[27]&0x10 != 0
			if upgrade != (ih == v1 && route != "no-layers") {
				t.Fatal("unexpected v2 upgrade bit")
			}
			if route == "upgrade" {
				copy(hello[28:48], v2)
			}
			clear(hello[20:28])
			copy(hello[48:], bytes.Repeat([]byte{7}, 20))
			if _, err = wire.Write(hello[:]); err != nil {
				t.Fatal(err)
			}
			for _, m := range []pp.Message{{Type: pp.Bitfield, Bitfield: []bool{false, false, true}}, {Type: pp.Unchoke}} {
				if _, err = wire.Write(m.MustMarshalBinary()); err != nil {
					t.Fatal(err)
				}
			}
			decoder := pp.Decoder{R: bufio.NewReader(wire), MaxLength: 1 << 20}
			if route == "staging-edit" {
				// Corrupt the other half of this already verified piece. A block-only
				// check would still return bytes rather than stop the worker.
				if _, err := out.WriteAt([]byte{payload[20000] ^ 1}, 20000); err != nil {
					t.Fatal(err)
				}
				sendFixture(t, c, pp.Message{Type: pp.Interested})
				requested := false
				for !sent {
					var reply pp.Message
					if err := decoder.Decode(&reply); err != nil {
						t.Fatal(err)
					}
					switch reply.Type {
					case pp.Unchoke:
						sendFixture(t, c, pp.Message{Type: pp.Request, Length: 16384})
						requested = true
					case pp.Piece:
						t.Fatal("worker served changed piece")
					case pp.Choke, pp.Reject:
						sent = requested
					}
				}
			}
			for !sent {
				var m pp.Message
				if err := decoder.Decode(&m); err != nil {
					t.Fatal(err)
				}
				if m.Type != pp.Request {
					continue
				}
				if m.Index != 2 || m.Begin != 0 || int(m.Length) != len(payload)-65536 {
					t.Fatal(m)
				}
				_, err = wire.Write((pp.Message{Type: pp.Piece, Index: 2, Piece: payload[65536:]}).MustMarshalBinary())
				if err != nil {
					t.Fatal(err)
				}
				sent = true
				break
			}
		}
		time.Sleep(50 * time.Millisecond)
		select {
		case <-ctx.Done():
			t.Fatal("timeout", status.Downloaded)
		case ops <- request{JobID: "job", Op: "status"}:
		}
	}
}

// Supply the DHT result in memory. Only a real TCP handshake goes on the wire.
type hybridDHT struct {
	torrent.DhtServer
	want [20]byte
	addr *net.TCPAddr
}

type hybridAnnounce chan dht.PeersValues

func (a hybridAnnounce) Peers() <-chan dht.PeersValues { return a }
func (a hybridAnnounce) Close()                        {}

func (s hybridDHT) Announce(ih [20]byte, _ int, _ bool) (torrent.DhtAnnounce, error) {
	a := make(hybridAnnounce, 1)
	if ih == s.want {
		a <- dht.PeersValues{Peers: []dht.Peer{{IP: s.addr.IP, Port: s.addr.Port}}}
	}
	close(a)
	return a, nil
}

func TestHybridDHT(t *testing.T) {
	file := filepath.Join(t.TempDir(), fixtureName)
	if err := os.WriteFile(file, []byte("test"), 0600); err != nil {
		t.Fatal(err)
	}
	info := metainfo.Info{PieceLength: 16384}
	layers, err := info.BuildHybridFromFilePath(file)
	if err != nil {
		t.Fatal(err)
	}
	raw, err := bencode.Marshal(&info)
	if err != nil {
		t.Fatal(err)
	}
	mi := metainfo.MetaInfo{InfoBytes: raw, PieceLayers: layers}
	v2 := sha256.Sum256(raw)
	for _, ih := range [][20]byte{mi.HashInfoBytes(), [20]byte(v2[:20])} {
		func() {
			cfg := fixtureConfig(t.TempDir(), false)
			cfg.IPBlocklist = fixtureNetwork{}
			encryptionDisabled.configure(cfg)
			cl, err := torrent.NewClient(cfg)
			if err != nil {
				t.Fatal(err)
			}
			defer cl.Close()
			tr, err := cl.AddTorrent(&mi)
			if err != nil {
				t.Fatal(err)
			}
			tr.DownloadAll()
			l, err := net.ListenTCP("tcp4", &net.TCPAddr{IP: net.IPv4(127, 0, 0, 1)})
			if err != nil {
				t.Fatal(err)
			}
			defer l.Close()
			_, stop, err := tr.AnnounceToDht(hybridDHT{want: ih, addr: l.Addr().(*net.TCPAddr)})
			if err != nil {
				t.Fatal(err)
			}
			defer stop()
			l.SetDeadline(time.Now().Add(4 * time.Second))
			c, err := l.Accept()
			if err != nil {
				t.Fatal(err)
			}
			defer c.Close()
			c.SetReadDeadline(time.Now().Add(4 * time.Second))
			var hello [68]byte
			if _, err := io.ReadFull(c, hello[:]); err != nil || !bytes.Equal(hello[28:48], ih[:]) {
				t.Fatal("DHT handshake", err)
			}
		}()
	}
}
