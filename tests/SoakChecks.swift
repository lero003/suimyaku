import Foundation

extension TransferChecks {
  @MainActor static func checkIdlePoll(upKiB: Int) async throws {
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try fm.createDirectory(at: root, withIntermediateDirectories: false)
    defer { try? fm.removeItem(at: root) }
    let queue = TransferQueue(root: root.appendingPathComponent("journal"))
    try queue.applySettings(QueueSettings(upKiB: upKiB, discovery: false))
    queue.setPresentation(visible: false, peerDetail: nil)
    let input = root.appendingPathComponent("idle.torrent")
    let data = hybrid(Data([1, 2, 3]))
    try data.write(to: input)
    let id = try await queue.importTorrent(input)
    try await queue.configure(id, metadata: TorrentMetadata(data), selection: [0], folder: root, up: 0, down: 0)
    try await wait(queue, id: id) { _ in (queue.metrics[id]?.waitingSeconds ?? 0) >= 38 }
    let samples = queue.speeds[id]?.samples ?? []
    let initial = samples.prefix(10).map(\.elapsed)
    let idle = samples.suffix(3).map(\.elapsed)
    try require(initial.count == 10 && initial.allSatisfy { $0 < 1.6 } && idle.allSatisfy { $0 >= 2.3 },
      "unexpected idle polling intervals")
    queue.setPresentation(visible: true, peerDetail: nil)
    try await wait(queue, id: id) { _ in queue.speeds[id]?.samples.last?.id != samples.last?.id }
    try require((queue.speeds[id]?.samples.last?.elapsed ?? 10) < 1.6, "foreground wake delayed")
    queue.pause(id)
    try await wait(queue, id: id) { _ in !queue.hasWorkers }
    try await queue.remove(id, staging: true)
    print("OK: hidden peerless polling up KiB/s", upKiB, "seconds", initial.reduce(0, +) / 10, idle.reduce(0, +) / 3)
  }

  // One long-lived queue, no tracker or discovery. Supply the missing bytes
  // locally while paused, so the normal resume, verification and export paths run.
  @MainActor static func soak(seconds: Int, idle: Int) async throws {
    guard (10...86_400).contains(seconds), (1...300).contains(idle) else { throw ProbeError.request }
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try fm.createDirectory(at: root, withIntermediateDirectories: false)
    defer { try? fm.removeItem(at: root) }
    let queue = TransferQueue(root: root.appendingPathComponent("journal"))
    try queue.applySettings(QueueSettings(concurrency: 1, discovery: false, peerEncryption: .required))
    let input = root.appendingPathComponent("fixture.torrent")
    let saved = root.appendingPathComponent("hybrid")
    let deadline = ContinuousClock.now + .seconds(seconds)
    var cycle = 0
    func phase(_ label: String) {
      FileHandle.standardOutput.write(Data("\(cycle) \(label)\n".utf8))
    }
    repeat {
      cycle += 1
      phase("receive")
      let bytes = Data(UUID().uuidString.utf8)
      let raw = hybrid(bytes)
      try raw.write(to: input)
      let metadata = try TorrentMetadata(raw)
      let id = try await queue.importTorrent(input)
      let stage = try TransferSession.shared.appendingPathComponent(id.uuidString.lowercased())
      defer { try? fm.removeItem(at: stage) }
      try await queue.configure(id, metadata: metadata, selection: [0], folder: root, up: 0, down: 0)
      try await wait(queue, id: id) { job in
        job.phase == .downloading && (queue.speeds[id]?.samples.count ?? 0) >= 3
      }
      try require(queue.job(id)?.downloaded == 0, "unexpected peer data in local soak")
      queue.pause(id)
      try await wait(queue, id: id) { _ in !queue.hasWorkers }
      phase("resume")
      let payload = stage.appendingPathComponent("payload")
      try fm.createDirectory(at: payload, withIntermediateDirectories: true)
      let source = payload.appendingPathComponent(metadata.files[0].storageName)
      try bytes.write(to: source)
      try require(chmod(source.path, 0o600) == 0, "soak staging permissions")
      let staged = try FileHandle(forReadingFrom: source)
      queue.start(id)
      try await wait(queue, id: id) { $0.phase == .complete && !queue.hasWorkers }
      try require(try Data(contentsOf: saved) == bytes && !fm.fileExists(atPath: stage.path),
        "soak output mismatch or staging left behind")
      let exported = try FileHandle(forReadingFrom: saved)
      try require(try cloneID(staged.fileDescriptor) == cloneID(exported.fileDescriptor),
        "soak used a byte copy instead of a clone")
      try staged.close()
      try exported.close()
      try require(queue.history.first?.id == id && queue.history.count == min(100, cycle),
        "soak history missing or unbounded")
      try await queue.remove(id, staging: true)
      try fm.removeItem(at: saved)
      try require(queue.jobs.isEmpty && queue.speeds.isEmpty && queue.metrics.isEmpty && queue.notice == nil,
        "soak queue did not return to idle")
      phase("idle")
      try await Task.sleep(for: .seconds(idle))
    } while ContinuousClock.now < deadline
    phase("complete")
  }
}
