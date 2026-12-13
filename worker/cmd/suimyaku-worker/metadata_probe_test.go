//go:build suimyaku_probe && darwin

package main

import (
	"fmt"
	"net"
	"strings"
	"testing"

	"github.com/anacrolix/torrent"
	"github.com/anacrolix/torrent/metainfo"
)

func TestMagnetResourceLimits(t *testing.T) {
	check := func(info metainfo.Info, want string) {
		t.Helper()
		err := torrent.SuimyakuProbeInfo(&info)
		if want == "" && err != nil || want != "" && (err == nil || !strings.Contains(err.Error(), want)) {
			t.Fatalf("wanted %q, got %v", want, err)
		}
	}
	v1 := metainfo.Info{PieceLength: 64 << 20, Files: make([]metainfo.FileInfo, 50000)}
	check(v1, "")
	v1.PieceLength++
	check(v1, "piece length")
	v1.PieceLength--
	v1.Files = append(v1.Files, metainfo.FileInfo{})
	check(v1, "too many v1 files")

	v2 := metainfo.Info{MetaVersion: 2, PieceLength: 1 << 14}
	leaf := metainfo.FileTree{File: metainfo.FileTreeFile{Length: 1 << 34, PiecesRoot: strings.Repeat("a", 32)}}
	v2.FileTree = leaf
	check(v2, "")
	v2.FileTree.File.Length++
	check(v2, "v2 piece count")

	files := make(map[string]metainfo.FileTree, 50001)
	for i := range 50000 {
		files[fmt.Sprintf("%05d", i)] = metainfo.FileTree{}
	}
	v2.FileTree = metainfo.FileTree{Dir: files}
	check(v2, "")
	files["extra"] = metainfo.FileTree{}
	check(v2, "v2 file count")
	delete(files, "extra")
	// 50,000 short leaves share a prefix. Expansion exceeds 32 MiB
	// even though each component is shorter than 255 bytes.
	for i := range 3 {
		v2.FileTree = metainfo.FileTree{Dir: map[string]metainfo.FileTree{strings.Repeat("y", 224+i): v2.FileTree}}
	}
	check(v2, "expanded paths")
}

func TestQueuedHybridPEX(t *testing.T) {
	addr := &net.TCPAddr{IP: net.IPv4(127, 0, 0, 1), Port: 1234}
	for _, order := range []string{"12p", "1p2", "p12", "21p", "2p1", "p21", "1p", "2p", "p2", "pp"} {
		t.Run(order, func(t *testing.T) {
			old := torrent.PeerInfo{Addr: addr}
			var v2, alternate bool
			for _, source := range order {
				next := torrent.PeerInfo{Addr: addr, Source: torrent.PeerSourceTracker}
				if source == 'p' {
					next.Source = torrent.PeerSourcePex
					next.SupportsEncryption = true
				}
				old, v2, alternate = torrent.SuimyakuProbeQueue(old, next, source != 'p', source == '2')
				if old.SupportsEncryption != next.SupportsEncryption || old.Source != next.Source {
					t.Fatal("discarded current peer attributes")
				}
			}
			routes := strings.ReplaceAll(order, "p", "")
			if v2 != strings.HasPrefix(routes, "2") || alternate != (len(routes) == 2) {
				t.Fatal("wrong route or unauthorized alternate", v2, alternate)
			}
			if alternate {
				wantV2 := !v2
				old = torrent.SuimyakuProbeRetry(old)
				for _, source := range "pp12p21" {
					next := torrent.PeerInfo{Addr: addr, Source: torrent.PeerSourceTracker}
					if source == 'p' {
						next.Source = torrent.PeerSourcePex
						next.SupportsEncryption = true
					}
					old, v2, alternate = torrent.SuimyakuProbeQueue(old, next, source != 'p', source == '2')
					if v2 != wantV2 || alternate || old.Source != next.Source || old.SupportsEncryption != next.SupportsEncryption {
						t.Fatal("lost or rearmed retry during refresh", v2, alternate)
					}
				}
			}
		})
	}
}
