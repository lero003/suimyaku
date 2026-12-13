import CryptoKit
import Foundation

extension TransferChecks {
  // Independent construction of a 5-leaf tree (3 pieces), including a short
  // last block, a v1 padding file and an empty file without a pieces root.
  private static func alignedHybrid(_ data: Data, layers: Bool = true, conflict: Bool = false) -> Data {
    func text(_ s: String) -> Data { Data(s.utf8) }
    func hash(_ d: Data) -> Data { Data(SHA256.hash(data: d)) }
    let zeros = Data(count: 32)
    var content = data
    if conflict { content[content.count - 1] ^= 1 }
    let first = hash(hash(content[0..<16384]) + hash(content[16384..<32768]))
    let second = hash(hash(content[32768..<49152]) + hash(content[49152..<65536]))
    let third = hash(hash(content[65536...]) + zeros)
    let root = hash(hash(first + second) + hash(third + hash(zeros + zeros)))
    var raw = text("d4:infod9:file treed1:ad0:d6:lengthi3e11:pieces root32:")
    raw += hash(text("abc")) + text("ee1:bd0:d6:lengthi\(data.count)e11:pieces root32:")
    raw += root + text("ee1:cd0:d6:lengthi0eeee")
    raw += text("5:filesld6:lengthi3e4:pathl1:aeed4:attr1:p6:lengthi32765e4:pathl4:.pad5:32765ee")
    raw += text("d6:lengthi\(data.count)e4:pathl1:beed6:lengthi0e4:pathl1:ceee")
    raw += text("12:meta versioni2e4:name4:Test12:piece lengthi32768e6:pieces80:")
    let bytes = text("abc") + Data(count: 32765) + data
    for i in stride(from: 0, to: bytes.count, by: 32768) {
      raw.append(contentsOf: Insecure.SHA1.hash(data: bytes[i..<min(i + 32768, bytes.count)]))
    }
    raw += text("e")
    if layers {
      raw += text("12:piece layersd32:") + root + text("96:")
      raw += first + second + third + text("e")
    }
    return raw + text("e")
  }

  #if SUIMYAKU_CHECKS
    @MainActor private static func checkLayerUpgrade(_ queue: TransferQueue, ticket: UUID, input: URL,
      metadata: TorrentMetadata, bytes: Data, root: URL, active: Bool, shutdownTimeout: Bool = false) async throws {
      let fm = FileManager.default
      let directory = try TransferSession.shared.appendingPathComponent(ticket.uuidString.lowercased())
      defer { try? fm.removeItem(at: directory) }
      let files = directory.appendingPathComponent("payload")
      let destination = root.appendingPathComponent("upgrade-\(ticket)")
      try fm.createDirectory(at: destination, withIntermediateDirectories: false)
      try fm.createDirectory(at: files, withIntermediateDirectories: true)
      let source = files.appendingPathComponent(metadata.files[2].storageName)
      try bytes.prefix(32768).write(to: source)
      var starts = 0
      queue.onReceive = { if $0 == ticket { starts += 1 } }
      defer { queue.onReceive = nil }
      try await WorkerProbe.$simulateShutdownTimeout.withValue(shutdownTimeout) {
        try await queue.configure(ticket, metadata: metadata, selection: [2], folder: destination, up: 12, down: 34)
      }
      try await wait(queue, id: ticket) { $0.phase == .downloading && $0.completed == 32768 }
      if !active {
        queue.pause(ticket)
        try await wait(queue, id: ticket) { _ in !queue.isRunning(ticket) }
        try bytes.write(to: source)
        queue.rehash(ticket)
        try await wait(queue, id: ticket) { $0.readyToExport == true && !queue.isRunning(ticket) }
      }
      let before = queue.job(ticket)
      let attempts = starts
      let revision = queue.metadataRevision
      try require(try await queue.importTorrent(input) == ticket, "hybrid promotion changed id")
      if shutdownTimeout {
        try await wait(queue, id: ticket) { $0.phase == .failed || starts > attempts }
        try require(starts == attempts && !queue.isRunning(ticket)
          && queue.job(ticket)?.message?.contains("shutdown") == true, "restarted after unconfirmed shutdown")
        try require(try Data(contentsOf: source) == bytes.prefix(32768), "lost staged bytes on shutdown timeout")
        queue.start(ticket)
      }
      if active {
        try await wait(queue, id: ticket) {
          starts == attempts + 1 && $0.phase == .downloading && $0.completed == 32768
        }
        queue.pause(ticket)
        try await wait(queue, id: ticket) { _ in !queue.isRunning(ticket) }
      } else {
        try require(starts == attempts && !queue.isRunning(ticket), "woke paused job")
      }
      let after = queue.job(ticket)
      try require(after?.selected == [2] && after?.phase == .paused && after?.readyToExport != true
        && after?.bookmark == before?.bookmark && after?.downLimit == 34 && after?.upLimit == 12,
        "lost selection, destination, limits or retained v1 shortcut")
      let upgraded = try await queue.metadata(ticket)
      try require(upgraded.hasV2PieceHashes && upgraded.trackers == metadata.trackers
        && upgraded.rawInfo == metadata.rawInfo && upgraded.v2Hash == metadata.v2Hash, "changed discovery or identity")
      try require(try await queue.importTorrent(input) == ticket && queue.metadataRevision == revision + 1,
        "repeated promotion")
      try require(try Data(contentsOf: source) == (active ? Data(bytes.prefix(32768)) : bytes), "lost staged bytes")
      if active { try bytes.write(to: source) }
      queue.rehash(ticket)
      try await wait(queue, id: ticket) { $0.readyToExport == true && !queue.isRunning(ticket) }
      // Simulate a disk change between the worker's check and independent export.
      var damaged = bytes
      damaged[damaged.count - 1] ^= 1
      try damaged.write(to: source)
      queue.start(ticket)
      try await wait(queue, id: ticket) { $0.phase == .failed && !queue.isRunning(ticket) }
      try require(queue.job(ticket)?.readyToExport != true && queue.job(ticket)?.completed == 0
        && !fm.fileExists(atPath: destination.appendingPathComponent("Test").path), "corruption skipped recheck")
      try bytes.write(to: source)
      queue.start(ticket)
      try await wait(queue, id: ticket) { $0.phase == .complete && !queue.isRunning(ticket) }
      try require(try Data(contentsOf: destination.appendingPathComponent("Test/b")) == bytes,
        "could not recover hybrid after staging repair")
      try await queue.remove(ticket, staging: true)
    }
  #endif

