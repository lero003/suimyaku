import Foundation
import Observation
import os

extension TransferChecks {
  #if SUIMYAKU_CHECKS
    @MainActor static func checkTrackerRotation() async throws {
      let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
      try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
      defer { try? FileManager.default.removeItem(at: root) }
      var job = TransferJob(hash: String(repeating: "a", count: 40), title: "Rotation")
      job.phase = .paused
      job.total = 100
      job.lastReceivedAt = .distantPast
      try JournalWriter(root: root).commit(Journal(jobs: [job], settings: QueueSettings(),
        pendingRemovals: nil, active: nil, privateStaging: true, history: nil))
      var queue: TransferQueue! = TransferQueue(root: root)
      queue.load()
      func poll(_ result: String, _ completed: Int64, _ downloaded: Int64) async throws {
        let status = WorkerStatus(version: 1, jobID: job.id.uuidString, result: result,
          Completed: completed, Uploaded: 0, Downloaded: downloaded, Peers: 0,
          PeerAddresses: nil, TrackerHost: nil, TrackerState: nil, torrentBytes: nil)
        try require(try await queue.consumeFixture(status, job: job), "poll stopped unexpectedly")
      }
      try await poll("checking", 12, 0)
      try await poll("receiving", 12, 0)
      try require(queue.job(job.id)?.lastReceivedAt == .distantPast, "rehash counted as reception")
      // A batched rate sample must not invalidate unrelated job and total observers.
      queue.setPresentation(visible: false, peerDetail: nil)
      let unrelated = OSAllocatedUnfairLock(initialState: false)
      _ = withObservationTracking { (queue.jobs, queue.totals) } onChange: {
        unrelated.withLock { $0 = true }
      }
      let progress = OSAllocatedUnfairLock(initialState: false)
      _ = withObservationTracking { queue.speeds } onChange: { progress.withLock { $0 = true } }
      try await Task.sleep(for: .milliseconds(300))
      try await poll("receiving", 12, 0)
      try require(queue.speeds[job.id]?.samples.last?.down == 0 && !progress.withLock { $0 },
        "hidden sample missing or displayed immediately")
      queue.setPresentation(visible: true, peerDetail: nil)
      try require(progress.withLock { $0 } && !unrelated.withLock { $0 }, "incorrect display batch")
      let before = Date()
      try await poll("retryTracker", 0, 4)
      guard let updated = queue.job(job.id), let last = updated.lastReceivedAt,
        last >= before, updated.completed == 12, updated.downloaded == 4
      else { throw TransferError("lost reception on tracker rotation") }
      try await poll("receiving", 16, 0)
      try await poll("retryTracker", 0, 0)
      try require(queue.job(job.id)?.lastReceivedAt == last, "empty poll changed last reception")
      queue.pause(job.id)
      queue.checkpoint()
      queue = nil
      queue = TransferQueue(root: root)
      queue.load()
      try require(queue.job(job.id)?.lastReceivedAt == last && queue.job(job.id)?.downloaded == 4,
        "last reception missing from restored queue")
      print("OK: tracker rotation counts useful data once and persists last reception")
    }
  #endif

