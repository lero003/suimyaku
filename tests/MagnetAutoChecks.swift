#if SUIMYAKU_CHECKS
import Foundation

extension TransferChecks {
  @MainActor static func checkManualFallback(_ root: URL) async throws {
    let queue = TransferQueue(root: root.appendingPathComponent("manual-fallback"))
    var policy = QueueSettings(discovery: true)
    policy.socks5Enabled = true
    policy.socks5Port = 1082
    try queue.applySettings(policy)
    queue.simulateMetadataTimeout = true
    var raw = encoded("manual", [("file", Data([1]))])
    raw.removeLast(2)
    raw += Data("7:privatei1eee".utf8)
    let metadata = try TorrentMetadata(raw)
    let input = root.appendingPathComponent("manual.torrent")
    try raw.write(to: input)
    let link = "magnet:?xt=urn:btih:" + metadata.hash
    let id = try await queue.importMagnet(link, folder: root)
    try await wait(queue, id: id) { $0.magnetRetryAt != nil && !queue.hasWorkers }
    guard let old = queue.job(id) else { throw TransferError("lost Magnet") }
    try require(try await queue.importTorrent(input, forMagnet: id) == id, "replaced job")
    for result in ["receiving", "resolved"] {
      var late = WorkerStatus(version: 1, jobID: id.uuidString, result: result,
        Completed: 0, Uploaded: 0, Downloaded: 0, Peers: 0,
        PeerAddresses: nil, TrackerHost: nil, TrackerState: nil, torrentBytes: nil)
      if result == "resolved" { late.resolved = raw }
      try require(try await !queue.consumeFixture(late, job: old), "accepted obsolete Magnet response")
    }
    let saved = try await queue.metadata(id)
    try require(saved.isPrivate && queue.settings.activeProxyPort == 1082 && !queue.settings.allowDiscovery
      && queue.job(id)?.phase == .configure && queue.job(id)?.bookmark == old.bookmark
      && queue.job(id)?.magnet == nil && !queue.hasWorkers, "fallback changed destination, phase or privacy")
    try await queue.remove(id, staging: true)
    queue.simulateMetadataTimeout = false
    queue.magnetFixture = raw
    let newID = try await queue.importMagnet(link)
    for stale in [id, newID] {
      try await wait(queue, id: newID) { $0.phase == .configure && !queue.hasWorkers }
      do {
        _ = try await queue.importTorrent(input, forMagnet: stale)
        throw TransferError("stale picker replaced resolved or removed job")
      } catch let error as TransferError where error.message.contains("取得待ち") {}
    }
    try require(queue.jobs.map(\.id) == [newID] && queue.job(newID)?.phase == .configure, "stale picker mutated queue")
    print("OK: manual private Torrent, proxy policy, late responses, removed and resolved picker targets")
  }

