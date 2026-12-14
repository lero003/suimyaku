import AppKit
import CryptoKit
import Darwin
import Foundation
import Observation
import os

@main struct TransferChecks {
  static func require(_ ok: Bool, _ message: String) throws {
    if !ok { throw TransferError(message) }
  }
  static func expectError(_ message: String, _ operation: () throws -> Void) throws {
    do { try operation() } catch { return }
    throw TransferError(message)
  }
  static func encoded(_ name: String, _ members: [(String, Data)]) -> Data {
    func field(_ bytes: Data) -> Data { Data("\(bytes.count):".utf8) + bytes }
    func text(_ s: String) -> Data { field(Data(s.utf8)) }
    let payload = members.reduce(into: Data()) { $0.append($1.1) }
    let hashes = stride(from: 0, to: payload.count, by: 4).reduce(into: Data()) {
      $0.append(contentsOf: Insecure.SHA1.hash(data: payload[$1..<min($1 + 4, payload.count)]))
    }
    var info = Data("d5:filesl".utf8)
    for (path, data) in members {
      info += Data("d6:lengthi\(data.count)e4:pathl".utf8) + text(path) + Data("ee".utf8)
    }
    info += Data("e".utf8)
    info +=
      text("name") + text(name) + Data("12:piece lengthi4e6:pieces".utf8) + field(hashes)
      + Data("e".utf8)
    return Data("d4:info".utf8) + info + Data("e".utf8)
  }
  static func hybrid(_ payload: Data) -> Data {
    let sha256 = Data(SHA256.hash(data: payload))
    let sha1 = Data(Insecure.SHA1.hash(data: payload))
    var raw = Data("d4:infod9:file treed6:hybridd0:d6:lengthi".utf8)
    raw += Data("\(payload.count)e11:pieces root32:".utf8) + sha256
    raw += Data(
      "eee6:lengthi\(payload.count)e12:meta versioni2e4:name6:hybrid12:piece lengthi16384e6:pieces20:"
        .utf8)
    return raw + sha1 + Data("ee".utf8)
  }
  @MainActor static func wait(
    _ queue: TransferQueue, id: UUID, line: Int = #line, until predicate: (TransferJob) -> Bool
  ) async throws {
    let deadline = ContinuousClock.now + .seconds(45)
    while ContinuousClock.now < deadline {
      guard let job = queue.job(id) else { throw TransferError("missing job") }
      if predicate(job) { return }
      if job.phase == .failed { throw TransferError(job.message ?? "failed job") }
      try await Task.sleep(for: .milliseconds(75))
    }
    let job = queue.job(id)
    let tick = queue.metrics[id]
    throw TransferError("timeout at line \(line): \(job?.phase.rawValue ?? "absent") "
      + "running=\(queue.isRunning(id)) status=\(tick != nil) completed=\(job?.completed ?? -1)/\(job?.total ?? -1) "
      + "ready=\(job?.readyToExport == true) published=\(job?.published == true)")
  }
  @MainActor static func run() async throws {
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent("transfer-test-" + UUID().uuidString)
    try fm.createDirectory(at: root, withIntermediateDirectories: false)
    defer { try? fm.removeItem(at: root) }
    try checkClonePolicy(root)
    try checkReceipt(root)
    try await checkHybrid(root)
    try await checkMagnetDestination(root)
    #if SUIMYAKU_CHECKS
      try await checkMagnetRetry(root)
      try await checkMagnetAutoReceive(root)
    #endif
    let members = [
      ("first.txt", Data("aa".utf8)), ("middle.txt", Data("bbbb".utf8)),
      ("last.txt", Data("ccc".utf8)),
    ]
    let raw = encoded("Bundle", members)
    let m = try TorrentMetadata(raw)
    let padded = Data([0]) + raw
    try require(try TorrentMetadata(padded.dropFirst()).hash == m.hash, "nonzero Data slice")
    let url = "magnet:?xt=urn:btih:" + m.hash
    try require(try MagnetInput(url + "&dn=").name == m.hash, "empty magnet name")
    for name in ["a%00b", "a%E2%80%AEb", String(repeating: "a", count: 256)] {
      try expectError("unsafe magnet display name") { _ = try MagnetInput(url + "&dn=" + name) }
    }
    let tiers = Data("d8:announce18:https://example.jp13:announce-listllee".utf8) + raw.dropFirst()
    try require(
      try TorrentMetadata(tiers).trackers == [["https://example.jp"]], "empty tracker tier")
    try require(m.files.count == 3 && m.size == 9 && m.hashes.count == 60, "incorrect file layout")
    for bad in ["..", "/bad", "a/b", "bad\u{202e}txt"] {
      try expectError("accepted unsafe name") {
        _ = try TorrentMetadata(encoded("Bundle", [(bad, Data([0]))]))
      }
    }
    try expectError("accepted colliding filenames") {
      _ = try TorrentMetadata(encoded("Bundle", [("A", Data([1])), ("a", Data([2]))]))
    }
    try expectError("accepted excess nesting") {
      _ = try TorrentMetadata(Data(repeating: 108, count: 66) + Data(repeating: 101, count: 66))
    }
    let input = root.appendingPathComponent("fixture.torrent")
    try raw.write(to: input)
    let journal = fm.temporaryDirectory.appendingPathComponent("journal-" + UUID().uuidString)
    defer { try? fm.removeItem(at: journal) }
    var queue: TransferQueue! = TransferQueue(root: journal)
    queue.load()
    var settings = QueueSettings()
    settings.concurrency = 1
    settings.discovery = false
    settings.peerEncryption = .required
    try queue.applySettings(settings)
    let id = try await queue.importTorrent(input)
    try require(try await queue.importTorrent(input) == id, "duplicate import")
    let staging = try TransferSession.shared.appendingPathComponent(id.uuidString.lowercased())
    defer { try? fm.removeItem(at: staging) }
    let payload = staging.appendingPathComponent("payload")
    try fm.createDirectory(at: payload, withIntermediateDirectories: true)
    for (f, (_, data)) in zip(m.files, members) {
      let path = payload.appendingPathComponent(f.storageName)
      try data.write(to: path)
      try require(chmod(path.path, 0o600) == 0, "staging mode")
    }
    // If the journal cannot commit a removal, the job and its payload must survive.
    let queueFile = journal.appendingPathComponent("queue.json")
    let validJournal = journal.appendingPathComponent("backup.json")
    try fm.moveItem(at: queueFile, to: validJournal)
    try fm.createDirectory(at: queueFile, withIntermediateDirectories: false)
    var rejected = false
    do { try await queue.remove(id, staging: true) } catch { rejected = true }
    try require(rejected, "accepted deletion without persisting the queue")
    try require(
      queue.job(id) != nil
        && fm.fileExists(atPath: payload.appendingPathComponent(m.files[1].storageName).path),
      "failed queue write discarded a job or payload")
    try fm.removeItem(at: queueFile)
    try fm.moveItem(at: validJournal, to: queueFile)
    queue.pause(id)
    try require(queue.job(id)?.phase == .configure, "paused an unconfigured job")
    let volume = ProcessInfo.processInfo.environment["SUIMYAKU_TEST_VOLUME"].map {
      URL(fileURLWithPath: $0)
    }
    let output = (volume ?? root).appendingPathComponent("output-" + UUID().uuidString)
    defer { try? fm.removeItem(at: output) }
    try fm.createDirectory(at: output, withIntermediateDirectories: false)
    if volume != nil {
      var a = stat()
      var b = stat()
      try require(
        stat(staging.path, &a) == 0 && stat(output.path, &b) == 0 && a.st_dev != b.st_dev,
        "test needs two volumes")
      if ProcessInfo.processInfo.environment["SUIMYAKU_EXPECT_LOW_SPACE"] == "1" {
        do {
          try await queue.configure(id, metadata: m, selection: [1], folder: output, up: 0, down: 0)
        } catch let failure as TransferError {
          try require(
            failure.message.contains("容量不足") && failure.message.contains("2147483648")
              && fm.fileExists(atPath: payload.path), "low space retained original")
          print("OK: low-space APFS destination rejected; job payload retained")
          return
        }
        throw TransferError("low-space volume accepted")
      }
    }
    try checkSavedSeed(root, destination: output)
    let second = root.appendingPathComponent("second")
    try fm.createDirectory(at: second, withIntermediateDirectories: false)
    let original = payload.appendingPathComponent(m.files[0].storageName)
    try Data("zz".utf8).write(to: original)
    try expectError("accepted corrupt adjacent piece") {
      try VerifiedExport.run(
        metadata: m, selected: [1], staging: staging, privateRoot: journal, destination: second
      ) { _ in }
    }
    try fm.removeItem(at: original)
    try fm.createSymbolicLink(at: original, withDestinationURL: input)
    try expectError("followed source symlink") {
      try VerifiedExport.run(
        metadata: m, selected: [1], staging: staging, privateRoot: journal, destination: second
      ) { _ in }
    }
    try require(
      try fm.contentsOfDirectory(atPath: second.path).isEmpty, "published failed verification")
    try fm.removeItem(at: original)
    try members[0].1.write(to: original)
    let hybridContent = Data("hybrid fixture".utf8)
    let hybridRaw = hybrid(hybridContent)
    let hybridMeta = try TorrentMetadata(hybridRaw)
    try require(hybridMeta.v2Hash == hex(SHA256.hash(data: hybridMeta.rawInfo)), "hybrid hash")
    let hybridInput = root.appendingPathComponent("hybrid.torrent")
    try hybridRaw.write(to: hybridInput)
    let next = try await queue.importTorrent(hybridInput)
    let hybridStage = try TransferSession.shared.appendingPathComponent(
      next.uuidString.lowercased())
    defer { try? fm.removeItem(at: hybridStage) }
    let hybridPayload = hybridStage.appendingPathComponent("payload")
    try fm.createDirectory(at: hybridPayload, withIntermediateDirectories: true)
    try hybridContent.write(
      to: hybridPayload.appendingPathComponent(hybridMeta.files[0].storageName))
    try await queue.configure(id, metadata: m, selection: [1], folder: output, up: 0, down: 0)
    try await queue.configure(next, metadata: hybridMeta, selection: [0], folder: output, up: 0, down: 0)
    queue.prioritize(next)
    try require(
      queue.jobs.first?.id == next && !queue.isRunning(next) && queue.job(next)?.phase == .queued,
      "queue priority or concurrency")
    let occupied = output.appendingPathComponent("hybrid")
    try Data("existing".utf8).write(to: occupied, options: .withoutOverwriting)
    let pendingPause = try StagingDirectory.existingPayload(in: TransferSession.shared, id: id)
    queue.pause(id)
    try await wait(queue, id: id) { _ in !queue.isRunning(id) }
    var opened: [URL] = []
    try await queue.presentStaging(pendingPause) { opened.append($0); return true }
    try require(opened.map(\.path) == [payload.path], "pause changed Finder target")
    try await wait(queue, id: next) { $0.phase == .failed && !queue.isRunning(next) }
    try await checkFinderRelease(queue, id: id, payload: payload)
    queue = nil
    queue = TransferQueue(root: journal)
    queue.load()
    guard let stopped = queue.job(next) else { throw TransferError("missing stopped transfer") }
    #if SUIMYAKU_CHECKS
      var startedWorker = false
      queue.onReceive = { if $0 == next { startedWorker = true } }
    #endif
    try require(stopped.failureStage == .checkingName && stopped.canRenameAfterConflict
      && stopped.message?.contains("保持") == true && stopped.message?.contains("errno") == false
      && stopped.diagnosticText.contains("export.check-name"), "lost name conflict on restart")
    let pendingCompletion = try StagingDirectory.existingPayload(in: TransferSession.shared, id: next)
    try await queue.configure(next, metadata: hybridMeta, selection: [0], folder: output,
      up: 0, down: 0, outputName: "hybrid-renamed")
    try require(queue.job(next)?.readyToExport == true && queue.job(next)?.failureStage == nil,
      "rename discarded the export checkpoint or retained failure")
    try await wait(queue, id: next) { $0.phase == .complete && !queue.isRunning(next) }
    try require(
      queue.job(next)?.stagingCleared == true && !fm.fileExists(atPath: hybridStage.path),
      "hybrid staging cleanup")
    try require(
      try Data(contentsOf: output.appendingPathComponent("hybrid-renamed")) == hybridContent
        && Data(contentsOf: occupied) == Data("existing".utf8)
        && queue.job(next)?.downloaded == stopped.downloaded, "hybrid export after rename")
    #if SUIMYAKU_CHECKS
      try require(!startedWorker, "rename started a receive worker")
      queue.onReceive = nil
    #endif
    print("OK: name conflict persisted across restart, renamed without discarding data or replacing output")
    queue.pause(next)
    queue.start(next)
    try require(
      queue.job(next)?.phase == .complete && !queue.isRunning(next), "restarted complete job")
    try await queue.presentStaging(pendingCompletion) { opened.append($0); return true }
    try await queue.remove(next, staging: true)
    try await queue.presentStaging(pendingCompletion) { opened.append($0); return true }
    try require(opened.count == 1, "opened completed or removed job")
    print("OK: pending Finder request survives pause, stops at completion and removal")
    // Open a fresh queue to check persisted pause and orphaned private snapshot recovery.
    let orphan = journal.appendingPathComponent("verify-" + UUID().uuidString)
    try fm.createDirectory(at: orphan, withIntermediateDirectories: false)
    queue = nil
    queue = TransferQueue(root: journal)
    queue.load()
    try require(
      queue.job(id)?.phase == .paused && !fm.fileExists(atPath: orphan.path),
      "pause or private snapshot recovery")
    var savedEvents = 0
    var confirmedOnDisk = false
    queue.onEvent = { key, event in
      guard key == id, event == .saved else { return }
      savedEvents += 1
      let state = try? JSONDecoder().decode(Journal.self, from: Data(contentsOf: queueFile))
      let saved = state?.jobs.first { $0.id == id }
      confirmedOnDisk = saved?.phase == .complete && saved?.published == true && saved?.stagingCleared == true
        && state?.history?.first?.id == id
    }
    try require(queue.settings == settings, "lost encryption preference on restart")
    queue.rehash(id)
    try await wait(queue, id: id) { $0.phase == .paused && !queue.isRunning(id) }
    try require(queue.job(id)?.completed == 4, "rehash after verification settled: \(queue.job(id)?.completed ?? -1)/4")
    // The two halves of the selection share distinct pieces with either neighbor.
    for neighbor in [0, 2] {
      let url = payload.appendingPathComponent(m.files[neighbor].storageName)
      try Data(repeating: 0, count: members[neighbor].1.count).write(to: url)
      queue.rehash(id)
      try await wait(queue, id: id) { $0.phase == .paused && !queue.isRunning(id) }
      try require(queue.job(id)?.completed == 2 && queue.job(id)?.readyToExport == false,
        "corrupt boundary \(neighbor): \(queue.job(id)?.completed ?? -1)/4")
      try members[neighbor].1.write(to: url)
    }
    queue.rehash(id)
    try await wait(queue, id: id) { $0.phase == .paused && !queue.isRunning(id) }
    try require(queue.job(id)?.completed == 4, "restored boundaries")
    print("OK: partial rehash, selected bytes 4 → 2 → 2 → 4")
    try await queue.configure(id, metadata: m, selection: [0], folder: output, up: 0, down: 0)
    try require(queue.job(id)?.completed == 0, "stale bytes after reselection")
    queue.pause(id)
    try await wait(queue, id: id) { _ in !queue.isRunning(id) }
    try await queue.configure(id, metadata: m, selection: [1], folder: output, up: 0, down: 0)
    let published = output.appendingPathComponent("Bundle")
    try Data("existing".utf8).write(to: published, options: .withoutOverwriting)
    try await wait(queue, id: id) { $0.phase == .failed && !queue.isRunning(id) }
    try require(
      try Data(contentsOf: published) == Data("existing".utf8)
        && fm.fileExists(atPath: payload.path), "export failure removed original")
    try require(
      queue.job(id)?.diagnostics?.count == 1 && queue.job(id)?.readyToExport == true,
      "destination failure erased the receive checkpoint")
    try fm.removeItem(at: published)
    let selectedSource = payload.appendingPathComponent(m.files[1].storageName)
    try fm.removeItem(at: selectedSource)
    queue.start(id)
    try await wait(queue, id: id) { $0.phase == .failed && !queue.isRunning(id) }
    try require(
      queue.job(id)?.readyToExport != true && queue.job(id)?.completed == 0
        && queue.job(id)?.failureStage == .verifying && queue.job(id)?.canRenameAfterConflict == false,
      "missing source kept export shortcut")
    // No tracker or discovery in this fixture. Observe the worker resume and
    // verify the remaining pieces before restoring the fixture's missing bytes.
    queue.start(id)
    try await wait(queue, id: id) { $0.phase == .downloading && queue.metrics[id] != nil }
    var proxy = settings
    proxy.socks5Enabled = true
    try expectError("proxy enabled during transfer") { try queue.applySettings(proxy) }
    try require(!queue.settings.socks5Enabled, "proxy state changed under active worker")
    try fm.moveItem(at: queueFile, to: validJournal)
    try fm.createDirectory(at: queueFile, withIntermediateDirectories: false)
    var uncommitted = settings
    uncommitted.peerEncryption = .disabled
    try expectError("accepted unsaved policy") { try queue.applySettings(uncommitted) }
    try require(queue.settings.peerEncryption == .required && queue.job(id)?.phase == .downloading,
      "failed settings change weakened policy or restarted transfer")
    try fm.removeItem(at: queueFile)
    try fm.moveItem(at: validJournal, to: queueFile)
    for mode in [PeerEncryption.disabled, .enabled, .required] {
      settings.peerEncryption = mode
      try queue.applySettings(settings)
      try require(queue.job(id)?.phase == .queued && queue.activeWorkerCount == 1,
        "encryption change did not wait for previous worker teardown")
      try await wait(queue, id: id) { $0.phase == .downloading && queue.metrics[id] != nil }
      try require(queue.settings.peerEncryption == mode && queue.activeWorkerCount == 1,
        "incorrect reconnect after encryption change")
    }
    print("OK: encryption policy restored, reconnected once per setting change")
    settings.concurrency = 3
    try queue.applySettings(settings)
    try await wait(queue, id: id) { $0.phase == .downloading && queue.speeds[id]?.samples.last != nil }
    // Simulate a route recovery without modifying the Mac's network or sleeping it.
    queue.connectionChanged(available: true, now: .now - .seconds(21))
    try await wait(queue, id: id) { _ in queue.speeds[id] == nil }
    try await wait(queue, id: id) { $0.phase == .downloading && queue.speeds[id]?.samples.last != nil }
    try require(queue.activeWorkerCount == 1 && queue.settings == settings,
      "connection recovery replaced policy or launched overlapping workers")
    print("OK: stalled worker reconnected after simulated path restoration")
    let beforeLimit = queue.speeds[id]?.samples.last?.id ?? 0
    queue.setLimits(id, down: 3, up: 0)
    var live = settings
    live.downKiB = 9
    live.upKiB = 2
    try queue.applySettings(live)
    try require(queue.job(id)?.phase == .downloading && queue.limits(for: id) == WorkerLimits(down: 3072, up: 2048),
      "rate change requeued worker")
    // A poll may already be in flight. Wait for a second response after each change.
    try await wait(queue, id: id) { _ in (queue.speeds[id]?.samples.last?.id ?? 0) >= beforeLimit + 2 }
    let competingInput = root.appendingPathComponent("competing.torrent")
    let competingRaw = encoded("second", [("fixture", Data("unused".utf8))])
    try competingRaw.write(to: competingInput)
    let competitor = try await queue.importTorrent(competingInput)
    let secondStage = try TransferSession.shared.appendingPathComponent(competitor.uuidString.lowercased())
    defer { try? fm.removeItem(at: secondStage) }
    try await queue.configure(competitor, metadata: TorrentMetadata(competingRaw), selection: [0],
      folder: output, up: 0, down: 0)
    try await wait(queue, id: competitor) { $0.phase == .downloading && queue.metrics[competitor] != nil }
    try require(queue.limits(for: id) == WorkerLimits(down: 3072, up: 1024)
      && queue.limits(for: competitor) == WorkerLimits(down: 6144, up: 1024), "two live workers did not share")
    queue.setPresentation(visible: true, peerDetail: id)
    try require(queue.wantsPeers(id) && !queue.wantsPeers(competitor), "peer details not scoped to selection")
    try await wait(queue, id: id) { _ in queue.metrics[id]?.performance?.Window != nil }
    let window = queue.metrics[id]?.performance?.Window
    try require(window?.used != nil && window?.Ready == 0 && window?.Choked == 0 && window?.Requested == 0
      && queue.metrics[competitor]?.performance == nil, "invalid or cross-job receive window")
    queue.setPresentation(visible: true, peerDetail: competitor)
    try require(queue.metrics[id]?.performance == nil && queue.metrics[id]?.peerAddresses == [],
      "switch retained the old job's peer details")
    queue.setPresentation(visible: true, peerDetail: id)
    try require(queue.metrics[id]?.performance == nil, "quick return reused stale measurements")
    try await wait(queue, id: id) { _ in queue.metrics[id]?.performance?.Window != nil }
    queue.setPresentation(visible: true, peerDetail: competitor)
    try await wait(queue, id: competitor) { _ in queue.metrics[competitor]?.performance?.Window != nil }
    try require(queue.metrics[id]?.performance == nil, "late reply leaked previous window")
    queue.setPresentation(visible: false, peerDetail: competitor)
    try require(!queue.wantsPeers(competitor) && queue.metrics[competitor]?.performance == nil
      && queue.metrics[competitor]?.peerAddresses == [], "hidden peer details")
    let notified = OSAllocatedUnfairLock(initialState: false)
    let firstSample = withObservationTracking {
      queue.speeds[id]?.samples.last?.id ?? 0
    } onChange: {
      notified.withLock { $0 = true }
    }
    let started = SuspendingClock.now
    try await wait(queue, id: id) { _ in (queue.speeds[id]?.samples.last?.id ?? 0) >= firstSample + 2 }
    try require(queue.metrics[id]?.performance == nil, "hidden receive window remained active")
    print("OK: live receive window scoped to the visible job and cleared while hidden")
    if started.duration(to: .now) < .seconds(4) {
      try require(!notified.withLock { $0 }, "hidden progress notified before batch")
    }
    try require(queue.limits(for: id) == WorkerLimits(down: 3072, up: 1024), "visibility changed bandwidth")
    queue.setPresentation(visible: true, peerDetail: nil)
    try require(notified.withLock { $0 } && !queue.wantsPeers(id), "restore did not flush accumulated progress")
    let redundant = OSAllocatedUnfairLock(initialState: false)
    _ = withObservationTracking { queue.speeds[id] } onChange: { redundant.withLock { $0 = true } }
    queue.setPresentation(visible: true, peerDetail: nil)
    try require(!redundant.withLock { $0 }, "redundant foreground graph refresh")
    queue.pause(competitor)
    try await wait(queue, id: competitor) { _ in !queue.isRunning(competitor) }
    try require(queue.limits(for: id) == WorkerLimits(down: 3072, up: 2048),
      "paused worker kept part of the budget")
    try await queue.remove(competitor, staging: true)
    print("OK: dynamic bandwidth with two live workers, inactive graph sampling and pause")
    let beforeReset = queue.speeds[id]?.samples.last?.id ?? 0
    queue.setLimits(id, down: 0, up: 0)
    try queue.applySettings(settings)
    try require(queue.limits(for: id) == WorkerLimits(down: 0, up: 0), "unlimited reset")
    try await wait(queue, id: id) { _ in (queue.speeds[id]?.samples.last?.id ?? 0) >= beforeReset + 2 }
    // Simulate an external move during a real, peerless receive session.
    let moved = root.appendingPathComponent("moved-source")
    let neighbor = payload.appendingPathComponent(m.files[0].storageName)
    try fm.moveItem(at: neighbor, to: moved)
    queue.pause(id)
    try await wait(queue, id: id) { _ in !queue.isRunning(id) }
    try require(queue.speeds[id] == nil, "stale speed series")
    try members[1].1.write(to: selectedSource)
    queue.rehash(id)
    try await wait(queue, id: id) { $0.phase == .paused && !queue.isRunning(id) }
    try require(try queue.job(id)?.completed == 2 && queue.job(id)?.readyToExport != true
      && !fm.fileExists(atPath: published.path) && Data(contentsOf: moved) == members[0].1,
      "moved boundary published or lost")
    try members[0].1.write(to: neighbor)
    print("OK: moved live boundary detected on rehash, original retained, publication blocked")
    try Data("Finder".utf8).write(to: payload.appendingPathComponent(".DS_Store"))
    try require(chmod(selectedSource.path, 0o600) == 0, "staging mode")
    try require(try Data(contentsOf: selectedSource) == members[1].1, "fixture restoration failed")
    try require(savedEvents == 0, "save event before verification and publication")
    let receiptURL = ExportReceipt.location(journal, id)
    try Data("{broken".utf8).write(to: receiptURL)
    queue.start(id)
    try await wait(queue, id: id) { $0.phase == .complete && !queue.isRunning(id) }
    try require(
      queue.job(id)?.stagingCleared == true && !fm.fileExists(atPath: staging.path),
      "staging survived successful export")
    try require(queue.job(id)?.diagnostics?.count == 2, "retry erased history")
    try require(queue.job(id)?.partialSelection == true && queue.job(id)?.canSeed == false,
      "partial save offered seeding")
    queue.startSeed(id, limit: .manual)
    try require(!queue.isRunning(id), "started seed for known partial selection")
    let shares = QueueSettings.bandwidthShares(globalKiB:capsKiB:)
    try require(shares(1, [0, 0, 0]) == [341, 341, 341], "aggregate bandwidth")
    try require(shares(9, [1, 0, 0]) == [1024, 4096, 4096], "redistribute capped share")
    try require(shares(12, [0, 5, 1]) == [6144, 5120, 1024], "successive capped shares")
    try require(shares(9, [2, 1]) == [2048, 1024], "all capped")
    try require(shares(0, [0, 1]) == [0, 1024] && shares(9, [0]) == [9216], "single or unlimited")
    try require(shares(1, Array(repeating: 0, count: 8)) == Array(repeating: 128, count: 8),
      "minimum bandwidth with eight jobs")
    try require(
      try fm.contentsOfDirectory(atPath: published.path) == ["middle.txt"], "incorrect selection")
    let file = published.appendingPathComponent("middle.txt")
    try require(try Data(contentsOf: file) == members[1].1, "export corruption")
    try require(getxattr(file.path, "com.apple.quarantine", nil, 0, 0, 0) > 0, "missing quarantine")
    let savedReceipt = try Data(contentsOf: receiptURL)
    try Data("{broken".utf8).write(to: receiptURL)
    queue.rehash(id)
    try await wait(queue, id: id) { $0.phase == .failed && !queue.isRunning(id) }
    try require(
      queue.job(id)?.published == true && !fm.fileExists(atPath: staging.path),
      "unreadable published receipt recreated staging")
    try savedReceipt.write(to: receiptURL, options: .atomic)
    queue.rehash(id)
    try require(queue.job(id)?.canPause == true, "saved-file rehash cannot be stopped")
    queue.pause(id)
    try await wait(queue, id: id) { $0.phase == .complete && !queue.isRunning(id) }
    queue.rehash(id)
    try await wait(queue, id: id) { $0.phase == .complete && !queue.isRunning(id) }
    try require(!fm.fileExists(atPath: staging.path), "saved output verification recreated staging")
    try require(savedEvents == 1 && confirmedOnDisk, "early, missing or duplicate save event after rehash")
    queue = nil
    queue = TransferQueue(root: journal)
    queue.onEvent = { key, event in if key == id && event == .saved { savedEvents += 1 } }
    queue.load()
    try require(!queue.hasWorkers && queue.job(id)?.phase == .complete && savedEvents == 1,
      "restart replayed a completed save")
    print("OK: one save event after journal commit, none on failure, rehash or normal restart")
    // Simulate an interruption after publication and before the final queue checkpoint.
    queue = nil
    var state =
      try JSONSerialization.jsonObject(with: Data(contentsOf: queueFile)) as! [String: Any]
    var jobs = state["jobs"] as! [[String: Any]]
    // Journal already committed a user-requested removal before process exit.
    let removedID = UUID()
    let removedStage = try TransferSession.shared.appendingPathComponent(
      removedID.uuidString.lowercased())
    try fm.createDirectory(at: removedStage, withIntermediateDirectories: false)
    defer { try? fm.removeItem(at: removedStage) }
    state["pendingRemovals"] = [["id": removedID.uuidString, "staging": true]]
    jobs[0]["stagingCleared"] = false
    jobs[0]["phase"] = JobPhase.cleanup.rawValue
    state["jobs"] = jobs
    try JSONSerialization.data(withJSONObject: state).write(to: queueFile, options: .atomic)
    queue = TransferQueue(root: journal)
    queue.load()
    try await wait(queue, id: id) { $0.phase == .complete && !queue.isRunning(id) }
    try require(
      queue.job(id)?.stagingCleared == true && !fm.fileExists(atPath: removedStage.path),
      "interrupted cleanup recovery")
    try require(queue.history.map(\.id) == [id, next], "lost, duplicated or reordered history")
    let priorNotice = queue.notice
    try fm.moveItem(at: queueFile, to: validJournal)
    try fm.createDirectory(at: queueFile, withIntermediateDirectories: false)
    try expectError("history write failure ignored") { try queue.clearHistory() }
    try require(queue.history.map(\.id) == [id, next] && queue.notice == priorNotice,
      "failed history deletion lost records or notified the parent window")
    try fm.removeItem(at: queueFile)
    try fm.moveItem(at: validJournal, to: queueFile)
    try queue.clearHistory()
    try require(queue.history.isEmpty && queue.job(id) != nil && fm.fileExists(atPath: file.path),
      "clear history affected jobs or output")
    let cleared = try JSONSerialization.jsonObject(with: Data(contentsOf: queueFile)) as! [String: Any]
    try require(cleared["history"] == nil, "history remained in journal")
    state.removeValue(forKey: "history")
    state.removeValue(forKey: "pendingRemovals")
    // Migrate an old published job without a receipt. A modified destination
    // must keep the only verified original until the user restores the saved file.
    queue = nil
    try fm.createDirectory(at: payload, withIntermediateDirectories: true)
    for (f, member) in zip(m.files, members) {
      try member.1.write(to: payload.appendingPathComponent(f.storageName))
    }
    try fm.removeItem(at: ExportReceipt.location(journal, id))
    jobs[0].removeValue(forKey: "stagingCleared")
    jobs[0].removeValue(forKey: "readyToExport")
    jobs[0]["phase"] = JobPhase.seeding.rawValue
    state["jobs"] = jobs
    try JSONSerialization.data(withJSONObject: state).write(to: queueFile, options: .atomic)
    try Data("edit".utf8).write(to: file)
    queue = TransferQueue(root: journal)
    queue.load()
    try await wait(queue, id: id) { $0.phase == .failed && !queue.isRunning(id) }
    try require(fm.fileExists(atPath: payload.path), "migration discarded original after mismatch")
    try members[1].1.write(to: file)
    queue.start(id)
    try await wait(queue, id: id) { $0.phase == .complete && !queue.isRunning(id) }
    try require(!fm.fileExists(atPath: staging.path), "verified legacy original survived")
    try Data("edit".utf8).write(to: file)
    queue.rehash(id)
    try await wait(queue, id: id) { $0.phase == .failed && !queue.isRunning(id) }
    try require(
      queue.job(id)?.published == true && !fm.fileExists(atPath: staging.path),
      "modified saved output triggered download")
    try await queue.remove(id, staging: true)
    try require(try Data(contentsOf: file) == Data("edit".utf8), "modified user file removed")
    print(
      "OK: signed v1/hybrid, pause/restart, rehash, collision/retry, quarantine, automatic Staging cleanup and saved-file checks"
    )
  }
  @MainActor static func checkBulkQueueControls() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let queue = TransferQueue(root: root)
    queue.load()
    var settings = QueueSettings()
    settings.concurrency = 1
    settings.discovery = false
    try queue.applySettings(settings)

