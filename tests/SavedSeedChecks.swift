import CryptoKit
import Darwin
import Foundation

// Local read-side experiment only. No worker API, sockets or production entry point.
// One outstanding request. The request names a piece, never a path.
private struct SavedSeedSource {
  let meta: TorrentMetadata
  let receipt: ExportReceipt
  let directory: FileHandle
  private var name: String { receipt.outputName ?? meta.name }
  private var mismatch: TransferError { TransferError("saved seed source changed") }

  init(_ meta: TorrentMetadata, receipt: ExportReceipt, directory: URL) throws {
    self.meta = meta
    self.receipt = receipt
    let fd = open(directory.path, O_RDONLY | O_NOFOLLOW | O_DIRECTORY | O_CLOEXEC)
    guard fd >= 0 else { throw OperationFailure("trial.open") }
    self.directory = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    guard receipt.selected == Set(meta.selectableFiles.map(\.id)),
      receipt.destination.matches(try FileIdentity(fd: fd)),
      receipt.final?.matches(try FileIdentity.at(fd, name)) == true else { throw mismatch }
    try receipt.verifyOutput(meta, parent: fd, check: {})
  }

  func read(piece: Int, offset: Int, count: Int) throws -> Data {
    guard (0..<(meta.hashes.count / 20)).contains(piece), offset >= 0, count > 0 else { throw mismatch }
    let start = Int64(piece) * meta.pieceLength
    let size = min(meta.pieceLength, meta.size - start)
    guard count <= size, offset <= size - Int64(count) else { throw mismatch }
    let parent = directory.fileDescriptor
    guard receipt.final?.matches(try FileIdentity.at(parent, name)) == true else { throw mismatch }
    var bytes = Data()
    bytes.reserveCapacity(Int(size))
    for file in meta.files {
      if file.offset >= start + size { break }
      let lo = max(file.offset, start), hi = min(file.offset + file.length, start + size)
      guard hi > lo else { continue }
      let length = Int(hi - lo)
      if file.padding { bytes.append(Data(count: length)); continue }
      var fd = dup(parent)
      guard fd >= 0 else { throw OperationFailure("trial.dup") }
      defer { close(fd) }
      let path = [name] + file.components.dropFirst()
      for (index, part) in path.enumerated() {
        let flags = O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK
        let next = openat(fd, part, flags | (index == path.count - 1 ? 0 : O_DIRECTORY))
        guard next >= 0 else { throw mismatch }
        close(fd)
        fd = next
        guard receipt.destination.sameVolume(as: try FileIdentity(fd: fd)) else { throw mismatch }
      }
      var st = stat()
      guard fstat(fd, &st) == 0, st.st_mode & S_IFMT == S_IFREG, st.st_nlink == 1,
        st.st_size == file.length else { throw mismatch }
      var chunk = Data(count: length)
      let n = chunk.withUnsafeMutableBytes { pread(fd, $0.baseAddress, length, lo - file.offset) }
      guard n == length else { throw mismatch }
      bytes.append(chunk)
    }
    guard bytes.count == size, Insecure.SHA1.hash(data: bytes).elementsEqual(
      meta.hashes[piece * 20 ..< (piece + 1) * 20]) else { throw mismatch }
    return bytes.subdata(in: offset ..< offset + count)
  }
}

extension TransferChecks {
  static func checkSavedSeed(_ root: URL, destination: URL) throws {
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
    let partial = ExportReceipt(token: receipt.token, hash: receipt.hash, selected: [0, 1],
      destination: receipt.destination, outputName: receipt.outputName, final: receipt.final,
      digests: receipt.digests.filter { $0.key != 2 })
    try expectError("partial seed") { _ = try SavedSeedSource(meta, receipt: partial, directory: destination) }
    try expectError("piece overflow") { _ = try source.read(piece: Int.max, offset: 0, count: 1) }
    try expectError("past last piece") { _ = try source.read(piece: 1, offset: 2, count: 2) }
    let folder = destination.appendingPathComponent("renamed")
    defer { try? fm.removeItem(at: folder) }
    let leaf = folder.appendingPathComponent("b")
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
