"""Build an isolated, loopback-only benchmark app from a baseline or the working tree."""
import argparse
import os
from pathlib import Path
import shutil
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[2]
# 10b7ffb predates idle notifications. 4d6063b predates the availability scan.
IDLE_BUILDS = ("v0.9.4", "10b7ffb", "4d6063b", "v0.9.5", "v0.9.6", "current")
LOAD_BUILDS = ("v0.9.1", "v0.9.2", "v0.9.3", *IDLE_BUILDS)
BUILDS = ("v0.6.0", "v0.8.0", "v0.9.0", *LOAD_BUILDS, "seed")


def replace(path, old, new):
    text = path.read_text()
    if old not in text:
        raise RuntimeError(f"benchmark hook missing in {path.name}")
    path.write_text(text.replace(old, new, 1))


def single_peer_engine(work, engine):
    # Both arms use the same worker, including its fallback on stalled scans.
    # Restrict the adapter to the unchoked, single-source partial fixture.
    replace(work / "app/Sources/SuimyakuApp.swift", "guard Bundle.main.bundleIdentifier",
            'guard ["--all", "--wide"].contains(mode), Bundle.main.bundleIdentifier')
    go = work / "worker/cmd/suimyaku-worker"
    perf = go / "performance.go"
    replace(perf, "t.SuimyakuWindow()", "0, 0, 0, 0, 0")
    for line in ("cfg.SuimyakuPipeline = true", "cfg.SuimyakuIdle = r.signal", "t.SuimyakuRefreshIdle()"):
        replace(perf, line, "")
    for _ in range(3):
        replace(perf, "torrent.SuimyakuSources", "trialSources")
    replace(go / "download.go", "t.SuimyakuAvailable", "trialAvailable(t)")
    shutil.copy(Path(__file__).with_name("SinglePeer.go"), go / "single_peer.go")
    # This benchmark uses a v1-only fixture. The unmodified engine has no
    # hybrid verification callbacks. Keep the same restriction on both arms.
    replace(go / "download.go", "cfg.SuimyakuV1Only = !dual && !pure",
            'if pure || metadataOnly { return failed("invalid") }')
    replace(go / "download.go", "pendingLayers = t.SuimyakuPendingLayers()",
            'return failed("invalid")')
    replace(go / "download.go", "cfg.SuimyakuHybridMismatch = func() { mismatch.Store(true) }",
            'return failed("invalid")')
    # The upstream client lacks the Staging verification hook. Both arms of
    # this receive-only loopback comparison must decline upload requests.
    replace(go / "download.go", "cfg.SuimyakuUploadFailed = func() { uploadFailed.Store(true) }",
            "spec.DisallowDataUpload = true")
    if engine == "upstream":
        # Keep module version, checksum verification, build flags, source
        # archive and temporary replace identical. Omit only the engine edits.
        script = work / "scripts/worker-go.py"
        text = script.read_text()
        start = text.index('        patch(engine / "misc.go"')
        end = text.index('        if command == "source":', start)
        script.write_text(text[:start] + text[end:])
        notices = work / "scripts/release-notices.py"
        text = notices.read_text()
        start = text.index('        output.write("Suimyaku modifies')
        end = text.index('        for (name, source, root)', start)
        notices.write_text(text[:start] + text[end:])


