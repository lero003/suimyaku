//go:build suimyaku_probe && darwin

package main

import (
	"os"
	"testing"
	"time"

	pp "github.com/anacrolix/torrent/peer_protocol"
)

// One piece has already arrived. A connected peer advertises the next
// window but never unchokes. Only the last peer can send more payload.
func TestChokedWindowAfterProgress(t *testing.T) {
	cfg := fixtureConfig(t.TempDir(), false)
	var idle idleRefresh
	idle.enable(cfg)
	tr, held, _ := configuredReceiver(t, cfg, 129, "standard", 0)
	tr.DownloadPieces(0, 129)
	first, reader := windowPeer(t, tr, 0, 1, true)
	zeros := make([]byte, 16<<10)
	for range 64 {
		m := firstWindowRequest(t, first, reader)
		if m.Index != 0 {
			t.Fatal(m)
		}
		if _, err := first.Write((pp.Message{Type: pp.Piece, Index: m.Index, Begin: m.Begin, Piece: zeros}).MustMarshalBinary()); err != nil {
			t.Fatal(err)
		}
	}
	windowWait(t, func() bool { return tr.Stats().PiecesComplete == 1 })
	first.Close()
	windowWait(t, func() bool { return tr.Stats().ActivePeers == 0 })
	windowPeer(t, tr, 1, 65, false)
	windowWait(t, func() bool {
		h, ready := tr.SuimyakuAvailable()
		return len(ready) == 0 && h != nil && h.GetCardinality() == 64
	})
	back, decoder := windowPeer(t, tr, 65, 129, true)
	windowWait(t, func() bool {
		h, ready := tr.SuimyakuAvailable()
		return len(ready) == 1 && h != nil && h.GetCardinality() == 64 && h.Contains(65)
	})
	if held.Load() != windowPiece {
		t.Fatal("fixture did not reproduce blocked tail")
	}
	r := requestRecovery{earlyMax: 64}
	measure := os.Getenv("SUIMYAKU_THROUGHPUT") == "1"
	start := time.Now()
	for tick := 0; tick <= 8; tick++ {
		elapsed := time.Duration(tick) * 800 * time.Millisecond
		if measure {
			time.Sleep(time.Until(start.Add(elapsed)))
			if held.Load() != windowPiece {
				t.Fatal("tail was not waiting for recovery")
			}
		}
		stats := tr.Stats()
		idle.poll(tr, &stats, 0, true)
		n := r.poll(start.Add(elapsed), stats.BytesReadUsefulData.Int64(), 0, 0,
			[]pieceSpan{{0, 129}}, recoverySource{Torrent: tr}, tr.SuimyakuAvailable)
		if n == 0 {
			continue
		}
		m := firstWindowRequest(t, back, decoder)
		delay := time.Since(start)
		if m.Index < 65 || n != 64 {
			t.Fatal("wrong promoted range", n, m)
		}
		if _, err := back.Write((pp.Message{Type: pp.Piece, Index: m.Index, Begin: m.Begin, Piece: zeros}).MustMarshalBinary()); err != nil {
			t.Fatal(err)
		}
		windowWait(t, func() bool { s := tr.Stats(); return s.BytesReadUsefulData.Int64() == windowPiece+16<<10 })
		if measure {
			t.Logf("blocked tail to request %.3f ms (poll %d)", float64(delay.Microseconds())/1000, tick)
		} else if tick != 1 {
			t.Fatalf("missed first idle poll: %v", elapsed)
		}
		return
	}
	t.Fatal("tail never resumed")
}
