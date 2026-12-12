//go:build suimyaku_probe

package main

import (
	"bytes"
	"os"
	"path/filepath"
	"sync/atomic"
	"testing"
	"time"

	"github.com/anacrolix/torrent"
	"github.com/anacrolix/torrent/bencode"
	"github.com/anacrolix/torrent/metainfo"
	"github.com/anacrolix/torrent/mse"
)

// Both clients listen only on loopback. Verify rejection after a real dial,
// not merely after a timeout that could also mean no peer was contacted.
func TestPeerEncryptionConnections(t *testing.T) {
	modes := []peerEncryption{encryptionRequired, encryptionEnabled, encryptionDisabled}
	for _, outgoing := range modes {
		for _, incoming := range modes {
			want := outgoing == incoming || outgoing == encryptionEnabled || incoming == encryptionEnabled
			t.Run(string(outgoing)+"-to-"+string(incoming), func(t *testing.T) {
				checkEncryptionPair(t, outgoing, incoming, want)
			})
		}
	}
	// A peer can accept MSE headers but insist on subsequent plaintext.
	t.Run("reject-plaintext-stream-out", func(t *testing.T) { checkEncryptionPair(t, encryptionRequired, "headerOnly", false) })
	t.Run("reject-plaintext-stream-in", func(t *testing.T) { checkEncryptionPair(t, "headerOnly", encryptionRequired, false) })
}

func checkEncryptionPair(t *testing.T, outgoing, incoming peerEncryption, want bool) {
	payload := bytes.Repeat([]byte("fixture"), 4096)
	root := t.TempDir()
	file := filepath.Join(root, fixtureName)
	if err := os.WriteFile(file, payload, 0600); err != nil {
		t.Fatal(err)
	}
	info := metainfo.Info{PieceLength: 16384}
	if err := info.BuildFromFilePath(file); err != nil {
		t.Fatal(err)
	}
	raw, err := bencode.Marshal(info)
	if err != nil {
		t.Fatal(err)
	}
	mi := &metainfo.MetaInfo{InfoBytes: raw}
	var attempted, connected atomic.Bool
	open := func(dir string, seed bool, mode peerEncryption) (*torrent.Client, *torrent.Torrent) {
		cfg := fixtureConfig(dir, seed)
		cfg.HandshakesTimeout = time.Second
		if mode == "headerOnly" {
			cfg.HeaderObfuscationPolicy = torrent.HeaderObfuscationPolicy{Preferred: true, RequirePreferred: true}
			cfg.CryptoProvides = mse.CryptoMethodPlaintext
			cfg.CryptoSelector = func(mse.CryptoMethod) mse.CryptoMethod { return mse.CryptoMethodPlaintext }
		} else if !mode.configure(cfg) {
			t.Fatal("invalid mode")
		}
		if seed {
			cfg.Callbacks.NewPeer = []func(*torrent.Peer){func(*torrent.Peer) { attempted.Store(true) }}
		}
		cfg.Callbacks.CompletedHandshake = func(*torrent.PeerConn, torrent.InfoHash) { connected.Store(true) }
		cl, err := torrent.NewClient(cfg)
		if err != nil {
			t.Fatal(err)
		}
		t.Cleanup(func() { cl.Close() })
		tr, err := cl.AddTorrent(mi)
		if err != nil {
			t.Fatal(err)
		}
		return cl, tr
	}
	seed, source := open(root, true, incoming)
	select {
	case <-source.Complete().On():
	case <-time.After(5 * time.Second):
		t.Fatal("seed not ready")
	}
	_, download := open(t.TempDir(), false, outgoing)
	download.DownloadAll()
	if download.AddClientPeer(seed) != 1 {
		t.Fatal("failed to add local peer")
	}
	timeout := time.After(5 * time.Second)
	for {
		select {
		case <-download.Complete().On():
			stats := download.Stats()
			if !want || stats.PeerConns.BytesReadUsefulData.Int64() != int64(len(payload)) {
				t.Fatal("unexpected transfer")
			}
			return
		case <-time.After(10 * time.Millisecond):
			if !want && attempted.Load() {
				stats := download.Stats()
				if connected.Load() || stats.PeerConns.BytesReadUsefulData.Int64() != 0 {
					t.Fatal("incompatible peer completed a handshake or sent data")
				}
				if stats.HalfOpenPeers == 0 && stats.PendingPeers == 0 && stats.ActivePeers == 0 {
					return
				}
			}
		case <-timeout:
			t.Fatal("peer negotiation did not finish")
		}
	}
}
