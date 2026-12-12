// This file is compiled in the build-local copy of anacrolix/torrent v1.66.0.
package torrent

import "github.com/RoaringBitmap/roaring/v2"

// One torrent per Suimyaku worker. Called with the torrent lock held, at
// request admission and again for late replies to cancelled requests.
// A normal reply removes its request before acceptChunk adds the dirty bit
// in the same turn. A steal transfers the existing slot. Dirty bits cover
// writes in progress and remain set through piece verification.
func (t *Torrent) suimyakuFreeBlocks() int64 {
	limit := t.cl.config.MaxUnverifiedBytes
	if limit == 0 {
		return 1 << 62
	}
	// Charge a complete block even for a short last block. As in the
	// original policy, always allow at least one full piece to be verified.
	block := min(int64(t.chunkSize), t.info.PieceLength)
	slots := max(limit/block, int64(t.chunksPerRegularPiece()))
	return slots - int64(t.dirtyChunks.GetCardinality()) - int64(len(t.requestState))
}

// Near the limit, don't split the last piece's worth of free space across
// unrelated peers. Count the candidate's own dirty and reserved blocks
// only when necessary. A partially received piece may still fit.
func (t *Torrent) suimyakuFits(req RequestIndex, free int64) bool {
	if free >= int64(t.chunksPerRegularPiece()) {
		return true
	}
	p := t.piece(t.pieceIndexOfRequestIndex(req))
	needed := int64(p.numChunks()) - int64(p.numDirtyChunks()) - free
	if needed <= 0 {
		return true
	}
	if needed > int64(len(t.requestState)) {
		return false
	}
	start := p.requestIndexBegin()
	for i, end := start, start+p.numChunks(); i < end; i++ {
		if _, ok := t.requestState[i]; ok {
			needed--
			if needed == 0 {
				return true
			}
		}
	}
	return false
}

// Only used on stalled scans. Prefer peers currently permitting requests.
// If all are choking, retain advertised pieces to allow expressing interest.
func (t *Torrent) SuimyakuAvailable() *roaring.Bitmap {
	t.rLockDomain()
	defer t.rUnlockDomain()
	ready, other := roaring.New(), roaring.New()
	for c := range t.conns {
		if c.wireState == nil {
			continue
		}
		target := ready
		if c.wireState.PeerChoking() {
			target = other
		}
		target.Or(c.newPeerPieces())
	}
	ready.AndNot(&t._completedPieces.Bitmap)
	if ready.IsEmpty() {
		other.AndNot(&t._completedPieces.Bitmap)
		ready = other
	}
	if ready.GetCardinality()+t._completedPieces.GetCardinality() == uint64(t.numPieces()) {
		return nil
	}
	return ready
}
