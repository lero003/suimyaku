import CoreServices
import CryptoKit
import Darwin
import Foundation

enum VerifiedExport {
  private static let directoryFlags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
  private static let missing = TransferError("受信データが不足しているか、検証中に変更されました。")
  private static let outputError = TransferError("保存先に書き込めません。空き容量とアクセス権を確認してください。")

  static func available(_ url: URL) throws -> Int64 {
    var fs = statfs()
    guard statfs(url.path, &fs) == 0 else { throw outputError }
    return Int64(clamping: UInt64(fs.f_bavail) * UInt64(fs.f_bsize))
  }

  static func run(
    metadata m: TorrentMetadata, selected: Set<Int>, staging: URL,
    privateRoot: URL, destination: URL, progress: @Sendable (Double) -> Void
  ) throws {
    let files = m.files.filter { selected.contains($0.id) && !$0.padding }
    guard !files.isEmpty else { throw TransferError("保存するファイルを選択してください。") }
    let needed = files.reduce(Int64(0)) { $0 + $1.length }
    guard try available(destination) - (2 << 30) >= needed else { throw outputError }
    // Selected files can start or end midway through a v1 piece. Snapshot
    // the adjoining data too, and verify whole pieces before publishing.
    var pieces = IndexSet()
    for file in files where file.length > 0 {
      pieces.insert(
        integersIn: Int(
          file.offset / m.pieceLength)...Int((file.offset + file.length - 1) / m.pieceLength))
    }
    let token = UUID().uuidString
    let snapshot = privateRoot.appendingPathComponent("verify-" + token)
    guard mkdir(snapshot.path, 0o700) == 0 else { throw missing }
    defer { try? FileManager.default.removeItem(at: snapshot) }
    let root = open(staging.path, directoryFlags)
    guard root >= 0 else { throw missing }
    defer { close(root) }
    let source = openat(root, "payload", directoryFlags)
    guard source >= 0 else { throw missing }
    defer { close(source) }
    let snapshots = open(snapshot.path, directoryFlags)
    guard snapshots >= 0 else { throw missing }
    defer { close(snapshots) }

    for f in m.files where !f.padding && f.length > 0 {
      let range = Int(f.offset / m.pieceLength)...Int((f.offset + f.length - 1) / m.pieceLength)
      guard pieces.intersects(integersIn: range) else { continue }
      try Task.checkCancellation()
      let fd = openat(source, f.storageName, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
      guard fd >= 0 else { throw missing }
      defer { close(fd) }
      var st = stat()
      guard fstat(fd, &st) == 0, st.st_mode & S_IFMT == S_IFREG, st.st_nlink == 1,
        st.st_size <= f.length,
        !selected.contains(f.id) || st.st_size == f.length,
        fclonefileat(fd, snapshots, String(f.id), 0) == 0
      else { throw missing }
    }

    var index = 0
    var verified = 0
    for range in pieces.rangeView {
      var pos = Int64(range.lowerBound) * m.pieceLength
      for piece in range {
        var digest = Insecure.SHA1()
        var remaining = min(m.pieceLength, m.size - pos)
        while remaining > 0 {
          try Task.checkCancellation()
          while index < m.files.count && m.files[index].offset + m.files[index].length <= pos {
            index += 1
          }
          guard index < m.files.count else { throw missing }
          let f = m.files[index]
          var count = min(remaining, f.offset + f.length - pos)
          let handle =
            f.padding
            ? nil : try FileHandle(forReadingFrom: snapshot.appendingPathComponent(String(f.id)))
          defer { try? handle?.close() }
          try handle?.seek(toOffset: UInt64(pos - f.offset))
          while count > 0 {
            let n = Int(min(1 << 20, count))
            let bytes = try handle?.read(upToCount: n) ?? (f.padding ? Data(count: n) : Data())
            guard bytes.count == n else { throw missing }
            digest.update(data: bytes)
            count -= Int64(n)
            pos += Int64(n)
            remaining -= Int64(n)
          }
        }
        let offset = piece * 20
        guard digest.finalize().elementsEqual(m.hashes[offset..<(offset + 20)]) else {
          throw missing
        }
        verified += 1
        if verified == pieces.count || verified % 32 == 0 {
          progress(Double(verified) / Double(pieces.count))
        }
      }
    }

    let dest = open(destination.path, directoryFlags)
    guard dest >= 0 else { throw outputError }
    defer { close(dest) }
    let temp = ".suimyaku-" + token
    guard mkdirat(dest, temp, 0o700) == 0 else { throw outputError }
    // The temporary tree and the final name are on the destination volume.
    defer { try? FileManager.default.removeItem(at: destination.appendingPathComponent(temp)) }
    let base = openat(dest, temp, directoryFlags)
    guard base >= 0 else { throw outputError }
    defer { close(base) }
    var untilSpaceCheck: Int64 = 0
    for f in files {
      try Task.checkCancellation()
      var parent = dup(base)
      guard parent >= 0 else { throw outputError }
      defer { close(parent) }
      for component in f.components.dropLast() {
        if mkdirat(parent, component, 0o700) != 0 && errno != EEXIST { throw outputError }
        let child = openat(parent, component, directoryFlags)
        guard child >= 0 else { throw outputError }
        close(parent)
        parent = child
        try quarantine(child)
      }
      let leaf = f.components.last!
      let output = openat(parent, leaf, O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
      guard output >= 0 else { throw outputError }
      let writer = FileHandle(fileDescriptor: output, closeOnDealloc: true)
      var sourceHash = SHA256()
      if f.length > 0 {
        let reader = try FileHandle(forReadingFrom: snapshot.appendingPathComponent(String(f.id)))
        defer { try? reader.close() }
        while let bytes = try reader.read(upToCount: 1 << 20), !bytes.isEmpty {
          try Task.checkCancellation()
          if untilSpaceCheck < bytes.count {
            untilSpaceCheck = min(16 << 20, try available(destination) - (2 << 30))
          }
          guard untilSpaceCheck >= bytes.count else { throw outputError }
          untilSpaceCheck -= Int64(bytes.count)
          sourceHash.update(data: bytes)
          try writer.write(contentsOf: bytes)
        }
      }
      try writer.synchronize()
      try writer.seek(toOffset: 0)
      var destHash = SHA256()
      while let bytes = try writer.read(upToCount: 1 << 20), !bytes.isEmpty {
        try Task.checkCancellation()
        destHash.update(data: bytes)
      }
      guard sourceHash.finalize() == destHash.finalize() else { throw outputError }
      try quarantine(output)
      try writer.close()
    }
    try Task.checkCancellation()
    guard renameatx_np(base, m.name, dest, m.name, UInt32(RENAME_EXCL)) == 0 else {
      if errno == EEXIST { throw TransferError("同名の項目があります。別の保存先を選択してください。") }
      throw outputError
    }
  }

  private static func quarantine(_ fd: Int32) throws {
    func present() -> Bool {
      var bytes = [UInt8](repeating: 0, count: 4096)
      let count = bytes.withUnsafeMutableBytes {
        fgetxattr(fd, "com.apple.quarantine", $0.baseAddress, $0.count, 0, 0)
      }
      guard count > 0, let separator = bytes.prefix(count).firstIndex(of: 59),
        let flags = UInt16(String(decoding: bytes[..<separator], as: UTF8.self), radix: 16)
      else { return false }
      return flags & 1 != 0
    }
    // Sandbox can impose a stronger quarantine than the requested fallback.
    if present() { return }
    var path = [CChar](repeating: 0, count: Int(MAXPATHLEN))
    var original = stat()
    var target = stat()
    guard fcntl(fd, F_GETPATH, &path) == 0, fstat(fd, &original) == 0,
      let url = NSURL(
        fileURLWithPath: path.withUnsafeBufferPointer { String(cString: $0.baseAddress!) }
      ).fileReferenceURL() as NSURL?,
      let reference = url.path, stat(reference, &target) == 0,
      original.st_dev == target.st_dev, original.st_ino == target.st_ino
    else {
      throw TransferError("検疫対象のファイルを特定できません。")
    }
    let properties: [String: Any] = [
      kLSQuarantineTypeKey as String: kLSQuarantineTypeOtherDownload,
      kLSQuarantineAgentNameKey as String: "Suimyaku",
      kLSQuarantineTimeStampKey as String: Date(),
    ]
    do { try url.setResourceValue(properties, forKey: .quarantinePropertiesKey) } catch {
      throw TransferError(
        "検疫情報の付与に失敗しました（\((error as NSError).domain) \((error as NSError).code)）。")
    }
    guard present() else { throw TransferError("保存先の検疫属性を確認できません。") }
  }
}
