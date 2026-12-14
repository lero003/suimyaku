import CryptoKit
import Darwin
import Foundation

extension FileHandle {
  /// Verification can take hours on a utility queue. Drain Foundation's temporary
  /// read objects per chunk rather than at the end of the whole export.
  func verificationChunk(upToCount bytes: Int, step: String) throws -> Data? {
    try autoreleasepool {
      try OperationFailure.performing(step) { try read(upToCount: bytes) }
    }
  }
}

struct FileIdentity: Codable, Sendable, Equatable {
  // device is retained to read receipts written before volume IDs were recorded.
  private let device: dev_t
  private let volumeUUID: UUID?
  private let filesystemID: [Int32]?
  private let inode: ino_t
  private let birthSeconds: Int
  private let birthNanoseconds: Int

  private init(_ st: stat, volumeFD: Int32) throws {
    device = st.st_dev
    inode = st.st_ino
    birthSeconds = st.st_birthtimespec.tv_sec
    birthNanoseconds = st.st_birthtimespec.tv_nsec
    // Query the mounted filesystem through the already pinned descriptor.
    var attributes = attrlist()
    attributes.bitmapcount = UInt16(ATTR_BIT_MAP_COUNT)
    attributes.volattr = UInt32(ATTR_VOL_INFO) | UInt32(ATTR_VOL_UUID)
    var value = (length: UInt32(0), uuid: uuid_t(0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0))
    let count = MemoryLayout.size(ofValue: value)
    let rc = fgetattrlist(volumeFD, &attributes, &value, count, 0)
    if rc == 0, value.length == count, withUnsafeBytes(of: value.uuid, { $0.contains { $0 != 0 } })
    {
      volumeUUID = UUID(uuid: value.uuid)
      filesystemID = nil
    } else {
      if rc != 0 && ![ENOTSUP, EOPNOTSUPP, ENOSYS, EINVAL, ENOTTY].contains(errno) {
        throw OperationFailure("export.volume-uuid")
      }
      var fs = statfs()
      guard fstatfs(volumeFD, &fs) == 0 else { throw OperationFailure("export.filesystem-id") }
      volumeUUID = nil
      filesystemID = [fs.f_fsid.val.0, fs.f_fsid.val.1]
    }
  }
  init(fd: Int32) throws {
    var st = stat()
    guard fstat(fd, &st) == 0 else { throw OperationFailure("export.identity") }
    try self.init(st, volumeFD: fd)
  }

  private func sameNode(as other: Self) -> Bool {
    inode == other.inode && birthSeconds == other.birthSeconds
      && birthNanoseconds == other.birthNanoseconds
  }

  func matches(_ current: Self?) -> Bool {
    guard let current, sameNode(as: current) else { return false }
    return sameVolume(as: current)
  }

  func sameVolume(as current: Self) -> Bool {
    if let volumeUUID { return volumeUUID == current.volumeUUID }
    if let filesystemID { return filesystemID == current.filesystemID }
    return device == current.device
  }

  // This is insufficient proof for cleanup. A published job may use it
  // to enter the full legacy verification using its original staged pieces.
  func isLegacyRemountCandidate(_ current: Self?) -> Bool {
    guard let current, volumeUUID == nil, filesystemID == nil else { return false }
    return device != current.device && sameNode(as: current)
  }

  static func at(_ parent: Int32, _ name: String) throws -> Self? {
    var st = stat()
    if fstatat(parent, name, &st, AT_SYMLINK_NOFOLLOW) != 0 {
      if errno == ENOENT { return nil }
      throw OperationFailure("export.lookup")
    }
    var directory = stat()
    guard fstat(parent, &directory) == 0 else { throw OperationFailure("export.identity") }
    // Every object created by this transaction is on its parent's volume.
    // A new mount at the same name must never be adopted or removed.
    guard st.st_dev == directory.st_dev else { return nil }
    return try Self(st, volumeFD: parent)
  }
}

enum ExportMethod: String, Codable, Sendable, Equatable {
  case cloned, copied, mixed

  var label: String {
    switch self {
    case .cloned: "APFSクローン保存"
    case .copied: "通常コピー保存"
    case .mixed: "クローン＋コピー保存"
    }
  }
}

struct ExportSummary: Codable, Sendable, Equatable {
  let method: ExportMethod
  let quarantineFlags: String?
}

struct ChecksumMatch: Sendable, Equatable, Identifiable {
  let fileID: Int
  let path: String
  let digest: String
  var id: Int { fileID }
}

enum ChecksumVerification: Sendable, Equatable {
  case matched([ChecksumMatch])
  case mismatch(path: String, expected: String, actual: String)
  case ambiguous(String)
  case noMatch
  case invalid

  private struct Entry {
    let digest: String
    let name: String?
  }

