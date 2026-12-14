// SPDX-License-Identifier: MPL-2.0
//go:build suimyaku_probe

// Copied only for test and vet. These hooks let the worker's tests exercise
// the patched dependency without exposing test APIs in the shipped engine.
package torrent

import "github.com/anacrolix/torrent/metainfo"

func SuimyakuProbeInfo(info *metainfo.Info) error { return validateInfo(info) }

func SuimyakuProbeQueue(old, next PeerInfo, discovered, v2 bool) (PeerInfo, bool, bool) {
	next.suimyakuDiscovered, next.suimyakuV2 = discovered, v2
	next.suimyakuMergeQueued(old)
	return next, next.suimyakuV2, next.suimyakuAlternate
}

func SuimyakuProbeRetry(p PeerInfo) PeerInfo {
	p.suimyakuSetRetry()
	return p
}

func (t *Torrent) SuimyakuProbeUpload(dst []byte, piece, begin int) (int, error) {
	return t.suimyakuReadUpload(dst, piece, begin)
}