    let active = try await queue.importMagnet("magnet:?xt=urn:btih:" + String(repeating: "a", count: 40))
    let waiting = try await queue.importMagnet("magnet:?xt=urn:btih:" + String(repeating: "b", count: 40))
    try require(queue.isRunning(active) && !queue.isRunning(waiting), "one active transfer slot")
    let other = try await queue.importMagnet("magnet:?xt=urn:btih:" + String(repeating: "c", count: 40))
    let selected: Set<UUID> = [active, waiting]
    queue.pause(selected)
    try require(queue.job(active)?.phase == .paused && queue.job(waiting)?.phase == .paused
      && queue.job(other)?.phase == .queued, "selected pause changed a hidden transfer")
    queue.pause(other)
    queue.resume(selected)
    try require(queue.job(active)?.phase == .queued && queue.job(waiting)?.phase == .queued
      && queue.job(other)?.phase == .paused && queue.activeWorkerCount == 1,
      "selected resume crossed selection or duplicated a worker")
    queue.pause([])
    queue.resume([])
    try require(queue.job(active)?.phase == .queued && queue.job(other)?.phase == .paused,
      "empty selection changed the queue")
    print("OK: selected pause/resume isolates unselected transfers and preserves the slot limit")
    queue.pauseAll()
    try require(queue.jobs.allSatisfy { $0.phase == .paused }, "pause queued and active transfers")
    try require(queue.canResumeAny, "resume while the previous worker is stopping")
    queue.resumeAll()
    try require(queue.jobs.allSatisfy { $0.phase == .queued }, "resume skipped the stopping worker")
    try require(queue.activeWorkerCount == 1, "duplicate worker before teardown")
    // Cancel before yielding so this test uses no tracker, staging, or worker process.
    queue.pauseAll()
    try await wait(queue, id: active) { _ in !queue.hasWorkers }

