//go:build suimyaku_probe

package main

import (
	"bytes"
	"context"
	"crypto/sha1"
	"errors"
	"os"
	"path/filepath"

	"github.com/anacrolix/torrent"
	"github.com/anacrolix/torrent/bencode"
	"github.com/anacrolix/torrent/metainfo"
	"github.com/anacrolix/torrent/storage"
)

const fixtureName = "suimyaku.txt"

func fixtureConfig(dir string, seed bool) *torrent.ClientConfig {
	cfg := torrent.NewDefaultClientConfig()
	cfg.DataDir = dir
	cfg.DefaultStorage = storage.NewFileWithCompletion(dir, storage.NewMapPieceCompletion())
	cfg.SetListenAddr("127.0.0.1:0")
	cfg.NoDHT = true
	cfg.DisablePEX = true
	cfg.DisableTrackers = true
	cfg.NoDefaultPortForwarding = true
	cfg.DisableIPv6 = true
	cfg.DisableUTP = true
	cfg.DisableWebtorrent = true
	cfg.DisableWebseeds = true
	cfg.Seed = seed
	return cfg
}

func client(dir string, seed bool) (*torrent.Client, error) {
	return torrent.NewClient(fixtureConfig(dir, seed))
}

// Two BitTorrent clients have separate storage. Only the seeder starts with data.
func transfer(ctx context.Context, job string) (int64, error) {
	payload := bytes.Repeat([]byte("Suimyaku PoC\n"), 8192)
	seedDir := filepath.Join(job, "seed")
	if err := os.Mkdir(seedDir, 0700); err != nil {
		return 0, err
	}
	if err := os.WriteFile(filepath.Join(seedDir, fixtureName), payload, 0600); err != nil {
		return 0, err
	}

	const pieceSize = 16384
	info := metainfo.Info{Name: fixtureName, Length: int64(len(payload)), PieceLength: pieceSize}
	for i := 0; i < len(payload); i += pieceSize {
		hash := sha1.Sum(payload[i:min(i+pieceSize, len(payload))])
		info.Pieces = append(info.Pieces, hash[:]...)
	}
	raw, err := bencode.Marshal(info)
	if err != nil {
		return 0, err
	}
	meta := &metainfo.MetaInfo{InfoBytes: raw}

	seed, err := client(seedDir, true)
	if err != nil {
		return 0, err
	}
	defer seed.Close()
	source, err := seed.AddTorrent(meta)
	if err != nil {
		return 0, err
	}
	select {
	case <-ctx.Done():
		return 0, ctx.Err()
	case <-source.Complete().On():
	}

	dest, err := client(filepath.Join(job, "received"), false)
	if err != nil {
		return 0, err
	}
	defer dest.Close()
	download, err := dest.AddTorrent(meta)
	if err != nil {
		return 0, err
	}
	download.AddClientPeer(seed)
	download.DownloadAll()
	select {
	case <-ctx.Done():
		return 0, ctx.Err()
	case <-download.Complete().On():
	}
	stats := download.Stats()
	n := stats.PeerConns.BytesReadUsefulData.Int64()
	if n != int64(len(payload)) {
		return 0, errors.New("peer byte count mismatch")
	}
	return n, nil
}