def build(which, limits=False, io=False, engine=None, inspector=False, interop=False):
    if engine and (which != "current" or not limits):
        raise SystemExit("--engine requires current --limits")
    if which not in BUILDS:
        raise SystemExit("Expected one of " + ", ".join(BUILDS))
    (ROOT / ".build").mkdir(exist_ok=True)
    work = Path(tempfile.mkdtemp(prefix=f"trial-{which}-", dir=ROOT / ".build"))
    if which in ("current", "seed"):
        for name in ("app", "assets", "scripts", "worker"):
            shutil.copytree(ROOT / name, work / name)
        shutil.copy(ROOT / "Makefile", work)
        shutil.copy(ROOT / "LICENSE", work)
    else:
        subprocess.run(["git", "archive", "--format=tar", "-o", work / "src.tar", which,
                        "app", "assets", "scripts", "worker", "Makefile"], cwd=ROOT, check=True)
        subprocess.run(["tar", "-xf", "src.tar"], cwd=work, check=True)
        (work / "src.tar").unlink()
    src = work / "app/Sources"
    if interop:
        if which != "current":
            raise SystemExit("Interop trial requires current")
        shutil.copy(Path(__file__).with_name("Interop.swift"), src / "SuimyakuApp.swift")
    elif limits:
        if which not in LOAD_BUILDS:
            raise SystemExit("Limits trial requires one of " + ", ".join(LOAD_BUILDS))
        shutil.copy(Path(__file__).with_name("LimitsTrial.swift"), src / "SuimyakuApp.swift")
        if engine:
            single_peer_engine(work, engine)
        queue = src / "TransferQueue.swift"
        confirm = next(line for line in queue.read_text().splitlines()
                       if line.startswith("    let applied = reservations.confirm(job.id)"))
        replace(queue, confirm, "    try await LimitsTrial.delayReduction(job.id)\n" + confirm +
                "\n    if let applied { LimitsTrial.record(job.id, status, applied) }")
    elif which == "seed":
        shutil.copy(Path(__file__).with_name("SeedTrial.swift"), src / "SuimyakuApp.swift")
    else:
        shutil.copy(Path(__file__).with_name("Trial.swift"), src)
        hook = "    queue.load()" if which == "current" else "    dockProgress.start(observing: queue)"
        replace(src / "SuimyakuApp.swift", hook, hook + """
    Task {
      await runTrial(queue, commands)
      NSApp.terminate(nil)
    }""")
        replace(src / "TransferQueue.swift", '    if status.result == "ready" {',
                '    if status.result == "ready" {\n      markTrial("ready")')
        replace(src / "TransferQueue.swift", '      try VerifiedExport.run(',
                '      markTrial("export-\\(job.id)")\n      defer { markTrial("published-\\(job.id)") }\n      try VerifiedExport.run(')
        if which not in LOAD_BUILDS:
            replace(src / "Trial.swift", 'if CommandLine.arguments.contains("--high") { settings.connectionLoad = .high }',
                    'if CommandLine.arguments.contains("--high") { throw ProbeError.request }')
        if which == "v0.6.0":
            replace(src / "Trial.swift", 'settings.reduceUpdates = reduced', 'if reduced { throw ProbeError.request }')
    makefile = work / "Makefile"
    bundle = "dev.suimyaku.seedbench" if which == "seed" else "dev.suimyaku.localbench"
    if interop:
        bundle = "dev.suimyaku.interopbench"
    if limits:
        bundle = "dev.suimyaku.limitsbench"
    makefile.write_text(makefile.read_text().replace("dev.suimyaku.review", bundle))
    go = work / "worker/cmd/suimyaku-worker"
    if inspector:
        if which != "current":
            raise SystemExit("Inspector trial requires current")
        # Both arms run offscreen. Toggle only queue detail collection, without
        # forcing diagnostics on as the separate --io build does.
        replace(src / "Trial.swift", 'markTrial("start")', '''queue.setPresentation(visible: true,
      peerDetail: CommandLine.arguments.contains("--details") ? trials[0].0 : nil)
    markTrial("start")''')
        engine = work / "scripts/torrent-window.go"
        replace(engine, "package torrent", 'package torrent\nimport trialTime "time"')
        replace(engine, "func (t *Torrent) SuimyakuWindow()", """var TrialWindowCount, TrialWindowWaitNS int64
func (t *Torrent) SuimyakuWindow()""")
        replace(engine, "choked int) {\n\tt.rLockDomain()", """choked int) {
    started := trialTime.Now()
    t.rLockDomain()
    TrialWindowWaitNS += trialTime.Since(started).Nanoseconds()
    TrialWindowCount++""")
        replace(go / "download.go", "type jobStatus struct {", "type jobStatus struct {\n TrialWindows, TrialWaitNS int64")
        replace(go / "download.go", 'status.Result = "ready"', """status.Result = "ready"
            status.TrialWindows, status.TrialWaitNS = torrent.TrialWindowCount, torrent.TrialWindowWaitNS""")
        replace(src / "TransferSession.swift", "let Peers: Int", "let TrialWindows, TrialWaitNS: Int?\n  let Peers: Int")
        replace(src / "TransferSession.swift", "case PeerAddresses,", "case TrialWindows, TrialWaitNS, PeerAddresses,")
        replace(src / "TransferQueue.swift", 'markTrial("ready")',
                'markTrial("ready")\n      print("WINDOW", status.TrialWindows ?? -1, status.TrialWaitNS ?? -1)')
    if io:
        if which not in LOAD_BUILDS:
            raise SystemExit("I/O trial requires one of " + ", ".join(LOAD_BUILDS))
        # Only the disposable build records every worker from the first poll.
        replace(go / "download.go", "includePeers := false", "includePeers := true")
        replace(go / "download.go", "includePeers = req.IncludePeers", "includePeers = true")
        replace(go / "performance.go", "type ioCounters struct {", "type ioCounters struct {\n stateNS atomic.Int64")
        replace(go / "performance.go", "type performance struct {", "type performance struct {\n StateUS int64")
        replace(go / "performance.go", "out.Hits,", "out.StateUS = c.stateNS.Load()/1000\n out.Hits,")
        for method in ("Completion() storage.Completion", "mark(complete bool) error"):
            header = f"func (f fdPiece) {method} {{"
            replace(go / "fd_storage.go", header, header + """
            if c := f.s.diagnostics.Load(); c != nil {
                start := time.Now()
                defer func() { c.stateNS.Add(time.Since(start).Nanoseconds()) }()
            }""")
        queue_us = "0" if which == "v0.9.1" else "p.QueueUS"
        replace(src / "TransferSession.swift", "let Hits, Misses", "let StateUS, Hits, Misses")
        replace(src / "TransferQueue.swift", 'markTrial("ready")',
                'markTrial("ready")\n      if let p = status.Performance { print("IO", p.Hits, p.Misses, p.BrokerUS, p.LockUS, p.StateUS, ' + queue_us + ') }')
        if which in IDLE_BUILDS:
            # The runner must still detect a lost report if *all* workers
            # fail to print. Keep this marker out of distribution builds.
            subprocess.run(["plutil", "-insert", "SuimyakuPollTiming", "-bool", "YES",
                            work / "app/Info.plist"], check=True)
            # Keep the authenticated PID inside the local parent/child pipe.
            # Report once per worker so long trials cannot fill that pipe.
            session = src / "TransferSession.swift"
            replace(session, "socket, _ in\n      let channel", """socket, trialPID in
      var trialTimes: [Double] = []
      var trialReady: Double?
      defer {
        trialTimes.sort()
        if let trialReady {
          let n = trialTimes.count
          let median = n == 0 ? 0 : (trialTimes[(n - 1) / 2] + trialTimes[n / 2]) / 2
          func percentile(_ p: Int) -> Double {
            n == 0 ? 0 : trialTimes[(n * p - 1) / 100]
          }
          print("POLL2", trialPID, n, median, trialTimes.last ?? 0, percentile(95), percentile(99), trialReady)
        }
      }
      let channel""")
            replace(session, "let (status, body) = try await socket.exchange(",
                    "let trialStart = SuspendingClock.now\n        let (status, body) = try await socket.exchange(")
            replace(session, "var reply = status", """if !initial || status.result == "ready" {
          let elapsed = trialStart.duration(to: .now).components
          let ms = Double(elapsed.seconds) * 1000 + Double(elapsed.attoseconds) / 1e15
          if status.result == "ready" { trialReady = ms }
          else if status.result == "receiving" { trialTimes.append(ms) }
        }
        var reply = status""")
            # One worker per process. Only the status loop calls the refresh
            # method and reads these counters. Never export peer identifiers.
            engine = work / "scripts/torrent-window.go"
            replace(engine, "package torrent", 'package torrent\nimport trialTime "time"')
            replace(engine, "func (t *Torrent) SuimyakuRefreshIdle() {\n\tt.lockDomain()", """
var TrialRefreshCount, TrialRefreshWaitNS int64
func (t *Torrent) SuimyakuRefreshIdle() {
    start := trialTime.Now()
    t.lockDomain()
    TrialRefreshWaitNS += trialTime.Since(start).Nanoseconds()
    TrialRefreshCount++""")
            replace(go / "performance.go", "StateUS int64", "StateUS, RefreshCount, RefreshWaitUS int64")
            replace(go / "performance.go", "out.StateUS =",
                    "out.RefreshCount, out.RefreshWaitUS = torrent.TrialRefreshCount, torrent.TrialRefreshWaitNS/1000\n out.StateUS =")
            replace(src / "TransferSession.swift", "let StateUS,", "let RefreshCount, RefreshWaitUS, StateUS,")
            replace(src / "TransferQueue.swift", 'print("IO",',
                    'print("REFRESH", p.RefreshCount, p.RefreshWaitUS)\n        print("IO",')
    test = (go / "download_test.go").read_text()
    fixture = test[test.index("type fixtureNetwork struct"):test.index("func TestPrivateTrackerTransfer")]
    (go / "local_trial.go").write_text('''package main
import ("context"; "net"; "net/netip"; "github.com/anacrolix/torrent/iplist")
''' + fixture)
    replace(go / "download.go", "policy, err := newPolicy()\n\tif err != nil {\n\t\treturn err\n\t}",
            "policy := fixtureNetwork{}")
    if interop:
        # Force the same tracker-only route even on public fixtures. No DNS,
        # public discovery, listener or non-loopback connections in this build.
        replace(go / "download.go", "restricted := !checkOnly && (policy.proxyOnly()",
                "restricted := !checkOnly && (!plan.Discovery || policy.proxyOnly()")
    reject = "plan.PublicMagnet" if interop else "!private"
    replace(go / "download.go", "if restricted {\n\t\tfor _, tier", "if " + reject + """ || plan.Discovery || *plan.Socks5Port != 0 { return failed("invalid") }
    if restricted {
        for _, tier""")
    exe = shutil.which("go") or str(ROOT / ".build/dev-go/go/bin/go")
    with (work / "build.log").open("w") as log:
        result = subprocess.run(["make", "PROFILE=review", "build"], cwd=work, stdout=log,
                                stderr=subprocess.STDOUT, env={**os.environ, "GO": exe, "GOPROXY": "off"})
    if result.returncode:
        raise SystemExit(f"Build failed: {work}/build.log")
    print(work / ".build/review/Suimyaku.app")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("which")
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--limits", action="store_true")
    mode.add_argument("--io", action="store_true")
    mode.add_argument("--interop", action="store_true")
    mode.add_argument("--inspector", action="store_true")
    parser.add_argument("--engine", choices=("upstream", "patched"),
                        help="Single-peer engine comparison only (current --limits, window.py all or wide)")
    args = parser.parse_args()
    build(args.which, args.limits, args.io, args.engine, args.inspector, args.interop)