  @MainActor static func checkMagnetRetry(_ root: URL) async throws {
    try await checkManualFallback(root)
    // Simulate a day with a free slot, full three-minute timeouts and no teardown delay.
    var trial = TransferJob(hash: "trial", title: "trial", magnet: "trial")
    let epoch = Date(timeIntervalSince1970: 0)
    var next = epoch
    var searches = 0
    while next < epoch.addingTimeInterval(86_400) {
      let timeout = next.addingTimeInterval(180)
      trial.scheduleMagnetRetry(after: trial.magnetRetryMinutes, now: timeout)
      guard let due = trial.magnetRetryAt else { throw TransferError("missing simulated retry") }
      let minutes = [10, 20, 40, 60][min(searches, 3)]
      try require(due.timeIntervalSince(timeout) == Double(minutes * 60), "incorrect Magnet backoff")
      next = due
      searches += 1
    }
    try require(searches == 25, "unexpected number of searches per day")

    let journal = root.appendingPathComponent("magnet-retry")
    let file = journal.appendingPathComponent("queue.json")
    let data = encoded("retry", [("a", Data([1]))])
    let link = "magnet:?xt=urn:btih:" + (try TorrentMetadata(data).hash)
    let other = encoded("other-retry", [("b", Data([2]))])
    let second = "magnet:?xt=urn:btih:" + (try TorrentMetadata(other).hash)
    let settings = QueueSettings(concurrency: 1, discovery: false)
    var queue: TransferQueue! = TransferQueue(root: journal)
    try queue.applySettings(settings)
    queue.simulateMetadataTimeout = true
    var failures = 0
    queue.onEvent = { _, event in if event == .failed { failures += 1 } }
    let start = Date()
    let id = try await queue.importMagnet(link, folder: root)
    let fallback = try await queue.importMagnet(second, folder: root, autoReceiveAll: true)
    try await wait(queue, id: fallback) { $0.magnetRetryAt != nil && !queue.hasWorkers }
    guard let due = queue.job(id)?.magnetRetryAt else { throw TransferError("missing Magnet retry") }
    try require(due >= start.addingTimeInterval(600) && due <= Date().addingTimeInterval(600)
      && failures == 0 && queue.job(id)?.phase == .queued && queue.job(id)?.diagnostics == nil
      && queue.job(fallback)?.autoReceiveAll == true, "timeout blocked the next job or reported failure")
    queue.prepareToQuit()
    queue.checkpoint()
    queue = nil
    queue = TransferQueue(root: journal)
    queue.simulateMetadataTimeout = true
    queue.load()
    try require(queue.job(id)?.magnetRetryAt == due && queue.job(id)?.magnetRetryMinutes == 10 && !queue.hasWorkers, "early retry on restart")
    queue.pause(id)
    queue.retryMagnetNow(id)
    try require(queue.job(id)?.phase == .paused && queue.job(id)?.magnetRetryAt == nil && queue.job(id)?.magnetRetryMinutes == nil
      && !queue.hasWorkers, "stale retry resumed a paused Magnet")
    queue.start(id)
    try await wait(queue, id: id) { $0.magnetRetryAt != nil && !queue.hasWorkers }
    let replacement = root.appendingPathComponent("retry.torrent")
    let unrelated = encoded("unrelated", [("c", Data([3]))])
    try unrelated.write(to: replacement)
    do {
      _ = try await queue.importTorrent(replacement, forMagnet: fallback)
      throw TransferError("accepted unrelated torrent")
    } catch let error as TransferError where error.message.contains("InfoHash") {}
    try other.write(to: replacement)
    do {
      _ = try await queue.importTorrent(replacement, forMagnet: id)
      throw TransferError("redirected fallback to a different pending Magnet")
    } catch let error as TransferError where error.message.contains("InfoHash") {}
    try require(queue.jobs.count == 2 && queue.job(fallback)?.magnetRetryAt != nil
      && queue.job(id)?.magnetRetryAt != nil, "rejected fallback changed pending jobs")
    try require(try await queue.importTorrent(replacement, forMagnet: fallback) == fallback, "retry fallback duplicated job")
    do {
      _ = try await queue.importTorrent(replacement, forMagnet: fallback)
      throw TransferError("accepted stale Magnet picker")
    } catch let error as TransferError where error.message.contains("取得待ち") {}
    try require(queue.job(fallback)?.magnetRetryAt == nil && queue.job(fallback)?.phase == .configure
      && queue.job(fallback)?.bookmark != nil, "fallback kept retry or lost destination")
    queue.prepareToQuit()
    queue = nil

    // Shorten only the stored deadline. Exercise the real queue wake and a second timeout.
    let state = try JSONDecoder().decode(Journal.self, from: Data(contentsOf: file))
    var jobs = state.jobs
    guard let i = jobs.firstIndex(where: { $0.id == id }) else { throw TransferError("lost Magnet") }
    jobs[i].magnetRetryAt = Date().addingTimeInterval(0.5)
    try JournalWriter(root: journal).commit(Journal(jobs: jobs, settings: settings,
      pendingRemovals: nil, active: nil, privateStaging: true, history: nil))
    queue = TransferQueue(root: journal)
    queue.simulateMetadataTimeout = true
    queue.load()
    try await wait(queue, id: id) {
      ($0.magnetRetryAt ?? .distantPast) > due && !queue.hasWorkers
    }
    try require(queue.job(id)?.magnetRetryMinutes == 20, "automatic retry lost previous delay")
    queue.retryMagnetNow(id)
    try await wait(queue, id: id) { $0.magnetRetryMinutes == 10 && !queue.hasWorkers }
    queue.simulateMetadataTimeout = false
    queue.magnetFixture = data
    queue.retryMagnetNow(id)
    try await wait(queue, id: id) { $0.phase == .configure && !queue.hasWorkers }
    try require(queue.job(id)?.magnet == nil && queue.job(id)?.magnetRetryAt == nil
      && queue.job(id)?.bookmark != nil, "successful retry bypassed manual selection")
    queue.prepareToQuit()
    queue = nil

    // Two expired timers and two free slots. Inspect before either task can start.
    var first = jobs[i]
    first.magnetRetryAt = epoch
    let secondJob = TransferJob(hash: try TorrentMetadata(other).hash,
      title: "second", magnet: second, magnetRetryAt: epoch.addingTimeInterval(1), phase: .queued)
    try JournalWriter(root: journal).commit(Journal(jobs: [secondJob, first],
      settings: QueueSettings(concurrency: 2, discovery: false), pendingRemovals: nil,
      active: nil, privateStaging: true, history: nil))
    queue = TransferQueue(root: journal)
    queue.simulateMetadataTimeout = true
    queue.load()
    try require(queue.isRunning(id) && !queue.isRunning(secondJob.id), "parallel automatic searches")
    try await wait(queue, id: secondJob.id) { $0.magnetRetryMinutes == 10 && !queue.hasWorkers }
    print("OK: Magnet backoff, 25 searches/day, serial retries, pause, fallback, restart and manual retry")
  }

