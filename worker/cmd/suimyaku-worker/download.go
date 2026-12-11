package main

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"io"
	"log/slog"
	"net"
	"net/url"
	"os"
	"path/filepath"
	"strings"
	"time"

	g "github.com/anacrolix/generics"
	"github.com/anacrolix/torrent"
	"github.com/anacrolix/torrent/metainfo"
	"github.com/anacrolix/torrent/storage"
	"golang.org/x/sys/unix"
	"golang.org/x/time/rate"
)

type downloadPlan struct {
	Hash           string
	Magnet         string
	Selected       []string
	DownKiB, UpKiB int
	Discovery      bool
}
type jobStatus struct {
	Version                         int    `json:"version"`
	JobID                           string `json:"jobID"`
	Result                          string `json:"result"`
	Completed, Uploaded, Downloaded int64
	Peers                           int
}

func loadBounded(path string, limit int64) ([]byte, error) {
	f, err := os.OpenFile(path, os.O_RDONLY|unix.O_NOFOLLOW|unix.O_NONBLOCK, 0)
	if err != nil {
		return nil, err
	}
	defer f.Close()
	st, err := f.Stat()
	if err != nil || !st.Mode().IsRegular() || st.Size() > limit {
		return nil, errProtocol
	}
	data, err := io.ReadAll(io.LimitReader(f, limit+1))
	if err != nil || int64(len(data)) != st.Size() {
		return nil, errProtocol
	}
	return data, nil
}
func keyedPath(s string) string { sum := sha256.Sum256([]byte(s)); return hex.EncodeToString(sum[:]) }
func safeTrackers(tiers [][]string) [][]string {
	var good [][]string
	for _, tier := range tiers {
		var urls []string
		for _, raw := range tier {
			u, e := url.Parse(raw)
			if e == nil && u.Hostname() != "" && (u.Scheme == "https" || u.Scheme == "http" || u.Scheme == "udp") {
				urls = append(urls, raw)
			}
		}
		if len(urls) > 0 {
			good = append(good, urls)
		}
	}
	return good
}
func limiter(kib int) *rate.Limiter {
	if kib <= 0 {
		return rate.NewLimiter(rate.Inf, 128*1024)
	}
	return rate.NewLimiter(rate.Limit(kib)*1024, 128*1024)
}
func downloadSession(ctx context.Context, id, job string, ops <-chan request, conn net.Conn) error {
	status := jobStatus{Version: 1, JobID: id, Result: "receiving"}
	send := func() error {
		conn.SetWriteDeadline(time.Now().Add(5 * time.Second))
		return json.NewEncoder(conn).Encode(status)
	}
	failed := func(reason string) error { status.Result = reason; return send() }
	data, err := loadBounded(filepath.Join(job, "plan.json"), 4<<20)
	if err != nil {
		return failed("invalid")
	}
	var plan downloadPlan
	if json.Unmarshal(data, &plan) != nil || len(plan.Selected) > 50_000 || len(plan.Hash) != 40 || len(plan.Magnet) > 16384 {
		return failed("invalid")
	}
	var spec torrent.TorrentSpec
	private := false
	metadataOnly := plan.Magnet != ""
	if metadataOnly {
		m, err := torrent.TorrentSpecFromMagnetUri(plan.Magnet)
		if err != nil {
			return failed("invalid")
		}
		spec.InfoHash = m.InfoHash
		spec.Trackers = safeTrackers(m.Trackers)
		spec.DeferStorageOpen = true
	} else {
		raw, err := loadBounded(filepath.Join(job, "input.torrent"), 32<<20)
		if err != nil {
			return failed("invalid")
		}
		mi, err := metainfo.Load(bytes.NewReader(raw))
		if err != nil {
			return failed("invalid")
		}
		spec.InfoHash = mi.HashInfoBytes()
		if spec.InfoHash.HexString() != plan.Hash {
			return failed("invalid")
		}
		info, err := mi.UnmarshalInfo()
		if err != nil || !info.HasV1() || info.PieceLength <= 0 {
			return failed("invalid")
		}
		private = info.Private != nil && *info.Private
		spec.InfoBytes = mi.InfoBytes
		spec.PieceLayers = mi.PieceLayers
		spec.Trackers = safeTrackers(mi.UpvertedAnnounceList())
	}
	if spec.InfoHash.HexString() != plan.Hash {
		return failed("invalid")
	}
	allTrackers := spec.Trackers
	// Before a magnet's privacy flag is known, prefer its designated tracker.
	restricted := private || (metadataOnly && len(spec.Trackers) > 0)
	if restricted && len(spec.Trackers) > 0 {
		spec.Trackers = [][]string{{spec.Trackers[0][0]}}
	}
	if restricted && len(spec.Trackers) == 0 {
		return failed("noTracker")
	}
	cfg := torrent.NewDefaultClientConfig()
	policy, err := newPolicy()
	if err != nil {
		return failed("network")
	}
	cfg.IPBlocklist = policy
	cfg.TrackerDialContext = policy.dial
	cfg.HTTPDialContext = policy.dial
	cfg.TrackerListenPacket = policy.listen
	cfg.ListenPacket = policy.listen
	cfg.HTTPProxy = nil
	cfg.NoDefaultPortForwarding = true
	cfg.DisableWebseeds = true
	cfg.DisableWebtorrent = true
	cfg.NoDHT = restricted || !plan.Discovery
	cfg.DisablePEX = cfg.NoDHT
	cfg.AcceptPeerConnections = !restricted
	cfg.ListenPort = 0
	cfg.EstablishedConnsPerTorrent = 64
	cfg.HalfOpenConnsPerTorrent = 16
	cfg.TotalHalfOpenConns = 16
	cfg.Seed = true
	cfg.DownloadRateLimiter = limiter(plan.DownKiB)
	cfg.UploadRateLimiter = limiter(plan.UpKiB)
	cfg.Slogger = slog.New(slog.NewTextHandler(io.Discard, nil))
	root := filepath.Join(job, "payload")
	if err := os.Mkdir(root, 0700); err != nil && !errors.Is(err, os.ErrExist) {
		return failed("storage")
	}
	if st, err := os.Lstat(root); err != nil || !st.IsDir() {
		return failed("storage")
	}
	store := storage.NewFileOpts(storage.NewFileClientOpts{ClientBaseDir: root, PieceCompletion: storage.NewMapPieceCompletion(), UsePartFiles: g.Some(false), DisableMmap: true, KeepFileModes: true,
		FilePathMaker: func(o storage.FilePathMakerOpts) string {
			return keyedPath(strings.Join(o.File.PathComponents(o.Info), "/"))
		}})
	defer store.Close()
	cfg.DefaultStorage = store
	cfg.DataDir = root
	cl, err := torrent.NewClient(cfg)
	if err != nil {
		return failed("network")
	}
	defer cl.Close()
	t, _, err := cl.AddTorrentSpec(&spec)
	if err != nil {
		return failed("invalid")
	}
	if metadataOnly {
		status.Result = "metadata"
		for {
			select {
			case <-ctx.Done():
				return ctx.Err()
			case <-t.GotInfo():
				var output bytes.Buffer
				mi := t.Metainfo()
				mi.AnnounceList = allTrackers
				if err := mi.Write(&output); err != nil || output.Len() > 32<<20 {
					return failed("invalid")
				}
				f, err := os.OpenFile(filepath.Join(job, "resolved.torrent"), os.O_WRONLY|os.O_CREATE|os.O_EXCL, 0600)
				if err != nil {
					return failed("storage")
				}
				_, err = f.Write(output.Bytes())
				closeErr := f.Close()
				if err != nil || closeErr != nil {
					return failed("storage")
				}
				status.Result = "resolved"
				return send()
			default:
			}
			if err := send(); err != nil {
				return err
			}
			select {
			case <-ctx.Done():
				return ctx.Err()
			case req := <-ops:
				if req.JobID != id || req.Op != "status" {
					return errProtocol
				}
			}
		}
	}
	selected := make(map[string]bool, len(plan.Selected))
	for _, s := range plan.Selected {
		selected[s] = true
	}
	var files []*torrent.File
	for _, f := range t.Files() {
		if selected[keyedPath(f.Path())] {
			files = append(files, f)
			f.Download()
		}
	}
	if len(files) == 0 || len(files) != len(selected) {
		return failed("invalid")
	}
	for {
		var space unix.Statfs_t
		if err := unix.Statfs(root, &space); err != nil || uint64(space.Bavail)*uint64(space.Bsize) < 2<<30 {
			return failed("space")
		}
		stats := t.Stats()
		status.Peers = stats.ActivePeers
		status.Uploaded = stats.BytesWrittenData.Int64()
		status.Downloaded = stats.BytesReadUsefulData.Int64()
		status.Completed = 0
		done := true
		for _, f := range files {
			n := f.BytesCompleted()
			status.Completed += n
			if n != f.Length() {
				done = false
			}
		}
		if done {
			for _, f := range files {
				for _, p := range f.State() {
					if !p.Complete {
						done = false
						break
					}
				}
				if !done {
					break
				}
			}
		}
		if done {
			status.Result = "ready"
		} else {
			status.Result = "receiving"
		}
		if err := send(); err != nil {
			return err
		}
		select {
		case <-ctx.Done():
			return ctx.Err()
		case req := <-ops:
			if req.JobID != id || req.Op != "status" {
				return errProtocol
			}
		}
	}
}