  #if SUIMYAKU_CHECKS
    @MainActor private static func checkPending(_ root: URL, v1: String, v2: String, both: String,
      metadata: TorrentMetadata) async throws {
      for (i, pair) in [(v2, both), (both, v2), (v1, both), (both, v1)].enumerated() {
        let dir = root.appendingPathComponent("pending-\(i)")
        let queue = TransferQueue(root: dir)
        try queue.applySettings(QueueSettings(discovery: false))
        queue.simulateMetadataTimeout = true
        let suffix = "&tr=https%3A%2F%2Fexample.invalid%2Ftrack%3Fk%3D1&dn=original"
        let id = try await queue.importMagnet(pair.0 + suffix, folder: root, autoReceiveAll: true)
        queue.pause(id)
        try await wait(queue, id: id) { $0.phase == .paused && !queue.hasWorkers }
        let bookmark = queue.job(id)?.bookmark
        try require(try await queue.importMagnet(pair.1, publicDiscovery: true) == id, "duplicate pending link")
        guard let pending = queue.job(id), let saved = pending.magnet else { throw TransferError("lost pending link") }
        try MagnetInput(saved).validate(metadata)
        let restored = try JSONDecoder().decode(TransferJob.self, from: JSONEncoder().encode(pending))
        try require(restored.workerHash == MagnetInput(pair.0).hash, "pending lookup route changed")
        var resolved = restored
        resolved.adoptIdentity(metadata)
        try require(resolved.workerHash == metadata.hash && resolved.keepV2Lookup == nil, "stale lookup route")
        try require(queue.jobs.count == 1 && pending.hash == metadata.hash && pending.hybridV2Hash == metadata.v2Hash
          && pending.phase == .paused && !queue.hasWorkers && saved.contains(suffix)
          && pending.bookmark == bookmark && pending.publicMagnet != true && pending.autoReceiveAll == true,
          "pending alias lost pins, tracker, pause or destination")
        for bad in [both.replacingOccurrences(of: metadata.hash, with: String(repeating: "f", count: 40)),
                    v1 + "&xt=urn:btmh:1220" + String(repeating: "0", count: 64)] {
          do {
            _ = try await queue.importMagnet(bad)
            throw TransferError("accepted conflicting pin")
          } catch let error as TransferError where error.message.contains("InfoHash") {}
        }
        try require(queue.jobs.count == 1 && queue.job(id)?.magnet == saved && !queue.hasWorkers, "mutated pins")
        let input = dir.appendingPathComponent("pending.torrent")
        try (Data("d4:info".utf8) + metadata.rawInfo + Data("e".utf8)).write(to: input)
        // A layerless hybrid supplied manually must still be rejected.
        do {
          _ = try await queue.importTorrent(input)
          throw TransferError("imported missing layers")
        } catch let error as TransferError where error.message.contains("ピース層") {}
        try await queue.remove(id, staging: true)
      }
      print("OK: pending Magnet pins in four orders, rejected conflicts and preserved settings")
    }
  #endif

