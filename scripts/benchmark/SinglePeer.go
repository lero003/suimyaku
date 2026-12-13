// Compiled only in the isolated single-peer comparison. The fixture has
// one continuously unchoked peer and selects both files. The worker still
// filters completed pieces before promoting any advertised range.
package main

import (
	"github.com/RoaringBitmap/roaring/v2"
	"github.com/anacrolix/torrent"
)

type trialSources map[*torrent.PeerConn]struct{}

func (s trialSources) HasNew(previous trialSources) bool {
	for peer := range s {
		if _, ok := previous[peer]; !ok {
			return true
		}
	}
	return false
}

func trialAvailable(t *torrent.Torrent) func() (*roaring.Bitmap, trialSources) {
	return func() (*roaring.Bitmap, trialSources) {
		peers := t.PeerConns()
		if len(peers) != 1 {
			return roaring.New(), nil
		}
		return peers[0].PeerPieces(), trialSources{peers[0]: {}}
	}
}

func (s recoverySource) SuimyakuReadySources() trialSources {
	_, sources := trialAvailable(s.Torrent)()
	return sources
}

// Neither arm of this engine-only comparison tests recovery after a choke.
func (s recoverySource) SuimyakuCanResume(int64) bool { return false }
