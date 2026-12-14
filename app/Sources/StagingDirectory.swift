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

  enum FinderError: Error { case missing, changed }

  // Pin all three directories until the handoff. Finder still resolves a path,
  // so a rename after our final check cannot be excluded.
  struct FinderTarget: Sendable {
    fileprivate let shared: URL
    let id: UUID
    fileprivate let root, job, payload: FileHandle

    func revalidatedURL() throws -> URL {
      let current = try existingPayload(in: shared, id: id)
      for (before, after) in [(root, current.root), (job, current.job), (payload, current.payload)] {
        var a = stat(), b = stat()
        guard fstat(before.fileDescriptor, &a) == 0, fstat(after.fileDescriptor, &b) == 0,
          a.st_dev == b.st_dev, a.st_ino == b.st_ino else { throw FinderError.changed }
      }
      return shared.appendingPathComponent(id.uuidString.lowercased(), isDirectory: true)
        .appendingPathComponent("payload", isDirectory: true)
    }
  }

  // Finder lookups must never create a missing job or inspect individual files.
  static func existingPayload(in shared: URL, id: UUID) throws -> FinderTarget {
    func directory(_ fd: Int32) throws -> FileHandle {
      if fd < 0 && errno == ENOENT { throw FinderError.missing }
      guard fd >= 0 else { throw ProbeError.staging }
      return FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    }
    let root = try directory(open(shared.path, flags))
    let job = try directory(openat(root.fileDescriptor, id.uuidString.lowercased(), flags))
    guard sameVolume(root.fileDescriptor, job.fileDescriptor) else { throw ProbeError.staging }
    let payload = try directory(openat(job.fileDescriptor, "payload", flags))
    guard sameVolume(job.fileDescriptor, payload.fileDescriptor) else { throw ProbeError.staging }
    return FinderTarget(shared: shared, id: id, root: root, job: job, payload: payload)
  }

  func openPayload() throws -> FileHandle {
    if mkdirat(fd, "payload", 0o700) != 0 && errno != EEXIST { throw ProbeError.staging }
    let child = openat(fd, "payload", Self.flags)
    guard child >= 0 else { throw OperationFailure("broker.payload") }
    guard Self.sameVolume(fd, child) else { close(child); throw ProbeError.staging }
    return FileHandle(fileDescriptor: child, closeOnDealloc: true)
  }

  static func openFile(in payload: FileHandle, name: String, readOnly: Bool) throws -> Int32 {
    guard isStorageName(name) else { throw ProbeError.staging }
    let parent = payload.fileDescriptor
    let access = readOnly ? O_RDONLY : (O_RDWR | O_CREAT)
    let file = openat(parent, name, access | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK, 0o600)
    guard file >= 0 else { throw OperationFailure("broker.open") }
    var st = stat()
    guard fstat(file, &st) == 0, st.st_mode & S_IFMT == S_IFREG, st.st_nlink == 1,
      st.st_uid == getuid(), sameVolume(parent, file)
    else { close(file); throw ProbeError.staging }
    return file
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

  struct Migration: Sendable {
    var moved = 0
    var existing = 0
    var unknown = Set<UUID>()
    var summary: String {
      "移行 \(moved)件・移行先に同じジョブあり \(existing)件・要確認 \(unknown.count)件。"
      + (existing + unknown.count > 0 ? "移行しなかったデータは旧フォルダに残っています。" : "")
    }
  }

  // The user grants access to the old root once. Move whole, recognized
  // jobs with exclusive rename. A retry skips jobs that already moved.
  static func relocate(from old: URL, to destination: URL, check: BlockingIO.Check) throws -> Migration {
    try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true,
      attributes: [.posixPermissions: 0o700])
    let source = open(old.path, flags)
    guard source >= 0 else { throw OperationFailure("migration.open") }
    defer { close(source) }
    let target = open(destination.path, flags)
    guard target >= 0 else { throw OperationFailure("migration.destination") }
    defer { close(target) }
    guard sameVolume(source, target) else { throw OperationFailure("migration.volume", EXDEV) }
    var names = [String]()
    try eachName(in: source) { name in
      if let id = UUID(uuidString: name), id.uuidString.lowercased() == name { names.append(name) }
    }
    var result = Migration()
    defer { if result.moved > 0 { _ = fsync(target); _ = fsync(source) } }
    for name in names {
      try check()
      guard let id = UUID(uuidString: name) else { continue }
      var prior = stat()
      if fstatat(target, name, &prior, AT_SYMLINK_NOFOLLOW) == 0 {
        result.existing += 1
        continue
      }
      guard errno == ENOENT else { throw OperationFailure("migration.lookup") }
      let child = openat(source, name, flags)
      guard child >= 0 else { result.unknown.insert(id); continue }
      let job = StagingDirectory(fd: child)
      defer { withExtendedLifetime(job) {} }
      guard sameVolume(source, child) else { result.unknown.insert(id); continue }
      try job.removeLegacyInputs()
      let row = try job.measure(id: id, allowFinderMetadata: false, check: check)
      var state = stat()
      guard row.recognized, fstatat(source, name, &state, AT_SYMLINK_NOFOLLOW) == 0,
        state.st_mode & S_IFMT == S_IFDIR, state.st_ino == row.inode
      else { result.unknown.insert(id); continue }
      if renameatx_np(source, name, target, name, UInt32(RENAME_EXCL)) == 0 {
        result.moved += 1
      } else if errno == EEXIST { result.existing += 1 }
      else { throw OperationFailure("migration.rename") }
    }
    return result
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
    let jobMetadata, payloadMetadata: ino_t?
  }

  static func usage(in shared: URL, check: BlockingIO.Check) throws -> [Usage] {
    var rows: [Usage] = []
    try visitJobs(in: shared) { id, directory in
      try check()
      rows.append(try directory.measure(id: id, check: check))
    }
    return rows.sorted { $0.bytes > $1.bytes }
  }

  // Only the exact Finder filename is allowed, never a wildcard for hidden files.
  private static func finderMetadata(in parent: Int32, device: dev_t) -> stat? {
    var st = stat()
    guard fstatat(parent, ".DS_Store", &st, AT_SYMLINK_NOFOLLOW) == 0,
      st.st_mode & S_IFMT == S_IFREG, st.st_nlink == 1, st.st_dev == device, st.st_uid == getuid()
    else { return nil }
    return st
  }

  private func measure(id: UUID, allowFinderMetadata: Bool = true, check: BlockingIO.Check) throws -> Usage {
    var directory = stat()
    guard fstat(fd, &directory) == 0 else { throw ProbeError.staging }
    var known = true
    var count = 0
    var bytes: Int64 = 0
    var payloadInode, jobMetadata, payloadMetadata: ino_t?
    try Self.eachName(in: fd) { name in
      try check()
      if allowFinderMetadata, name == ".DS_Store", let st = Self.finderMetadata(in: fd, device: directory.st_dev) {
        jobMetadata = st.st_ino
        bytes += st.st_blocks * 512
        return
      }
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
        if allowFinderMetadata, file == ".DS_Store",
          let metadata = Self.finderMetadata(in: payload, device: directory.st_dev) {
          payloadMetadata = metadata.st_ino
          bytes += metadata.st_blocks * 512
          return
        }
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
      bytes: bytes, files: count, recognized: known,
      jobMetadata: jobMetadata, payloadMetadata: payloadMetadata)
  }

  private static func isStorageName(_ name: String) -> Bool {
    name.utf8.count == 64 && name.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
  }

  #if SUIMYAKU_CHECKS
    @TaskLocal static var beforeRemovingPayload: (@Sendable () throws -> Void)?
  #endif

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
    func removeMetadata(in parent: Int32, expected: ino_t?) throws {
      guard let expected else { return }
      var st = stat()
      guard fstat(parent, &st) == 0, finderMetadata(in: parent, device: st.st_dev)?.st_ino == expected,
        unlinkat(parent, ".DS_Store", 0) == 0 else { throw ProbeError.staging }
    }
    if let inode = row.payloadInode {
      let payload = openat(child, "payload", flags)
      guard payload >= 0 else { throw ProbeError.staging }
      defer { close(payload) }
      var st = stat()
      guard fstat(payload, &st) == 0, st.st_ino == inode else { throw ProbeError.staging }
      var names: [String] = []
      try eachName(in: payload) { file in
        if file == ".DS_Store", row.payloadMetadata != nil { return }
        guard isStorageName(file) else { throw ProbeError.staging }
        names.append(file)
      }
      guard names.count == row.files else { throw ProbeError.staging }
      try removeMetadata(in: payload, expected: row.payloadMetadata)
      for file in names {
        guard unlinkat(payload, file, 0) == 0 else { throw ProbeError.staging }
      }
      #if SUIMYAKU_CHECKS
        try beforeRemovingPayload?()
      #endif
      guard unlinkat(child, "payload", AT_REMOVEDIR) == 0 else { throw ProbeError.staging }
    }
    try removeMetadata(in: child, expected: row.jobMetadata)
    guard unlinkat(root, name, AT_REMOVEDIR) == 0 else { throw ProbeError.staging }
  }
}
