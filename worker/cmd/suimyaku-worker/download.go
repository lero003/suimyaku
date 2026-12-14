package main

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"io"
	"iter"
	"log/slog"
	"net"
	"net/netip"
	"net/url"
	"os"

	"slices"
	"strings"
	"sync/atomic"
	"time"

	"github.com/anacrolix/torrent"
	"github.com/anacrolix/torrent/metainfo"
	"github.com/anacrolix/torrent/storage"
	infohashV2 "github.com/anacrolix/torrent/types/infohash-v2"
	"golang.org/x/sys/unix"
	"golang.org/x/time/rate"
)

type downloadPlan struct {
	ConnectionLoad string
	Socks5Port     *uint16
	PeerEncryption peerEncryption
	Hash           string
	Magnet         string
	Selected       []string
	DownBPS, UpBPS int
	ListenPort     int
	Discovery      bool
	PublicMagnet   bool
	Resume         bool
}
type jobStatus struct {
	Performance                     *performance `json:"Performance,omitempty"`
	Version                         int          `json:"version"`
	JobID                           string       `json:"jobID"`
	Result                          string       `json:"result"`
	Completed, Uploaded, Downloaded int64
	SampleNS                        int64 `json:"SampleNS,omitempty"`
	Peers                           int
	PeerAddresses                   []string
	TrackerHost                     string
	TrackerState                    string `json:"TrackerState,omitempty"`
	PendingLayers                   int    `json:"pendingLayers,omitempty"`
	TorrentBytes                    int    `json:"torrentBytes,omitempty"`
}

// A layer count only describes an active metadata reply. Do not leak
// the previous poll's value into tracker rotation or terminal failures.
func (s jobStatus) frame() ([]byte, error) {
	if s.Result != "metadata" {
		s.PendingLayers = 0
	}
	return json.Marshal(s)
}

// GotInfo remains closed while hash replies are pending. Do not let that
// permanently ready channel compete with cancellation or tracker rotation.
func metadataReady(ctx context.Context, announceDone, gotInfo <-chan struct{}) (bool, error) {
	if err := ctx.Err(); err != nil {
		return false, err
	}
	select {
	case <-announceDone:
		return false, errRotateTracker
	default:
	}
	select {
	case <-gotInfo:
		return true, nil
	default:
		return false, nil
	}
}

func keyedPath(s string) string { sum := sha256.Sum256([]byte(s)); return hex.EncodeToString(sum[:]) }
func httpTracker(raw string) bool {
	u, err := url.Parse(raw)
	return err == nil && (u.Scheme == "http" || u.Scheme == "https") && u.Hostname() != ""
}

func safeTrackers(tiers [][]string) [][]string {
	var good [][]string
	for _, tier := range tiers {
		var urls []string
		for _, raw := range tier {
			u, e := url.Parse(raw)
			if e == nil && u.Hostname() != "" && len(u.Hostname()) <= 253 && (u.Scheme == "https" || u.Scheme == "http" || u.Scheme == "udp") {
				urls = append(urls, raw)
			}
		}
		if len(urls) > 0 {
			good = append(good, urls)
		}
	}
	return good
}

// The broker and controller use identical file numbers, including padding
// entries in v1/hybrid and implicit alignment gaps (no entry) in v2.
func storageFiles(info *metainfo.Info) iter.Seq[metainfo.FileInfo] {
	if info.HasV1() {
		return info.UpvertedV1Files()
	}
	return info.UpvertedFilesIter()
}

