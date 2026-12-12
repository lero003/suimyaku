import Darwin
import Foundation

enum Quarantine {
  static func flags(_ bytes: [UInt8]) -> UInt16? {
    guard let end = bytes.firstIndex(of: 59), (1...4).contains(end),
      bytes[..<end].allSatisfy({ (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0) })
    else { return nil }
    return UInt16(String(decoding: bytes[..<end], as: UTF8.self), radix: 16)
  }

  static func flags(fd: Int32) -> UInt16? {
    var bytes = [UInt8](repeating: 0, count: 4096)
    let count = fgetxattr(fd, "com.apple.quarantine", &bytes, bytes.count, 0, 0)
    return count > 0 ? flags(Array(bytes.prefix(count))) : nil
  }

  static func canClone(_ flags: UInt16) -> Bool {
    // Sandbox-created, no user approval or unknown flags.
    flags & 0x0082 == 0x0082 && flags & ~0x0087 == 0
  }

  static func protected(_ flags: UInt16) -> Bool { flags & 0x0041 == 1 }
}

enum CloneExport {
  // An estimate for filesystem metadata, not a bound on APFS allocations.
  static func estimate(_ length: Int64) -> Int64 { min(length, 64 << 10) }

  static func supports(_ folder: URL) -> Bool {
    var fs = statfs()
    return statfs(folder.path, &fs) == 0 && isAPFS(fs)
  }

  static func supports(source: Int32, destination: Int32) -> Bool {
    var a = statfs(), b = statfs()
    return fstatfs(source, &a) == 0 && fstatfs(destination, &b) == 0
      && a.f_fsid.val == b.f_fsid.val && isAPFS(b)
  }

  private static func isAPFS(_ fs: statfs) -> Bool {
    withUnsafeBytes(of: fs.f_fstypename) { $0.prefix { $0 != 0 }.elementsEqual("apfs".utf8) }
  }

  static func eligible(_ fd: Int32, output: Bool = false) -> Bool {
    var st = stat()
    guard fstat(fd, &st) == 0, st.st_uid == getuid(), st.st_nlink == 1, st.st_flags == 0,
      st.st_mode & S_IFMT == S_IFREG, st.st_mode & 0o7777 == 0o600 else { return false }
    guard noACL(fd) else { return false }
    var names = [CChar](repeating: 0, count: 4096)
    let count = flistxattr(fd, &names, names.count, 0)
    guard count >= 0 else { return false }
    // Preserve system provenance. Quarantine must be established on the output.
    return names.prefix(count).split(separator: 0).allSatisfy { name in
      name.elementsEqual("com.apple.provenance".utf8CString.dropLast())
        || (name.elementsEqual("com.apple.quarantine".utf8CString.dropLast())
          && Quarantine.flags(fd: fd).map { output ? Quarantine.protected($0) : Quarantine.canClone($0) } == true)
    }
  }

  private static func noACL(_ fd: Int32) -> Bool {
    if let acl = acl_get_fd_np(fd, ACL_TYPE_EXTENDED) {
      defer { acl_free(UnsafeMutableRawPointer(acl)) }
      var entry: acl_entry_t?
      guard acl_get_entry(acl, Int32(ACL_FIRST_ENTRY.rawValue), &entry) == -1, errno == EINVAL else { return false }
    } else if errno != ENOENT { return false }
    return true
  }

  enum Result {
    case cloned(FileHandle)
    case copyFile
    case copyRemaining
  }

  // Never reopen a collision for writing. Permission errors only allow
  // trying an independent, exclusive create under the same directory FD.
  static func create(source: Int32, parent: Int32, leaf: String, length: Int64) throws -> Result {
    guard noACL(parent) else { return .copyRemaining }
    guard eligible(source) else { return .copyFile }
    guard fclonefileat(source, parent, leaf, UInt32(CLONE_NOOWNERCOPY)) == 0 else {
      let code = errno
      if [ENOTSUP, EOPNOTSUPP, ENOSYS, EXDEV, EINVAL, EPERM, EACCES].contains(code) {
        return .copyRemaining
      }
      throw OperationFailure("export.clone", code)
    }
    let fd = openat(parent, leaf, O_RDWR | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
    guard fd >= 0 else { throw OperationFailure("export.open-clone") }
    let result = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    var st = stat()
    guard eligible(fd) || eligible(fd, output: true), fstat(fd, &st) == 0, st.st_size == length else {
      throw TransferError("複製したファイルの権限・属性またはサイズを確認できません。")
    }
    return .cloned(result)
  }
}
