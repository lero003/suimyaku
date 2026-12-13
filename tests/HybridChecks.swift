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

  @MainActor static func checkHybrid(_ root: URL) async throws {
    let fm = FileManager.default
    let data = Data((0..<65546).map { UInt8(truncatingIfNeeded: $0 / 17) })
    let raw = alignedHybrid(data)
    let m = try TorrentMetadata(raw)
    try require(m.hasV2PieceHashes && m.selectableFiles.map(\.id) == [0, 2, 3], "hybrid layout")
    let missing = alignedHybrid(data, layers: false)
    let fallback = try TorrentMetadata(missing, allowMissingLayers: true)
    try require(!fallback.hasV2PieceHashes && fallback.v2Hash == m.v2Hash, "metadata-only hash")
    try expectError("missing required layer") { _ = try TorrentMetadata(missing, allowMissingLayers: false) }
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
    let wrong = try TorrentMetadata(alignedHybrid(data, conflict: true))
    try require(wrong.hashes == m.hashes, "conflict must pass v1")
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
    for bytes in [raw, missing, alignedHybrid(data, conflict: true)] {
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
        try require(metadata.hash != wrong.hash, "worker accepted mismatched v2 piece")
      } catch let error as TransferError where error.message == HybridMerkle.mismatch.message {
        try require(metadata.hash == wrong.hash, "worker rejected valid hybrid")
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
      try await queue.remove(failed, staging: true)
      let ticket = try await queue.importMagnet(link + topic)
      try await wait(queue, id: ticket) { $0.phase == .configure && !queue.hasWorkers }
      try require(try await queue.importMagnet(link + topic) == ticket, "duplicate hybrid")
      do {
        _ = try await queue.importMagnet(bad)
        throw TransferError("accepted wrong duplicate")
      } catch let error as TransferError where error.message.contains("InfoHash") {}
      try await queue.remove(ticket, staging: true)
    #endif
    print("OK: hybrid layout, layers, short tail, dual verification, partial export, saved seed and Magnet pins")
  }
}