  @MainActor private static func checkV2Boundaries(_ root: URL) async throws {
    func text(_ s: String) -> Data { Data(s.utf8) }
    func leaf(_ s: String) -> Data {
      if s.isEmpty { return text("d0:d6:lengthi0eee") }
      return text("d0:d6:lengthi\(s.utf8.count)e11:pieces root32:")
        + Data(SHA256.hash(data: text(s))) + text("ee")
    }
    let mixed = text("1:a") + leaf("") + text("1:b") + leaf("abc") + text("1:c") + leaf("")
      + text("1:d") + leaf("xy") + text("1:e") + leaf("")
    for (name, tree) in [("nested", text("3:subd1:b") + leaf("abc") + text("e")), ("mixed", mixed)] {
      let raw = text("d4:infod9:file treed") + tree
        + text("e12:meta versioni2e4:name4:Test12:piece lengthi16384ee12:piece layersdee")
      let m = try TorrentMetadata(raw)
      let nested = name == "nested"
      let paths = nested ? ["sub/b"] : ["Test/a", "Test/b", "Test/c", "Test/d", "Test/e"]
      try require(m.multi && m.files.map(\.path) == paths, "v2 path mismatch")
      let id = UUID()
      let stage = try TransferSession.shared.appendingPathComponent(id.uuidString.lowercased())
      let payload = stage.appendingPathComponent("payload")
      let out = root.appendingPathComponent(name)
      let journal = root.appendingPathComponent(name + "-receipts")
      let fm = FileManager.default
      for dir in [payload, out, journal] { try fm.createDirectory(at: dir, withIntermediateDirectories: true) }
      defer { try? fm.removeItem(at: stage) }
      for file in m.files where file.length > 0 {
        try text(file.length == 3 ? "abc" : "xy").write(to: payload.appendingPathComponent(file.storageName))
      }
      let all = Set(m.files.indices)
      let plan = WorkerPlan(hash: m.hash, magnet: "", selected: m.files.map(\.storageName),
        downBPS: 0, upBPS: 0, listenPort: 0, discovery: false, publicMagnet: false, peerEncryption: .required)
      try await TransferSession.receive(id: id, input: raw, metadata: m, selection: all,
        plan: plan, rehash: true) { status in
          if status.result == "checking" { return true }
          try require(status.result == "checked" && status.Completed == m.selectableBytes, "boundary rehash")
          return false
      }
      try VerifiedExport.run(metadata: m, selected: all, staging: stage, privateRoot: journal,
        destination: out, id: id) { _ in }
      for file in m.files {
        let contents = try Data(contentsOf: out.appendingPathComponent(file.path))
        try require(contents.count == file.length, "wrong v2 output size")
      }
      guard let receipt = try ExportReceipt.read(ExportReceipt.location(journal, id)) else {
        throw TransferError("missing boundary receipt")
      }
      let source = try SavedSeedSource(m, receipt: receipt, directory: out)
      #if SUIMYAKU_CHECKS || FD_CHECKS
        try require(try source.read(piece: 0, offset: 0, count: 3) == text("abc"), "first v2 seed")
        if !nested { try require(try source.read(piece: 1, offset: 0, count: 2) == text("xy"), "second v2 seed") }
      #endif
    }
    print("OK: v2 single nested file and leading, middle, trailing empty files via IPC, export and seed")
  }

