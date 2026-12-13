import CryptoKit
import Darwin
import Foundation

/// Only this process holds the bookmark and file descriptors. Each session
/// serializes reads, retaining up to 64 MiB of verified pieces.
struct SavedSeedSource: Sendable {
  private struct Stamp: Equatable, Sendable {
    let device: dev_t
    let inode: ino_t
    let seconds, nanos: Int

    init(_ st: stat) throws {
      guard st.st_nlink == 1, st.st_mode & S_IFMT == S_IFREG else { throw mismatch }
      device = st.st_dev
      inode = st.st_ino
      seconds = st.st_mtimespec.tv_sec
      nanos = st.st_mtimespec.tv_nsec
    }
  }

  private let meta: TorrentMetadata
  private let receipt: ExportReceipt
  private let directory: FileHandle
  private let stamps: [Int: Stamp]
  private var name: String { receipt.outputName ?? meta.name }
  private static let mismatch = TransferError("保存済みファイルに変更があるか、読み出せないためシードを停止しました。")

  init(_ meta: TorrentMetadata, receipt: ExportReceipt, directory: URL,
    check: BlockingIO.Check = {}, progress: @Sendable (Double) -> Void = { _ in }) throws {
    let name = receipt.outputName ?? meta.name
    guard TorrentMetadata.isValidComponent(name),
      receipt.selected == Set(meta.selectableFiles.map(\.id)) else {
      throw TransferError("全ファイルを保存したジョブだけシードできます。")
    }
    let fd = open(directory.path, O_RDONLY | O_NOFOLLOW | O_DIRECTORY | O_CLOEXEC)
    guard fd >= 0 else { throw DestinationUnavailable() }
    self.directory = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    guard receipt.destination.matches(try FileIdentity(fd: fd)),
      receipt.final?.matches(try FileIdentity.at(fd, name)) == true else { throw Self.mismatch }
    var stamps = [Int: Stamp]()
    try receipt.verifyOutput(meta, parent: fd, check: check, progress: progress, inspect: { id, leaf, st in
      guard receipt.destination.sameVolume(as: try FileIdentity(fd: leaf)) else { throw Self.mismatch }
      stamps[id] = try Stamp(st)
    })
    self.stamps = stamps
    self.meta = meta
    self.receipt = receipt
    try validateRoot()
  }

  private func validateRoot() throws {
    guard receipt.final?.matches(try FileIdentity.at(directory.fileDescriptor, name)) == true
    else { throw Self.mismatch }
  }

  private func withFile(_ file: TorrentFile, _ body: (Int32) throws -> Void) throws {
    var fd = dup(directory.fileDescriptor)
    guard fd >= 0 else { throw Self.mismatch }
    defer { close(fd) }
    let path = [name] + file.components.dropFirst()
    for (index, part) in path.enumerated() {
      let flags = O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK
      let next = openat(fd, part, flags | (index == path.count - 1 ? 0 : O_DIRECTORY))
      guard next >= 0 else { throw Self.mismatch }
      close(fd)
      fd = next
    }
    var st = stat()
    guard fstat(fd, &st) == 0, st.st_size == file.length, try Stamp(st) == stamps[file.id],
      receipt.destination.sameVolume(as: try FileIdentity(fd: fd)) else { throw Self.mismatch }
    try body(fd)
  }

  // Bound background work even when a torrent has tens of thousands of files.
  func checkFiles(from cursor: Int) throws -> Int {
    try validateRoot()
    let end = min(cursor + 16, meta.selectableFiles.count)
    for file in meta.selectableFiles[cursor..<end] { try withFile(file) { _ in } }
    return end == meta.selectableFiles.count ? 0 : end
  }

  private func pieceSize(_ piece: Int) throws -> Int {
    guard let size = meta.pieceSize(piece) else { throw Self.mismatch }
    return size
  }

  static func readExactly(_ fd: Int32, into buffer: UnsafeMutableRawBufferPointer,
    offset: off_t, check: BlockingIO.Check,
    read: (Int32, UnsafeMutableRawPointer, Int, off_t) -> Int = { pread($0, $1, $2, $3) }) throws {
    var done = 0
    while done < buffer.count {
      try check()
      let count = min(1 << 20, buffer.count - done)
      let n = read(fd, buffer.baseAddress!.advanced(by: done), count, offset + off_t(done))
      if n < 0 && errno == EINTR { continue }
      guard n > 0, n <= count else { throw mismatch }
      done += n
    }
  }

  // Oldest first. Evict before allocating the next piece, including on a miss
  // for a single maximum-size piece. Failed verifications never enter the cache.
  struct PieceCache {
    let capacity: Int
    let byteLimit: Int
    private var entries: [(index: Int, data: Data)] = []

