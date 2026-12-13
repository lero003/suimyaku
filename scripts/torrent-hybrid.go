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
	if !bytes.Equal(v1.materialize().Sum(nil), p.v1HashBytes()) {
		return // Normal incomplete or corrupt piece. The engine can retry.
	}
	if hash := p.state().hashV2; hash != nil {
		correct = bytes.Equal(v2.SumMinLength(nil, int(t.info.PieceLength)), hash[:])
	} else if !p.hasPieceLayer() && p.numFiles() == 1 {
		root := p.mustGetOnlyFile().piecesRoot
		correct = root.Ok && bytes.Equal(v2.Sum(nil), root.Value[:])
	}
	if !correct {
		t.cl.config.SuimyakuHybridMismatch()
	}
	return
}
