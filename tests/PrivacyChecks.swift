import AppKit
import Darwin
import Foundation

extension TransferChecks {
  // Paired with scripts/check-socks5.py. Keep the worker alive during OS sampling.
  static func checkProxySockets(_ port: UInt16) async throws {
    let id = UUID()
    let stage = try TransferSession.shared.appendingPathComponent(id.uuidString.lowercased())
    defer { try? FileManager.default.removeItem(at: stage) }
    let hash = String(repeating: "a", count: 40)
    let magnet = "magnet:?xt=urn:btih:" + hash + "&tr=https%3A%2F%2Ftracker.example.net%2Fannounce"
    let plan = WorkerPlan(hash: hash, magnet: magnet, selected: [], downBPS: 0, upBPS: 0,
      listenPort: 0, discovery: true, publicMagnet: true, peerEncryption: .enabled, socks5Port: port)
    let deadline = ContinuousClock.now + .seconds(5)
    try await TransferSession.receive(id: id, input: nil, metadata: nil, selection: [], plan: plan) { status in
      try require(status.result == "metadata" || status.result == "retryTracker", "unexpected proxy status")
      return ContinuousClock.now < deadline
    }
  }

  static func checkPeerSettings() throws {
    let decoder = JSONDecoder()
    var legacy: [String: Any] = [
      "concurrency": 2, "downKiB": 40, "upKiB": 7, "discovery": false,
      "preventSleep": false, "basePort": 51000,
    ]
    let old = try decoder.decode(QueueSettings.self, from: JSONSerialization.data(withJSONObject: legacy))
    try require(old == QueueSettings(concurrency: 2, basePort: 51000, downKiB: 40, upKiB: 7,
      discovery: false, preventSleep: false, peerEncryption: .enabled), "v0.4 settings migration")
    var proxy = old
    proxy.socks5Port = 1081
    proxy.socks5Enabled = true
    proxy.discovery = true
    let restoredProxy = try decoder.decode(QueueSettings.self, from: JSONEncoder().encode(proxy))
    try require(restoredProxy == proxy && !restoredProxy.allowDiscovery && restoredProxy.activeProxyPort == 1081
      && old.activeProxyPort == 0, "SOCKS5 policy lost on restore")
    for bad in [NSNull(), "1080", -1, 0, 65536] as [Any] {
      var invalid = legacy
      invalid["socks5Enabled"] = true
      invalid["socks5Port"] = bad
      try expectError("bad SOCKS5 port accepted") {
        _ = try decoder.decode(QueueSettings.self, from: JSONSerialization.data(withJSONObject: invalid))
      }
    }
    for load in ConnectionLoad.allCases {
      var settings = old
      settings.connectionLoad = load
      let restored = try decoder.decode(QueueSettings.self, from: JSONEncoder().encode(settings))
      try require(old.connectionLoad == .standard && restored == settings && !settings.requiresReconnect(from: old),
        "connection load migration or unwanted reconnect")
    }
    for mode in PeerEncryption.allCases {
      var settings = old
      settings.peerEncryption = mode
      let restored = try decoder.decode(QueueSettings.self, from: JSONEncoder().encode(settings))
      try require(restored == settings && settings.requiresReconnect(from: old) == (mode != .enabled),
        "peer encryption round trip or reconnect")
    }
    for bad in [NSNull(), "unexpected", 42] as [Any] {
      legacy["peerEncryption"] = bad
      let data = try JSONSerialization.data(withJSONObject: legacy)
      try expectError("invalid encryption mode accepted") {
        _ = try decoder.decode(QueueSettings.self, from: data)
      }
    }
  }

