import CryptoKit
import Darwin
import Foundation

// Deliberately linked only into the checks bundle. No user bookmarks or job data.
extension TransferChecks {
  private static func eligible(_ fd: Int32, syntheticTrial: Bool = false) throws -> Bool {
    var st = stat()
    guard fstat(fd, &st) == 0, st.st_uid == getuid(), st.st_nlink == 1,
      st.st_mode & S_IFMT == S_IFREG, st.st_mode & 0o7777 == 0o600 else { return false }
    // Limit the prototype to simple files with no inherited ACL.
    if let acl = acl_get_fd_np(fd, ACL_TYPE_EXTENDED) {
      defer { acl_free(UnsafeMutableRawPointer(acl)) }
      var entry: acl_entry_t?
      guard acl_get_entry(acl, Int32(ACL_FIRST_ENTRY.rawValue), &entry) == -1, errno == EINVAL else { return false }
    } else if errno != ENOENT { return false }
    var names = [CChar](repeating: 0, count: 4096)
    let count = flistxattr(fd, &names, names.count, 0)
    if count < 0, errno == ERANGE { return false }
    guard count >= 0 else { throw OperationFailure("trial.attributes") }
    // Some macOS builds attach provenance even to our synthetic data.
    // Keep it intact for the private comparison, never approve it for export.
    return names.prefix(count).split(separator: 0).allSatisfy { name in
      name.elementsEqual("com.apple.quarantine".utf8CString.dropLast())
        || (syntheticTrial && name.elementsEqual("com.apple.provenance".utf8CString.dropLast()))
    }
  }

  static func checkCloneExport(mebibytes: Int, in base: URL) throws {
    let fm = FileManager.default
    let root = base.appendingPathComponent(UUID().uuidString)
    try fm.createDirectory(at: root, withIntermediateDirectories: false)
    defer { try? fm.removeItem(at: root) }
    try VerifiedExport.requireSpace(VerifiedExport.available(root), bytes: Int64(mebibytes) * 3 << 20)
    let dir = open(root.path, O_DIRECTORY | O_NOFOLLOW | O_RDONLY | O_CLOEXEC)
    guard dir >= 0 else { throw OperationFailure("trial.directory") }
    defer { close(dir) }
    func handle(_ name: String, create: Bool) throws -> FileHandle {
      let fd = openat(dir, name, O_RDWR | O_NOFOLLOW | O_CLOEXEC | (create ? O_CREAT | O_EXCL : 0), 0o600)
      guard fd >= 0 else { throw OperationFailure("trial.open") }
      return FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    }
    func hash(_ file: FileHandle) throws -> String {
      try file.seek(toOffset: 0)
      return try ExportReceipt.digest(file, step: "trial.read", check: {})
    }
    let original = try handle("stage", create: true)
    var block = Data(count: 1 << 20)
    for _ in 0..<mebibytes {
      block.withUnsafeMutableBytes { (bytes: UnsafeMutableRawBufferPointer) in
        arc4random_buf(bytes.baseAddress!, bytes.count)
      }
      try original.write(contentsOf: block)
    }
    try DurableFile.flush(original.fileDescriptor)
    let expected = try hash(original)
    try require(fclonefileat(original.fileDescriptor, dir, "snapshot", 0) == 0, "trial snapshot")
    let snapshot = try handle("snapshot", create: false)
    let fd = snapshot.fileDescriptor
    try require(try hash(snapshot) == expected, "trial snapshot mismatch")
    if try !eligible(fd) {
      try require(try eligible(fd, syntheticTrial: true), "unsupported trial metadata")
      print("Strict preflight rejected provenance. Measuring only inside the synthetic fixture.")
    }

    for cloning in [false, true] {
      let suffix = cloning ? "clone" : "copy"
      let before = try VerifiedExport.available(root)
      let start = ContinuousClock.now
      let sourceHash: String
      if cloning {
        try require(fclonefileat(fd, dir, "tmp", UInt32(CLONE_NOOWNERCOPY)) == 0, "trial clone")
        try require(fclonefileat(fd, dir, "tmp", 0) == -1 && errno == EEXIST, "overwrote clone")
      }
      let output = try handle("tmp", create: !cloning)
      if cloning {
        sourceHash = try hash(snapshot)
      } else {
        var digest = SHA256()
        try snapshot.seek(toOffset: 0)
        while let bytes = try snapshot.verificationChunk(upToCount: 1 << 20, step: "trial.read"), !bytes.isEmpty {
          digest.update(data: bytes)
          try output.write(contentsOf: bytes)
        }
        sourceHash = hex(digest.finalize())
      }
      try VerifiedExport.quarantine(output.fileDescriptor)
      try require(try eligible(output.fileDescriptor, syntheticTrial: true), "unexpected output attributes")
      try DurableFile.flush(output.fileDescriptor)
      try require(try hash(output) == sourceHash && sourceHash == expected, "trial readback mismatch")
      try require(renameatx_np(dir, "tmp", dir, suffix, UInt32(RENAME_EXCL)) == 0, "trial publish")
      try DurableFile.syncDirectory(dir)
      print("trial \(suffix), \(mebibytes) MiB, elapsed \(start.duration(to: .now)), free delta \(before - (try VerifiedExport.available(root))) B")
      try output.seek(toOffset: 0)
      try output.write(contentsOf: Data("changed".utf8))
      try require(try hash(snapshot) == expected && hash(original) == expected, "shared write")
      try output.close()
    }
    try require(fchmod(fd, 0o700) == 0, "trial chmod")
    try require(try !eligible(fd, syntheticTrial: true), "executable eligible")
    try require(fchmod(fd, 0o600) == 0, "trial reset")
    try require(fsetxattr(fd, "org.suimyaku.test", "x", 1, 0, 0) == 0, "trial set attribute")
    try require(try !eligible(fd, syntheticTrial: true), "unexpected attribute eligible")
    print("OK: sandbox clone, quarantine, hash, COW, executable and xattr rejection")
  }
}
