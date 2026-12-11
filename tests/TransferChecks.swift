import CryptoKit
import Darwin
import Foundation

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
    _ queue: TransferQueue, id: UUID, until predicate: (TransferJob) -> Bool
  ) async throws {
    let deadline = ContinuousClock.now + .seconds(45)
    while ContinuousClock.now < deadline {
      guard let job = queue.job(id) else { throw TransferError("missing job") }
      if job.phase == .failed { throw TransferError(job.message ?? "failed job") }
      if predicate(job) { return }
      try await Task.sleep(for: .milliseconds(75))
    }
    throw TransferError("timeout: " + (queue.job(id)?.phase.rawValue ?? "absent"))
  }
  @MainActor static func run() async throws {
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent("transfer-test-" + UUID().uuidString)
    try fm.createDirectory(at: root, withIntermediateDirectories: false)
    defer { try? fm.removeItem(at: root) }
    let members = [
      ("first.txt", Data("aa".utf8)), ("middle.txt", Data("bbbb".utf8)),
      ("last.txt", Data("ccc".utf8)),
    ]
    let raw = encoded("Bundle", members)
    let m = try TorrentMetadata(raw)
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
    let queue = TransferQueue(root: journal)
    queue.load()
    var settings = QueueSettings()
    settings.concurrency = 1
    settings.discovery = false
    queue.applySettings(settings)
    let id = try await queue.importTorrent(input)
    try require(try await queue.importTorrent(input) == id, "duplicate import")
    let staging = try TransferSession.shared.appendingPathComponent(id.uuidString.lowercased())
    defer { try? fm.removeItem(at: staging) }
    let payload = staging.appendingPathComponent("payload")
    try fm.createDirectory(at: payload, withIntermediateDirectories: true)
    for (f, (_, data)) in zip(m.files, members) {
      try data.write(to: payload.appendingPathComponent(f.storageName))
    }
    let output = root.appendingPathComponent("output")
    try fm.createDirectory(at: output, withIntermediateDirectories: false)
    try queue.configure(id, metadata: m, selection: [1], folder: output, up: 0, down: 0)
    try await wait(queue, id: id) { $0.published && $0.phase == .seeding }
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
    try queue.configure(next, metadata: hybridMeta, selection: [0], folder: output, up: 0, down: 0)
    queue.prioritize(next)
    try require(
      queue.jobs.first?.id == next && !queue.isRunning(next) && queue.job(next)?.phase == .queued,
      "queue priority or concurrency")
    queue.pause(id)
    try await wait(queue, id: id) { _ in !queue.isRunning(id) }
    try await wait(queue, id: next) { $0.published && $0.phase == .seeding }
    queue.pause(next)
    try await wait(queue, id: next) { _ in !queue.isRunning(next) }
    try require(
      try Data(contentsOf: output.appendingPathComponent("hybrid")) == hybridContent,
      "hybrid export")
    try queue.remove(next, staging: true)
    var policy = settings
    policy.concurrency = 3
    try require(
      policy.bytesPerSecond(jobKiB: 0, globalKiB: 1) == 341
        && policy.bytesPerSecond(jobKiB: 1, globalKiB: 9) == 1024
        && policy.bytesPerSecond(jobKiB: 0, globalKiB: 0) == 0, "aggregate bandwidth")
    var seed = queue.job(id)!
    seed.uploaded = seed.total - 1
    seed.seedSeconds = 24 * 3600 - 1
    try require(!seed.shouldStopSeeding, "early seed stop")
    seed.seedSeconds += 1
    try require(seed.shouldStopSeeding, "seed duration")
    seed.seedSeconds = 0
    seed.uploaded = seed.total
    try require(seed.shouldStopSeeding, "share ratio")
    let published = output.appendingPathComponent("Bundle")
    try require(
      try fm.contentsOfDirectory(atPath: published.path) == ["middle.txt"], "incorrect selection")
    let file = published.appendingPathComponent("middle.txt")
    try require(try Data(contentsOf: file) == members[1].1, "export corruption")
    try require(getxattr(file.path, "com.apple.quarantine", nil, 0, 0, 0) > 0, "missing quarantine")
    try expectError("overwrote prior output") {
      try VerifiedExport.run(
        metadata: m, selected: [1], staging: staging, privateRoot: root, destination: output
      ) { _ in }
    }
    let second = root.appendingPathComponent("second")
    try fm.createDirectory(at: second, withIntermediateDirectories: false)
    try Data("zz".utf8).write(to: payload.appendingPathComponent(m.files[0].storageName))
    try expectError("accepted corrupt adjacent piece") {
      try VerifiedExport.run(
        metadata: m, selected: [1], staging: staging, privateRoot: root, destination: second
      ) { _ in }
    }
    try require(
      try fm.contentsOfDirectory(atPath: second.path).isEmpty, "published failed verification")
    let original = payload.appendingPathComponent(m.files[0].storageName)
    try fm.removeItem(at: original)
    try fm.createSymbolicLink(at: original, withDestinationURL: file)
    try expectError("followed source symlink") {
      try VerifiedExport.run(
        metadata: m, selected: [1], staging: staging, privateRoot: root, destination: second
      ) { _ in }
    }
    try fm.removeItem(at: original)
    try members[0].1.write(to: original)
    let restored = TransferQueue(root: journal)
    restored.load()
    try require(restored.job(id)?.phase == .paused, "lost pause state")
    restored.rehash(id)
    try await wait(restored, id: id) { j in !restored.isRunning(id) && j.phase == .paused }
    try require(restored.job(id)?.completed == 4, "offline rehash failed")
    try restored.remove(id, staging: true)
    try require(
      !fm.fileExists(atPath: staging.path) && fm.fileExists(atPath: file.path),
      "incorrect deletion scope")
    print(
      "OK: signed queue, selected files, boundary pieces, hybrid, priority, limits, seed stops, quarantine, restart, rehash and deletion"
    )
  }
  @MainActor static func main() async {
    do { try await run() } catch {
      FileHandle.standardError.write(Data("Transfer test failed: \(error)\n".utf8))
      exit(1)
    }
  }
}