  @MainActor static func checkMagnetAutoReceive(_ root: URL) async throws {
    let fm = FileManager.default
    let queue = TransferQueue(root: root.appendingPathComponent("auto-journal"))
    try queue.applySettings(QueueSettings(discovery: false))
    let folder = root.appendingPathComponent("auto-destination")
    try fm.createDirectory(at: folder, withIntermediateDirectories: false)
    let environment = ProcessInfo.processInfo.environment
    if environment["SUIMYAKU_EXPECT_LOW_SPACE"] == "1", let mount = environment["SUIMYAKU_TEST_VOLUME"] {
      let bytes = encoded("auto-low-space", [("a", Data([1]))])
      let metadata = try TorrentMetadata(bytes)
      queue.magnetFixture = bytes
      let ticket = try await queue.importMagnet("magnet:?xt=urn:btih:" + metadata.hash,
        folder: URL(fileURLWithPath: mount), autoReceiveAll: true)
      try await wait(queue, id: ticket) { _ in !queue.isRunning(ticket) }
      try require(queue.job(ticket)?.phase == .configure && queue.job(ticket)?.message?.contains("容量不足") == true,
        "automatic transfer started without space")
      print("OK: Magnet automatic reception refused a low-space destination")
    }
    var prompts = 0
    queue.onEvent = { _, event in if event == .metadataReady { prompts += 1 } }
    for name in ["manual", "conflict", "wrong-hash", "auto"] {
      let raw = encoded(name, [("first", Data([1, 2])), ("last", Data([3, 4, 5]))])
      let meta = try TorrentMetadata(raw)
      let url = folder.appendingPathComponent(name)
      if name == "conflict" { try Data([9]).write(to: url) }
      queue.magnetFixture = name == "wrong-hash" ? encoded("other", [("a", Data([1]))]) : raw
      let id = try await queue.importMagnet("magnet:?xt=urn:btih:" + meta.hash,
        folder: folder, autoReceiveAll: name != "manual")
      let stage = try TransferSession.shared.appendingPathComponent(id.uuidString.lowercased())
      defer { try? fm.removeItem(at: stage) }
      if name == "auto" {
        // The only mock is the metadata response. Run the real worker with no tracker or discovery.
        try await wait(queue, id: id) { $0.phase == .downloading && queue.metrics[id] != nil }
        let job = queue.job(id)
        try require(job?.selected == [0, 1] && job?.total == 5 && job?.stagingSize == 5 &&
          job?.autoReceiveAll == nil && job?.magnet == nil && prompts == 2, "auto receive did not select all")
        queue.pause(id)
      }
      try await wait(queue, id: id) { _ in !queue.isRunning(id) }
      if name == "wrong-hash" {
        try require(queue.job(id)?.phase == .failed && queue.job(id)?.magnet != nil, "wrong InfoHash accepted")
      } else if name != "auto" {
        try require(queue.job(id)?.phase == .configure && queue.job(id)?.stagingSize == nil,
          "manual or conflicting job started receiving")
        if name == "conflict" {
          try require(try Data(contentsOf: url) == Data([9]) && queue.job(id)?.message != nil, "collision lost")
        }
      }
    }
    for (rootName, leaf) in [("Manual.PDF.APP", "Info.plist"), ("Videos", "trailer.mp4.command")] {
      let raw = encoded(rootName, [("notes.txt", Data([1])), (leaf, Data([2]))])
      let meta = try TorrentMetadata(raw)
      queue.magnetFixture = raw
      let before = prompts
      let id = try await queue.importMagnet("magnet:?xt=urn:btih:" + meta.hash,
        folder: folder, autoReceiveAll: true)
      try await wait(queue, id: id) { _ in !queue.isRunning(id) }
      queue.start(id)
      let job = queue.job(id)
      try require(job?.phase == .configure && job?.autoReceiveAll == nil && job?.magnet == nil
        && job?.message?.contains("自動受信を保留") == true && prompts == before + 1
        && job?.stagingSize == nil && job?.selected == [0, 1] && job?.bookmark != nil
        && !fm.fileExists(atPath: folder.appendingPathComponent(rootName).path),
        "automatic Magnet skipped name review or lost its selection")
    }
    print("OK: Magnet auto receive, name review, manual selection, same-name refusal, InfoHash mismatch")
  }
}
#endif
