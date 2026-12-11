import Darwin
import Foundation

// Worker-writable names are never followed when inspecting or cleaning Staging.
final class StagingDirectory {
  private static let flags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
  let fd: Int32

  init(shared: URL, id: UUID) throws {
    let parent = open(shared.path, Self.flags)
    guard parent >= 0 else { throw ProbeError.staging }
    defer { close(parent) }
    let name = id.uuidString.lowercased()
    if mkdirat(parent, name, 0o700) != 0 && errno != EEXIST { throw ProbeError.staging }
    let child = openat(parent, name, Self.flags)
    guard child >= 0 else { throw ProbeError.staging }
    guard Self.sameVolume(parent, child) else {
      close(child)
      throw ProbeError.staging
    }
    fd = child
  }

  private init(fd: Int32) { self.fd = fd }
  deinit { close(fd) }

  private static func sameVolume(_ parent: Int32, _ child: Int32) -> Bool {
    var root = stat()
    var job = stat()
    return fstat(parent, &root) == 0 && fstat(child, &job) == 0 && root.st_dev == job.st_dev
  }

  private static func eachName(in directory: Int32, _ visit: (String) throws -> Void) throws {
    let copy = openat(directory, ".", flags)
    guard copy >= 0 else { throw ProbeError.staging }
    guard let stream = fdopendir(copy) else {
      close(copy)
      throw ProbeError.staging
    }
    defer { closedir(stream) }
    while true {
      errno = 0
      guard let entry = readdir(stream) else {
        if errno != 0 { throw ProbeError.staging }
        return
      }
      let name = withUnsafeBytes(of: entry.pointee.d_name) {
        String(decoding: $0.prefix(Int(entry.pointee.d_namlen)), as: UTF8.self)
      }
      if name != "." && name != ".." { try visit(name) }
    }
  }

  // v0.1 also used .input-<UUID> while replacing the two input files.
  // The authoritative torrent or magnet is already in the private container.
  func removeLegacyInputs() throws {
    var names = [String]()
    try Self.eachName(in: fd) { name in
      if ["input.torrent", "plan.json", "resolved.torrent"].contains(name)
        || (name.hasPrefix(".input-") && UUID(uuidString: String(name.dropFirst(7))) != nil)
      { names.append(name) }
    }
    for name in names {
      var st = stat()
      if fstatat(fd, name, &st, AT_SYMLINK_NOFOLLOW) == 0, st.st_mode & S_IFMT == S_IFDIR {
        continue
      }
      if unlinkat(fd, name, 0) != 0 && errno != ENOENT { throw ProbeError.staging }
    }
  }

  // Called under the app's exclusive queue lock, before scheduling any worker.
  // Include paused jobs and data intentionally left behind by "一覧から削除".
  static func migrate(in shared: URL) throws {
    try visitJobs(in: shared) { _, directory in try directory.removeLegacyInputs() }
  }

  private static func visitJobs(
    in shared: URL, _ visit: (UUID, StagingDirectory) throws -> Void
  ) throws {
    let parent = open(shared.path, flags)
    if parent < 0 && errno == ENOENT { return }
    guard parent >= 0 else { throw ProbeError.staging }
    defer { close(parent) }
    try eachName(in: parent) { name in
      guard let id = UUID(uuidString: name), name == id.uuidString.lowercased() else { return }
      let child = openat(parent, name, flags)
      if child < 0 && [ENOENT, ELOOP, ENOTDIR].contains(errno) { return }
      guard child >= 0 else { throw ProbeError.staging }
      let directory = StagingDirectory(fd: child)
      guard sameVolume(parent, directory.fd) else { return }
      try visit(id, directory)
    }
  }

  struct Usage: Identifiable, Equatable, Sendable {
    let id: UUID
    let inode: ino_t
    let payloadInode: ino_t?
    let bytes: Int64
    let files: Int
    let recognized: Bool
  }

  static func usage(in shared: URL, check: BlockingIO.Check) throws -> [Usage] {
    var rows: [Usage] = []
    try visitJobs(in: shared) { id, directory in
      try check()
      rows.append(try directory.measure(id: id, check: check))
    }
    return rows.sorted { $0.bytes > $1.bytes }
  }

  private func measure(id: UUID, check: BlockingIO.Check) throws -> Usage {
    var directory = stat()
    guard fstat(fd, &directory) == 0 else { throw ProbeError.staging }
    var known = true
    var count = 0
    var bytes: Int64 = 0
    var payloadInode: ino_t?
    try Self.eachName(in: fd) { name in
      try check()
      guard name == "payload" else { known = false; return }
      let payload = openat(fd, name, Self.flags)
      guard payload >= 0 else { known = false; return }
      defer { close(payload) }
      var subdir = stat()
      guard fstat(payload, &subdir) == 0, subdir.st_dev == directory.st_dev else {
        known = false
        return
      }
      payloadInode = subdir.st_ino
      try Self.eachName(in: payload) { file in
        try check()
        var st = stat()
        guard Self.isStorageName(file),
          fstatat(payload, file, &st, AT_SYMLINK_NOFOLLOW) == 0,
          st.st_mode & S_IFMT == S_IFREG, st.st_nlink == 1, st.st_dev == directory.st_dev
        else { known = false; return }
        bytes += st.st_blocks * 512
        count += 1
      }
    }
    return Usage(
      id: id, inode: directory.st_ino, payloadInode: payloadInode,
      bytes: bytes, files: count, recognized: known)
  }

  private static func isStorageName(_ name: String) -> Bool {
    name.utf8.count == 64 && name.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
  }

  // Recheck both directory identities after confirmation. Never recursively
  // delete an unexpected file, a symlink target, or another job's directory.
  static func discard(_ row: Usage, in shared: URL, protected: Set<UUID>) throws {
    guard !protected.contains(row.id), row.recognized else { throw ProbeError.staging }
    let root = open(shared.path, flags)
    guard root >= 0 else { throw ProbeError.staging }
    defer { close(root) }
    let name = row.id.uuidString.lowercased()
    let child = openat(root, name, flags)
    guard child >= 0 else { throw ProbeError.staging }
    let job = StagingDirectory(fd: child)
    defer { withExtendedLifetime(job) {} }
    guard sameVolume(root, child), try job.measure(id: row.id, check: {}) == row else {
      throw ProbeError.staging
    }
    if let inode = row.payloadInode {
      let payload = openat(child, "payload", flags)
      guard payload >= 0 else { throw ProbeError.staging }
      defer { close(payload) }
      var st = stat()
      guard fstat(payload, &st) == 0, st.st_ino == inode else { throw ProbeError.staging }
      var names: [String] = []
      try eachName(in: payload) { file in
        guard isStorageName(file) else { throw ProbeError.staging }
        names.append(file)
      }
      guard names.count == row.files else { throw ProbeError.staging }
      for file in names {
        guard unlinkat(payload, file, 0) == 0 else { throw ProbeError.staging }
      }
      guard unlinkat(child, "payload", AT_REMOVEDIR) == 0 else { throw ProbeError.staging }
    }
    guard unlinkat(root, name, AT_REMOVEDIR) == 0 else { throw ProbeError.staging }
  }
}
