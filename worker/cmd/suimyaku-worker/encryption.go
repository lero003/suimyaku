package main

import (
	"github.com/anacrolix/torrent"
	"github.com/anacrolix/torrent/mse"
)

type peerEncryption string

const (
	encryptionEnabled  peerEncryption = "enabled"
	encryptionRequired peerEncryption = "required"
	encryptionDisabled peerEncryption = "disabled"
)

// Header negotiation and the subsequent stream are separate choices in MSE.
// A required header alone would still permit a plaintext data stream.
func (mode peerEncryption) configure(cfg *torrent.ClientConfig) bool {
	switch mode {
	case encryptionEnabled, encryptionRequired:
		strict := mode == encryptionRequired
		cfg.HeaderObfuscationPolicy = torrent.HeaderObfuscationPolicy{Preferred: true, RequirePreferred: strict}
		cfg.CryptoProvides = mse.CryptoMethodRC4
		if !strict {
			cfg.CryptoProvides |= mse.CryptoMethodPlaintext
		}
		cfg.CryptoSelector = func(offered mse.CryptoMethod) mse.CryptoMethod {
			if offered&mse.CryptoMethodRC4 != 0 {
				return mse.CryptoMethodRC4
			}
			if !strict {
				return offered & mse.CryptoMethodPlaintext
			}
			return 0 // Reject a peer offering only plaintext after its MSE header.
		}
	case encryptionDisabled:
		cfg.HeaderObfuscationPolicy = torrent.HeaderObfuscationPolicy{RequirePreferred: true}
	default:
		return false
	}
	return true
}