  private static func isSHA256(_ token: Substring) -> Bool {
    token.utf8.count == 64 && token.utf8.allSatisfy {
      (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0)
    }
  }

  private static func parse(_ line: String) -> Entry? {
    // BSD / openssl tag format: SHA256 (filename) = <64-hex>
    if let open = line.firstIndex(of: "("), let close = line.lastIndex(of: ")"), open < close,
      line[..<open].trimmingCharacters(in: .whitespaces).uppercased() == "SHA256"
    {
      let suffix = line[line.index(after: close)...].trimmingCharacters(in: .whitespaces)
      guard suffix.first == "=" else { return nil }
      let digest = suffix.dropFirst().trimmingCharacters(in: .whitespaces)
      let file = String(line[line.index(after: open)..<close])
      guard !file.isEmpty, isSHA256(digest[...]) else { return nil }
      return Entry(digest: digest.lowercased(), name: file)
    }
    let parts = line.split(maxSplits: 1, whereSeparator: \.isWhitespace)
    guard let first = parts.first, isSHA256(first) else { return nil }
    guard parts.count == 2 else { return Entry(digest: first.lowercased(), name: nil) }
    // GNU's second separator is a space (text) or '*' (binary).
    var rest = parts[1]
    if rest.first == "*" || rest.first == " " { rest = rest.dropFirst() }
    guard !rest.isEmpty else { return nil }
    return Entry(digest: first.lowercased(), name: String(rest))
  }

  static func verify(
    input: String,
    receipt: ExportReceipt,
    files: [TorrentFile],
    outputName: String? = nil
  ) -> Self {
    var entries: [Entry] = []
    for raw in input.split(whereSeparator: \.isNewline) {
      let line = raw.trimmingCharacters(in: .whitespaces)
      if line.isEmpty || line.hasPrefix("#") { continue }
      guard let entry = parse(line) else { return .invalid }
      entries.append(entry)
    }
    guard !entries.isEmpty else { return .invalid }
    // Only a standalone digest may be matched by content alone.
    if entries.count > 1 && entries.contains(where: { $0.name == nil }) { return .invalid }
    let rawDigest = entries.first?.name == nil
    var names: [String: Int] = [:]
    var ambiguous = Set<String>()
    var exported: [Int: ChecksumMatch] = [:]
    func register(_ name: String, id: Int) {
      if let other = names.updateValue(id, forKey: name), other != id { ambiguous.insert(name) }
    }
    for file in files where !file.padding && receipt.selected.contains(file.id) {
      guard let digest = receipt.digests[file.id] else { return .invalid }
      let match = ChecksumMatch(fileID: file.id, path: file.path, digest: digest.lowercased())
      if rawDigest {
        if match.digest == entries[0].digest { exported[file.id] = match }
        continue
      }
      exported[file.id] = match
      register(match.path, id: file.id)
      let relative = file.components.dropFirst()
      if !relative.isEmpty {
        register(relative.joined(separator: "/"), id: file.id)
        if let leaf = relative.last { register(leaf, id: file.id) }
      }
      if let root = outputName ?? receipt.outputName {
        register(([root] + relative).joined(separator: "/"), id: file.id)
      }
    }
    if rawDigest {
      return exported.isEmpty ? .noMatch : .matched(exported.values.sorted { $0.fileID < $1.fileID })
    }

    var matches: [ChecksumMatch] = []
    var seen = Set<Int>()
    for entry in entries {
      guard var name = entry.name else { return .invalid }
      if name.hasPrefix("./") { name.removeFirst(2) }
      if ambiguous.contains(name) { return .ambiguous(name) }
      guard let id = names[name], let file = exported[id] else { continue }
      guard file.digest == entry.digest else {
        return .mismatch(path: file.path, expected: entry.digest, actual: file.digest)
      }
      if seen.insert(id).inserted { matches.append(file) }
    }
    return matches.isEmpty ? .noMatch : .matched(matches)
  }
}

/// The receipt is in the controller's container. Record the verified object
/// before the exclusive rename, so a crash cannot turn a successful publish
/// into either an overwrite or deletion of the last verified copy.
struct ExportReceipt: Codable, Sendable {
  let token: UUID
  let hash: String
  let selected: Set<Int>
  let destination: FileIdentity
  var outputName: String?
  var temporary: FileIdentity?
  var final: FileIdentity?
  var digests: [Int: String] = [:]
  var cloneCount: Int?
  var copyCount: Int?
  var quarantineFlags: String?
  var tempName: String { ".suimyaku-" + token.uuidString }

  var summary: ExportSummary? {
    guard cloneCount != nil || copyCount != nil else { return nil }
    let clones = cloneCount ?? 0
    let copies = copyCount ?? 0
    let method: ExportMethod
    if clones > 0 && copies > 0 {
      method = .mixed
    } else if clones > 0 {
      method = .cloned
    } else {
      method = .copied
    }
    return ExportSummary(method: method, quarantineFlags: quarantineFlags)
  }

