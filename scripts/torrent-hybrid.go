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

// Metadata sessions never open storage. The engine installs an entire file's
// layer under one lock after checking its root. Check the first piece of each
// file rather than serializing the metainfo at every poll.
func (t *Torrent) SuimyakuLayersReady() bool {
	t.rLockDomain()
	defer t.rUnlockDomain()
	if !t.haveInfo() || !t.info.HasV2() {
		return false
	}
	for _, f := range *t.files {
		if f.Length() > t.info.PieceLength && t.pieces[f.BeginPieceIndex()].hashV2 == nil {
			return false
		}
	}
	return true
}
