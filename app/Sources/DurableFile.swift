import Darwin
import Foundation

enum DurableFile {
  // Some external file systems implement fsync but not F_FULLFSYNC.
  @discardableResult
  static func flush(_ fd: Int32) throws -> Bool {
    if fcntl(fd, F_FULLFSYNC) == 0 { return true }
    guard [EINVAL, ENOTSUP, ENOTTY, ENOSYS].contains(errno), fsync(fd) == 0 else {
      throw OperationFailure("storage.flush")
    }
    return false
  }

  static func syncDirectory(_ fd: Int32) throws {
    if fsync(fd) != 0 && ![EINVAL, ENOTSUP, ENOTTY].contains(errno) {
      throw OperationFailure("storage.sync-directory")
    }
  }

  // Commit is a single rename. Do not roll in-memory state back after a
  // successful rename, even on file systems without directory sync.
  static func publish(_ staged: URL, at url: URL, exclusive: Bool) throws {
    guard staged.deletingLastPathComponent().path == url.deletingLastPathComponent().path else {
      throw ProbeError.staging
    }
    let parent = open(url.deletingLastPathComponent().path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
    guard parent >= 0 else { throw OperationFailure("metadata.directory") }
    defer { close(parent) }
    guard renameatx_np(parent, staged.lastPathComponent, parent, url.lastPathComponent,
      exclusive ? UInt32(RENAME_EXCL) : 0) == 0 else { throw OperationFailure("metadata.save") }
    try syncDirectory(parent)
  }

  static func replace(_ bytes: Data, at url: URL, exclusive: Bool = false) throws {
    let parent = open(url.deletingLastPathComponent().path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
    guard parent >= 0 else { throw OperationFailure("journal.directory") }
    defer { close(parent) }
    let name = ".commit-" + UUID().uuidString
    let fd = openat(parent, name, O_CREAT | O_WRONLY | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
    guard fd >= 0 else { throw OperationFailure("journal.create") }
    let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    var committed = false
    defer { if !committed { unlinkat(parent, name, 0) } }
    try file.write(contentsOf: bytes)
    try flush(fd)
    try file.close()
    guard renameatx_np(parent, name, parent, url.lastPathComponent, exclusive ? UInt32(RENAME_EXCL) : 0) == 0 else {
      throw OperationFailure("journal.rename")
    }
    committed = true
    try? syncDirectory(parent)
  }
}
