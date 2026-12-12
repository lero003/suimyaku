import CryptoKit
import Darwin
import Foundation
import os

extension TransferChecks {
  @MainActor static func checkSeedSlots() async throws {
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try fm.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: root) }
    var waiting = TransferJob(hash: String(repeating: "b", count: 40), title: "waiting")
    waiting.phase = .paused
    waiting.magnet = "magnet:?xt=urn:btih:" + waiting.hash
    let waitingStage = try TransferSession.shared.appendingPathComponent(waiting.id.uuidString.lowercased())
    defer { try? fm.removeItem(at: waitingStage) }
    var seeds = [TransferJob]()
    for digit in ["1", "2"] {
      var item = TransferJob(hash: String(repeating: digit, count: 40), title: digit)
      item.phase = .queued
      item.selected = [0]
      item.bookmark = Data()
      try require(!item.canPlanSeed, "reserved empty seed")
      item.total = 4
      item.phase = .complete
      item.published = true
      item.stagingCleared = true
      seeds.append(item)
    }
    try JournalWriter(root: root).commit(Journal(jobs: seeds + [waiting],
      settings: QueueSettings(concurrency: 2, discovery: false), pendingRemovals: nil, active: nil,
      privateStaging: true, history: nil))
    let queue = TransferQueue(root: root)
    queue.load()
    for item in seeds { queue.startSeed(item.id, limit: .manual) }
    try require(queue.seedingOnly && queue.activeWorkerCount == 2, "seed slots")
    queue.start(waiting.id)
    queue.setPriority(.high, for: [waiting.id])
    try require(queue.job(seeds[0].id)?.phase == .seeding && queue.job(seeds[1].id)?.phase == .complete,
      "cancelled more than one seed or chose unstable victim")
    queue.pauseAll()
    try await wait(queue, id: waiting.id) { _ in !queue.hasWorkers }
    try require(queue.job(seeds[1].id)?.message?.contains("転送枠") == true, "lost preemption reason")

    // Fully staged local payload, followed by a waiting job with discovery disabled.
    try queue.applySettings(QueueSettings(concurrency: 1, discovery: false))
    let data = Data("local payload".utf8)
    let raw = encoded("Reserved", [("local.txt", data)])
    let meta = try TorrentMetadata(raw)
    let torrent = root.appendingPathComponent("local.torrent")
    let tracker = "http://127.0.0.1:1/announce"
    try (Data("d8:announce\(tracker.utf8.count):\(tracker)".utf8) + raw.dropFirst()).write(to: torrent)
    let id = try await queue.importTorrent(torrent)
    let stage = try TransferSession.shared.appendingPathComponent(id.uuidString.lowercased())
    defer { try? fm.removeItem(at: stage) }
    let payload = stage.appendingPathComponent("payload")
    try fm.createDirectory(at: payload, withIntermediateDirectories: true)
    let file = payload.appendingPathComponent(meta.files[0].storageName)
    try data.write(to: file)
    try require(chmod(file.path, 0o600) == 0, "seed slot staging mode")
    let output = root.appendingPathComponent("output")
    try fm.createDirectory(at: output, withIntermediateDirectories: false)
    try await queue.configure(id, metadata: meta, selection: [0], folder: output, up: 0, down: 0)
    queue.planSeed(id, limit: .hour)
    queue.start(waiting.id)
    try require(queue.plannedSeeds[id] == .hour && !queue.isRunning(waiting.id), "expected reserved seed")
    try await wait(queue, id: id) { $0.phase == .complete && !queue.isRunning(id) }
    let admitted = queue.isRunning(waiting.id) || queue.job(waiting.id)?.phase == .failed
    queue.pauseAll()
    try await wait(queue, id: waiting.id) { _ in !queue.hasWorkers }
    try require(admitted && queue.plannedSeeds.isEmpty && queue.job(id)?.message?.contains("開始しませんでした") == true
      && queue.notice == queue.job(id)?.message, "silently dropped seed")
    print("OK: deterministic single seed preemption and waiting download before reservation")

    // Start from an older journal without a mount path and move the bookmarked
    // folder without changing its identity. No user directory or drive is touched.
    guard var legacy = queue.job(id), let bookmark = legacy.bookmark else { throw ProbeError.content }
    legacy.destinationMount = nil
    let moved = root.appendingPathComponent("moved")
    try fm.moveItem(at: output, to: moved)
    let (_, stale) = try DestinationVolume.resolve(bookmark, expected: legacy.destinationIdentity)
    let restoredRoot = root.appendingPathComponent("restored")
    try fm.createDirectory(at: restoredRoot, withIntermediateDirectories: false)
    try JournalWriter(root: restoredRoot).commit(Journal(jobs: [legacy], settings: queue.settings,
      pendingRemovals: nil, active: nil, privateStaging: true, history: nil))
    let restored = TransferQueue(root: restoredRoot)
    try fm.copyItem(at: queue.inputURL(id), to: restored.inputURL(id))
    try fm.copyItem(at: ExportReceipt.location(root, id), to: ExportReceipt.location(restoredRoot, id))
    restored.load()
    restored.startSeed(id, limit: .manual)
    try await wait(restored, id: id) { _ in restored.seedSessions[id] != nil || !restored.isRunning(id) }
    let mount = try moved.resourceValues(forKeys: [.volumeURLKey]).volume?.standardizedFileURL.path
    try require(restored.isRunning(id) && mount != nil && restored.job(id)?.destinationMount == mount,
      "legacy seed mount not refreshed")
    if stale {
      guard let updated = restored.job(id)?.bookmark else { throw ProbeError.content }
      let (_, stillStale) = try DestinationVolume.resolve(updated, expected: legacy.destinationIdentity)
      try require(!stillStale, "seed bookmark remains stale")
    }
    try restored.applySettings(QueueSettings(concurrency: 2, discovery: false))
    try await wait(restored, id: id) { _ in !restored.isRunning(id) }
    try require(restored.job(id)?.message?.contains("設定変更") == true, "lost settings stop reason")
    print("OK: restored seed mount, moved folder (stale=\(stale)), settings stop")
  }

  static func checkSeedIO() throws {
    var buffer = Data(count: (1 << 20) + 4)
    var offsets: [off_t] = []
    try buffer.withUnsafeMutableBytes { bytes in
      try SavedSeedSource.readExactly(-1, into: bytes, offset: 17, check: {}) { _, ptr, size, offset in
        offsets.append(offset)
        if offsets.count == 1 { errno = EINTR; return -1 }
        let n = offsets.count == 2 ? 3 : size
        memset(ptr, 7, n)
        return n
      }
      for result in [0, -1] {
        try expectError("seed accepted EOF or I/O failure") {
          try SavedSeedSource.readExactly(-1, into: bytes, offset: 0, check: {}) { _, _, _, _ in
            errno = EIO
            return result
          }
        }
      }
      let cancelled = OSAllocatedUnfairLock(initialState: false)
      var reads = 0
      do {
        try SavedSeedSource.readExactly(-1, into: bytes, offset: 0, check: {
          if cancelled.withLock({ $0 }) { throw CancellationError() }
        }) { _, _, size, _ in
          reads += 1
          cancelled.withLock { $0 = true }
          return size
        }
        throw ProbeError.content
      } catch is CancellationError {}
      try require(reads == 1, "read continued after cancellation")
    }
    try require(offsets == [17, 17, 20, 20 + (1 << 20)] && buffer.allSatisfy { $0 == 7 },
      "interrupted or short read lost data")
    var cache = SavedSeedSource.PieceCache(capacity: 2, byteLimit: 5)
    var misses: [Int] = []
    for i in [0,1,0,2,0,1,3,1] {
      let size = i == 3 ? 5 : 2
      _ = try cache.value(i, size: size) {
        misses.append(i)
        return Data(count: size)
      }
    }
    try require(misses == [0,1,2,1,3,1], "piece LRU or byte budget")
    try expectError("oversized cache entry") { _ = try cache.value(4, size: 6) { Data(count: 6) } }
    try expectError("unverified cache entry") { _ = try cache.value(5, size: 2) { throw ProbeError.content } }
    _ = try cache.value(5, size: 2) { misses.append(5); return Data(count: 2) }
    try require(misses.last == 5, "failed verification cached")
  }

  static func checkSavedSeed(_ root: URL, destination: URL) throws {
    try checkSeedIO()
    let fm = FileManager.default
    let stage = root.appendingPathComponent("seed-stage")
    let payload = stage.appendingPathComponent("payload")
    try fm.createDirectory(at: payload, withIntermediateDirectories: true)
    let parts = [("a", Data([1,2])), ("empty", Data()), ("b", Data([3,4,5,6,7]))]
    let meta = try TorrentMetadata(encoded("seed", parts))
    for file in meta.files where file.length > 0 {
      try parts[file.id].1.write(to: payload.appendingPathComponent(file.storageName))
    }
    let id = UUID()
    try VerifiedExport.run(metadata: meta, selected: [0,1,2], staging: stage, privateRoot: root,
      destination: destination, id: id, outputName: "renamed") { _ in }
    try fm.removeItem(at: stage)
    guard let receipt = try ExportReceipt.read(ExportReceipt.location(root, id)) else { throw ProbeError.content }
    let source = try SavedSeedSource(meta, receipt: receipt, directory: destination)
    let bytes = try source.read(piece: 0, offset: 0, count: 4) + source.read(piece: 1, offset: 0, count: 3)
    try require(bytes == Data([1,2,3,4,5,6,7]), "seed reconstructed incorrect payload")
    // Feed real binary requests to the same socket protocol used by Go.
    var pair: [Int32] = [-1, -1]
    try require(socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0, "seed socket")
    defer { close(pair[0]); close(pair[1]) }
    var frames = [UInt32](arrayLiteral: 2, 0, 1, 2, 2, 0, 3, 1, 2, 1, 0, 3,
      2, 1, 0, 4).map { $0.bigEndian }
    try require(send(pair[0], &frames, 64, 0) == 64, "seed requests")
    shutdown(pair[0], SHUT_WR)
    try source.serve(pair[1], check: {})
    shutdown(pair[1], SHUT_WR)
    var reply = [UInt8](repeating: 0, count: 10)
    let n = recv(pair[0], &reply, 10, MSG_WAITALL)
    try require(n == 6 && reply.prefix(n).elementsEqual([2,3,4,5,6,7]), "seed block bounds")
    let partial = ExportReceipt(token: receipt.token, hash: receipt.hash, selected: [0, 1],
      destination: receipt.destination, outputName: receipt.outputName, final: receipt.final,
      digests: receipt.digests.filter { $0.key != 2 })
    try expectError("partial seed") { _ = try SavedSeedSource(meta, receipt: partial, directory: destination) }
    try expectError("piece overflow") { _ = try source.read(piece: Int.max, offset: 0, count: 1) }
    try expectError("past last piece") { _ = try source.read(piece: 1, offset: 2, count: 2) }
    let folder = destination.appendingPathComponent("renamed")
    defer { try? fm.removeItem(at: folder) }
    let leaf = folder.appendingPathComponent("b")
    try require(leaf.path.withCString { path in
      setxattr(path, "dev.suimyaku.seedtest", "1", 1, 0, XATTR_NOFOLLOW) == 0
    }, "set metadata")
    try require(try source.checkFiles(from: 0) == 0 && source.read(piece: 1, offset: 0, count: 3) == Data([5,6,7]),
      "metadata-only change halted seed")
    let alias = destination.appendingPathComponent("hard-link")
    try fm.linkItem(at: leaf, to: alias)
    try expectError("hard-linked source") { _ = try SavedSeedSource(meta, receipt: receipt, directory: destination) }
    try fm.removeItem(at: alias)
    try Data([9,4,5,6,7]).write(to: leaf)
    try expectError("served changed neighboring bytes") { _ = try source.read(piece: 0, offset: 0, count: 1) }
    try fm.removeItem(at: leaf)
    try expectError("missing file") { _ = try source.read(piece: 1, offset: 0, count: 1) }
    let other = destination.appendingPathComponent("other")
    try parts[2].1.write(to: other)
    try fm.createSymbolicLink(at: leaf, withDestinationURL: other)
    try expectError("followed replaced link") { _ = try source.read(piece: 0, offset: 0, count: 1) }
    try require(try Data(contentsOf: other) == parts[2].1, "modified saved data")
    print("OK: local seed reader after cleanup, cross-file pieces, partial, modified, missing and linked files")
  }
}

