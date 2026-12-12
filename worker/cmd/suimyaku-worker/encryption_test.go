package main

import (
	"encoding/json"
	"testing"

	"github.com/anacrolix/torrent"
	"github.com/anacrolix/torrent/mse"
)

func TestPeerEncryption(t *testing.T) {
	for _, raw := range []string{`{}`, `{"peerEncryption":null}`, `{"peerEncryption":"unknown"}`} {
		var plan downloadPlan
		if json.Unmarshal([]byte(raw), &plan) == nil && plan.PeerEncryption.configure(torrent.NewDefaultClientConfig()) {
			t.Fatalf("accepted invalid encryption policy: %s", raw)
		}
	}
	for _, mode := range []peerEncryption{encryptionEnabled, encryptionRequired, encryptionDisabled} {
		cfg := torrent.NewDefaultClientConfig()
		if !mode.configure(cfg) {
			t.Fatalf("rejected %s", mode)
		}
		p := cfg.HeaderObfuscationPolicy
		if p.Preferred != (mode != encryptionDisabled) || p.RequirePreferred != (mode != encryptionEnabled) {
			t.Fatalf("incorrect header fallback for %s", mode)
		}
		if mode == encryptionDisabled {
			continue
		}
		if cfg.CryptoSelector(mse.AllSupportedCrypto) != mse.CryptoMethodRC4 || cfg.CryptoSelector(0) != 0 {
			t.Fatalf("incorrect stream preference for %s", mode)
		}
		want := mse.CryptoMethodPlaintext
		if mode == encryptionRequired {
			want = 0
		}
		if cfg.CryptoSelector(mse.CryptoMethodPlaintext) != want || cfg.CryptoProvides != mse.CryptoMethodRC4|want {
			t.Fatalf("incorrect plaintext policy for %s", mode)
		}
	}
}