    queue.setPriority(.low, for: [active])
    queue.setPriority(.high, for: [waiting])
    queue.resumeAll()
    try require(queue.isRunning(waiting) && !queue.isRunning(active), "priority ignored")
    queue.setPriority(.normal, for: [active, waiting])
    try require(queue.isRunning(waiting) && queue.jobs.allSatisfy { $0.queuePriority == .normal },
      "priority change interrupted worker")
    queue.pauseAll()
    try await wait(queue, id: waiting) { _ in !queue.hasWorkers }
    queue.resumeAll()
    try require(queue.isRunning(active), "same-priority order changed")
    queue.pauseAll()
    try await wait(queue, id: active) { _ in !queue.hasWorkers }
    print("OK: queue priority, selection reset, stable order and non-preemption")
    try require(
      QueueSettings.maxFixedBasePort(for: 3) == 65533 && QueueSettings.maxFixedBasePort(for: 8) == 65528,
      "fixed port range must preserve three-slot settings and fit eight slots")
  }

  @MainActor static func checkWorkerStartup() async throws {
    // Endpoint setup errors must be returned before launching a child that
    // cannot receive a shutdown request.
    let invalid = FileManager.default.temporaryDirectory.appendingPathComponent(
      String(repeating: "x", count: 160))
    do {
      try await WorkerProbe.withWorker(shared: invalid) { @Sendable _, _ in
        throw TransferError("unexpected IPC connection")
      }
      throw TransferError("accepted an overlong socket path")
    } catch ProbeError.pathLength {}

    // A helper started after the controller has gone away gets one dial.
    let shared = try TransferSession.ipc
    try FileManager.default.createDirectory(at: shared, withIntermediateDirectories: true)
    // Serialize this intentionally unpaired launch with genuine handshakes.
    let lock = open(
      shared.appendingPathComponent(".ipc-start.lock").path,
      O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
    guard lock >= 0 else { throw OperationFailure("test.startup-lock") }
    defer { close(lock) }
    let deadline = ContinuousClock.now + .seconds(15)
    while flock(lock, LOCK_EX | LOCK_NB) != 0 {
      guard errno == EWOULDBLOCK, ContinuousClock.now < deadline else {
        throw OperationFailure("test.acquire-lock")
      }
      try await Task.sleep(for: .milliseconds(20))
    }
    let config = NSWorkspace.OpenConfiguration()
    config.createsNewApplicationInstance = true
    config.activates = false
    config.addsToRecentItems = false
    config.promptsUserIfNeeded = false
    let helperURL = Bundle.main.bundleURL.appendingPathComponent(
      "Contents/Helpers/SuimyakuWorker.app")
    let child = try await NSWorkspace.shared.openApplication(at: helperURL, configuration: config)
    let end = ContinuousClock.now + .seconds(4)
    while !child.isTerminated && ContinuousClock.now < end {
      try await Task.sleep(for: .milliseconds(50))
    }
    try require(child.isTerminated, "helper kept retrying an absent listener")
  }

  static func checkSocketCancellation() async throws {
    var pair: [Int32] = [-1, -1]
    guard socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0 else {
      throw OperationFailure("test.socketpair")
    }
    defer { close(pair[1]) }
    let socket = ProbeSocket(connection: pair[0])
    let task = Task { () -> String in try await socket.exchange("status") }
    try await Task.sleep(for: .milliseconds(100))
    let start = ContinuousClock.now
    task.cancel()
    do {
      _ = try await task.value
      throw TransferError("silent worker returned a response")
    } catch is CancellationError {}
    try require(start.duration(to: .now) < .seconds(2), "cancellation waited for IPC timeout")
  }

  @MainActor static func main() async {
    umask(0o077)
    do {
      let args = CommandLine.arguments
      if args.count == 3, args[1] == "--socks5-trial", let port = UInt16(args[2]), port != 0 {
        try await checkProxySockets(port)
        return
      }
      if args.count == 2, args[1] == "--external-clone" {
        runExternalClone()
        return
      }
      if args.count == 2, args[1] == "--journal-trial" {
        try await journalTrial()
        return
      }
      if args.count == 3, args[1] == "--check-exclusive-rename" {
        let folder = URL(fileURLWithPath: args[2])
        do {
          try TransferQueue.validateDestination(folder)
          let fd = open(folder.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
          guard fd >= 0 else { throw OperationFailure("test.open") }
          defer { close(fd) }
          let source = UUID().uuidString, target = UUID().uuidString
          guard mkdirat(fd, source, 0o700) == 0 else { throw OperationFailure("test.create") }
          guard renameatx_np(fd, source, fd, target, UInt32(RENAME_EXCL)) == 0
          else { throw OperationFailure("test.unsupported-rename-not-detected") }
          print("OK: volume supports exclusive rename")
        } catch let failure as TransferError where failure.message == DestinationVolume.exclusiveRenameError.message {
          print("OK: unsupported exclusive rename rejected before transfer")
        }
        return
      }
      if args.count == 3, args[1] == "--tight-volume" {
        try checkTightVolume(URL(fileURLWithPath: args[2]))
        return
      }
      if args.count == 3, args[1] == "--clone-trial", let mib = Int(args[2]), (1...1024).contains(mib) {
        try checkCloneExport(mebibytes: mib, in: FileManager.default.temporaryDirectory)
        return
      }
      if args.count == 2, args[1] == "--seed-read-trial" {
        try seedReadTrial()
        return
      }
      if args.count == 2, args[1] == "--fd-probe" {
        try await checkFileDescriptors()
        return
      }
      if args.count == 2, args[1] == "--idle-poll" {
        try await checkIdlePoll(upKiB: 0)
        try await checkIdlePoll(upKiB: 128)
        return
      }
      if args.count == 4, args[1] == "--soak", let seconds = Int(args[2]), let idle = Int(args[3]) {
        try await soak(seconds: seconds, idle: idle)
        return
      }
      if args.count == 4, args[1] == "--stress", let jobs = Int(args[2]), let count = Int(args[3]) {
        try await stress(jobs: jobs, count: count)
        return
      }
      if args.count == 4, ["--prepare-redirect", "--recover-redirect"].contains(args[1]) {
        try await RemountChecks(state: URL(fileURLWithPath: args[2]), volume: URL(fileURLWithPath: args[3]))
          .redirect(prepare: args[1] == "--prepare-redirect")
        return
      }
      if args.count == 4 {
        try RemountChecks(
          state: URL(fileURLWithPath: args[2]), volume: URL(fileURLWithPath: args[3])
        ).run(args[1])
        return
      }
      try require(args.count == 1, "unexpected test arguments")
      try checkPeerSettings()
      try checkActivity()
      try await checkPollCancellation()
      #if SUIMYAKU_CHECKS
        try await checkTrackerRotation()
      #endif
      try await checkJournalOrdering()
      try MetadataChecks.run()
      try checkPrivateStorage()
      try await checkStagingPrivacy()
      try await checkClearCompletedAndProxyIPC()
      try await checkBulkQueueControls()
      try await checkSeedSlots()
      try await checkWorkerStartup()
      try await checkSocketCancellation()
      try await run()
    } catch {
      FileHandle.standardError.write(Data("Transfer test failed: \(error)\n".utf8))
      exit(1)
    }
  }
}
