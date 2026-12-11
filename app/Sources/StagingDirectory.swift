import Darwin
import Foundation

// All controller writes into worker-writable storage are relative to a pinned
// directory. Replacing a path component cannot redirect a write into the app.
final class StagingDirectory {
  let fd: Int32
  init(shared: URL, id: UUID) throws {
    let flags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
    let parent = open(shared.path, flags)
    guard parent >= 0 else { throw ProbeError.staging }
    defer { close(parent) }
    let name = id.uuidString.lowercased()
    if mkdirat(parent, name, 0o700) != 0 && errno != EEXIST { throw ProbeError.staging }
    let fd = openat(parent, name, flags)
    guard fd >= 0 else { throw ProbeError.staging }
    self.fd = fd
  }
  deinit { close(fd) }
  func replace(_ name: String, data: Data) throws {
    let temp = ".input-" + UUID().uuidString
    let file = openat(fd, temp, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
    guard file >= 0 else { throw ProbeError.writing }
    defer { unlinkat(fd, temp, 0) }
    let handle = FileHandle(fileDescriptor: file, closeOnDealloc: true)
    try handle.write(contentsOf: data)
    try handle.close()
    guard renameat(fd, temp, fd, name) == 0 else { throw ProbeError.writing }
  }
  func resolved() throws -> Data {
    let f = openat(fd, "resolved.torrent", O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
    guard f >= 0 else { throw ProbeError.reading }
    let handle = FileHandle(fileDescriptor: f, closeOnDealloc: true)
    var st = stat()
    guard fstat(f, &st) == 0, st.st_mode & S_IFMT == S_IFREG, st.st_nlink == 1,
      st.st_size <= TorrentMetadata.maxBytes
    else { throw ProbeError.reading }
    let data = try handle.read(upToCount: TorrentMetadata.maxBytes + 1) ?? Data()
    guard data.count == st.st_size else { throw ProbeError.reading }
    return data
  }
}