  static func checkResolvedFrames() async throws {
    let id = UUID().uuidString.lowercased()
    let content = Data(repeating: 10, count: 1800)
    for count in [content.count, content.count + 1, 0, TorrentMetadata.maxBytes + 1] {
      var pair: [Int32] = [-1, -1]
      guard socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0 else {
        throw OperationFailure("test.socketpair")
      }
      let socket = ProbeSocket(connection: pair[0])
      let worker = FileHandle(fileDescriptor: pair[1], closeOnDealloc: true)
      defer { try? worker.close() }
      let header: [String: Any] = [
        "version": 1, "jobID": id, "result": "resolved", "Completed": 0, "Uploaded": 0,
        "Downloaded": 0, "Peers": 0, "torrentBytes": count,
      ]
      // A single read may include the end of the control header and part of the binary reply.
      try worker.write(contentsOf: JSONSerialization.data(withJSONObject: header) + Data([10]) + content)
      _ = shutdown(worker.fileDescriptor, SHUT_WR)
      do {
        let (_, body) = try await socket.exchange("status", sending: []) { (status: WorkerStatus) in
          try status.expectedBytes(job: id, magnet: true)
        }
        try require(count == content.count && body == content, "broken resolved IPC body")
      } catch ProbeError.reply where count == 0 || count > TorrentMetadata.maxBytes {
      } catch let failure as OperationFailure where count == content.count + 1
          && failure.step == "ipc.read-body" {
      }
    }
  }

