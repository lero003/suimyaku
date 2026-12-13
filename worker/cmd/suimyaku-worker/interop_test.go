//go:build suimyaku_probe && darwin

package main

import (
	"bufio"
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/binary"
	"encoding/hex"
	"encoding/json"
	"io"
	"maps"
	"net"
	"net/http"
	"net/http/httptest"
	"net/url"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"testing"
	"time"

	"github.com/anacrolix/torrent/bencode"
	"github.com/anacrolix/torrent/metainfo"
)

// scripts/check-libtorrent.py supplies two synthetic seeds on IPv4 loopback.
// Ignore all announce URLs from the fixture. Only our local tracker is used.
func TestLibtorrent(t *testing.T) {
	dir := os.Getenv("SUIMYAKU_INTEROP")
	if dir == "" {
		t.Skip("run scripts/check-libtorrent.py")
	}
	port, err := strconv.ParseUint(os.Getenv("SUIMYAKU_INTEROP_PORT"), 10, 16)
	if err != nil || port == 0 {
		t.Fatal("invalid test port")
	}
	for _, kind := range []string{"v2", "hybrid"} {
		t.Run(kind, func(t *testing.T) {
			mi, err := metainfo.LoadFromFile(filepath.Join(dir, kind+".torrent"))
			if err != nil {
				t.Fatal(err)
			}
			info, err := mi.UnmarshalInfo()
			if err != nil || !info.HasV2() || info.HasV1() != (kind == "hybrid") || len(mi.PieceLayers) != 1 {
				t.Fatal("unexpected torrent", err)
			}
			sum := sha256.Sum256(mi.InfoBytes)
			identity := hex.EncodeToString(sum[:])
			if info.HasV1() {
				identity = mi.HashInfoBytes().HexString()
			}
			peer := []byte{127, 0, 0, 1, 0, 0}
			binary.BigEndian.PutUint16(peer[4:], uint16(port))
			tracker := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				ih := r.URL.Query().Get("info_hash")
				peers := ""
				if ih == string(sum[:20]) {
					peers = string(peer)
				} else if !info.HasV1() || ih != string(mi.HashInfoBytes().Bytes()) {
					t.Error("unexpected tracker hash")
				}
				body, _ := bencode.Marshal(map[string]any{"interval": 60, "peers": peers})
				w.Write(body)
			}))
			defer tracker.Close()
			mi.AnnounceList = nil
			mi.Announce = tracker.URL + "/announce"
			t.Run("magnet", func(t *testing.T) {
				v2 := hex.EncodeToString(sum[:])
				plan := downloadPlan{Socks5Port: new(uint16), Hash: v2, PeerEncryption: encryptionRequired,
					Magnet: "magnet:?xt=urn:btmh:1220" + v2 + "&tr=" + url.QueryEscape(mi.Announce)}
				resolved := interopTransfer(t, plan, nil, nil)
				if !bytes.Equal(mi.InfoBytes, resolved.InfoBytes) || !maps.Equal(mi.PieceLayers, resolved.PieceLayers) {
					t.Fatal("incorrect metadata or layers")
				}
			})
			t.Run("partial-resume", func(t *testing.T) {
				var raw bytes.Buffer
				if err := mi.Write(&raw); err != nil {
					t.Fatal(err)
				}
				expected, err := os.ReadFile(filepath.Join(dir, kind, "b"))
				if err != nil || len(expected) <= 32768 {
					t.Fatal("fixture", err)
				}
				file, err := os.CreateTemp(t.TempDir(), "payload")
				if err != nil {
					t.Fatal(err)
				}
				t.Cleanup(func() { file.Close() })
				if _, err := file.Write(expected[:32768]); err != nil {
					t.Fatal(err)
				}
				var files []*os.File
				for f := range storageFiles(&info) {
					if strings.Join(f.PathComponents(&info), "/") == kind+"/b" {
						files = append(files, file)
					} else {
						files = append(files, nil)
					}
				}
				plan := downloadPlan{Socks5Port: new(uint16), Hash: identity, PeerEncryption: encryptionRequired, Selected: []string{keyedPath(kind + "/b")}, Resume: true}
				interopTransfer(t, plan, raw.Bytes(), files)
				got, err := os.ReadFile(file.Name())
				if err != nil || !bytes.Equal(got, expected) {
					t.Fatal("saved file differs", err)
				}
			})
		})
	}
}

func interopTransfer(t *testing.T, plan downloadPlan, raw []byte, files []*os.File) *metainfo.MetaInfo {
	t.Helper()
	broker := startFDStore(t, 1, files, 2)
	b, err := json.Marshal(plan)
	if err != nil {
		t.Fatal(err)
	}
	server, ctrl := net.Pipe()
	ctx, cancel := context.WithTimeout(t.Context(), 20*time.Second)
	ops := make(chan request)
	done := make(chan error, 1)
	job := t.TempDir()
	go func() {
		defer server.Close()
		done <- runTransfer(ctx, "job", job, ops, server, false, fixtureNetwork{}, transferInput{plan: b, torrent: raw, broker: broker.socket})
	}()
	defer func() { cancel(); ctrl.Close(); <-done }()
	ctrl.SetReadDeadline(time.Now().Add(21 * time.Second))
	reader := bufio.NewReader(ctrl)
	for {
		line, err := reader.ReadBytes('\n')
		if err != nil {
			t.Fatal(err)
		}
		var status jobStatus
		if err = json.Unmarshal(line, &status); err != nil {
			t.Fatal(err)
		}
		switch status.Result {
		case "resolved":
			if plan.Magnet == "" || status.TorrentBytes < 1 || status.TorrentBytes > maxTorrent {
				t.Fatal("invalid metadata reply")
			}
			mi, err := metainfo.Load(io.LimitReader(reader, int64(status.TorrentBytes)))
			if err != nil {
				t.Fatal(err)
			}
			return mi
		case "ready":
			if plan.Magnet != "" || status.Downloaded != status.Completed-32768 || status.Downloaded <= 0 {
				t.Fatal("unexpected resumed bytes", status.Downloaded, status.Completed)
			}
			t.Log("verified bytes", status.Completed, "received", status.Downloaded)
			return nil
		case "checking", "receiving", "metadata":
		default:
			t.Fatal(status.Result)
		}
		time.Sleep(50 * time.Millisecond)
		select {
		case <-ctx.Done():
			t.Fatal("timeout", status.Result, status.Peers, status.Completed)
		case ops <- request{JobID: "job", Op: "status"}:
		}
	}
}
