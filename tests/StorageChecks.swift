import Darwin
import Foundation

extension TransferChecks {
  static func checkPrivateStorage() throws {
    let fm = FileManager.default
    let dir = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? fm.removeItem(at: dir) }
    let old = dir.appendingPathComponent("legacy")
    let fresh = dir.appendingPathComponent("private")
    let id = UUID()
    let key = id.uuidString.lowercased()
    let source = old.appendingPathComponent(key)
    let bytes = Data("123".utf8)
    let meta = try TorrentMetadata(encoded("fixture", [("a", bytes), ("b", bytes), ("c", bytes)]))
    let name = meta.files[0].storageName
    let payload = source.appendingPathComponent("payload")
    try fm.createDirectory(at: payload, withIntermediateDirectories: true)
    try bytes.write(to: payload.appendingPathComponent(name))
    try bytes.write(to: source.appendingPathComponent("plan.json"))
    try require(try StagingDirectory.relocate(from: old, to: fresh, check: {}).moved == 1, "no job migrated")
    try require(try StagingDirectory.relocate(from: old, to: fresh, check: {}).moved == 0, "migration not idempotent")
    let job = fresh.appendingPathComponent(key)
    try require(try fm.contentsOfDirectory(atPath: job.path) == ["payload"], "legacy input copied")
    try require(try Data(contentsOf: job.appendingPathComponent("payload/" + name)) == bytes, "payload changed")
    try fm.createDirectory(at: payload, withIntermediateDirectories: true)
    let unknown = UUID()
    let stray = old.appendingPathComponent(unknown.uuidString.lowercased())
    try fm.createDirectory(at: stray, withIntermediateDirectories: true)
    try bytes.write(to: stray.appendingPathComponent(".DS_Store"))
    let valid = UUID().uuidString.lowercased()
    try fm.createDirectory(at: old.appendingPathComponent(valid), withIntermediateDirectories: true)
    let result = try StagingDirectory.relocate(from: old, to: fresh, check: {})
    try require(result.moved == 1 && result.existing == 1 && result.unknown == [unknown]
      && fm.fileExists(atPath: fresh.appendingPathComponent(valid).path)
      && fm.fileExists(atPath: stray.path) && fm.fileExists(atPath: source.path),
      "migration skipped a valid neighbor or overwrote a conflict")
    let broker = try StorageBroker(root: fresh, id: id, metadata: meta, selection: [0], readOnly: false)
    try require(Set(broker.approved.keys) == [0,1], "wrong boundary grant")
    guard let directory = broker.payload else { throw ProbeError.setup }
    let other = meta.files[1].storageName
    try fm.createSymbolicLink(at: job.appendingPathComponent("payload/" + other),
      withDestinationURL: job.appendingPathComponent("payload/" + name))
    try expectError("broker followed a symlink") {
      close(try StagingDirectory.openFile(in: directory, name: other, readOnly: false))
    }
    let start = ContinuousClock.now
    for _ in 0..<10 { try DurableFile.replace(bytes, at: dir.appendingPathComponent("queue.json")) }
    print("OK: boundary FD grants, migration, no overwrite, ten journal commits in \(start.duration(to: .now))")
  }

  // Opt-in disk benchmark. Prepare distinct files, then recheck through
  // production worker sessions. No public tracker, peer or user data.
  static func stress(jobs: Int, count: Int) async throws {
    guard (1...8).contains(jobs), (1...50_000).contains(count), jobs*count <= 50_000
    else { throw ProbeError.request }
    let data = Data("test".utf8)
    let raw = encoded("bench", (0..<count).map { ("f" + String($0), data) })
    let m = try TorrentMetadata(raw)
    let plan = WorkerPlan(hash: m.hash, magnet: "", selected: m.files.map(\.storageName),
      downBPS: 0, upBPS: 0, listenPort: 0, discovery: false, publicMagnet: false,
      peerEncryption: .required)
    let ids = (0..<jobs).map { _ in UUID() }
    let root = try TransferSession.shared
    let dirs = ids.map { root.appendingPathComponent($0.uuidString.lowercased()) }
    let fm = FileManager.default
    try fm.createDirectory(at: root, withIntermediateDirectories: true)
    var created: [URL] = []
    defer { for dir in created { try? fm.removeItem(at: dir) } }
    for dir in dirs {
      guard mkdir(dir.path, 0o700) == 0 else { throw ProbeError.setup }
      created.append(dir)
      let payload = dir.appendingPathComponent("payload")
      try fm.createDirectory(at: payload, withIntermediateDirectories: false)
      for name in plan.selected { try data.write(to: payload.appendingPathComponent(name), options: .withoutOverwriting) }
    }
    let start = ContinuousClock.now
    try await withThrowingTaskGroup(of: Void.self) { group in
      for id in ids {
        group.addTask {
          try await TransferSession.receive(id: id, input: raw, metadata: m, selection: Set(0..<count),
            plan: plan, rehash: true) { status in
              if status.result == "checking" { return true }
              try require(status.result == "checked" && status.Completed == m.size, "incomplete stress recheck")
              return false
          }
        }
      }
      try await group.waitForAll()
    }
    print("OK: \(jobs) workers x \(count) files rehashed in \(start.duration(to: .now))")
  }
}