extension TransferChecks {
  // Measure local preparation plus 256 reads. No disk outside the temporary test root.
  static func seedReadTrial() throws {
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let stage = root.appendingPathComponent("staging")
    let payload = stage.appendingPathComponent("payload")
    try fm.createDirectory(at: payload, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: root) }
    var raw = Data("d4:infod6:lengthi4194304e4:name4:seed12:piece lengthi1048576e6:pieces80:".utf8)
    var data = Data()
    for n in 1...4 {
      let piece = Data(repeating: UInt8(n), count: 1 << 20)
      raw.append(contentsOf: Insecure.SHA1.hash(data: piece))
      data.append(piece)
    }
    raw += Data("ee".utf8)
    let meta = try TorrentMetadata(raw), id = UUID()
    try data.write(to: payload.appendingPathComponent(meta.files[0].storageName))
    try VerifiedExport.run(metadata: meta, selected: [0], staging: stage, privateRoot: root,
      destination: root, id: id) { _ in }
    try fm.removeItem(at: stage)
    guard let receipt = try ExportReceipt.read(ExportReceipt.location(root, id)) else { throw ProbeError.content }
    let block = 16 * 1024
    func measure(_ label: String, _ body: () throws -> Data) throws {
      let cpu = clock()
      let start = ContinuousClock.now
      let result = try body()
      let elapsed = start.duration(to: .now)
      let used = Double(clock() - cpu) / Double(CLOCKS_PER_SEC)
      try require(result == data, "wrong trial output")
      print("seed read \(label), 4 MiB, 256 x 16 KiB: \(elapsed), CPU seconds \(used)")
    }
    try measure("verify each request") {
      let source = try SavedSeedSource(meta, receipt: receipt, directory: root)
      var result = Data()
      for i in 0..<256 {
        result.append(try source.read(piece: i / 64, offset: (i % 64) * block, count: block))
      }
      return result
    }
    try measure("one verified piece at a time") {
      let source = try SavedSeedSource(meta, receipt: receipt, directory: root)
      var result = Data()
      for i in 0..<4 {
        let piece = try source.read(piece: i, offset: 0, count: 1 << 20)
        for j in 0..<64 { result.append(piece[j * block ..< (j + 1) * block]) }
      }
      return result
    }
    for capacity in [1, 8] {
      try measure("interleaved, cache capacity \(capacity)") {
        let source = try SavedSeedSource(meta, receipt: receipt, directory: root)
        var cache = SavedSeedSource.PieceCache(capacity: capacity)
        var output = Array(repeating: Data(), count: 4)
        var loads = 0
        for j in 0..<64 {
          for i in 0..<4 {
            let piece = try cache.value(i, size: 1 << 20) {
              loads += 1
              return try source.read(piece: i, offset: 0, count: 1 << 20)
            }
            output[i].append(piece[j * block ..< (j + 1) * block])
          }
        }
        try require(loads == (capacity == 1 ? 256 : 4), "interleaved cache miss count")
        return output.reduce(Data(), +)
      }
    }
    try measure("private APFS clone") {
      let copy = root.appendingPathComponent("snapshot")
      guard clonefile(root.appendingPathComponent("seed").path, copy.path, UInt32(CLONE_NOFOLLOW)) == 0
      else { throw OperationFailure("trial.clone") }
      let handle = try FileHandle(forReadingFrom: copy)
      defer { try? handle.close() }
      let hash = try ExportReceipt.digest(handle, step: "trial.read", check: {})
      try require(hash == receipt.digests[0], "snapshot mismatch")
      try handle.seek(toOffset: 0)
      var result = Data()
      for _ in 0..<256 { result.append(try handle.read(upToCount: block) ?? Data()) }
      return result
    }
  }
}