  static func checkActivity() throws {
    var estimator = SaveEstimator()
    let epoch = Date(timeIntervalSince1970: 1000)
    func estimate(_ stage: ExportStage, _ fraction: Double, _ seconds: Double) -> SaveEstimate? {
      estimator.record(ExportProgress(stage: stage, fraction: fraction), now: epoch.addingTimeInterval(seconds))
    }
    try require(estimate(.verifying, 0.2, 0) == nil && estimate(.writing, 0.38, 1) == nil
      && estimate(.readingBack, 0.48, 2) == nil && estimate(.readingBack, 0.58, 3) == nil
      && estimate(.readingBack, 0.68, 4) == nil, "premature save estimate")
    let predicted = estimate(.readingBack, 0.78, 5)
    try require(predicted?.end == epoch.addingTimeInterval(7) && predicted?.expires == predicted?.end,
      "readback completion estimate")
    try require(estimate(.readingBack, 0.79, 11) == nil && estimate(.publishing, 0.99, 12) == nil,
      "stale estimate after IO stall or publish")
    for invalid in ["magnet:?xt=urn:btmh:1220abcd", String(repeating: "x", count: 16_385)] {
      do {
        _ = try MagnetInput(invalid)
        throw ProbeError.content
      } catch let issue as TransferError {
        try require(issue.message.contains(invalid.hasPrefix("magnet") ? "v2" : "16 KiB"), "magnet advice")
      }
    }
    func file(_ id: Int, _ path: String, pad: Bool = false) -> TorrentFile {
      TorrentFile(id: id, components: ["T"] + path.components(separatedBy: "/"),
        offset: 0, length: Int64(id + 1), padding: pad)
    }
    let tree = try FileTree([file(0, "A/C/0"), file(1, "B/1"), file(2, "A/2"), file(3, "A/p", pad: true)])
    let top = try tree.rows(expanded: [])
    var selection = FileTree.Selection(tree: tree, selected: [0, 1, 3])
    try require(top.count == 2 && top[0].bytes == 4 && top[0].files.count == 2
      && selection.count(in: top[0]) == 1 && selection.bytes == 3, "partial folder includes padding or unrelated sibling")
    let nested = try tree.rows(expanded: ["T/A", "T/A/C"])
    try require(nested.map(\.depth) == [0, 1, 1, 2, 0] && nested[3].id == .file(0),
      "unstable expansion for unsorted Torrent")
    var replacement = FileTree.Selection(tree: tree, matching: [file(2, "A/2"), file(1, "B/1")])
    try require(nested.map { replacement.count(in: $0) } == [1, 1, 0, 0, 1]
      && replacement.bytes == 5, "replacement lost folder offsets")
    replacement.set(nested[3].files, true)
    replacement.set(top[1].files, false)
    try require(replacement.ids == [0, 2] && replacement.bytes == 4 && replacement.count(in: top[0]) == 2,
      "toggling after replacement corrupted the counts")
    selection.set(top[0].files, true)
    selection.set(nested[3].files.first!, false)
    try require(selection.count(in: nested[2]) == 0 && selection.count(in: top[0]) == 1
      && selection.count(in: top[1]) == 1 && selection.ids == [1, 2] && selection.bytes == 5,
      "filtered toggle out of sync with nested selection")
    let names = try FileTree([
      file(0, "Docs/manual.pdf.APP/Contents/Info.plist"), file(1, "Docs/demo.mp4.Command"),
      file(2, "Archive/photos.tar.gz"), file(3, "Archive/tool.app.txt"),
      file(4, "Install.Pkg"), file(5, "example.scpt"), file(6, "Archive/p.app", pad: true),
      file(7, "Docs/manual.pdf")
    ])
    let collapsed = try names.rows(expanded: [])
    let opened = try names.rows(expanded: ["T/Docs", "T/Docs/manual.pdf.APP", "T/Docs/manual.pdf.APP/Contents"])
    try require(names.launchablePathIDs == [0, 1, 4, 5]
      && collapsed.first(where: { $0.name == "Docs" })?.hasLaunchableName == true
      && collapsed.first(where: { $0.name == "Archive" })?.hasLaunchableName == false
      && opened.first(where: { $0.id == .file(0) })?.hasLaunchableName == true
      && opened.first(where: { $0.id == .file(7) })?.hasLaunchableName == false,
      "extension hints missed a package or flagged an unrelated file")
    let single = TorrentFile(id: 0, components: ["report.pdf.app"], offset: 0, length: 1, padding: false)
    let singleRows = try FileTree([single]).rows(expanded: [])
    try require(singleRows.first?.hasLaunchableName == true, "single-file extension hint missing")
    try require(["session.Terminal", "open.tool", "run.workflow"].allSatisfy(FileTree.isLaunchableName)
      && !FileTree.isLaunchableName(".app") && !FileTree.needsNameReview(file(8, "pad.pkg", pad: true)),
      "extension or padding classification changed")
    var warned = FileTree.Selection(tree: names, selected: [0, 2, 5, 6])
    try require(warned.selectedWarnings == 2, "initial warning count")
    warned.set(names.files[...], true)
    warned.set(names.files[...], true)
    try require(warned.selectedWarnings == 4, "bulk selection double counted warnings")
    warned.set(names.files[...], false)
    try require(warned.selectedWarnings == 0, "bulk clear left warnings")
    let matched = FileTree.Selection(tree: names, matching: names.files.filter { $0.id < 3 })
    try require(matched.selectedWarnings == 2, "search replacement lost warnings")
    let start = ContinuousClock.now
    let large = try FileTree((0..<50_000).map { file($0, "Folder/\($0)" + ($0 == 49_999 ? ".pkg" : ".txt")) })
    let rows = try large.rows(expanded: ["T/Folder"])
    try require(rows.count == 50_001 && rows[0].hasLaunchableName
      && large.launchablePathIDs == [49_999], "lost tree children or folder hint")
    var many = FileTree.Selection(tree: large, selected: Set(0..<50_000))
    for index in stride(from: 0, to: large.files.count, by: 2) {
      many.set(large.files[index], false)
      try require(many.count(in: rows[0]) == 49_999 - index / 2, "large folder count drift")
    }
    many.set(rows[0].files, false)
    try require(many.ids.isEmpty && many.bytes == 0, "bulk clear lost sync")
    print("OK: 50000 file tree (model only) in \(start.duration(to: .now))")
    try expectError("tree traversal ignored cancellation") {
      _ = try large.rows(expanded: []) { throw CancellationError() }
    }
    var recovery = ConnectionRecovery()
    let event = SuspendingClock.now
    let idle = UUID(), active = UUID(), cancelled = UUID()
    recovery.changed(eligible: [idle, active, cancelled], now: event)
    recovery.forget(cancelled)
    try require(!recovery.shouldReconnect(idle, progressed: false, peers: 2, tracker: nil,
      now: event + .seconds(1)), "stale peers triggered reconnect")
    try require(!recovery.shouldReconnect(idle, progressed: false, peers: 0, tracker: "waiting",
      now: event + .seconds(2)), "tracker wait triggered reconnect")
    try require(!recovery.shouldReconnect(idle, progressed: false, peers: 0, tracker: nil, now: event + .seconds(19)), "early reconnect")
    try require(!recovery.shouldReconnect(active, progressed: true, peers: 0, tracker: nil, now: event + .seconds(19)), "busy reconnect")
    for id in [cancelled, active, UUID()] {
      try require(!recovery.shouldReconnect(id, progressed: false, peers: 0, tracker: nil, now: event + .seconds(20)), "unrelated restart")
    }
    try require(recovery.shouldReconnect(idle, progressed: false, peers: 0, tracker: nil, now: event + .seconds(20)), "missed reconnect")
    recovery.changed(eligible: [idle], now: event + .seconds(21))
    try require(!recovery.shouldReconnect(idle, progressed: false, peers: 0, tracker: nil, now: event + .seconds(60)), "reconnect loop")
    recovery.changed(eligible: [idle], now: event + .seconds(320))
    recovery.changed(eligible: [], now: event + .seconds(321))
    try require(!recovery.shouldReconnect(idle, progressed: false, peers: 0, tracker: nil, now: event + .seconds(360)), "offline retry")
    recovery.changed(eligible: [idle, active], now: event + .seconds(400))
    try require(!recovery.shouldReconnect(idle, progressed: false, peers: 0, tracker: "retrying",
      now: event + .seconds(420)), "interrupted tracker retry")
    try require(recovery.shouldReconnect(idle, progressed: false, peers: 0, tracker: nil,
      now: event + .seconds(421)), "lost candidate during retry")
    try require(!recovery.shouldReconnect(active, progressed: false, peers: 0, tracker: nil,
      now: event + .seconds(460)), "stale recovery event restarted transfer")
    var samples = SpeedSeries()
    let now = Date()
    samples.append(down: 0, up: 0, now: now)
    try require(samples.samples.count == 1 && samples.rateDomain == 0...1024, "initial idle sample")
    samples.append(down: 0, up: 0, now: now)
    try require(samples.rateDomain == 0...1024, "flat speed graph")
    samples.append(down: 512, up: 8192, now: now)
    try require(samples.rateDomain == 0...8192, "upload peak missing")
    for i in 0..<120 { samples.append(down: Int64(i), up: 0, now: now.addingTimeInterval(Double(i))) }
    try require(samples.samples.count == 61 && samples.samples.first?.down == 59, "speed window")
    try require(samples.visible(seconds: 15).samples.count == 16 &&
      samples.visible(seconds: 30).samples.count == 31 && samples.samples.count == 61,
      "display range changed retained samples")
    var quiet = SpeedSeries()
    for i in 0..<60 {
      quiet.append(down: 0, up: 0, now: now.addingTimeInterval(Double(i)))
    }
    try require(!quiet.append(down: 0, up: 0, now: now.addingTimeInterval(60))
      && quiet.samples.last?.id == 61, "idle graph redrew or stopped sampling")
    try require(quiet.append(down: 0, up: 10, now: now.addingTimeInterval(61))
      && quiet.append(down: 0, up: 0, now: now.addingTimeInterval(62)), "upload disappeared from idle graph")
    try require(quiet.append(down: 0, up: 0, now: now.addingTimeInterval(180)) && quiet.samples.count == 1,
      "wake did not reset idle graph")
    var smooth = SpeedSeries()
    var time = Date(timeIntervalSince1970: 86_390)
    func add(_ down: Int64, _ elapsed: Double) {
      time.addTimeInterval(elapsed)
      smooth.append(down: down, up: 0, elapsed: elapsed, now: time)
    }
    add(600, 1)
    try require(smooth.averageDown == nil, "predicted during warmup")
    add(300, 2)
    try require(smooth.averageDown == 400 && smooth.receptionEnd(remaining: 8000) == time.addingTimeInterval(20),
      "duration-weighted estimate across midnight")
    try require(smooth.receptionEnd(remaining: 0) == nil && smooth.receptionEnd(remaining: Int64.max) == nil,
      "unbounded estimate")
    for _ in 0..<7 { add(300, 4) }
    add(900, 1)
    try require(smooth.averageDown == 320, "trim oldest interval to 30 seconds")
    add(0, 2)
    try require(smooth.averageDown != nil, "lost estimate on a brief pause")
    add(0, 4)
    try require(smooth.averageDown == nil, "stale estimate during a stall")
    add(1000, 1)
    try require(smooth.averageDown == nil, "reused pre-stall rate")
    add(1000, 2)
    try require(smooth.averageDown == 1000, "did not recover from stall")
    for _ in 0..<8 { add(1000, 3) }
    try require(smooth.averageDown == 1000, "tail of a long stall leaked into the 30 second window")
    time.addTimeInterval(120)
    add(500, 1)
    try require(smooth.averageDown == nil && smooth.samples.count == 1, "wake retained stale rates")
    add(500, 3)
    time.addTimeInterval(-120)
    add(500, 1)
    try require(smooth.averageDown == nil && smooth.samples.count == 1, "clock rewind retained rates")
    let oldID = smooth.samples.last!.id
    add(500, 12)
    try require(smooth.samples.isEmpty, "accepted delayed sample")
    add(500, 1)
    try require(smooth.samples.last!.id > oldID, "sample ID rewound after a gap")
    var job = TransferJob(hash: "unused", title: "title")
    job.startedAt = now
    job.total = 1024
    job.outputName = "renamed"
    let record = DownloadRecord(job: job, finished: now.addingTimeInterval(4))
    try require(record.name == "renamed" && record.average == 256, "average rate")
    try require(DownloadRecord(job: job, finished: now).average == nil, "zero interval")
    try checkDailyPolicy()
    try checkAdaptiveBandwidth()
  }

