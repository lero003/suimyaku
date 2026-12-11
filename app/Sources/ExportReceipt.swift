import CryptoKit
import Darwin
import Foundation

struct FileIdentity: Codable, Equatable {
  let device: dev_t
  let inode: ino_t
  let birthSeconds: Int
  let birthNanoseconds: Int
  init(_ st: stat) {
    device = st.st_dev
    inode = st.st_ino
    birthSeconds = st.st_birthtimespec.tv_sec
    birthNanoseconds = st.st_birthtimespec.tv_nsec
  }
  init(fd: Int32) throws {
    var st = stat()
    guard fstat(fd, &st) == 0 else { throw OperationFailure("export.identity") }
    self.init(st)
  }
  static func at(_ parent: Int32, _ name: String) throws -> Self? {
    var st = stat()
    if fstatat(parent, name, &st, AT_SYMLINK_NOFOLLOW) != 0 {
      if errno == ENOENT { return nil }
      throw OperationFailure("export.lookup")
    }
    return Self(st)
  }
}

/// The receipt is in the controller's container. Record the verified object
/// before the exclusive rename, so a crash cannot turn a successful publish
/// into either an overwrite or deletion of the last verified copy.
struct ExportReceipt: Codable {
  let token: UUID
  let hash: String
  let selected: Set<Int>
  let destination: FileIdentity
  var temporary: FileIdentity?
  var final: FileIdentity?
  var digests: [Int: String] = [:]
  var tempName: String { ".suimyaku-" + token.uuidString }

  static func location(_ root: URL, _ id: UUID) -> URL {
    root.appendingPathComponent(id.uuidString + ".export.json")
  }
  static func read(_ url: URL) throws -> Self? {
    do { return try JSONDecoder().decode(Self.self, from: Data(contentsOf: url)) } catch let err
      as NSError where err.domain == NSCocoaErrorDomain && err.code == NSFileReadNoSuchFileError
    { return nil }
  }
  func save(_ url: URL) throws { try JSONEncoder().encode(self).write(to: url, options: .atomic) }
  func cleanTemporary(parent: Int32, at directory: URL) throws {
    guard let temporary, try FileIdentity.at(parent, tempName) == temporary else { return }
    try FileManager.default.removeItem(at: directory.appendingPathComponent(tempName))
  }

  static func digest(_ file: FileHandle, check: BlockingIO.Check) throws -> String {
    var digest = SHA256()
    while let bytes = try file.read(upToCount: 1 << 20), !bytes.isEmpty {
      try check()
      digest.update(data: bytes)
    }
    return hex(digest.finalize())
  }
  func verifyOutput(_ metadata: TorrentMetadata, parent: Int32, check: BlockingIO.Check) throws {
    guard hash == metadata.hash, Set(digests.keys) == selected else {
      throw TransferError("保存記録が一致しません。")
    }
    for file in metadata.files where selected.contains(file.id) {
      try check()
      var fd = dup(parent)
      guard fd >= 0 else { throw OperationFailure("verify.open-directory") }
      defer { close(fd) }
      for part in file.components.dropLast() {
        let child = openat(fd, part, O_DIRECTORY | O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard child >= 0 else { throw OperationFailure("verify.open-directory") }
        close(fd)
        fd = child
      }
      let leaf = openat(fd, file.components.last!, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
      guard leaf >= 0 else { throw OperationFailure("verify.open-file") }
      let reader = FileHandle(fileDescriptor: leaf, closeOnDealloc: true)
      var st = stat()
      guard fstat(leaf, &st) == 0 else { throw OperationFailure("verify.stat") }
      guard st.st_mode & S_IFMT == S_IFREG, st.st_size == file.length,
        try Self.digest(reader, check: check) == digests[file.id]
      else { throw TransferError("保存済みファイルの内容が検証記録と一致しません。") }
    }
  }
}