    init(capacity: Int = 8, byteLimit: Int = 64 << 20) {
      self.capacity = capacity
      self.byteLimit = byteLimit
    }

    mutating func value(_ piece: Int, size: Int, load: () throws -> Data) throws -> Data {
      guard capacity > 0, size > 0, size <= byteLimit else { throw mismatch }
      if let index = entries.firstIndex(where: { $0.index == piece }) {
        let hit = entries.remove(at: index)
        entries.append(hit)
        return hit.data
      }
      var used = entries.reduce(0) { $0 + $1.data.count }
      while entries.count >= capacity || used > byteLimit - size {
        used -= entries.removeFirst().data.count
      }
      let bytes = try load()
      guard bytes.count == size else { throw mismatch }
      entries.append((piece, bytes))
      return bytes
    }
  }

  private func verifiedPiece(_ piece: Int, check: BlockingIO.Check) throws -> Data {
    let size = try pieceSize(piece)
    let start = Int64(piece) * meta.pieceLength
    try validateRoot()
    var low = 0, high = meta.files.count
    while low < high {
      let mid = (low + high) / 2, file = meta.files[mid]
      if file.offset + file.length <= start { low = mid + 1 } else { high = mid }
    }
    var bytes = Data(count: size)
    for file in meta.files[low...] {
      if file.offset >= start + Int64(size) { break }
      if file.padding || file.length == 0 { continue }
      try check()
      let lo = max(file.offset, start), hi = min(file.offset + file.length, start + Int64(size))
      try withFile(file) { fd in
        try bytes.withUnsafeMutableBytes { raw in
          try Self.readExactly(fd, into: .init(rebasing: raw[Int(lo - start)..<Int(hi - start)]),
            offset: lo - file.offset, check: check)
        }
      }
    }
    try Self.verifyHashes(bytes, metadata: meta, piece: piece, firstFile: low)
    return bytes
  }

  static func verifyHashes(_ bytes: Data, metadata meta: TorrentMetadata, piece: Int, firstFile low: Int) throws {
    guard meta.pieceSize(piece) == bytes.count else { throw mismatch }
    if !meta.isV2Only {
      guard Insecure.SHA1.hash(data: bytes).elementsEqual(meta.hashes[piece * 20 ..< (piece + 1) * 20])
      else { throw Self.mismatch }
    }
    if meta.hasV2PieceHashes {
      guard meta.files.indices.contains(low), let expected = meta.v2PieceHash(piece, file: meta.files[low])
      else { throw Self.mismatch }
      let file = meta.files[low]
      // v1 hashes include explicit zero padding. BEP 52 hashes only the
      // real bytes of the aligned file and pads the tree with zero hashes.
      let start = Int64(piece) * meta.pieceLength
      let real = min(Int64(bytes.count), file.offset + file.length - start)
      guard file.offset <= start, real > 0 else { throw Self.mismatch }
      var tree = HybridMerkle()
      tree.update(bytes.prefix(Int(real)))
      let minimum = file.length > meta.pieceLength ? meta.pieceLength : 0
      guard tree.matches(expected, minimumLength: minimum) else { throw Self.mismatch }
    }
  }

  #if SUIMYAKU_CHECKS || FD_CHECKS
  func read(piece: Int, offset: Int, count: Int) throws -> Data {
    let size = try pieceSize(piece)
    guard offset >= 0, count > 0, offset <= size - count else { throw Self.mismatch }
    return try verifiedPiece(piece, check: {}).subdata(in: offset ..< offset + count)
  }
  #endif

  func serve(_ socket: Int32, check: BlockingIO.Check) throws {
    var request = [UInt32](repeating: 0, count: 4)
    var cache = PieceCache()
    while true {
      let received = recv(socket, &request, 16, MSG_WAITALL)
      if received < 0 && errno == EINTR { continue }
      guard received == 16, request[0].bigEndian == 2 else { return }
      try check()
      let piece = Int(request[1].bigEndian)
      let offset = Int(request[2].bigEndian), count = Int(request[3].bigEndian)
      let size = try pieceSize(piece)
      guard (1...65536).contains(count), offset <= size - count else { return }
      let bytes = try cache.value(piece, size: size) { try verifiedPiece(piece, check: check) }
      // Never reopen a file between hash verification and the send.
      try bytes.withUnsafeBytes { raw in
        var sent = 0
        while sent < count {
          try check()
          let n = send(socket, raw.baseAddress!.advanced(by: offset + sent), count - sent, 0)
          if n < 0 && errno == EINTR { continue }
          guard n > 0 else { throw Self.mismatch }
          sent += n
        }
      }
    }
  }
}