  static func checkDailyPolicy() throws {
    for value in ["24:00", "08:60", "-1:00", "1:2", "09:00:01", ""] {
      try require(DailyBandwidth.parse(value) == nil, "invalid clock accepted")
    }
    for m in 0..<1440 {
      try require(DailyBandwidth.parse(DailyBandwidth.clock(m)) == m, "local minute conversion")
    }
    let day = DailyBandwidth(start: 420, end: 1320, downKiB: 100, upKiB: 0)
    let night = DailyBandwidth(start: 1320, end: 420, downKiB: 0, upKiB: 120)
    try require(day.contains(420) && !day.contains(1320) && night.contains(0) && night.contains(1320)
      && (0..<1440).allSatisfy { day.contains($0) != night.contains($0) }, "daily bounds")
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(secondsFromGMT: 0)!
    let noon = Date(timeIntervalSince1970: 12 * 3600)
    var settings = QueueSettings(downKiB: 300, upKiB: 50)
    settings.daily = day
    try require(settings.effectiveLimits(at: noon, calendar: calendar) == (100,50,true), "day limit")
    calendar.timeZone = TimeZone(secondsFromGMT: -8 * 3600)!
    try require(settings.effectiveLimits(at: noon, calendar: calendar) == (300,50,false), "zone change")
    settings.daily = night
    try require(settings.effectiveLimits(at: noon, calendar: calendar) == (300,50,true), "relaxed a base cap")
    settings.upKiB = 0
    try require(settings.effectiveLimits(at: noon, calendar: calendar) == (300,120,true), "night cap")
    settings.daily = DailyBandwidth(start: 0, end: 0, downKiB: 0, upKiB: 1)
    try expectError("empty time range") {
      _ = try JSONDecoder().decode(QueueSettings.self, from: JSONEncoder().encode(settings))
    }
    var totals = SessionTotals()
    totals.add(down: 100, up: 8, seed: false)
    totals.add(down: 0, up: 12, seed: true)
    try require(totals.down == 100 && totals.up == 20 && totals.seeded == 12, "session counters")
    let sample = TransferJob(hash: "stats", title: "temp")
    let records = [0,1,6,7,10].map { DownloadRecord(job: sample, finished: noon.addingTimeInterval(Double(-86400 * $0))) }
    try require(HistoryPeriod.today.entries(records, now: noon, calendar: calendar).count == 1
      && HistoryPeriod.week.entries(records, now: noon, calendar: calendar).count == 3
      && HistoryPeriod.all.entries(records, now: noon, calendar: calendar).count == 5, "history range")
    print("OK: daily limits, midnight, time zone, session counters, calendar history and chart range")
  }
}