  @MainActor private static func checkV2(_ root: URL, hybrid: Data, data: Data) async throws {
    var raw = hybrid
    guard let start = raw.range(of: Data("5:files".utf8)),
      let stop = raw.range(of: Data("12:meta version".utf8)) else { throw TransferError("missing v1 files") }
    raw.removeSubrange(start.lowerBound..<stop.lowerBound)
    guard let pieces = raw.range(of: Data("6:pieces80:".utf8)) else { throw TransferError("missing v1 pieces") }
    raw.removeSubrange(pieces.lowerBound..<(pieces.upperBound + 80))
    let m = try TorrentMetadata(raw)
    let hash = hex(SHA256.hash(data: m.rawInfo))
    try require(m.isV2Only && m.hash == hash && m.v2Hash == hash && m.hasV2PieceHashes, "v2 identity")
    try require(m.files.map(\.offset) == [0, 32768, 131072] && m.selectableBytes == 65549, "v2 offsets")
    let selection = try SelectionSize(metadata: m, selected: [0, 1])
    try require(selection.staging == 65549 && selection.output == 65549, "v2 gap charged")
    let link = "magnet:?xt=urn:btmh:1220" + hash
    try MagnetInput(link).validate(m)
    let other = String(hash.prefix(40)) + String(repeating: "a", count: 24)
    try expectError("short hash accepted") { try MagnetInput("magnet:?xt=urn:btmh:1220" + other).validate(m) }
    let noLayers = Data("d4:info".utf8) + m.rawInfo + Data("e".utf8)
    try expectError("v2 missing layer") { _ = try TorrentMetadata(noLayers, allowMissingLayers: true) }
    var broken = raw
    broken[broken.count - 3] ^= 1
    try expectError("v2 bad layer") { _ = try TorrentMetadata(broken) }
    let tiny = Data("d4:infod9:file treed3:oned0:d6:lengthi3e11:pieces root32:".utf8)
      + Data(SHA256.hash(data: Data("abc".utf8)))
      + Data("eee12:meta versioni2e4:name3:alt12:piece lengthi16384ee12:piece layersdee".utf8)
    let single = try TorrentMetadata(tiny)
    try require(single.name == "one" && !single.multi && single.files[0].path == "one", "v2 advisory name")
    for (before, after) in [("3:one", "2:.."), ("i16384e", "i16385e"), ("i3e11:", "i9223372036854775807e11:"),
      ("6:lengthi3e", "4:attr1:l6:lengthi3e"), ("4:name3:alt", "4:name3:alt6:pieces0:")] {
      var invalid = tiny
      guard let range = invalid.range(of: Data(before.utf8)) else { throw TransferError("v2 fixture") }
      invalid.replaceSubrange(range, with: after.utf8)
      try expectError("accepted v2 \(after)") { _ = try TorrentMetadata(invalid) }
    }
    let fm = FileManager.default
    let id = UUID()
    let stage = try TransferSession.shared.appendingPathComponent(id.uuidString.lowercased())
    let payload = stage.appendingPathComponent("payload")
    let out = root.appendingPathComponent("pure-out")
    let journal = root.appendingPathComponent("pure-receipts")
    for dir in [payload, out, journal] { try fm.createDirectory(at: dir, withIntermediateDirectories: true) }
    defer { try? fm.removeItem(at: stage) }
    let source = payload.appendingPathComponent(m.files[1].storageName)
    try data.write(to: source)
    func rehash(_ selected: Set<Int>, _ expected: Int64, pin: String? = nil) async throws {
      let plan = WorkerPlan(hash: pin ?? m.hash, magnet: "",
        selected: m.files.filter { selected.contains($0.id) }.map(\.storageName),
        downBPS: 0, upBPS: 0, listenPort: 0, discovery: false, publicMagnet: false, peerEncryption: .required)
      try await TransferSession.receive(id: id, input: raw, metadata: m, selection: selected,
        plan: plan, rehash: true) { status in
          if status.result == "checking" { return true }
          try require(status.result == "checked" && status.Completed == expected, "v2 IPC rehash")
          return false
      }
    }
    do {
      try await rehash([1], 65546, pin: other)
      throw TransferError("worker accepted a truncated v2 identity")
    } catch let e as TransferError where e.message.contains("ワーカーがメタデータを受理") {}
    try await rehash([1], 65546)
    try VerifiedExport.run(metadata: m, selected: [1], staging: stage, privateRoot: journal,
      destination: out, outputName: "Partial") { _ in }
    try require(try fm.contentsOfDirectory(atPath: out.appendingPathComponent("Partial").path) == ["b"],
      "v2 exported an unselected neighbour")
    try Data("abc".utf8).write(to: payload.appendingPathComponent(m.files[0].storageName))
    let all: Set<Int> = [0, 1, 2]
    try await rehash(all, 65549)
    var damaged = data
    damaged[damaged.count - 1] ^= 1
    try damaged.write(to: source)
    try await rehash(all, 65539)
    do {
      try VerifiedExport.run(metadata: m, selected: all, staging: stage, privateRoot: journal,
        destination: out, id: id) { _ in }
      throw TransferError("v2 published damaged staging")
    } catch where VerifiedExport.requiresStagingRecheck(error) {}
    try data.write(to: source)
    try VerifiedExport.run(metadata: m, selected: all, staging: stage, privateRoot: journal,
      destination: out, id: id) { _ in }
    guard let receipt = try ExportReceipt.read(ExportReceipt.location(journal, id)) else {
      throw TransferError("missing v2 receipt")
    }
    let saved = try SavedSeedSource(m, receipt: receipt, directory: out)
    #if SUIMYAKU_CHECKS || FD_CHECKS
      try require(try saved.read(piece: 0, offset: 0, count: 3) == Data("abc".utf8)
        && saved.read(piece: 3, offset: 0, count: 10) == data.suffix(10), "v2 seed short pieces")
      try expectError("seeded gap") { _ = try saved.read(piece: 0, offset: 3, count: 1) }
    #endif
    #if SUIMYAKU_CHECKS
      let queue = TransferQueue(root: root.appendingPathComponent("pure-queue"))
      try queue.applySettings(QueueSettings(discovery: false))
      queue.magnetFixture = raw
      let ticket = try await queue.importMagnet(link)
      try await wait(queue, id: ticket) { $0.phase == .configure && !queue.hasWorkers }
      let input = root.appendingPathComponent("pure.torrent")
      try raw.write(to: input)
      try require(try await queue.importTorrent(input) == ticket, "duplicate v2 torrent")
      try require(try await queue.importMagnet(link) == ticket, "duplicate v2 magnet")
      try require(queue.job(ticket)?.hash == hash, "v2 queue lost full hash")
      queue.checkpoint()
      let copy = root.appendingPathComponent("v2-restored")
      try fm.copyItem(at: queue.root, to: copy)
      let restored = TransferQueue(root: copy)
      restored.load()
      try require(restored.job(ticket)?.phase == .configure && !restored.hasWorkers, "v2 restore started worker")
      try require(try await restored.metadata(ticket).hash == hash, "v2 identity not persisted")
      try await queue.remove(ticket, staging: true)
    #endif
    print("OK: v2 identity, layers, FD rehash, gap, partial export, corruption recovery and seed")
  }