  static func location(_ root: URL, _ id: UUID) -> URL {
    root.appendingPathComponent(id.uuidString + ".export.json")
  }
  static func read(_ url: URL, allowInvalid: Bool = false) throws -> Self? {
    let data: Data? = try OperationFailure.performing("export.read-receipt") {
      do { return try Data(contentsOf: url) } catch let err as NSError
        where err.domain == NSCocoaErrorDomain && err.code == NSFileReadNoSuchFileError
      {
        return nil
      }
    }
    guard let data else { return nil }
    do { return try JSONDecoder().decode(Self.self, from: data) } catch is DecodingError {
      if allowInvalid { return nil }
      throw TransferError("保存時の検証記録が破損しています。")
    }
  }
  func save(_ url: URL) throws { try DurableFile.replace(JSONEncoder().encode(self), at: url) }
  func cleanTemporary(parent: Int32) throws {
    guard let temporary, try temporary.matches(FileIdentity.at(parent, tempName)) else { return }
    guard
      SuimyakuRemoveTreeAt(parent, tempName) == 0
        || errno == ENOENT
    else { throw OperationFailure("export.clean-temp") }
  }

  static func digest(
    _ file: FileHandle, step: String, check: BlockingIO.Check, piecesRoot: Data? = nil,
    onRead: (Int) throws -> Void = { _ in }
  ) throws -> String {
    var digest = SHA256()
    var merkle = piecesRoot == nil ? nil : HybridMerkle()
    while true {
      try check()
      guard let data = try file.verificationChunk(upToCount: 1 << 20, step: step),
        !data.isEmpty
      else { break }
      try onRead(data.count)
      digest.update(data: data)
      merkle?.update(data)
    }
    if let piecesRoot, merkle?.matches(piecesRoot) != true {
      throw TransferError("保存済みファイルがv2の検証情報と一致しません。")
    }
    return hex(digest.finalize())
  }

  func verifyOutput(
    _ metadata: TorrentMetadata, parent: Int32, check: BlockingIO.Check,
    progress: @Sendable (Double) -> Void = { _ in },
    inspect: (Int, Int32, stat) throws -> Void = { _, _, _ in }
  ) throws {
    let files = metadata.files.filter { selected.contains($0.id) && !$0.padding }
    guard hash == metadata.hash, !files.isEmpty, Set(files.map(\.id)) == selected,
      Set(digests.keys) == selected
    else {
      throw TransferError("保存記録が一致しません。")
    }
    let name = outputName ?? metadata.name
    let current = try FileIdentity(fd: parent)
    guard TorrentMetadata.isValidComponent(name),
      destination.matches(current) || destination.isLegacyRemountCandidate(current)
    else { throw TransferError("保存時と同じ保存先を接続してください。") }
    let mismatch = TransferError("保存済みファイルの内容が検証記録と一致しません。")
    let total = files.reduce(Int64(0)) { $0 + $1.length }
    var verifiedBytes: Int64 = 0
    var lastProgress = 0.0
    var nextUpdate = ContinuousClock.now + .milliseconds(200)
    progress(0)
    for file in files {
      try check()
      var fd = dup(parent)
      guard fd >= 0 else { throw OperationFailure("verify.open-directory") }
      defer { close(fd) }
      let parts = [name] + file.components.dropFirst()
      for part in parts.dropLast() {
        let child = openat(fd, part, O_DIRECTORY | O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard child >= 0 else { throw OperationFailure("verify.open-directory") }
        close(fd)
        fd = child
      }
      let leaf = openat(fd, parts.last!, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
      guard leaf >= 0 else { throw OperationFailure("verify.open-file") }
      let reader = FileHandle(fileDescriptor: leaf, closeOnDealloc: true)
      var st = stat()
      guard fstat(leaf, &st) == 0 else { throw OperationFailure("verify.stat") }
      guard st.st_mode & S_IFMT == S_IFREG, st.st_size == file.length else { throw mismatch }
      try inspect(file.id, leaf, st)
      var remaining = file.length
      let actual = try Self.digest(reader, step: "verify.read", check: check, piecesRoot: file.piecesRoot) { count in
        guard count <= remaining else { throw mismatch }
        remaining -= Int64(count)
        verifiedBytes += Int64(count)
        let fraction = Double(verifiedBytes) / Double(total)
        let now = ContinuousClock.now
        if fraction < 1 && (fraction - lastProgress >= 0.01 || now >= nextUpdate) {
          progress(fraction)
          lastProgress = fraction
          nextUpdate = now + .milliseconds(200)
        }
      }
      guard remaining == 0, actual == digests[file.id] else { throw mismatch }
    }
    try check()
    progress(1)
  }
}
