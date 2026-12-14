# SPDX-License-Identifier: MPL-2.0
"""Build, test or export source using the same patched copy of the torrent engine."""
import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import zipfile

ROOT = Path(__file__).resolve().parents[1]
MODULE = "github.com/anacrolix/torrent"
VERSION = "v1.66.0"


def patch(path, digest, before, after, *more):
    original = path.read_bytes()
    error = f"Review the Suimyaku window patch for {path.name}"
    if hashlib.sha256(original).hexdigest() != digest:
        raise SystemExit(error)
    text = original.decode()
    for old, new in ((before, after), *more):
        if text.count(old) != 1:
            raise SystemExit(error)
        text = text.replace(old, new)
    path.write_text(text)


def export_source(engine, destination):
    # Ship only the patched module, never the worker or the local build tree.
    with zipfile.ZipFile(destination, "w") as archive:
        for path in sorted(engine.rglob("*")):
            relative = path.relative_to(engine)
            if path.is_file() and relative.parts[0] != ".github":
                entry = zipfile.ZipInfo(f"torrent-{VERSION}/{relative.as_posix()}")
                archive.writestr(entry, path.read_bytes(), compress_type=zipfile.ZIP_DEFLATED)


def main():
    go, command, *args = sys.argv[1:]
    if command not in ("build", "test", "vet", "source"):
        raise SystemExit("Expected build, test, vet or source")
    if command == "source" and len(args) != 1:
        raise SystemExit("Expected source OUTPUT.zip")
    if "/" in go:
        go = str(Path(go).resolve())
    os.environ["GOWORK"] = "off"
    source = ROOT / "worker"
    info = json.loads(subprocess.check_output(
        [go, "list", "-mod=readonly", "-m", "-json", MODULE], cwd=source))
    if info.get("Version") != VERSION or "Replace" in info:
        raise SystemExit("Review the Suimyaku window patch before changing the torrent engine")
    # Use Go's module checksum validation. Never edit the shared module cache.
    mod = json.loads(subprocess.check_output(
        [go, "mod", "download", "-json", MODULE], cwd=source))
    if mod["Sum"] != "h1:36toDBd2Dupz41lGHz639QWWdLudF4PVUHu+CUmSenc=":
        raise SystemExit("Unexpected torrent module checksum")
    subprocess.run([go, "mod", "verify"], cwd=source, check=True, stdout=subprocess.DEVNULL)
    (ROOT / ".build").mkdir(exist_ok=True)
    with tempfile.TemporaryDirectory(prefix="worker-", dir=ROOT / ".build") as tmp:
        work = Path(tmp)
        with zipfile.ZipFile(mod["Zip"]) as archive:
            archive.extractall(work)
        engine = work / "torrent"
        (work / f"{MODULE}@{VERSION}").rename(engine)
        # Reject oversized Magnet metadata before setInfo allocates piece
        # state. Keep upstream's relative tree limit as well as our absolute
        # limits. Count each expanded file path, even for shared roots.
        patch(engine / "misc.go", "40d8364b3db144955fa69db8edc41135e1f68aee97d156d3eb2855c56397e182",
              "const maxPieceLength = 1 << 30", "const maxPieceLength = 64 << 20",
              ("var v1Total int64", """if len(info.Files) > 50_000 {
		return errors.New("too many v1 files")
	}
	var v1Total int64"""),
              ("var numPieces, nodesCost, filePathsCost int64", """var fileCount, expandedBytes int
		var numPieces, nodesCost, filePathsCost int64"""),
              ("filePathsCost += fileTreePathComponentCost + int64(len(name))\n\t\t\t}",
               """filePathsCost += fileTreePathComponentCost + int64(len(name))
				expandedBytes += len(name) + 1
			}
			fileCount++
			if fileCount > 50_000 || expandedBytes > 32<<20 {
				err = errors.New("v2 file count or expanded paths exceed controller limit")
				return
			}"""),
              ("if numPieces > maxInfoPieces {", """if !info.HasV1() && numPieces > 1<<20 {
				err = fmt.Errorf("v2 piece count exceeds controller limit")
				return
			}
			if numPieces > maxInfoPieces {"""))
        patch(engine / "config.go", "9e3d4809ff869304e610f3781e969366977899d93adda8a31669e9d476616148",
              "MaxUnverifiedBytes int64",
              "MaxUnverifiedBytes int64\n\tSuimyakuPipeline bool\n\tSuimyakuIdle chan<- struct{}\n\tSuimyakuV1Only bool\n\tSuimyakuHybridMismatch func()\n\tSuimyakuUploadFailed func()")
        # Retain the swarm of origin through the existing dial path, including
        # MSE retries. Merge alternate routes only for actual tracker/DHT sightings.
        patch(engine / "peer-info.go", "cdc255a5e713c27e090812ac089cca8ca38b67e242ce1390e596f93396e9f0f4",
              "type PeerInfo struct {", "type PeerInfo struct {\n\tsuimyakuV2, suimyakuDiscovered, suimyakuAlternate, suimyakuRetry bool")
        patch(engine / "client-tracker-announcer.go", "a180b04f51423eac0772ac4a34cbc2a98b8effaa741e0219cc664e55d6c42e05",
              "res.t.addPeers(peerInfos(nil).AppendFromTracker(res.resp.Peers))",
              """peers := peerInfos(nil).AppendFromTracker(res.resp.Peers)
	res.t.suimyakuMarkRoute(peers, res.t.isTruncatedV2Infohash(res.key.ShortInfohash))
	res.t.addPeers(peers)""")
        patch(engine / "client.go", "c731c3f8d1f754a1ccab72e8882961c5b272da94b2d54f516923cded87aeff91",
              "type newConnectionOpts struct {", "type newConnectionOpts struct {\n\tsuimyakuV2 bool",
              ("addr PeerRemoteAddr,\n\tdr DialResult,", "peer PeerInfo,\n\tdr DialResult,"),
              ("nc := dr.Conn\n\taddrIpPort", "nc := dr.Conn\n\taddr := peer.Addr\n\taddrIpPort"),
              ("outgoing:   true,\n\t\t\tremoteAddr: addr,", "outgoing:   true,\n\t\t\tsuimyakuV2: peer.suimyakuV2,\n\t\t\tremoteAddr: addr,"),
              ("addr,\n\t\tfirstDialResult,", "opts.peerInfo,\n\t\tfirstDialResult,"),
              ("addr,\n\t\tsecondDialResult,", "opts.peerInfo,\n\t\tsecondDialResult,"),
              ("cl.initiateHandshakes(ctx, c, t)", "cl.initiateHandshakes(ctx, c, t, newConnOpts.suimyakuV2)"),
              ("initiateHandshakes(ctx context.Context, c *PeerConn, t *Torrent)",
               "initiateHandshakes(ctx context.Context, c *PeerConn, t *Torrent, useV2 bool)"),
              ("cl.noLongerHalfOpen(opts.t, opts.peerInfo.Addr.String(), attemptKey)", """cl.noLongerHalfOpen(opts.t, opts.peerInfo.Addr.String(), attemptKey)
	if err != nil && c != nil && attemptKey.suimyakuAlternate {
		opts.t.suimyakuRetryPeer(*attemptKey)
	}"""),
              ("ih := t.outgoingHandshakeInfohash()", """ih := t.outgoingHandshakeInfohash()
	if useV2 && ih.v2Short.Ok {
		ih.sent = ih.v2Short.Value
	}"""))
        patch(engine / "torrent.go", "ea6aeddee3aea25f1130b57ccdb60f158e78f4e0504f4ab1bf8848ed550fa80d",
              "t.onPieceCompleted(piece)", "t.onPieceCompleted(piece)\n\t\tt.suimyakuNotifyIdle()",
              ("storageLock sync.RWMutex", "storageLock sync.RWMutex\n\tsuimyakuUpload suimyakuUpload"),
              ("if replaced, ok := t.peers.AddReturningReplacedPeer(p); ok {", """if t.suimyakuMergeDial(p) {
		return false
	}
	if replaced, ok := t.peers.AddReturningReplacedPeer(p); ok {
		if p.suimyakuMergeQueued(replaced) {
			t.peers.AddReturningReplacedPeer(p)
		}"""),
              ("consumeDhtAnnouncePeers(pvs <-chan dht.PeersValues)", "consumeDhtAnnouncePeers(pvs <-chan dht.PeersValues, ih [20]byte)"),
              ("cl.lock()\n\t\t\tt.addPeers(peerInfos)", """cl.lock()
			t.suimyakuMarkRoute(peerInfos, t.isTruncatedV2Infohash(ih))
			t.addPeers(peerInfos)"""),
              ("t.dhtAnnounceConsumer(ctx, ann)", "t.dhtAnnounceConsumer(ctx, ann, ih)"),
              ("ps DhtAnnounce,\n", "ps DhtAnnounce, ih [20]byte,\n"),
              ("t.consumeDhtAnnouncePeers(ps.Peers())", "t.consumeDhtAnnouncePeers(ps.Peers(), ih)"),
              ("if info.HasV2() {\n\t\t\t\tt.infoHashV2.Set(v2Hash)",
               "if info.HasV2() && !cl.config.SuimyakuV1Only {\n\t\t\t\tt.infoHashV2.Set(v2Hash)"),
              ("hashPieceWithSpecificHash(piece pieceIndex, hw *hashWriter)",
               "hashPieceWithSpecificHash(piece pieceIndex, hw io.Writer)"),
              ("// Does the backend want to do its own hashing?", """if t.cl.config.SuimyakuHybridMismatch != nil && t.info.HasV2() {
			return t.suimyakuHashHybrid(p)
		}
		// Does the backend want to do its own hashing?"""))
        shutil.copyfile(ROOT / "scripts/torrent-hybrid.go", engine / "suimyaku_hybrid.go")
        shutil.copyfile(ROOT / "scripts/torrent-upload.go", engine / "suimyaku_upload.go")
        patch(engine / "peerconn.go", "9755ce4e6889097f7ccf0c9b419e36207b095180f3ad76e16ccb1b07a73a0841",
              'if c.isLowOnRequests() {\n\t\t\t\tc.onNeedUpdateRequests("Peer.receiveChunk deleted request")',
              'if c.isLowOnRequests() || (requested && c.suimyakuRefill()) {\n\t\t\t\tc.onNeedUpdateRequests("Peer.receiveChunk deleted request")',
              ("n, err := c.t.readAt(b, p.Offset()+int64(r.Begin))", """var n int
	if c.t.cl.config.SuimyakuUploadFailed != nil {
		n, err = c.t.suimyakuReadUpload(b, int(r.Index), r.Begin.Int())
	} else {
		n, err = c.t.readAt(b, p.Offset()+int64(r.Begin))
	}"""))
        # Only extend the candidate scan. Keep storage, hash and actual block
        # accounting intact, and bound extra work under the client lock.
        scan = "for item := range pro.tree.Scan {"
        request = "if t.PieceRequest(item.Key.Index) {"
        patch(engine / "internal/request-strategy/order.go",
              "58d13b5d9708191c24b9eedbe3185542359e422e90d4466602eee699ac16adc6",
              scan, "live, _ := input.(interface{ SuimyakuUnavailable(int) (int64, bool) })\n\tskipsLeft := 256\n\t" + scan,
              (request, request + """
			if live != nil && skipsLeft > 0 {
				if retained, absent := live.SuimyakuUnavailable(item.Key.Index); absent {
					skipsLeft--
					allTorrentsUnverifiedBytes += min(retained, pieceLength)
					if maxUnverifiedBytes != 0 && allTorrentsUnverifiedBytes >= maxUnverifiedBytes {
						break
					}
					continue
				}
			}"""))
        patch(engine / "requesting.go", "37411dbbf2bbbd257b50363dd789def3d524c605d2209d32ccb95a67109fcf03",
              "existing := t.requestingPeer(req)",
              """existing := t.requestingPeer(req)
        if existing == nil {
            free := t.suimyakuFreeBlocks()
            if free <= 0 {
                break
            }
            if !t.suimyakuFits(req, free) {
                continue
            }
        }""")
        patch(engine / "peer.go", "bf5689fb2e00d1388af279c7d0ba83363d7e3dd92b0ec06c832c1bef1e7403a5",
              "if t.haveChunk(ppReq) {",
              "if t.haveChunk(ppReq) || (t.suimyakuFreeBlocks() <= 0 && t.requestingPeer(req) == nil) {")
        shutil.copyfile(ROOT / "scripts/torrent-window.go", engine / "suimyaku_window.go")
        if command == "source":
            export_source(engine, args[0])
            return
        if command in ("test", "vet"):
            # Test-only access to internal validation and queue decisions.
            shutil.copyfile(ROOT / "scripts/torrent-probe.go", engine / "suimyaku_probe.go")
        worker = shutil.copytree(source, work / "worker")
        with (worker / "go.mod").open("a") as f:
            f.write(f"\nreplace {MODULE} {VERSION} => ../torrent\n")
        raise SystemExit(subprocess.run([go, command, "-mod=readonly", *args], cwd=worker).returncode)


if __name__ == "__main__":
    main()