// The controller selects the v1 file layout on hybrid, while the engine uses the v2
// tree when present. Check that both describe the same bytes on disk.
func compatibleLayout(info *metainfo.Info) bool {
	if !info.HasV2() || !info.HasV1() {
		return info.HasV1() || info.HasV2()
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

func bytesRate(n int) rate.Limit {
	if n == 0 {
		return rate.Inf
	}
	return rate.Limit(n)
}

func (b *bandwidth) configure(cfg *torrent.ClientConfig, attempt int, initial bandwidth) {
	if attempt == 0 {
		*b = initial
	}
	cfg.DownloadRateLimiter = rate.NewLimiter(bytesRate(b.Down), 128*1024)
	// Unlimited uploads can queue requests up to the per-peer allocation cap.
	// ReserveN must still accept those requests after a live limit change.
	cfg.UploadRateLimiter = rate.NewLimiter(bytesRate(b.Up), cfg.MaxAllocPeerRequestDataPerConn)
}

// Keep the same limiters for existing peer connections. A tracker rotation
// creates a new client, so also retain the most recent rates across attempts.
func (b *bandwidth) update(cfg *torrent.ClientConfig, next bandwidth) {
	if next == *b {
		return
	}
	*b = next
	cfg.DownloadRateLimiter.SetLimit(bytesRate(b.Down))
	cfg.UploadRateLimiter.SetLimit(bytesRate(b.Up))
}

func downloadSession(ctx context.Context, id, job string, ops <-chan request, conn net.Conn, checkOnly bool, input transferInput) error {
	policy, err := newPolicy()
	if err != nil {
		return err
	}
	return runTransfer(ctx, id, job, ops, conn, checkOnly, policy, input)
}

func runTransfer(ctx context.Context, id, job string, ops <-chan request, conn net.Conn, checkOnly bool, policy transferNetwork, input transferInput) error {
	var latest bandwidth
	for attempt := 0; ; attempt++ {
		err := downloadAttempt(ctx, id, job, ops, conn, attempt, checkOnly, policy, input, &latest)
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

// PeerConns iterates a map. Sort before applying the display limit so both
// membership and order stay stable when there are more than sixteen peers.
func displayPeers(addresses []string) []string {
	slices.Sort(addresses)
	return addresses[:min(16, len(addresses))]
}

func downloadAttempt(ctx context.Context, id, job string, ops <-chan request, conn net.Conn, attempt int, checkOnly bool, policy transferNetwork, input transferInput, latest *bandwidth) error {
	var peers *privatePeers
	status := jobStatus{Version: 1, JobID: id, Result: "receiving"}
	send := func() error {
		status.TrackerState = ""
		if peers != nil {
			switch peers.tracking.Load() {
			case trackerWaiting:
				status.TrackerState = "waiting"
			case trackerRetrying:
				status.TrackerState = "retrying"
			}
		}
		conn.SetWriteDeadline(time.Now().Add(5 * time.Second))
		line, err := status.frame()
		if err != nil || len(line) >= maxFrame {
			return errProtocol
		}
		_, err = conn.Write(append(line, '\n'))
		return err
	}
	failed := func(reason string) error { status.Result = reason; return send() }
	var plan downloadPlan
	if json.Unmarshal(input.plan, &plan) != nil || plan.Socks5Port == nil || (plan.Magnet == "") != (len(input.torrent) > 0) || len(plan.Selected) > 50_000 || (len(plan.Hash) != 40 && len(plan.Hash) != 64) || len(plan.Magnet) > 16384 {
		return failed("invalid")
	}
	if port := *plan.Socks5Port; port != 0 && !checkOnly {
		endpoint := netip.AddrPortFrom(netip.MustParseAddr("127.0.0.1"), port)
		proxy, err := newSocksNetwork(policy, endpoint, defaultDoHResolvers()...)
		if err != nil {
			return failed("proxyFailed")
		}
		policy = proxy
	}
	observed := &observedNetwork{transferNetwork: policy}
	policy = observed
	limits := bandwidth{plan.DownBPS, plan.UpBPS}
	if !limits.valid() {
		return failed("invalid")
	}
	var spec torrent.TorrentSpec
	private, dual := false, false
	pure := len(plan.Hash) == 64
	metadataOnly := plan.Magnet != ""
	if input.seed && (metadataOnly || checkOnly || plan.Resume || input.broker == nil || plan.DownBPS != 0) {
		return failed("invalid")
	}
	if metadataOnly {
		m, err := torrent.TorrentSpecFromMagnetUri(plan.Magnet)
		if err != nil {
			return failed("invalid")
		}
		if pure {
			// The plan selects one lookup swarm. A later btih pin must
			// not change that route. Swift verifies both full topics before
			// accepting the returned metadata in resolveMagnet.
			if !m.InfoHashV2.Ok {
				return failed("invalid")
			}
			spec.InfoHashV2 = m.InfoHashV2
		} else {
			if m.InfoHash.IsZero() {
				return failed("invalid")
			}
			spec.InfoHash = m.InfoHash
		}
		spec.Trackers = safeTrackers(m.Trackers)
		spec.DeferStorageOpen = true
	} else {
		mi, err := metainfo.Load(bytes.NewReader(input.torrent))
		if err != nil {
			return failed("invalid")
		}
		info, err := mi.UnmarshalInfo()
		if err != nil || info.HasV1() == pure || info.PieceLength <= 0 || !compatibleLayout(&info) {
			return failed("invalid")
		}
		if pure {
			spec.InfoHashV2.Set(infohashV2.HashBytes(mi.InfoBytes))
		} else {
			spec.InfoHash = mi.HashInfoBytes()
		}
		if info.HasV2() {
			// BEP 9 may supply only the info dictionary. Never mix swarms
			// until every required layer can be authenticated by the engine.
			dual = !pure
			for file := range info.UpvertedFilesIter() {
				if file.Length > info.PieceLength {
					if _, ok := mi.PieceLayers[string(file.PiecesRoot.Value[:])]; !ok {
						if pure || len(mi.PieceLayers) != 0 {
							return failed("invalid")
						}
						dual = false
					}
				}
			}
		}
		if input.seed {
			remaining := make(map[string]bool)
			for f := range storageFiles(&info) {
				if !strings.Contains(f.Attr, "p") {
					remaining[keyedPath(strings.Join(f.PathComponents(&info), "/"))] = true
				}
			}
			if len(remaining) == 0 || len(remaining) != len(plan.Selected) {
				return failed("invalid")
			}
			for _, name := range plan.Selected {
				delete(remaining, name)
			}
			if len(remaining) != 0 {
				return failed("invalid")
			}
			spec.DisallowDataDownload = true
			spec.DisableInitialPieceCheck = true
		}
		private = info.Private != nil && *info.Private
		spec.InfoBytes = mi.InfoBytes
		spec.PieceLayers = mi.PieceLayers
		spec.Trackers = safeTrackers(mi.UpvertedAnnounceList())
		if len(spec.Trackers) == 0 {
			spec.Trackers = safeTrackers([][]string{{mi.Announce}})
		}
	}
	// Truncation is exclusively a wire concern. Pin all 256 bits for both
	// metadata resolution and every later download, rehash or seed.
	if (pure && spec.InfoHashV2.Value.HexString() != plan.Hash) || (!pure && spec.InfoHash.HexString() != plan.Hash) {
		return failed("invalid")
	}
	if input.seed && len(spec.Trackers) == 0 && !plan.Discovery {
		return failed("noTracker")
	}
	allTrackers := spec.Trackers
	// Before a magnet's privacy flag is known, prefer its designated tracker.
	restricted := !checkOnly && (policy.proxyOnly() || private || (metadataOnly && !(plan.PublicMagnet && plan.Discovery)))
	var trackerURL string
	var candidates []string
	if restricted {
		for _, tier := range spec.Trackers {
			for _, raw := range tier {
				if !policy.proxyOnly() || httpTracker(raw) {
					candidates = append(candidates, raw)
				}
			}
		}
		if len(candidates) == 0 {
			return failed("noTracker")
		}
		if attempt >= len(candidates) {
			return failed("trackerFailed")
		}
		trackerURL = candidates[attempt]
		u, _ := url.Parse(trackerURL)
		status.TrackerHost = u.Hostname()
	}
	cfg := torrent.NewDefaultClientConfig()
	var mismatch, uploadFailed atomic.Bool
	if !metadataOnly && !checkOnly && !input.seed {
		cfg.SuimyakuUploadFailed = func() { uploadFailed.Store(true) }
	}
	cfg.SuimyakuV1Only = !dual && !pure
	if dual {
		cfg.SuimyakuHybridMismatch = func() { mismatch.Store(true) }
	}
	if !plan.PeerEncryption.configure(cfg) {
		return failed("invalid")
	}
	var spaceTick <-chan time.Time
	var stopForSpace func()
	var t *torrent.Torrent
	var idle idleRefresh
	if !metadataOnly && !input.seed && !checkOnly && plan.ConnectionLoad != "low" {
		idle.enable(cfg)
	}
	// Timestamp the counter snapshot before collecting peer details,
	// file progress or running recovery. The origin resets on rotation.
	origin := time.Now()
	includePeers := false
	var peerSession uint64
	waitStatus := func() error {
		for {
			select {
			case <-spaceTick:
				stopForSpace()
			case <-idle.wake:
				idle.schedule()
			case <-idle.due:
				idle.run(t)
			case <-ctx.Done():
				return ctx.Err()
			case req := <-ops:
				if req.JobID != id || req.Op != "status" || (req.IncludePeers && checkOnly) {
					return errProtocol
				}
				includePeers = req.IncludePeers
				peerSession = req.PeerSession
				if req.Limits != nil {
					if checkOnly || !req.Limits.valid() || (input.seed && req.Limits.Down != 0) {
						return errProtocol
					}
					latest.update(cfg, *req.Limits)
					if latest.Down != 0 {
						idle.reset()
					}
				}
				return nil
			}
		}
	}
	rotate := func() error {
		if uploadFailed.Load() {
			return failed("stagingChanged")
		}
		if attempt+1 >= len(candidates) {
			return failed("trackerFailed")
		}
		status.Result = "retryTracker"
		idle = idleRefresh{} // Stop servicing the old client's notifications.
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
	cfg.AcceptPeerConnections = !restricted && !checkOnly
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
		cfg.DialForPeerConns = false
		spec.DisallowDataDownload = true
		spec.DisallowDataUpload = true
	}
	// On resume, explicitly verify selected pieces
	// before setting download priorities, including adjacent file bytes.
	if checkOnly || (plan.Resume && !metadataOnly) {
		spec.IgnoreUnverifiedPieceCompletion = true
		spec.DisableInitialPieceCheck = true
	}
	if plan.ListenPort != 0 && (plan.ListenPort < 1024 || plan.ListenPort > 65535) {
		return failed("invalid")
	}
	cfg.ListenPort = plan.ListenPort
	if probeBuild && !restricted && (input.seed || policy.allowed(netip.MustParseAddr("127.0.0.1"))) {
		// Public-mode tests must bind only to loopback, with no public discovery.
		cfg.SetListenAddr("127.0.0.1:0")
		cfg.DisableIPv6, cfg.DisableUTP = true, true
		cfg.NoDHT, cfg.DisablePEX = true, true
	}
	if !configureLoad(cfg, plan.ConnectionLoad, restricted || checkOnly) {
		return failed("invalid")
	}
	cfg.Seed = true
	latest.configure(cfg, attempt, limits)
	cfg.Slogger = slog.New(slog.NewTextHandler(io.Discard, nil))
	root, store, err := transferStorage(job, input.broker, metadataOnly, checkOnly)
	if err != nil {
		return failed("storage")
	}
	defer store.Close()
	fd, _ := store.(*fdStore)
	if fd != nil && !input.seed && !checkOnly && !metadataOnly {
		// A tracker retry can see pieces written by the previous client.
		fd.fresh = attempt == 0 && !plan.Resume
		if plan.ConnectionLoad != "low" {
			fd.limit = 64
		}
		if plan.ConnectionLoad == "high" {
			fd.hashBuffers = make(chan []byte, 2)
		}
	}
	if input.seed {
		s, ok := store.(*fdStore)
		if !ok {
			return failed("storage")
		}
		s.readOnly, s.seed = true, true
	}
	cfg.DefaultStorage = store
	cl, err := torrent.NewClient(cfg)
	if err != nil {
		return failed("network")
	}
	defer cl.Close()
	peers = &privatePeers{policy: policy}
	if restricted {
		if len(cl.ListenAddrs()) != 0 {
			return failed("network")
		}
		cl.AddDialer(peers)
	}
	t, _, err = cl.AddTorrentSpec(&spec)
	if err != nil {
		return failed("invalid")
	}
	if input.seed && !t.Complete().Bool() {
		return failed("storage")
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
	var diag *diagnostics
	updatePeers := func(stats torrent.TorrentStats) {
		status.SampleNS = time.Since(origin).Nanoseconds()
		status.Peers = stats.ActivePeers
		status.PeerAddresses = nil
		status.Performance = nil
		if !includePeers {
			if diag != nil {
				observed.active.Store(nil)
				if fd != nil {
					fd.diagnostics.Store(nil)
				}
				diag = nil
			}
			return
		}
		if diag == nil || diag.session != peerSession {
			diag = &diagnostics{session: peerSession, failedAtStart: unsuccessfulDials()}
			observed.active.Store(diag)
			if fd != nil {
				fd.diagnostics.Store(&diag.io)
			}
		}
		conns := t.PeerConns()
		status.Performance = diag.snapshot(stats, conns, *latest)
		addresses := make([]string, 0, len(conns))
		for _, p := range conns {
			if a, ok := p.RemoteAddr.(interface{ String() string }); ok {
				addresses = append(addresses, a.String())
			}
		}
		status.PeerAddresses = displayPeers(addresses)
	}
	if metadataOnly {
		status.Result = "metadata"
		var pendingLayers func() int
		for {
			updatePeers(t.Stats())
			ready, err := metadataReady(ctx, announceDone, t.GotInfo())
			if err == errRotateTracker {
				return rotate()
			}
			if err != nil {
				return err
			}
			// BEP 9 supplies only info. Keep the existing metadata timeout
			// and network policy until BEP 52 hash replies authenticate all layers.
			if ready && pure {
				if pendingLayers == nil {
					if !t.Info().HasV2() {
						return failed("invalid")
					}
					pendingLayers = t.SuimyakuPendingLayers()
				}
				status.PendingLayers = pendingLayers()
			}
			if ready && status.PendingLayers == 0 {
				var output bytes.Buffer
				mi := t.Metainfo()
				mi.AnnounceList = allTrackers
				if err := mi.Write(&output); err != nil || output.Len() > maxTorrent {
					return failed("invalid")
				}
				status.Result = "resolved"
				status.TorrentBytes = output.Len()
				if err := send(); err != nil {
					return err
				}
				conn.SetWriteDeadline(time.Now().Add(30 * time.Second))
				_, err = output.WriteTo(conn)
				return err
			}
			if err := send(); err != nil {
				return err
			}
			if err := waitStatus(); err != nil {
				return err
			}
		}
	}
	if input.seed {
		status.Result = "seeding"
		for {
			select {
			case <-ctx.Done():
				return ctx.Err()
			case <-announceDone:
				return rotate()
			default:
			}
			if store.(*fdStore).seedFailed.Load() || !t.Complete().Bool() {
				return failed("seedChanged")
			}
			stats := t.Stats()
			updatePeers(stats)
			status.Uploaded = stats.BytesWrittenData.Int64()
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
		}
	}
	if len(files) == 0 || len(files) != len(selected) {
		return failed("invalid")
	}
	spaceStopped := false
	var writeFailed atomic.Bool
	if !checkOnly {
		// The library's default handler silently disables downloading. Surface
		// that condition on the next status poll without logging file paths.
		t.SetOnWriteChunkError(func(error) {
			if !writeFailed.Swap(true) {
				t.DisallowDataDownload()
			}
		})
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
	// Files are in torrent order. Never verify a shared piece twice.
	var spans []pieceSpan
	for _, f := range files {
		if f.Length() == 0 {
			continue
		}
		begin, end := f.BeginPieceIndex(), f.EndPieceIndex()
		n := len(spans)
		if n == 0 || begin > spans[n-1].end {
			spans = append(spans, pieceSpan{begin, end})
		} else {
			spans[n-1].end = max(spans[n-1].end, end)
		}
	}
	startDownload := func() {
		for _, r := range spans {
			t.DownloadPieces(r.begin, r.end)
		}
	}
	var recovery requestRecovery
	source := recoverySource{t, fd}
	// Even if every completed or advertised piece belongs to our selection,
	// can the remaining unavailable pieces fill the entire request window?
	var earlyMax int
	if cfg.MaxUnverifiedBytes > 0 {
		for _, span := range spans {
			earlyMax += span.end - span.begin
		}
		earlyMax -= int(1 + (cfg.MaxUnverifiedBytes-1)/t.Info().PieceLength)
	}
	var verified chan error
	if checkOnly || plan.Resume {
		verified = make(chan error, 1)
		go func(done chan<- error) {
			for _, r := range spans {
				for i := r.begin; i < r.end; i++ {
					if err := t.Piece(i).VerifyDataContext(ctx); err != nil {
						done <- err
						return
					}
				}
			}
			done <- nil
		}(verified)
	} else if !spaceStopped {
		startDownload()
	}
	for {
		if uploadFailed.Load() {
			return failed("stagingChanged")
		}
		if spaceStopped {
			return failed("space")
		}
		if writeFailed.Load() {
			return failed("writeFailed")
		}
		stats := t.Stats()
		updatePeers(stats)
		status.Uploaded = stats.BytesWrittenData.Int64()
		status.Downloaded = stats.BytesReadUsefulData.Int64()
		if mismatch.Load() {
			return failed("hybridMismatch")
		}
		status.Completed = 0
		var incomplete *torrent.File
		done := true
		for _, f := range files {
			n := f.BytesCompleted()
			status.Completed += n
			if n != f.Length() {
				if incomplete == nil {
					incomplete = f
				}
				done = false
			}
		}
		if done && !checkOnly {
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
		if verified != nil {
			status.Result = "checking"
			select {
			case err := <-verified:
				if err != nil {
					return failed("storage")
				}
				if mismatch.Load() {
					return failed("hybridMismatch")
				}
				verified = nil
				if !checkOnly {
					startDownload()
					continue // resample after all marks are committed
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
			if uploadFailed.Load() {
				return failed("stagingChanged")
			}
			status.Result = "ready"
			return send()
		} else {
			status.Result = "receiving"
			if status.Performance != nil {
				status.Performance.Window = windowSnapshot(t)
			}
			first := -1
			if incomplete != nil && stats.ActivePeers > 0 && stats.PiecesHashing == 0 && stats.PiecesQueuedForHash == 0 {
				first = incomplete.BeginPieceIndex()
			}
			recovery.earlyMax = earlyMax - stats.PiecesComplete
			now := time.Now()
			idle.poll(t, &stats, latest.Down, first >= 0 && recovery.earlyMax > 0)
			recovery.poll(now, status.Downloaded, latest.Down, first, spans, source, t.SuimyakuAvailable)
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

// The path-based fixture is compiled only into the loopback test binary.
func transferStorage(job string, broker *net.UnixConn, metadata, readOnly bool) (string, storage.ClientImplCloser, error) {
	if broker == nil {
		return fixtureStorage(job)
	}
	home, err := os.UserHomeDir()
	if err != nil {
		return "", nil, err
	}
	return home, &fdStore{socket: broker, job: 1, limit: 32, closed: make(chan struct{}), borrowed: true, metadataOnly: metadata, readOnly: readOnly}, nil
}

func (s *fdStore) Close() error { s.close(); return nil }