extension TransferChecks {
  @MainActor static func checkJournalOrdering() async throws {
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try fm.createDirectory(at: root, withIntermediateDirectories: false)
    defer { try? fm.removeItem(at: root) }
    let file = root.appendingPathComponent("queue.json")
    let writer = JournalWriter(root: root)
    var job = TransferJob(hash: "test", title: "fixture")
    job.selected = Set(0..<50_000)
    job.phase = .downloading
    let progress = Journal(jobs: [job], settings: QueueSettings(), pendingRemovals: nil,
      active: [ActiveTransfer(id: job.id, metrics: nil)], privateStaging: true, history: nil)
    job.phase = .paused
    let stopped = Journal(jobs: [job], settings: QueueSettings(), pendingRemovals: nil,
      active: nil, privateStaging: true, history: nil)
    func inode() throws -> ino_t {
      var st = stat()
      guard lstat(file.path, &st) == 0 else { throw ProbeError.staging }
      return st.st_ino
    }
    try writer.commit(progress)
    let initial = try inode()
    try await writer.progress(progress)
    try require(try inode() == initial, "unchanged progress replaced journal")
    try writer.commit(progress)
    try require(try inode() != initial, "explicit checkpoint skipped")
    try Data().write(to: file, options: .atomic)
    try await writer.progress(progress)
    try require(try JSONDecoder().decode(Journal.self, from: Data(contentsOf: file)) == progress,
      "replaced journal not restored")
    var metrics = TransferMetrics()
    metrics.exportStage = .readingBack
    metrics.verification = 0.5
    let changed = Journal(jobs: progress.jobs, settings: progress.settings, pendingRemovals: nil,
      active: [ActiveTransfer(id: job.id, metrics: metrics)], privateStaging: true, history: nil)
    try await writer.progress(changed)
    try await writer.progress(changed)
    let crash = try JSONDecoder().decode(Journal.self, from: Data(contentsOf: file))
    var interrupted = crash.jobs[0]
    try require(crash == changed && interrupted.interruptIfActive(crash.active?.first)
      && interrupted.diagnosticText.contains("50%"), "lost recovery context")
    // The next MainActor turn commits a pause while progress is on the writer.
    let finalCommit = Task { @MainActor in try writer.commit(stopped) }
    try await writer.progress(progress)
    try await finalCommit.value
    let saved = try JSONDecoder().decode(Journal.self, from: Data(contentsOf: file))
    try require(saved.active == nil && saved.jobs.first?.phase == .paused, "stale progress after stop")
    try fm.removeItem(at: file)
    try fm.createDirectory(at: file, withIntermediateDirectories: false)
    do {
      try await writer.progress(progress)
      throw TransferError("failed journal write reported success")
    } catch is OperationFailure {}
    try fm.removeItem(at: file)
    try await writer.progress(progress)
    try require(try JSONDecoder().decode(Journal.self, from: Data(contentsOf: file)) == progress,
      "failed progress suppressed retry")
    try writer.commit(stopped)
    print("OK: unchanged progress skipped, active recovery, forced commits, progress ordered before stop, journal failure and retry")
  }

