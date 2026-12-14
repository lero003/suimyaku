// SPDX-License-Identifier: MPL-2.0
package torrent

import (
	"bytes"
	"crypto/sha1"
	"errors"
	"sync"

	"github.com/anacrolix/torrent/merkle"
)

// Only used for peer uploads during reception. The original completion bit
// describes an earlier read: Finder and other local programs can edit Staging.
// Serialize refills outside the client lock. Two slots handle interleaved
// peers for small pieces. Large pieces share one slot. Never return aliases.
type suimyakuUpload struct {
	mu    sync.Mutex
	slots [2]struct {
		data  []byte
		index int
	}
	next   int
	failed bool
}

var errSuimyakuUpload = errors.New("cannot verify staging upload")

func (t *Torrent) suimyakuReadUpload(dst []byte, index, begin int) (int, error) {
	cache := &t.suimyakuUpload
	cache.mu.Lock()
	defer cache.mu.Unlock()
	if cache.failed || t.closed.IsSet() {
		return 0, errSuimyakuUpload
	}
	// The caller already zeroes the part beyond the real file in aligned torrents.
	if len(dst) == 0 {
		return 0, nil
	}
	length := t.pieceLength(index).Int()
	if length <= 0 || length > 64<<20 || begin < 0 || begin > length-len(dst) {
		return 0, errSuimyakuUpload
	}
	for _, slot := range cache.slots {
		if slot.data != nil && slot.index == index {
			return copy(dst, slot.data[begin:]), nil
		}
	}
	t.storageLock.RLock()
	defer t.storageLock.RUnlock()
	if t.closed.IsSet() {
		return 0, errSuimyakuUpload
	}
	p := t.piece(index)
	store := p.Storage()
	slot := &cache.slots[cache.next]
	if t.info.PieceLength <= 4<<20 {
		cache.next ^= 1
	}
	// Evict before reuse. No reader can see a refill or a failed hash.
	data := slot.data
	slot.data = nil
	if cap(data) < length {
		data = make([]byte, length)
	}
	data = data[:length]
	n, err := store.ReadAt(data, 0)
	if err != nil || n != length || !p.suimyakuMatchesUpload(data) {
		cache.failed = true
		_ = store.MarkNotComplete()
		t.cl.config.SuimyakuUploadFailed()
		return 0, errSuimyakuUpload
	}
	slot.index, slot.data = index, data
	return copy(dst, data[begin:]), nil
}

// Match the checks used for receiving, including the v1-only fallback for
// hybrids with missing piece layers. Only SHA-1 includes alignment padding.
func (p Piece) suimyakuMatchesUpload(data []byte) bool {
	if want := p.v1HashBytes(); want != nil {
		h := sha1.New()
		h.Write(data)
		if p.t.info.FilesArePieceAligned() {
			var zeros [4096]byte
			for left := p.Info().V1Length() - int64(len(data)); left > 0; {
				n := min(left, int64(len(zeros)))
				h.Write(zeros[:n])
				left -= n
			}
		}
		if !bytes.Equal(h.Sum(nil), want) {
			return false
		}
		if p.t.cl.config.SuimyakuHybridMismatch == nil {
			return true
		}
	}
	h := merkle.NewHash()
	h.Write(data)
	if want := p.state().hashV2; want != nil {
		return bytes.Equal(h.SumMinLength(nil, int(p.t.info.PieceLength)), want[:])
	}
	if p.numFiles() != 1 || p.hasPieceLayer() {
		return false
	}
	root := p.mustGetOnlyFile().piecesRoot
	return root.Ok && bytes.Equal(h.Sum(nil), root.Value[:])
}
