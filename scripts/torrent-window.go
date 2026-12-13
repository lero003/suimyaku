// SPDX-License-Identifier: MPL-2.0
// Compiled in the build-local copy of anacrolix/torrent.
package torrent

import (
	"weak"

	"github.com/RoaringBitmap/roaring/v2"
)

// Called under the client lock for single-torrent request scans. A seed
// can join or leave without updating every stored order key. Count live
// advertisements (even from choked peers), and keep all dirty pieces charged.
func (r requestStrategyInputSingleTorrent) SuimyakuUnavailable(i int) (int64, bool) {
	p := r.t.piece(i)
	if len(r.t.webSeeds) != 0 || p.availability() != 0 {
		return 0, false
	}
	// No peer can supply the holes. Charge the retained blocks, without
	// reserving the rest of this piece in the candidate scan. Admission
	// still counts all dirty and in-flight blocks across the torrent.
	return int64(p.numDirtyChunks()) * int64(r.t.chunkSize), true
}

// Start replenishing a busy connection before the last blocks arrive.
// Keep the engine's ramp-up, remote queue, cancellation and storage limits.
func (c *PeerConn) suimyakuRefill() bool {
	cfg := c.t.cl.config
	if !cfg.SuimyakuPipeline {
		return false
	}
	limit := c.nominalMaxRequests()
	return limit >= 64 && c.wireState.NumRequests() == min(limit/2, 128) &&
		c.wireState.NumCancelled() == 0 &&
		!c.wireState.PeerChoking() && limiting(cfg.DownloadRateLimiter) == nil
}

// One torrent per Suimyaku worker. Called with the torrent lock held, at
// request admission and again for late replies to cancelled requests.
// A normal reply removes its request before acceptChunk adds the dirty bit
// in the same turn. A steal transfers the existing slot. Dirty bits cover
// writes in progress and remain set through piece verification.
func (t *Torrent) suimyakuSlots() int64 {
	limit := t.cl.config.MaxUnverifiedBytes
	if limit == 0 {
		return 1 << 62
	}
	// Charge a complete block even for a short last block. As in the
	// original policy, always allow at least one full piece to be verified.
	block := min(int64(t.chunkSize), t.info.PieceLength)
	return max(limit/block, int64(t.chunksPerRegularPiece()))
}

func (t *Torrent) suimyakuFreeBlocks() int64 {
	return t.suimyakuSlots() - int64(t.dirtyChunks.GetCardinality()) - int64(len(t.requestState))
}

// One coherent snapshot for the visible inspector. Count connections
// advertising wanted pieces without copying their bitfields or identities.
func (t *Torrent) SuimyakuWindow() (slots, dirty, requested int64, ready, choked int) {
	t.rLockDomain()
	defer t.rUnlockDomain()
	if t.closed.IsSet() || !t.haveInfo() || t.cl.config.MaxUnverifiedBytes == 0 {
		return
	}
	slots, dirty, requested = t.suimyakuSlots(), int64(t.dirtyChunks.GetCardinality()), int64(len(t.requestState))
	for c := range t.conns {
		if c.wireState == nil || !c.peerHasWantedPieces() {
			continue
		}
		if c.wireState.PeerChoking() {
			choked++
		} else {
			ready++
		}
	}
	return
}