  @MainActor static func journalTrial() async throws {
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try fm.createDirectory(at: root, withIntermediateDirectories: false)
    defer { try? fm.removeItem(at: root) }
    let queueFile = root.appendingPathComponent("queue.json")
    struct Fixture: Encodable {
      let jobs: [TransferJob]
      let settings = QueueSettings()
      let privateStaging = true
    }
    var job = TransferJob(hash: "fixture", title: "fixture")
    job.phase = .paused
    job.selected = Set(0..<50_000)
    try JSONEncoder().encode(Fixture(jobs: [job])).write(to: queueFile)
    let queue = TransferQueue(root: root)
    queue.load()
    try require(queue.loaded && queue.jobs.first?.selected.count == 50_000, "benchmark setup")
    for busy in [false, true] {
      let writer = Task.detached {
        guard busy else { return }
        let block = Data(repeating: 0x61, count: 4 << 20)
        for _ in 0..<64 {
          if Task.isCancelled { break }
          try DurableFile.replace(block, at: root.appendingPathComponent("load"))
        }
      }
      try await Task.sleep(for: .milliseconds(10))
      var times = [Duration]()
      for _ in 0..<20 {
        let start = ContinuousClock.now
        queue.checkpoint()
        times.append(start.duration(to: .now))
        await Task.yield()
      }
      writer.cancel()
      try await writer.value
      try require(queue.notice == nil, "checkpoint failed")
      times.sort()
      print("checkpoint 50k, competing writer=\(busy), n=20, median=\(times[9]), p95=\(times[18]), max=\(times[19])")
    }
  }
}
