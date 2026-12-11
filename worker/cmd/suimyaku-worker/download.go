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
	"slices"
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
	DownBPS, UpBPS int
	ListenPort     int
	Discovery      bool
	PublicMagnet   bool
}
type jobStatus struct {
	Version                         int    `json:"version"`
	JobID                           string `json:"jobID"`
	Result                          string `json:"result"`
	Completed, Uploaded, Downloaded int64
	Peers                           int
	PeerAddresses                   []string
	TrackerHost                     string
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

// The controller selects the v1 file layout, while the engine uses the v2
// tree when present. Check that both describe the same bytes on disk.
func compatibleLayout(info *metainfo.Info) bool {
	if !info.HasV2() {
		return true
	}
	name := info.NameUtf8
	if name == "" {
		name = info.Name
	}
	if name != info.BestName() {
		return false
	}
	v1 := info.UpvertedV1Files()
	files := make([]metainfo.FileInfo, 0, len(info.Files)+1)
	for file := range v1 {
		if !strings.Contains(file.Attr, "p") {
			files = append(files, file)
		}
	}
	i := 0
	for file := range info.UpvertedFilesIter() {
		if i >= len(files) {
			return false
		}
		v := files[i]
		if file.Length != v.Length || (file.Length != 0 && file.TorrentOffset != v.TorrentOffset) || !slices.Equal(file.BestPath(), v.BestPath()) {
			return false
		}
		i++
	}
	return i == len(files)
}

func limiter(bytesPerSecond int) *rate.Limiter {
	if bytesPerSecond <= 0 {
		return rate.NewLimiter(rate.Inf, 128*1024)
	}
	return rate.NewLimiter(rate.Limit(bytesPerSecond), 128*1024)
}
func downloadSession(ctx context.Context, id, job string, ops <-chan request, conn net.Conn, checkOnly bool) error {
	policy, err := newPolicy()
	if err != nil {
		return err
	}
	return runTransfer(ctx, id, job, ops, conn, checkOnly, policy)
}

func runTransfer(ctx context.Context, id, job string, ops <-chan request, conn net.Conn, checkOnly bool, policy transferNetwork) error {
	for attempt := 0; ; attempt++ {
		err := downloadAttempt(ctx, id, job, ops, conn, attempt, checkOnly, policy)
		if !errors.Is(err, errRotateTracker) {
			return err
		}
		select {
		case <-ctx.Done():
			return ctx.Err()
		case <-time.After(time.Second):
		}
	}
}

func downloadAttempt(ctx context.Context, id, job string, ops <-chan request, conn net.Conn, attempt int, checkOnly bool, policy transferNetwork) error {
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
		if err != nil || !info.HasV1() || info.PieceLength <= 0 || !compatibleLayout(&info) {
			return failed("invalid")
		}
		private = info.Private != nil && *info.Private
		spec.InfoBytes = mi.InfoBytes
		spec.PieceLayers = mi.PieceLayers
		spec.Trackers = safeTrackers(mi.UpvertedAnnounceList())
		if len(spec.Trackers) == 0 {
			spec.Trackers = safeTrackers([][]string{{mi.Announce}})
		}
	}
	if spec.InfoHash.HexString() != plan.Hash {
		return failed("invalid")
	}
	allTrackers := spec.Trackers
	// Before a magnet's privacy flag is known, prefer its designated tracker.
	restricted := !checkOnly && (private || (metadataOnly && !(plan.PublicMagnet && plan.Discovery)))
	var trackerURL string
	var candidates []string
	if restricted && len(spec.Trackers) > 0 {

		for _, tier := range spec.Trackers {
			candidates = append(candidates, tier...)
		}
		if attempt >= len(candidates) {
			return failed("trackerFailed")
		}
		trackerURL = candidates[attempt]
		u, _ := url.Parse(trackerURL)
		status.TrackerHost = u.Hostname()
	}
	if restricted && len(spec.Trackers) == 0 {
		return failed("noTracker")
	}
	cfg := torrent.NewDefaultClientConfig()
	var spaceTick <-chan time.Time
	var stopForSpace func()
	waitStatus := func() error {
		for {
			select {
			case <-spaceTick:
				stopForSpace()
			case <-ctx.Done():
				return ctx.Err()
			case req := <-ops:
				if req.JobID != id || req.Op != "status" {
					return errProtocol
				}
				return nil
			}
		}
	}
	rotate := func() error {
		if attempt+1 >= len(candidates) {
			return failed("trackerFailed")
		}
		status.Result = "retryTracker"
		if err := send(); err != nil {
			return err
		}
		if err := waitStatus(); err != nil {
			return err
		}
		return errRotateTracker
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
	if restricted {
		cfg.DisableTrackers = true
		cfg.DisableTCP = true
		cfg.DisableUTP = true
		cfg.DialForPeerConns = false
		spec.Trackers = nil
	}
	if checkOnly {
		if metadataOnly {
			return failed("invalid")
		}
		cfg.NoDHT = true
		cfg.DisablePEX = true
		cfg.DisableTrackers = true
		cfg.DisableTCP = true
		cfg.DisableUTP = true
		spec.DisallowDataDownload = true
		spec.DisallowDataUpload = true
		spec.IgnoreUnverifiedPieceCompletion = true
	}
	if plan.ListenPort != 0 && (plan.ListenPort < 1024 || plan.ListenPort > 65535) {
		return failed("invalid")
	}
	cfg.ListenPort = plan.ListenPort
	cfg.EstablishedConnsPerTorrent = 64
	cfg.HalfOpenConnsPerTorrent = 16
	cfg.TotalHalfOpenConns = 16
	cfg.MaxPendingIncomingHandshakes = 5
	cfg.Seed = true
	cfg.DownloadRateLimiter = limiter(plan.DownBPS)
	cfg.UploadRateLimiter = limiter(plan.UpBPS)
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
	peers := &privatePeers{policy: policy}
	if restricted {
		cl.AddDialer(peers)
	}
	t, _, err := cl.AddTorrentSpec(&spec)
	if err != nil {
		return failed("invalid")
	}
	var announceDone chan struct{}
	if restricted {
		announceCtx, cancel := context.WithCancel(ctx)
		announceDone = make(chan struct{})
		go func() {
			defer close(announceDone)
			_ = announcePrivate(announceCtx, trackerURL, cl, t, peers, attempt+1 < len(candidates))
		}()
		defer func() { cancel(); <-announceDone }()
	}
	if metadataOnly {
		status.Result = "metadata"
		for {
			select {
			case <-ctx.Done():
				return ctx.Err()
			case <-announceDone:
				return rotate()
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
			if err := waitStatus(); err != nil {
				return err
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
			if !checkOnly {
				f.Download()
			}
		}
	}
	if len(files) == 0 || len(files) != len(selected) {
		return failed("invalid")
	}
	spaceStopped := false
	if !checkOnly {
		ticker := time.NewTicker(time.Second)
		defer ticker.Stop()
		spaceTick = ticker.C
		stopForSpace = func() {
			var space unix.Statfs_t
			if err := unix.Statfs(root, &space); err != nil || uint64(space.Bavail)*uint64(space.Bsize) < 2<<30 {
				spaceStopped = true
				t.DisallowDataDownload()
			}
		}
		stopForSpace()
	}
	var verified chan error
	if checkOnly {
		verified = make(chan error, 1)
		go func() { verified <- t.VerifyDataContext(ctx) }()
	}
	for {
		if spaceStopped {
			return failed("space")
		}
		stats := t.Stats()
		status.Peers = stats.ActivePeers
		status.PeerAddresses = nil
		for _, p := range t.PeerConns() {
			if len(status.PeerAddresses) >= 16 {
				break
			}
			if a, ok := p.RemoteAddr.(interface{ String() string }); ok {
				status.PeerAddresses = append(status.PeerAddresses, a.String())
			}
		}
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
		if checkOnly {
			status.Result = "checking"
			select {
			case err := <-verified:
				if err != nil {
					return failed("storage")
				}
				status.Completed = 0
				for _, f := range files {
					status.Completed += f.BytesCompleted()
				}
				status.Result = "checked"
				return send()
			default:
			}
		} else if !done && stats.PiecesHashing+stats.PiecesQueuedForHash > 0 && status.Downloaded == 0 {
			status.Result = "checking"
		} else if done {
			t.DisallowDataDownload()
			if err := t.CloseWriters(); err != nil {
				return failed("storage")
			}
			status.Result = "ready"
			return send()
		} else {
			status.Result = "receiving"
		}
		// A final tracker error may race the last piece or the next IPC poll.
		// Give verified selected data precedence over a switch to another client.
		select {
		case <-announceDone:
			return rotate()
		default:
		}
		if err := send(); err != nil {
			return err
		}
		if err := waitStatus(); err != nil {
			return err
		}
	}
}
