// SPDX-License-Identifier: MPL-2.0
package torrent

import (
	"bytes"
	"io"

	"github.com/anacrolix/torrent/merkle"
)

// The storage lock held by hashPiece protects the piece hashes. addPieceLayersLocked
// authenticates the layer before the first check. SHA-1 covers v1 padding too,
// whereas the Merkle tree gets only the bytes read from the real file.
func (t *Torrent) suimyakuHashHybrid(p Piece) (correct bool, peers map[bannableAddr]struct{}, short bool, err error) {
	v1 := hashWriter{hashCache: sha1HashCache}
	v2 := merkle.NewHash()
	peers, short, err = t.hashPieceWithSpecificHash(p.Index(), io.MultiWriter(&v1, v2))
	if short || err != nil {
		return
	}
	padding := p.Info().V1Length() - p.Info().Length()
	if _, err = v1.WriteZeroes(padding); err != nil {
		return
	}
	t.countBytesHashed(padding)
	v1OK := bytes.Equal(v1.materialize().Sum(nil), p.v1HashBytes())
	var v2OK bool
	if hash := p.state().hashV2; hash != nil {
		v2OK = bytes.Equal(v2.SumMinLength(nil, int(t.info.PieceLength)), hash[:])
	} else if !p.hasPieceLayer() && p.numFiles() == 1 && p.mustGetOnlyFile().piecesRoot.Ok {
		root := p.mustGetOnlyFile().piecesRoot.Value
		v2OK = bytes.Equal(v2.Sum(nil), root[:])
	} else {
		// Dual mode requires an authenticated v2 hash for every piece.
		t.cl.config.SuimyakuHybridMismatch()
		return
	}
	// Both failing is ordinary corruption. Retrying bytes that match exactly
	// one authenticated hash cannot resolve a contradictory hybrid.
	if v1OK != v2OK {
		t.cl.config.SuimyakuHybridMismatch()
	}
	correct = v1OK && v2OK
	return
}

// For repeated files the engine installs the authenticated layer on the
// first matching file. Build the index once after GotInfo. The metadata
// polling loop owns the closure and never serializes layers while waiting.
func (t *Torrent) SuimyakuPendingLayers() func() int {
	info := t.Info()
	seen := make(map[[32]byte]bool)
	var starts []int
	for f := range info.UpvertedFilesIter() {
		if f.Length > info.PieceLength && !seen[f.PiecesRoot.Value] {
			seen[f.PiecesRoot.Value] = true
			starts = append(starts, f.BeginPieceIndex(info.PieceLength))
		}
	}
	return func() int {
		t.rLockDomain()
		defer t.rUnlockDomain()
		pending := starts[:0]
		for _, i := range starts {
			if t.pieces[i].hashV2 == nil {
				pending = append(pending, i)
			}
		}
		starts = pending
		return len(starts)
	}
}

// All three operations run under the client lock. The other route belongs
// only to an existing candidate or half-open attempt, never an address cache.
func (t *Torrent) suimyakuMarkRoute(peers []PeerInfo, v2 bool) {
	both := t.infoHash.Ok && t.infoHashV2.Ok && t.cl.config.SuimyakuHybridMismatch != nil
	for i := range peers {
		peers[i].suimyakuV2 = v2
		peers[i].suimyakuDiscovered = both
	}
}

func (t *Torrent) suimyakuMergeDial(p PeerInfo) bool {
	for _, pending := range t.halfOpen[p.Addr.String()] {
		if pending.suimyakuRetry {
			return true
		}
		if p.suimyakuDiscovered && pending.suimyakuDiscovered && pending.suimyakuV2 != p.suimyakuV2 {
			pending.suimyakuAlternate = true
			return true
		}
	}
	return false
}

// Keep the first tracker or DHT route across a PEX refresh.
// PEX contributes peer attributes, never evidence for another swarm.
func (p *PeerInfo) suimyakuMergeQueued(old PeerInfo) bool {
	if old.Addr.String() != p.Addr.String() {
		return false
	}
	// Refresh attributes without losing the retry route or rearming it.
	if old.suimyakuRetry {
		p.suimyakuV2, p.suimyakuRetry = old.suimyakuV2, true
		p.suimyakuAlternate, p.suimyakuDiscovered = false, false
		return true
	}
	if !old.suimyakuDiscovered || (!p.suimyakuDiscovered && p.Source != PeerSourcePex) {
		return false
	}
	p.suimyakuAlternate = old.suimyakuAlternate || (p.suimyakuDiscovered && p.suimyakuV2 != old.suimyakuV2)
	p.suimyakuDiscovered = true
	p.suimyakuV2 = old.suimyakuV2
	return true
}

// Only after a connected socket fails protocol negotiation, re-enter the
// regular dial queue once. Preserve encryption requirements and rate limits.
func (t *Torrent) suimyakuRetryPeer(p PeerInfo) {
	if t.closed.IsSet() || t.hasPeerConnForAddr(p.Addr) || t.connectingToPeerAddr(p.Addr.String()) {
		return
	}
	p.suimyakuSetRetry()
	t.addPeer(p)
}

func (p *PeerInfo) suimyakuSetRetry() {
	p.suimyakuAlternate, p.suimyakuDiscovered = false, false
	p.suimyakuV2, p.suimyakuRetry = !p.suimyakuV2, true
}