  @MainActor static func checkStagingPrivacy() async throws {
    try await checkResolvedFrames()
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try fm.createDirectory(at: root, withIntermediateDirectories: false)
    defer { try? fm.removeItem(at: root) }
    let token = "fixture-private-key"
    let peer = "192.0.2.120"
    let tracker = "invalid://\(peer)/Users/fixture/announce?passkey=\(token)"
    let secret = Data(tracker.utf8)
    let shared = root.appendingPathComponent("Staging")
    let id = UUID()
    let job = shared.appendingPathComponent(id.uuidString.lowercased())
    let payload = job.appendingPathComponent("payload")
    let file = payload.appendingPathComponent(String(repeating: "a", count: 64))
    try fm.createDirectory(at: payload, withIntermediateDirectories: true)
    try Data("keep".utf8).write(to: file)
    let sentinel = root.appendingPathComponent("input.torrent")
    try secret.write(to: sentinel)
    try fm.createSymbolicLink(at: shared.appendingPathComponent(UUID().uuidString.lowercased()),
                              withDestinationURL: root)
    try fm.createSymbolicLink(at: job.appendingPathComponent("input.torrent"),
                              withDestinationURL: sentinel)
    for name in ["plan.json", "resolved.torrent", ".input-" + UUID().uuidString] {
      try secret.write(to: job.appendingPathComponent(name))
    }
    for _ in 0..<2 { try StagingDirectory.migrate(in: shared) }
    try require(try fm.contentsOfDirectory(atPath: job.path) == ["payload"], "legacy secrets retained")
    try require(try Data(contentsOf: sentinel) == secret, "followed legacy link")
    let inventory = try StagingDirectory.usage(in: shared, check: {})
    guard let row = inventory.first, inventory.count == 1, row.id == id, row.recognized,
      row.files == 1, row.bytes > 0 else { throw TransferError("staging inventory") }
    try expectError("deleted a queued job") {
      try StagingDirectory.discard(row, in: shared, protected: [id])
    }
    let unexpected = payload.appendingPathComponent("unexpected")
    try fm.createSymbolicLink(at: unexpected, withDestinationURL: sentinel)
    try expectError("discarded changed contents") {
      try StagingDirectory.discard(row, in: shared, protected: [])
    }
    try fm.removeItem(at: unexpected)
    try require(try Data(contentsOf: file) == Data("keep".utf8), "original payload changed")
    try StagingDirectory.discard(row, in: shared, protected: [])
    try require(!fm.fileExists(atPath: job.path) && fm.fileExists(atPath: sentinel.path),
                "discard touched another job")

    // An unsupported tracker scheme prevents all network requests. The signed
    // helper must still receive and parse the private input on both attempts.
    let journal = root.appendingPathComponent("private")
    var queue: TransferQueue! = TransferQueue(root: journal)
    queue.load()
    let torrent = Self.encoded("sample", [("example.txt", Data("ok".utf8))])
    let hash = try TorrentMetadata(torrent).hash
    let encoded = tracker.addingPercentEncoding(withAllowedCharacters: .alphanumerics)!
    let magnet = "magnet:?xt=urn:btih:" + hash + "&tr=" + encoded
    let key = try await queue.importMagnet(magnet, folder: root)
    let stage = try TransferSession.shared.appendingPathComponent(key.uuidString.lowercased())
    defer { try? fm.removeItem(at: stage) }
    for attempt in 1...2 {
      if attempt == 2 { queue.start(key) }
      try await wait(queue, id: key) { $0.phase == .failed && !queue.isRunning(key) }
      try require(try fm.contentsOfDirectory(atPath: stage.path).isEmpty, "magnet left a file")
      queue = nil
      queue = TransferQueue(root: journal)
      queue.load()
      guard let saved = queue.job(key), saved.magnet == magnet, saved.diagnostics?.count == attempt,
        saved.bookmark != nil, saved.destinationIdentity != nil,
        saved.diagnosticText.contains("トラッカー") else { throw TransferError("private retry journal") }
      let displayed = saved.diagnosticText + (saved.message ?? "")
      for value in [token, peer, "/Users/", "passkey", "invalid://", "magnet:"] {
        try require(!displayed.contains(value), "private diagnostic content")
      }
    }
    try TransferSession.checkMetadataWait(.seconds(179), status: "metadata")
    try TransferSession.checkMetadataWait(.seconds(181), status: "resolved")
    try expectError("unbounded metadata wait") {
      try TransferSession.checkMetadataWait(.seconds(180), status: "metadata")
    }
    let replacement = root.appendingPathComponent("sample.torrent")
    try torrent.write(to: replacement)
    try require(try await queue.importTorrent(replacement) == key, "duplicate Magnet fallback")
    queue.start(key)
    queue.rehash(key)
    try require(
      queue.job(key)?.phase == .configure && queue.job(key)?.magnet == nil &&
        queue.job(key)?.bookmark != nil && !queue.isRunning(key),
      "Magnet lost the chosen folder or bypassed selection")

    // A journal snapshot taken before process death must not start a verification crash loop.
    let journalFile = journal.appendingPathComponent("queue.json")
    queue = nil
    var state = try JSONSerialization.jsonObject(with: Data(contentsOf: journalFile)) as! [String: Any]
    var jobs = state["jobs"] as! [[String: Any]]
    jobs[0]["phase"] = JobPhase.verifying.rawValue
    jobs[0]["readyToExport"] = true
    state["jobs"] = jobs
    state["active"] = [["id": key.uuidString, "stage": ExportStage.readingBack.rawValue, "percent": 76]]
    try JSONSerialization.data(withJSONObject: state).write(to: journalFile, options: .atomic)
    for _ in 0..<2 {
      queue = TransferQueue(root: journal)
      queue.load()
      guard let saved = queue.job(key), saved.phase == .failed, !queue.hasWorkers,
        saved.readyToExport == true, saved.diagnostics?.count == 3, saved.failureStage == .saving,
        saved.diagnosticText.contains("session.interrupted"),
        saved.diagnosticText.contains("読み戻し 76%"), !saved.diagnosticText.contains(root.path)
      else { throw TransferError("verification crash loop or missing diagnostics") }
      queue = nil
    }
    queue = TransferQueue(root: journal)
    queue.load()
    try await queue.remove(key, staging: true)
    print("OK: Magnet folder, timeout, same-hash fallback and interrupted verification diagnostics")
    print("OK: legacy migration, protected Staging cleanup and private Magnet diagnostics after retry/restart")
  }

