import Darwin
import Foundation

extension TransferChecks {
  static func checkPrivateStorage() throws {
    let fm = FileManager.default
    let dir = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? fm.removeItem(at: dir) }
    try checkStagingFinder(dir.appendingPathComponent("finder"))
    try checkFinderMetadata(dir.appendingPathComponent("metadata"))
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

  @MainActor static func checkFinderRelease(_ queue: TransferQueue, id: UUID, payload: URL) async throws {
    let root = try TransferSession.shared
    let folders = try [root, payload.deletingLastPathComponent(), payload].map { url in
      var st = stat()
      guard stat(url.path, &st) == 0 else { throw ProbeError.staging }
      return st
    }
    func pinned() -> Int {
      var st = stat()
      return (0..<getdtablesize()).count { fd in
        fstat(fd, &st) == 0 && folders.contains { $0.st_dev == st.st_dev && $0.st_ino == st.st_ino }
      }
    }
    let before = pinned()
    for i in 0..<64 {
      let task = Task { @MainActor in
        let target = try StagingDirectory.existingPayload(in: root, id: id)
        var opened = false
        try await queue.presentStaging(target) { _ in opened = true; return true }
        return opened
      }
      if i.isMultiple(of: 2) { task.cancel() }
      let opened = try await task.value
      try require(opened == !i.isMultiple(of: 2), "cancelled Finder handoff")
    }
    try require(pinned() == before, "Finder targets leaked directory descriptors")
    print("OK: 32 Finder handoffs and 32 cancellations, no retained directory FDs")
  }

  private static func checkStagingFinder(_ root: URL) throws {
    let fm = FileManager.default
    var row = TransferJob(hash: "test", title: "fixture", phase: .downloading)
    let job = root.appendingPathComponent(row.id.uuidString.lowercased())
    let folder = job.appendingPathComponent("payload")
    func lookup() throws -> StagingDirectory.FinderTarget { try StagingDirectory.existingPayload(in: root, id: row.id) }
    try require(row.canRevealStaging, "missing active Staging menu")
    row.phase = .paused
    try require(row.canRevealStaging, "missing paused Staging menu")
    row.magnet = "pending"
    try require(!row.canRevealStaging, "offered Magnet Staging")
    row.magnet = nil
    row.published = true
    try require(!row.canRevealStaging, "offered published Staging")
    row.published = false
    row.stagingCleared = true
    try require(!row.canRevealStaging, "offered cleared Staging")

    try expectError("accepted missing Staging") { _ = try lookup() }
    try require(!fm.fileExists(atPath: root.path), "created Staging on lookup")
    try fm.createDirectory(at: job, withIntermediateDirectories: true)
    do {
      _ = try lookup()
      throw TransferError("accepted missing payload")
    } catch StagingDirectory.FinderError.missing {}
    try require(!fm.fileExists(atPath: folder.path), "created payload on lookup")
    let other = root.appendingPathComponent(UUID().uuidString.lowercased())
    let otherFolder = other.appendingPathComponent("payload")
    try fm.createDirectory(at: otherFolder, withIntermediateDirectories: true)
    try fm.createSymbolicLink(at: folder, withDestinationURL: otherFolder)
    try expectError("followed payload symlink") { _ = try lookup() }
    try fm.removeItem(at: folder)
    try fm.createDirectory(at: folder, withIntermediateDirectories: false)
    let original = try lookup()
    try require(try original.revalidatedURL().path == folder.path, "wrong job or payload")
    try fm.moveItem(at: folder, to: job.appendingPathComponent("moved"))
    try fm.createDirectory(at: folder, withIntermediateDirectories: false)
    try expectError("opened replacement payload") { _ = try original.revalidatedURL() }
    let prior = try lookup()
    try fm.moveItem(at: job, to: root.appendingPathComponent("old"))
    try fm.createDirectory(at: job, withIntermediateDirectories: false)
    try fm.moveItem(at: root.appendingPathComponent("old/payload"), to: folder)
    try expectError("opened a different job with original payload") { _ = try prior.revalidatedURL() }
    try fm.removeItem(at: job)
    try expectError("recreated removed job") { _ = try lookup() }
    try fm.createSymbolicLink(at: job, withDestinationURL: other)
    try expectError("followed job symlink") { _ = try lookup() }
    print("OK: Finder targets only existing job payloads, no creation, links, Magnet or saved jobs")
  }

  private static func checkFinderMetadata(_ root: URL) throws {
    let fm = FileManager.default
    let id = UUID()
    let job = root.appendingPathComponent(id.uuidString.lowercased())
    let payload = job.appendingPathComponent("payload")
    let file = payload.appendingPathComponent(String(repeating: "a", count: 64))
    let metadata = payload.appendingPathComponent(".DS_Store")
    let outside = root.appendingPathComponent("outside")
    let data = Data(repeating: 1, count: 4096)
    try fm.createDirectory(at: payload, withIntermediateDirectories: true)
    try data.write(to: file)
    try data.write(to: outside)
    func measure() throws -> StagingDirectory.Usage {
      let rows = try StagingDirectory.usage(in: root, check: {})
      guard rows.count == 1, rows[0].id == id else { throw ProbeError.staging }
      return rows[0]
    }
    func reject(_ url: URL) throws {
      let row = try measure()
      try require(!row.recognized, "unexpected Finder entry accepted")
      try expectError("discarded unknown file") { try StagingDirectory.discard(row, in: root, protected: []) }
      try fm.removeItem(at: url)
    }
    try fm.createSymbolicLink(at: metadata, withDestinationURL: outside)
    try reject(metadata)
    try fm.linkItem(at: outside, to: metadata)
    try reject(metadata)
    try fm.createDirectory(at: metadata, withIntermediateDirectories: false)
    try reject(metadata)
    let stray = payload.appendingPathComponent(".DS_Store.backup")
    try data.write(to: stray)
    try reject(stray)
    let before = try measure()
    try data.write(to: job.appendingPathComponent(".DS_Store"))
    try data.write(to: metadata)
    let row = try measure()
    try require(row.recognized && row.files == 1 && row.bytes > before.bytes, "Finder metadata accounting")
    try expectError("deleted active job") { try StagingDirectory.discard(row, in: root, protected: [id]) }
    try fm.moveItem(at: metadata, to: root.appendingPathComponent("prior"))
    try data.write(to: metadata)
    try expectError("deleted replaced metadata") { try StagingDirectory.discard(row, in: root, protected: []) }
    try require(try Data(contentsOf: file) == data, "stale confirmation removed payload")
    #if SUIMYAKU_CHECKS
      // Deterministically recreate Finder metadata between unlink and rmdir.
      let confirmed = try measure()
      try StagingDirectory.$beforeRemovingPayload.withValue({ try data.write(to: metadata) }) {
        try expectError("removed newly created metadata") {
          try StagingDirectory.discard(confirmed, in: root, protected: [])
        }
      }
      let remainder = try measure()
      try require(remainder.recognized && remainder.files == 0 && remainder.payloadMetadata != nil
        && remainder.bytes > 0 && !fm.fileExists(atPath: file.path), "lost partial cleanup state")
      try expectError("reused stale confirmation") {
        try StagingDirectory.discard(confirmed, in: root, protected: [])
      }
    #endif
    try StagingDirectory.discard(measure(), in: root, protected: [])
    try require(try !fm.fileExists(atPath: job.path) && Data(contentsOf: outside) == data, "unsafe cleanup")
    print("OK: Finder metadata accounting, orphan cleanup, protected jobs, stale confirmation and links")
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