  @MainActor static func checkHybrid(_ root: URL) async throws {
    let fm = FileManager.default
    let data = Data((0..<65546).map { UInt8(truncatingIfNeeded: $0 / 17) })
    let raw = alignedHybrid(data)
    try await checkV2(root, hybrid: raw, data: data)
    try await checkV2Boundaries(root)
    let frame = #"{"version":1,"jobID":"job","result":"retryTracker","Completed":0,"Uploaded":0,"Downloaded":0,"Peers":0}"#
    func validate(_ json: String) throws {
      let reply = try JSONDecoder().decode(WorkerStatus.self, from: Data(json.utf8))
      _ = try reply.expectedBytes(job: "job", magnet: true)
    }
    try validate(frame)
    let stale = String(frame.dropLast()) + #","pendingLayers":3}"#
    try expectError("accepted old tracker layer count") { try validate(stale) }
    try validate(stale.replacingOccurrences(of: "retryTracker", with: "metadata"))
    let m = try TorrentMetadata(raw)
    try require(m.hasV2PieceHashes && m.selectableFiles.map(\.id) == [0, 2, 3], "hybrid layout")
    let missing = alignedHybrid(data, layers: false)
    let fallback = try TorrentMetadata(missing, allowMissingLayers: true)
    try require(!fallback.hasV2PieceHashes && fallback.v2Hash == m.v2Hash, "metadata-only hash")
    try expectError("missing required layer") { _ = try TorrentMetadata(missing, allowMissingLayers: false) }
    let empty = Data(missing.dropLast()) + Data("12:piece layersdee".utf8)
    try require(try !TorrentMetadata(empty, allowMissingLayers: true).hasV2PieceHashes, "empty layer fallback")
    try expectError("accepted empty required layer on import") { _ = try TorrentMetadata(empty) }
    let outer = Data(raw.dropLast()) + Data("7:comment4:teste".utf8)
    try require(try TorrentMetadata(outer).rawInfo == m.rawInfo, "outer metadata order")
    let duplicate = Data(outer.dropLast()) + Data("7:comment4:teste".utf8)
    try expectError("duplicate outer key") { _ = try TorrentMetadata(duplicate) }
    var unsorted = raw
    guard let fields = unsorted.range(of: Data("12:meta versioni2e4:name4:Test".utf8)) else {
      throw TransferError("missing hybrid fields")
    }
    unsorted.replaceSubrange(fields, with: "4:name4:Test12:meta versioni2e".utf8)
    try expectError("unsorted info") { _ = try TorrentMetadata(unsorted) }
    var corrupt = raw
    corrupt[corrupt.count - 3] ^= 1
    try expectError("altered binary piece layer") { _ = try TorrentMetadata(corrupt) }
    for (before, after) in [
      ("1:bd0:", "1:zd0:"), ("i32765e", "i32764e"), ("i32768e", "i32767e"),
      ("i0eeee", "i1eeee"), ("4:attr1:p", "4:attr1:h"), ("i2e4:name", "i3e4:name"),
    ] {
      var invalid = raw
      guard let range = invalid.range(of: Data(before.utf8)) else { throw TransferError("fixture") }
      invalid.replaceSubrange(range, with: after.utf8)
      try expectError("accepted \(after)") { _ = try TorrentMetadata(invalid) }
    }
    guard let expected = m.files[2].piecesRoot, let v2 = m.v2Hash else { throw TransferError("roots") }
    var tree = HybridMerkle()
    for i in stride(from: 0, to: data.count, by: 997) {
      tree.update(data[i..<min(data.count, i + 997)])
    }
    try tree.verify(expected)
    let stage = root.appendingPathComponent("hybrid-stage")
    let payload = stage.appendingPathComponent("payload")
    let output = root.appendingPathComponent("hybrid-out")
    let journal = root.appendingPathComponent("hybrid-receipts")
    for dir in [payload, output, journal] { try fm.createDirectory(at: dir, withIntermediateDirectories: true) }
    let source = payload.appendingPathComponent(m.files[2].storageName)
    try data.write(to: source)
    var reverse = raw
    guard let hashes = reverse.range(of: m.hashes) else { throw TransferError("missing v1 hashes") }
    reverse[hashes.upperBound - 1] ^= 1
    let wrongBytes = alignedHybrid(data, conflict: true)
    let wrong = try TorrentMetadata(wrongBytes)
    try expectError("merged a different info dictionary") {
      _ = try wrong.supplement(missing, from: wrongBytes, check: {})
    }
    try expectError("merged a corrupted layer") {
      _ = try m.supplement(missing, from: corrupt, check: {})
    }
    var damaged = data
    damaged[damaged.count - 1] ^= 1
    try damaged.write(to: source)
    do {
      try VerifiedExport.run(metadata: m, selected: [2], staging: stage, privateRoot: journal,
        destination: output) { _ in }
      throw TransferError("published damaged staging")
    } catch where VerifiedExport.requiresStagingRecheck(error) {}
    try data.write(to: source)
    try require(wrong.hashes == m.hashes, "conflict must pass v1")
    let tail = Data(data.suffix(10))
    try SavedSeedSource.verifyHashes(tail, metadata: m, piece: 3, firstFile: 2)
    try SavedSeedSource.verifyHashes(tail, metadata: fallback, piece: 3, firstFile: 2)
    try expectError("hybrid seed accepted only v1") {
      try SavedSeedSource.verifyHashes(tail, metadata: wrong, piece: 3, firstFile: 2)
    }
    let badV1 = try TorrentMetadata(reverse)
    try expectError("hybrid seed accepted only v2") {
      try SavedSeedSource.verifyHashes(tail, metadata: badV1, piece: 3, firstFile: 2)
    }
    print("OK: cached seed admission checks both hybrid hashes when layers exist")
    do {
      try VerifiedExport.run(metadata: wrong, selected: [2], staging: stage, privateRoot: journal,
        destination: output) { _ in }
      throw TransferError("published despite wrong v2 root")
    } catch let error as TransferError where error.message == HybridMerkle.mismatch.message {}
    try require(try fm.contentsOfDirectory(atPath: output.path).isEmpty && Data(contentsOf: source) == data,
      "failed export changed output or staging")
    try VerifiedExport.run(metadata: fallback, selected: [2], staging: stage, privateRoot: journal,
      destination: output) { _ in }
    let partial = output.appendingPathComponent("Test")
    try require(try fm.contentsOfDirectory(atPath: partial.path) == ["b"] &&
      Data(contentsOf: partial.appendingPathComponent("b")) == data, "partial hybrid output")
    try Data("abc".utf8).write(to: payload.appendingPathComponent(m.files[0].storageName))
    let id = UUID()
    try VerifiedExport.run(metadata: m, selected: [0, 2, 3], staging: stage, privateRoot: journal,
      destination: output, id: id, outputName: "All") { _ in }
    guard let receipt = try ExportReceipt.read(ExportReceipt.location(journal, id)) else {
      throw TransferError("missing hybrid receipt")
    }
    let saved = try SavedSeedSource(m, receipt: receipt, directory: output)
    #if SUIMYAKU_CHECKS || FD_CHECKS
      try require(try saved.read(piece: 0, offset: 0, count: 4) == Data("abc".utf8) + Data([0])
        && saved.read(piece: 3, offset: 0, count: 10) == data.suffix(10), "hybrid seed padding")
    #endif
    // Cross the real sandbox/FD boundary with a multi-file hybrid. Both the
    // v1 padding and the v2 short tail must be accepted by the worker.
    let job = UUID()
    let stageRoot = try TransferSession.shared.appendingPathComponent(job.uuidString.lowercased())
    let stored = stageRoot.appendingPathComponent("payload")
    try fm.createDirectory(at: stored, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: stageRoot) }
    try Data("abc".utf8).write(to: stored.appendingPathComponent(m.files[0].storageName))
    try data.write(to: stored.appendingPathComponent(m.files[2].storageName))
    for bytes in [raw, missing, empty, outer, reverse, wrongBytes] {
      let conflict = bytes == reverse || bytes == wrongBytes
      let metadata = try TorrentMetadata(bytes, allowMissingLayers: true)
      let plan = WorkerPlan(hash: metadata.hash, magnet: "", selected: metadata.selectableFiles.map(\.storageName),
        downBPS: 0, upBPS: 0, listenPort: 0, discovery: false, publicMagnet: false, peerEncryption: .required)
      do {
        try await TransferSession.receive(id: job, input: bytes, metadata: metadata,
          selection: [0, 2, 3], plan: plan, rehash: true) { status in
            if status.result == "checking" { return true }
            try require(status.result == "checked" && status.Completed == metadata.selectableBytes,
              "incomplete hybrid rehash")
            return false
        }
        try require(!conflict, "worker accepted mismatched v2 piece")
      } catch let error as TransferError where error.message == HybridMerkle.mismatch.message {
        try require(conflict, "worker rejected valid hybrid")
      }
    }
    print("OK: multi-file hybrid worker IPC, v1 padding, v2 short piece, missing layer and conflict")
    let link = "magnet:?xt=urn:btih:" + m.hash
    let topic = "&xt=urn:btmh:1220" + v2.uppercased()
    let bad = link + "&xt=urn:btmh:1220" + String(repeating: "0", count: 64)
    try MagnetInput(link + topic).validate(m)
    for suffix in [topic + topic, String(topic.dropLast()), "&xt=urn:btmh:1120" + v2] {
      try expectError("invalid btmh") { _ = try MagnetInput(link + suffix) }
    }
    try expectError("mismatching btmh") { try MagnetInput(bad).validate(m) }
    #if SUIMYAKU_CHECKS
      let queue = TransferQueue(root: root.appendingPathComponent("hybrid-queue"))
      try queue.applySettings(QueueSettings(discovery: false))
      let onlyV2 = "magnet:?xt=urn:btmh:1220" + v2
      queue.magnetFixture = raw
      try await checkPending(root, v1: link, v2: onlyV2, both: link + topic, metadata: m)
      let viaV2 = try await queue.importMagnet(onlyV2)
      try await wait(queue, id: viaV2) { $0.phase == .configure && !queue.hasWorkers }
      try require(queue.job(viaV2)?.hash == m.hash && queue.job(viaV2)?.hybridV2Hash == v2,
        "hybrid Magnet did not retain both keys")
      try require(try await queue.importMagnet(link) == viaV2, "hybrid btih duplicate")
      try require(try await queue.importMagnet(onlyV2) == viaV2, "hybrid btmh duplicate")
      try await queue.remove(viaV2, staging: true)
      queue.magnetFixture = missing
      let failed = try await queue.importMagnet(bad)
      try await wait(queue, id: failed) { $0.phase == .failed && !queue.hasWorkers }
      try require(!fm.fileExists(atPath: queue.inputURL(failed).path), "persisted unpinned metadata")
      let input = root.appendingPathComponent("aligned.torrent")
      try raw.write(to: input)
      do {
        _ = try await queue.importTorrent(input)
        throw TransferError("overrode pinned hash")
      } catch let error as TransferError where error.message.contains("InfoHash") {}
      for pin in [bad, "magnet:?xt=urn:btih:" + String(repeating: "f", count: 40) + topic] {
        let wrong = pin == bad ? failed : try await queue.importMagnet(pin)
        try await wait(queue, id: wrong) { $0.phase == .failed && !queue.hasWorkers }
        do {
          _ = try await queue.importTorrent(input, forMagnet: wrong)
          throw TransferError("accepted only one matching hybrid hash")
        } catch let error as TransferError where error.message.contains("InfoHash") {}
        try require(queue.job(wrong)?.magnet != nil && !fm.fileExists(atPath: queue.inputURL(wrong).path),
          "partial hybrid match modified pending job")
        try await queue.remove(wrong, staging: true)
      }
      queue.simulateMetadataTimeout = true
      let separateV1 = try await queue.importMagnet(link)
      let separateV2 = try await queue.importMagnet(onlyV2)
      try await wait(queue, id: separateV2) { $0.magnetRetryAt != nil && !queue.hasWorkers }
      do {
        _ = try await queue.importTorrent(input, forMagnet: separateV1)
        throw TransferError("merged independent pending jobs")
      } catch let error as TransferError where error.message.contains("別々") {}
      try require(queue.jobs.count == 2 && queue.jobs.allSatisfy { $0.magnet != nil }, "merged hybrid pins")
      try await queue.removeFromList([separateV1, separateV2])
      queue.simulateMetadataTimeout = false
      let ticket = try await queue.importMagnet(link + topic)
      try await wait(queue, id: ticket) { $0.phase == .configure && !queue.hasWorkers }
      try require(try await queue.importMagnet(link + topic) == ticket, "duplicate hybrid")
      do {
        _ = try await queue.importMagnet(bad)
        throw TransferError("accepted wrong duplicate")
      } catch let error as TransferError where error.message.contains("InfoHash") {}
      // A supplemental .torrent must never replace the Magnet's tracker set.
      let incoming = Data("d8:announce20:https://invalid.test".utf8) + raw.dropFirst()
      try incoming.write(to: input)
      try require(try !TorrentMetadata(incoming).trackers.isEmpty, "fixture tracker missing")
      try await checkLayerUpgrade(queue, ticket: ticket, input: input, metadata: fallback,
        bytes: data, root: root, active: true)
      let timeout = try await queue.importMagnet(link + topic)
      try await wait(queue, id: timeout) { $0.phase == .configure && !queue.hasWorkers }
      try await checkLayerUpgrade(queue, ticket: timeout, input: input, metadata: fallback,
        bytes: data, root: root, active: true, shutdownTimeout: true)
      print("OK: unconfirmed worker exit blocks automatic layer upgrade restart until manual resume")
      queue.magnetFixture = empty
      let paused = try await queue.importMagnet(link + topic)
      try await wait(queue, id: paused) { $0.phase == .configure && !queue.hasWorkers }
      try await checkLayerUpgrade(queue, ticket: paused, input: input, metadata: fallback,
        bytes: data, root: root, active: false)
      print("OK: active and paused layer upgrades preserve trackers and bytes, corrupt staging recovers")
    #endif
    print("OK: hybrid layout, layers, short tail, dual verification, partial export, saved seed and Magnet pins")
  }
}
