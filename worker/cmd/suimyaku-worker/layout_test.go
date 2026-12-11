package main

import (
	"fmt"
	"testing"

	"github.com/anacrolix/torrent/metainfo"
)

func fileNode(n int64) metainfo.FileTree {
	return metainfo.FileTree{File: metainfo.FileTreeFile{Length: n}}
}

func TestLayoutAtFileLimit(t *testing.T) {
	const count = 50_000
	info := metainfo.Info{MetaVersion: 2, Name: "files", PieceLength: 16384}
	info.FileTree.Dir = make(map[string]metainfo.FileTree, count)
	info.Files = make([]metainfo.FileInfo, count)
	for i := range info.Files {
		name := fmt.Sprintf("%05d", i)
		info.Files[i] = metainfo.FileInfo{Path: []string{name}, Length: info.PieceLength}
		info.FileTree.Dir[name] = fileNode(info.PieceLength)
	}
	if !compatibleLayout(&info) {
		t.Fatal("rejected matching hybrid layout")
	}
	info.Files[count-1].Length--
	if compatibleLayout(&info) {
		t.Fatal("ignored a mismatch at the last file")
	}
}

// Generate two matching representations first so that mutations reach the
// offset, padding, path and file-count checks instead of failing bdecode.
func FuzzCompatibleLayout(f *testing.F) {
	for variant := uint8(0); variant < 6; variant++ {
		f.Add("é", uint32(17), uint32(1), uint8(2), variant)
		f.Add("e\u0301", uint32(16384), uint32(0), uint8(0), variant)
	}
	f.Fuzz(func(t *testing.T, path string, size, tail uint32, power, variant uint8) {
		if len(path) > 255 {
			return
		}
		piece := int64(16384) << (power % 13)
		first, last := int64(size), int64(tail)+1
		name := "a" + path
		info := metainfo.Info{MetaVersion: 2, Name: "set", PieceLength: piece}
		info.FileTree.Dir = map[string]metainfo.FileTree{name: fileNode(first), "z": fileNode(last)}
		info.Files = []metainfo.FileInfo{{Path: []string{name}, Length: first}}
		padding := metainfo.FileInfo{Length: (piece - first%piece) % piece}
		padding.Attr = "p"
		if variant%6 == 1 {
			padding.Length++
		}
		if padding.Length != 0 {
			info.Files = append(info.Files, padding)
		}
		info.Files = append(info.Files, metainfo.FileInfo{Path: []string{"z"}, Length: last})
		switch variant % 6 {
		case 2:
			info.Files[0].Length++
		case 3:
			info.Files[0].PathUtf8 = []string{name + "x"}
		case 4:
			delete(info.FileTree.Dir, "z")
		case 5:
			info.FileTree.Dir["zz"] = fileNode(0)
		}
		if got, want := compatibleLayout(&info), variant%6 == 0; got != want {
			t.Fatalf("variant %d: compatible=%t, expected %t", variant%6, got, want)
		}
	})
}