// Checked around the availability scan on the first quiet poll after progress.
// Reject a stale worker sample or an active pipeline before merging bitmaps.
func (t *Torrent) SuimyakuCanResume(sample int64) bool {
	t.rLockDomain()
	defer t.rUnlockDomain()
	if t.cl.config.SuimyakuIdle == nil || t.closed.IsSet() || !t.haveInfo() || t.dataDownloadDisallowed.Bool() ||
		limiting(t.cl.config.DownloadRateLimiter) != nil || len(t.requestState) != 0 ||
		t.connStats.BytesReadUsefulData.Int64() != sample || t.suimyakuFreeBlocks() < int64(t.chunksPerRegularPiece()) {
		return false
	}
	for c := range t.conns {
		if c.suimyakuIdle() {
			return true
		}
	}
	return false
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

// Weak keys distinguish even reconnects with the same peer ID, without
// retaining disconnected peers or storing addresses during backoff.
type SuimyakuSources map[weak.Pointer[PeerConn]]struct{}

func (sources SuimyakuSources) HasNew(previous SuimyakuSources) bool {
	for c := range sources {
		if _, ok := previous[c]; !ok {
			return true
		}
	}
	return false
}

// Probe permissions during a long backoff without cloning or unioning
// bitfields. Only the worker retains this small set of weak references.
func (t *Torrent) SuimyakuReadySources() SuimyakuSources {
	t.rLockDomain()
	defer t.rUnlockDomain()
	sources := make(SuimyakuSources)
	for c := range t.conns {
		if c.wireState != nil && !c.wireState.PeerChoking() && c.peerHasWantedPieces() {
			sources[weak.Make(c)] = struct{}{}
		}
	}
	return sources
}

// Only used on stalled scans. Prefer peers currently permitting requests.
// If all are choking, retain advertised pieces to allow expressing interest.
func (t *Torrent) SuimyakuAvailable() (*roaring.Bitmap, SuimyakuSources) {
	t.rLockDomain()
	defer t.rUnlockDomain()
	wanted := &t._pendingPieces.Bitmap
	ready, other := roaring.New(), roaring.New()
	sources := make(SuimyakuSources)
	for c := range t.conns {
		if c.wireState == nil {
			continue
		}
		if c.wireState.PeerChoking() {
			if len(sources) == 0 {
				other.Or(c.newPeerPieces())
			}
			continue
		}
		pieces := c.newPeerPieces()
		if pieces.Intersects(wanted) {
			sources[weak.Make(c)] = struct{}{}
			ready.Or(pieces)
		}
	}
	if len(sources) == 0 {
		ready = other
	}
	ready.And(wanted)
	if ready.GetCardinality() == wanted.GetCardinality() {
		return nil, sources
	}
	return ready, sources
}

func (c *PeerConn) suimyakuIdle() bool {
	return c.wireState != nil && c.isLowOnRequests() && !c.wireState.PeerChoking() && c.peerHasWantedPieces()
}

// Called with the domain lock held after the pending set has been updated.
// Never wait for the worker or issue requests on the verifier's stack.
func (t *Torrent) suimyakuNotifyIdle() {
	ch := t.cl.config.SuimyakuIdle
	if ch == nil || len(ch) != 0 || len(t.conns) == 0 || t.connStats.BytesReadUsefulData.Int64() == 0 ||
		t.dataDownloadDisallowed.Bool() || limiting(t.cl.config.DownloadRateLimiter) != nil {
		return
	}
	// Verification frees at most one regular piece. With less than two
	// pieces free now, the previous gap may have been too small to refill.
	if len(t.conns) == 1 && t.suimyakuFreeBlocks() >= 2*int64(t.chunksPerRegularPiece()) {
		return
	}
	for c := range t.conns {
		if c.suimyakuIdle() {
			select {
			case ch <- struct{}{}:
			default:
			}
			return
		}
	}
}

// A verification can move previously unreachable pieces into the window.
// Only reconsider idle peers, leaving outstanding requests untouched.
func (t *Torrent) SuimyakuRefreshIdle() {
	t.lockDomain()
	defer t.unlockDomain()
	if t.closed.IsSet() || len(t.conns) == 0 || t.dataDownloadDisallowed.Bool() || t.suimyakuFreeBlocks() <= 0 ||
		limiting(t.cl.config.DownloadRateLimiter) != nil {
		return
	}
	left := 8
	for c := range t.conns {
		if !c.suimyakuIdle() {
			continue
		}
		// Use the engine’s no-steal path for this opportunistic refill.
		c.onNeedUpdateRequests(peerUpdateRequestsPeerCancelReason)
		left--
		if left == 0 {
			break
		}
	}
}