  @MainActor static func checkClearCompletedAndProxyIPC() async throws {
    // 1. Validate checkProxy rejects port 0 before spawning a worker and fails closed
    // through the signed sandboxed worker on an unused local port.
    do {
      try await TransferSession.checkProxy(port: 0)
      throw TransferError("checkProxy accepted port 0")
    } catch let failure as TransferError where failure.message.contains("ポートが不正") {}

    do {
      try await TransferSession.checkProxy(port: 1)
      throw TransferError("checkProxy succeeded against closed port 1")
    } catch let failure as TransferError {
      try require(failure.message.contains("127.0.0.1:1"), "unexpected checkProxy message: \(failure.message)")
    }

    // 2. Validate exportReceipt(_:), exportSummary persistence, and clearCompleted().
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent("clear-completed-" + UUID().uuidString)
    try fm.createDirectory(at: root, withIntermediateDirectories: false)
    defer { try? fm.removeItem(at: root) }
    let journal = root.appendingPathComponent("journal")
    let output = root.appendingPathComponent("output")
    try fm.createDirectory(at: output, withIntermediateDirectories: false)

    let dataA = Data("completed payload".utf8)
    let rawA = Self.encoded("DoneItem", [("done.txt", dataA)])
    let metaA = try TorrentMetadata(rawA)
    let torrentA = root.appendingPathComponent("done.torrent")
    try rawA.write(to: torrentA)

    let dataB = Data("paused payload".utf8)
    let rawB = Self.encoded("KeepItem", [("keep.txt", dataB)])
    let torrentB = root.appendingPathComponent("keep.torrent")
    try rawB.write(to: torrentB)

    let queue = TransferQueue(root: journal)
    queue.load()
    var settings = QueueSettings()
    settings.concurrency = 1
    settings.discovery = false
    try queue.applySettings(settings)

    let idA = try await queue.importTorrent(torrentA)
    let idB = try await queue.importTorrent(torrentB)
    let stageA = try TransferSession.shared.appendingPathComponent(idA.uuidString.lowercased())
    defer { try? fm.removeItem(at: stageA) }
    let payloadA = stageA.appendingPathComponent("payload")
    try fm.createDirectory(at: payloadA, withIntermediateDirectories: true)
    let stagedFileA = payloadA.appendingPathComponent(metaA.files[0].storageName)
    try dataA.write(to: stagedFileA)
    try require(chmod(stagedFileA.path, 0o600) == 0, "staging mode")

    // Use a loopback URL rejected by the production network policy and disable
    // discovery. An announce URL is outside the hashed info dictionary.
    let tracker = "http://127.0.0.1:1/announce"
    let fixture = Data("d8:announce\(tracker.utf8.count):\(tracker)".utf8) + rawA.dropFirst()
    try fixture.write(to: queue.inputURL(idA))
    try await queue.configure(idA, metadata: metaA, selection: [0], folder: output, up: 0, down: 0)
    queue.planSeed(idA, limit: .hour)
    try require(queue.plannedSeeds[idA] == .hour, "missing seed intent")
    try await wait(queue, id: idA) { _ in queue.seedSessions[idA] != nil || !queue.isRunning(idA) }
    try require(queue.seedSessions[idA]?.limit == .hour && queue.plannedSeeds.isEmpty,
      "saved job did not start requested seed")
    queue.pause(idA)
    try await wait(queue, id: idA) { $0.phase == .complete && !queue.isRunning(idA) }

    try require(queue.job(idA)?.message == "シードを停止しました。", "lost manual stop reason")
    #if SUIMYAKU_CHECKS
      let initial = queue.job(idA)!.uploaded
      let total = queue.totals.seeded
      queue.seedPollFixture = WorkerStatus(version: 1, jobID: idA.uuidString, result: "seeding",
        Completed: 0, Uploaded: 1234, Downloaded: 0, Peers: 1, PeerAddresses: nil,
        TrackerHost: nil, TrackerState: nil, torrentBytes: nil)
      queue.startSeed(idA, limit: .hour)
      try await wait(queue, id: idA) { !queue.isRunning($0.id) }
      queue.seedPollFixture = nil
      try require(queue.job(idA)?.message?.contains("1時間") == true && queue.totals.seeded == total + 1234
        && queue.job(idA)?.uploaded == initial + 1234, "lost final upload or hour stop reason")
    #endif
    try require(queue.completedRemovableIDs.count == 1, "expected 1 removable completed job")
    guard let summary = queue.job(idA)?.exportSummary else {
      throw TransferError("completed job missing exportSummary")
    }
    guard let receipt = try await queue.exportReceipt(idA) else {
      throw TransferError("exportReceipt returned nil for completed job")
    }
    try require(receipt.summary == summary && receipt.digests.count == 1, "receipt summary mismatch")

    settings.concurrency = 2
    queue.setLimits(idA, down: 42, up: 11)
    try require(queue.job(idA)?.downLimit == 0 && queue.job(idA)?.upLimit == 11, "saved seed limits")
    settings.upKiB = 100
    settings.downKiB = 200
    try queue.applySettings(settings)
    queue.startSeed(idA, limit: .hour)
    try require(!queue.canRemove([idA, idB]), "allowed active batch")
    var refused = false
    do { try await queue.removeFromList([idA, idB]) } catch { refused = true }
    try require(refused && queue.jobs.count == 2, "partially deleted active selection")
    try await wait(queue, id: idA) { _ in queue.metrics[idA]?.exportStage == nil
      && queue.metrics[idA] != nil || !queue.isRunning(idA) }
    try require(queue.isRunning(idA) && queue.seedSessions[idA] != nil,
      "seed worker failed: \(queue.notice ?? "no status")")
    try require(queue.completedRemovableIDs.isEmpty && queue.limits(for: idA)?.down == 0,
      "active seed removable or has down share")
    try require(queue.limits(for: idA) == WorkerLimits(down: 0, up: 11 * 1024) && queue.seedingOnly,
      "seed lost its individual cap or direction")
    queue.setLimits(idA, down: 30, up: 8)
    try require(queue.limits(for: idB) == WorkerLimits(down: 200 * 1024, up: 92 * 1024), "live seed cap")
    queue.setLimits(idA, down: 30, up: 0)
    try require(queue.limits(for: idB) == WorkerLimits(down: 200 * 1024, up: 50 * 1024), "incorrect seed bandwidth")
    try require(!fm.fileExists(atPath: stageA.path), "seed recreated staging")
    let now = Calendar.current.dateComponents([.hour,.minute], from: Date())
    let minute = now.hour! * 60 + now.minute!
    settings.daily = DailyBandwidth(start: (minute + 1380) % 1440, end: (minute + 60) % 1440,
      downKiB: 80, upKiB: 40)
    settings.reduceUpdates = true
    try queue.applySettings(settings)
    try require(queue.limits(for: idB) == WorkerLimits(down: 80 * 1024, up: 20 * 1024)
      && queue.seedSessions[idA] != nil, "scheduled limits or live seed interrupted")
    try await Task.sleep(for: .milliseconds(1000))
    try require(queue.isRunning(idA), "worker failed with live limits")
    queue.checkpoint()
    let crashRoot = root.appendingPathComponent("interrupted")
    try fm.createDirectory(at: crashRoot, withIntermediateDirectories: true)
    try fm.copyItem(at: journal.appendingPathComponent("queue.json"), to: crashRoot.appendingPathComponent("queue.json"))
    let recovered = TransferQueue(root: crashRoot)
    recovered.load()
    try require(recovered.settings == settings && recovered.job(idA)?.phase == .complete && !recovered.hasWorkers, "restarted a seed automatically")
    guard let mount = try output.resourceValues(forKeys: [.volumeURLKey]).volume else { throw ProbeError.content }
    try require(queue.job(idA)?.destinationMount == mount.standardizedFileURL.path, "missing seed mount")
    NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.willUnmountNotification, object: nil,
      userInfo: [NSWorkspace.volumeURLUserInfoKey: mount])
    try require(queue.job(idA)?.phase == .complete, "unmount did not cancel synchronously")
    try await wait(queue, id: idA) { $0.phase == .complete && !queue.isRunning(idA) }
    try require(queue.job(idA)?.message?.contains("取り出し") == true, "lost unmount reason")
    let file = output.appendingPathComponent("DoneItem/done.txt")
    queue.startSeed(idA, limit: .manual)
    try await wait(queue, id: idA) { _ in queue.seedSessions[idA] != nil || !queue.isRunning(idA) }
    try require(queue.isRunning(idA), "seed restart failed")
    try Data(repeating: 9, count: dataA.count).write(to: file, options: .atomic)
    try await wait(queue, id: idA) { $0.phase == .complete && !queue.isRunning(idA) }
    try require(queue.notice != nil && !fm.fileExists(atPath: stageA.path), "change did not halt seed")
    queue.notice = nil
    queue.startSeed(idA, limit: .ratio)
    try await wait(queue, id: idA) { $0.phase == .complete && !queue.isRunning(idA) }
    try require(try Data(contentsOf: file) != dataA && queue.notice != nil, "seed repaired or accepted changed output")
    try dataA.write(to: file)
    try await queue.clearCompleted([idB])
    try require(queue.job(idA) != nil && queue.job(idB) != nil, "removed an unconfirmed or unfinished job")
    // Simulate leaving the confirmation open until another transfer finishes.
    let confirmed = queue.completedRemovableIDs
    try require(confirmed == [idA], "unexpected clear candidates")
    let lateTorrent = root.appendingPathComponent("later.torrent")
    let lateData = Self.encoded("Later", [("later.txt", dataB)])
    try lateData.write(to: lateTorrent)
    let later = try await queue.importTorrent(lateTorrent)
    let laterStage = try TransferSession.shared.appendingPathComponent(later.uuidString.lowercased())
    defer { try? fm.removeItem(at: laterStage) }
    let laterPayload = laterStage.appendingPathComponent("payload")
    let laterMeta = try TorrentMetadata(lateData)
    try fm.createDirectory(at: laterPayload, withIntermediateDirectories: true)
    let laterFile = laterPayload.appendingPathComponent(laterMeta.files[0].storageName)
    try dataB.write(to: laterFile)
    try require(chmod(laterFile.path, 0o600) == 0, "late staging mode")
    try await queue.configure(later, metadata: laterMeta, selection: [0], folder: output, up: 0, down: 0)
    try await wait(queue, id: later) { $0.phase == .complete && !queue.isRunning(later) }
    try require(queue.completedRemovableIDs == [idA, later], "second job did not become removable")
    try await queue.clearCompleted(confirmed)
    try require(try queue.completedRemovableIDs == [later] && queue.job(later)?.canSeed == true
      && ExportReceipt.read(ExportReceipt.location(journal, later))?.final != nil,
      "removed a job or receipt completed after confirmation opened")
    print("OK: clearCompleted preserved a later completion, its receipt and seed eligibility")
    try await queue.clearCompleted(queue.completedRemovableIDs)
    try require(queue.completedRemovableIDs.isEmpty, "clearCompleted left removable jobs")
    try require(queue.job(idA) == nil && queue.job(idB) != nil, "clearCompleted removed wrong job")
    try require(queue.history.contains { $0.id == idA }, "clearCompleted erased download history")
    let savedFile = output.appendingPathComponent("DoneItem/done.txt")
    try require(try Data(contentsOf: savedFile) == dataA, "clearCompleted touched saved output")
    try require(
      !fm.fileExists(atPath: ExportReceipt.location(journal, idA).path),
      "clearCompleted left orphaned export receipt"
    )
    let idC = try await queue.importTorrent(torrentA)
    let stageB = try TransferSession.shared.appendingPathComponent(idB.uuidString.lowercased())
    defer { try? fm.removeItem(at: stageB) }
    try fm.createDirectory(at: stageB, withIntermediateDirectories: true)
    let marker = stageB.appendingPathComponent("marker")
    try dataB.write(to: marker)
    try require(!queue.canRemove([idB, idA]), "included stale selection")
    try await queue.removeFromList([idB, idC])
    try require(queue.jobs.isEmpty && queue.history.contains { $0.id == idA }, "batch list removal lost history")
    try require(try Data(contentsOf: marker) == dataB && Data(contentsOf: savedFile) == dataA, "batch removed payloads")
    print("OK: seed IPC, stop/restart, change detection, bandwidth, interrupted journal and batch list removal")
    print("OK: checkProxy worker IPC fail-closed, exportReceipt provenance, and clearCompleted")
  }
}
