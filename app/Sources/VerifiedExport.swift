import CoreServices
import CryptoKit
import Darwin
import Foundation

enum VerifiedExport {
  private static let directoryFlags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
  private struct StagingIntegrityFailure: LocalizedError {
    var errorDescription: String? = "受信データが不足しているか、検証中に変更されました。"
  }
  static let stagingChanged: any LocalizedError = StagingIntegrityFailure(
    errorDescription: "送信前の検証で受信データを確認できなかったため、転送を停止しました。再開すると受信済みのデータを再検証します。")
  private static let missing = StagingIntegrityFailure()
  static func requiresStagingRecheck(_ error: Error) -> Bool {
    error is StagingIntegrityFailure
      || (error as? OperationFailure)?.step.hasPrefix("snapshot.") == true
  }
  static let reserve: Int64 = 2 << 30
  static func requireSpace(_ available: Int64, bytes: Int64, reserved: Int64 = 0, copy: Bool = false) throws {
    let required = CapacityForecast.add(bytes, reserved)
    guard available - reserve >= required else {
      let shortfall = CapacityForecast.add(required, reserve) - available
      throw TransferError(
        "保存先容量不足（空き \(available) B、書込予定 \(bytes) B、他ジョブ予約分（停止中を含む） \(reserved) B、"
        + "確保分 2 GiB（\(reserve) B））。\(copy ? "通常コピーには" : "")あと \(shortfall) B 必要です。"
        + "空きを増やして再試行するか、保存先を変更してください。")
    }
  }

  static func available(_ url: URL) throws -> Int64 {
    try space(url).free
  }

  static func space(_ url: URL) throws -> (free: Int64, total: Int64) {
    var fs = statfs()
    guard statfs(url.path, &fs) == 0 else { throw OperationFailure("export.statfs") }
    let (total, overflow) = UInt64(fs.f_blocks).multipliedReportingOverflow(by: UInt64(fs.f_bsize))
    return (freeSpace(fs), overflow ? Int64.max : Int64(clamping: total))
  }

  private static func freeSpace(_ fs: statfs) -> Int64 {
    let (bytes, overflow) = UInt64(fs.f_bavail).multipliedReportingOverflow(by: UInt64(fs.f_bsize))
    return overflow ? Int64.max : Int64(clamping: bytes)
  }

  static func run(
    metadata m: TorrentMetadata, selected: Set<Int>, staging: URL,
    privateRoot: URL, destination: URL, id: UUID = UUID(), legacyPublished: Bool = false,
    outputName: String? = nil, expectedDestination: FileIdentity? = nil,
    reserved: Int64 = 0, check: BlockingIO.Check = { try Task.checkCancellation() }, progress: @Sendable (ExportProgress) -> Void
  ) throws {
    let name = outputName ?? m.name
    guard TorrentMetadata.isValidComponent(name) else { throw TransferError("保存名に使用できない文字があります。") }
    let files = m.files.filter { selected.contains($0.id) && !$0.padding }
    guard !files.isEmpty, Set(files.map(\.id)) == selected else {
      throw TransferError("保存するファイルを選択してください。")
    }
    let needed = files.reduce(Int64(0)) { $0 + $1.length }
    let dest = open(destination.path, directoryFlags)
    guard dest >= 0 else { throw OperationFailure("export.open-destination") }
    defer { close(dest) }
    let identity = try FileIdentity(fd: dest)
    if let expectedDestination, !expectedDestination.matches(identity) { throw DestinationUnavailable() }
    let receiptURL = ExportReceipt.location(privateRoot, id)
    var legacyReceipt: ExportReceipt?
    var verifiedTemporary: ExportReceipt?
    if let previous = try ExportReceipt.read(receiptURL, allowInvalid: !legacyPublished) {
      if previous.hash == m.hash, previous.destination.matches(identity) {
        if (previous.outputName ?? m.name) == name, previous.selected == selected, let expected = previous.final,
          try expected.matches(FileIdentity.at(dest, name))
        {
          try previous.verifyOutput(m, parent: dest, check: check) {
            progress(.init(stage: .readingBack, fraction: $0 * ExportProgress.ioEnd))
          }
          guard try expected.matches(FileIdentity.at(dest, name)) else {
            throw TransferError("検証中に保存先の項目が変更されました。")
          }
          try previous.cleanTemporary(parent: dest)
          try DurableFile.syncDirectory(dest)
          progress(.init(stage: .publishing, fraction: 1))
          return
        }
        // If the process stopped just before rename, this temporary output
        // could now be the only complete copy. Retire it after validating Staging.
        if previous.final != nil {
          verifiedTemporary = previous
        } else {
          try previous.cleanTemporary(parent: dest)
        }
      }
      if legacyPublished {
        // An old receipt cannot identify a remounted volume. The bookmarked
        // output is eligible for migration only after validating both copies.
        guard previous.hash == m.hash, previous.selected == selected, (previous.outputName ?? m.name) == name,
          previous.destination.isLegacyRemountCandidate(identity), let expected = previous.final,
          try expected.isLegacyRemountCandidate(FileIdentity.at(dest, name))
        else {
          throw TransferError("保存した項目と検証記録が一致しません。保存先を確認してください。")
        }
        legacyReceipt = previous
      }
    }
    func free() throws -> Int64 {
      var fs = statfs()
      guard fstatfs(dest, &fs) == 0 else { throw OperationFailure("export.statfs") }
      return freeSpace(fs)
    }
    if !legacyPublished {
      try DestinationVolume.requireExclusiveRename(dest)
      // Preserve the previous receipt on a collision, including a dangling link.
      // RENAME_EXCL also enforces this if a name appears during the copy.
      var item = stat()
      if fstatat(dest, name, &item, AT_SYMLINK_NOFOLLOW) == 0 {
        throw OperationFailure("export.check-name", EEXIST)
      }
      guard errno == ENOENT else { throw OperationFailure("export.check-name") }
    }
    progress(.init(stage: .snapshot, fraction: 0))
    var receipt = ExportReceipt(
      token: UUID(), hash: m.hash, selected: selected, destination: identity, outputName: outputName)
    // Selected files can start or end midway through a v1 piece. Snapshot
    // the adjoining data too, and verify whole pieces before publishing.
    var pieces = IndexSet()
    for file in files where file.length > 0 {
      pieces.insert(
        integersIn: Int(
          file.offset / m.pieceLength)...Int((file.offset + file.length - 1) / m.pieceLength))
    }
    let token = receipt.token.uuidString
    let snapshot = privateRoot.appendingPathComponent("verify-" + token)
    guard mkdir(snapshot.path, 0o700) == 0 else { throw OperationFailure("snapshot.mkdir") }
    defer { try? FileManager.default.removeItem(at: snapshot) }
    let root = open(staging.path, directoryFlags)
    guard root >= 0 else { throw OperationFailure("snapshot.open-root") }
    defer { close(root) }
    let source = openat(root, "payload", directoryFlags)
    guard source >= 0 else { throw OperationFailure("snapshot.open-source") }
    defer { close(source) }
    let snapshots = open(snapshot.path, directoryFlags)
    guard snapshots >= 0 else { throw OperationFailure("snapshot.open-snapshots") }
    defer { close(snapshots) }

    var cloning = CloneExport.supports(source: snapshots, destination: dest)
    var remaining = cloning ? files.reduce(Int64(0)) { $0 + CloneExport.estimate($1.length) } : needed
    if !legacyPublished && verifiedTemporary == nil {
      try requireSpace(free(), bytes: remaining, reserved: reserved)
    }

    var copyFiles = Set<Int>()
    var nextSnapshotUpdate = ContinuousClock.now + .milliseconds(200)
    for (position, f) in m.files.enumerated() where !f.padding && f.length > 0 {
      let range = Int(f.offset / m.pieceLength)...Int((f.offset + f.length - 1) / m.pieceLength)
      guard pieces.intersects(integersIn: range) else { continue }
      try check()
      let fd = openat(source, f.storageName, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
      guard fd >= 0 else { throw OperationFailure("snapshot.open-fd") }
      defer { close(fd) }
      var st = stat()
      guard fstat(fd, &st) == 0 else { throw OperationFailure("snapshot.stat") }
      guard st.st_mode & S_IFMT == S_IFREG, st.st_nlink == 1,
        st.st_size <= f.length,
        !selected.contains(f.id) || st.st_size == f.length
      else { throw missing }
      if cloning && selected.contains(f.id) && !CloneExport.eligible(fd) {
        copyFiles.insert(f.id)
        remaining = CapacityForecast.add(remaining, f.length - CloneExport.estimate(f.length))
      }
      guard fclonefileat(fd, snapshots, String(f.id), 0) == 0 else {
        throw OperationFailure("snapshot.clone")
      }
      let now = ContinuousClock.now
      if now >= nextSnapshotUpdate {
        progress(.init(stage: .snapshot, fraction: 0.05 * Double(position + 1) / Double(m.files.count)))
        nextSnapshotUpdate = now + .milliseconds(200)
      }
    }

    // A clone has no full write pass. Give verification and readback similar
    // weight, keeping each file's share fixed if cloning falls back to copying.
    let verifiedEnd = legacyPublished || (cloning && copyFiles.isEmpty) ? 0.50 : 0.32
    progress(.init(stage: .verifying, fraction: 0.05))
    var nextPieceUpdate = ContinuousClock.now + .milliseconds(200)
    var cached: FileHandle?
    var cachedID: Int?
    var cursor: Int64 = 0
    // Bind each output digest to exactly the bytes checked against the torrent.
    // Unselected neighbors and padding belong only to the piece hash.
    var sourceHash = SHA256()
    var merkle: HybridMerkle?
    var expected = [Int: SHA256.Digest]()
    let emptyDigest = SHA256.hash(data: Data())
    for file in files where file.length == 0 { expected[file.id] = emptyDigest }
    defer { try? cached?.close() }
    var index = 0
    var verified = 0
    for range in pieces.rangeView {
      for piece in range {
        // Hybrid files start on piece boundaries, so at most one non-empty
        // file ends here. Its final v1 piece may still have padding to hash.
        var pendingRoot: Data?
        var pos = Int64(piece) * m.pieceLength
        guard let length = m.pieceSize(piece) else { throw missing }
        var remaining = Int64(length)
        var digest = m.isV2Only ? nil : Insecure.SHA1()
        while remaining > 0 {
          try check()
          while index < m.files.count && m.files[index].offset + m.files[index].length <= pos {
            index += 1
          }
          guard index < m.files.count else { throw missing }
          let f = m.files[index]
          var count = min(remaining, f.offset + f.length - pos)
          let selectedFile = selected.contains(f.id)
          if cachedID != f.id {
            if selectedFile {
              sourceHash = SHA256()
              merkle = f.piecesRoot == nil ? nil : HybridMerkle()
            }
            try OperationFailure.performing("snapshot.close") { try cached?.close() }
            cached =
              f.padding
              ? nil
              : try OperationFailure.performing("snapshot.open-file") {
                try FileHandle(forReadingFrom: snapshot.appendingPathComponent(String(f.id)))
              }
            cachedID = f.id
            cursor = 0
          }
          if cursor != pos - f.offset {
            guard !selectedFile else { throw missing }
            try OperationFailure.performing("snapshot.seek") {
              try cached?.seek(toOffset: UInt64(pos - f.offset))
            }
            cursor = pos - f.offset
          }
          while count > 0 {
            let n = Int(min(1 << 20, count))
            try check()
            let bytes =
              try cached?.verificationChunk(upToCount: n, step: "snapshot.read")
              ?? (f.padding ? Data(count: n) : Data())
            guard bytes.count == n else { throw missing }
            digest?.update(data: bytes)
            if selectedFile {
              sourceHash.update(data: bytes)
              merkle?.update(bytes)
            }
            count -= Int64(n)
            cursor += Int64(n)
            pos += Int64(n)
            remaining -= Int64(n)
          }
          if selectedFile && cursor == f.length {
            pendingRoot = f.piecesRoot
            expected[f.id] = sourceHash.finalize()
          }
        }
        let offset = piece * 20
        if let digest, !digest.finalize().elementsEqual(m.hashes[offset..<(offset + 20)]) {
          throw missing
        }
        // A damaged snapshot needs a staging recheck, even if its Merkle
        // root also fails. Report conflicting metadata only after v1 passed.
        if let pendingRoot {
          guard var tree = merkle else { throw missing }
          if !tree.matches(pendingRoot) {
            if m.isV2Only { throw missing }
            throw HybridMerkle.mismatch
          }
        }
        verified += 1
        let now = ContinuousClock.now
        if verified == pieces.count || now >= nextPieceUpdate {
          progress(.init(stage: .verifying, fraction: 0.05 + (verifiedEnd - 0.05) * Double(verified) / Double(pieces.count)))
          nextPieceUpdate = now + .milliseconds(200)
        }
      }
    }

    guard expected.count == files.count else { throw missing }
    if legacyPublished {
      receipt.digests = expected.mapValues { hex($0) }
      guard let final = try FileIdentity.at(dest, name) else {
        throw OperationFailure("verify.lookup-final", ENOENT)
      }
      if let legacyReceipt {
        guard legacyReceipt.digests == receipt.digests,
          legacyReceipt.final?.isLegacyRemountCandidate(final) == true
        else {
          throw TransferError("受信データまたは保存先の項目が、保存時の検証記録と一致しません。")
        }
      }
      try receipt.verifyOutput(m, parent: dest, check: check) {
        progress(.init(stage: .readingBack, fraction: verifiedEnd + $0 * (ExportProgress.ioEnd - verifiedEnd)))
      }
      guard try final.matches(FileIdentity.at(dest, name)) else {
        throw TransferError("検証中に保存先の項目が変更されました。")
      }
      receipt.final = final
      try OperationFailure.performing("export.save-receipt") { try receipt.save(receiptURL) }
      try DurableFile.syncDirectory(dest)
      progress(.init(stage: .publishing, fraction: 1))
      return
    }
    if let verifiedTemporary {
      try check()
      try verifiedTemporary.cleanTemporary(parent: dest)
    }
    // Account for all per-file exceptions before writing any destination data.
    try requireSpace(free(), bytes: remaining, reserved: reserved, copy: !copyFiles.isEmpty)
    var fullRemaining = needed
    let temp = receipt.tempName
    guard mkdirat(dest, temp, 0o700) == 0 else { throw OperationFailure("export.mkdir-temp") }
    defer {
      if receipt.temporary != nil {
        try? receipt.cleanTemporary(parent: dest)
      } else {
        // No children have been created before the directory's identity is known.
        _ = unlinkat(dest, temp, AT_REMOVEDIR)
      }
    }
    let base = openat(dest, temp, directoryFlags)
    guard base >= 0 else { throw OperationFailure("export.open-temp") }
    defer { close(base) }
    receipt.temporary = try FileIdentity(fd: base)
    try OperationFailure.performing("export.save-receipt") { try receipt.save(receiptURL) }
    var untilSpaceCheck: Int64 = 0
    var cloneCount = 0
    var copyCount = 0
    var observedQuarantine = Set<UInt16>()
    var ioUnits = 0.0
    var nextReport = ContinuousClock.now
    var lastReported: ExportStage?
    var wroteBytes = false
    func report(_ stage: ExportStage) {
      let now = ContinuousClock.now
      let firstWrite = (stage == .writing || stage == .cloning) && ioUnits > 0 && !wroteBytes
      if firstWrite { wroteBytes = true }
      // Every file has its own flush, even when consecutive files take less than 150 ms.
      guard stage != lastReported || firstWrite || now >= nextReport else { return }
      lastReported = stage
      nextReport = now + .milliseconds(150)
      progress(.init(stage: stage, fraction: verifiedEnd + (ExportProgress.ioEnd - verifiedEnd) * ioUnits / max(1, Double(needed))))
    }
    for f in files {
      try check()
      var parent = dup(base)
      guard parent >= 0 else { throw OperationFailure("export.dup-directory") }
      defer { close(parent) }
      for component in f.components.dropLast() {
        let created = mkdirat(parent, component, 0o700) == 0
        if !created && errno != EEXIST { throw OperationFailure("export.mkdir") }
        let child = openat(parent, component, directoryFlags)
        guard child >= 0 else { throw OperationFailure("export.open-directory") }
        close(parent)
        parent = child
        if created { _ = try autoreleasepool { try quarantine(child) } }
      }
      let leaf = f.components.last!
      let reader: FileHandle?
      if f.length > 0 {
        let fd = openat(snapshots, String(f.id), O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw OperationFailure("snapshot.open-file") }
        reader = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
      } else { reader = nil }
      defer { try? reader?.close() }
      let candidate = cloning && !copyFiles.contains(f.id) && f.length > 0
      let result: CloneExport.Result
      if candidate, let reader {
        result = try CloneExport.create(source: reader.fileDescriptor, parent: parent, leaf: leaf, length: f.length)
      } else { result = .copyFile }
      let writer: FileHandle
      let cloned: Bool
      switch result {
      case .cloned(let handle):
        cloned = true
        writer = handle
      case .copyRemaining, .copyFile:
        cloned = false
        if case .copyRemaining = result {
          cloning = false
          remaining = fullRemaining
        } else if candidate {
          remaining = CapacityForecast.add(remaining, f.length - CloneExport.estimate(f.length))
        }
        if candidate {
          try requireSpace(free(), bytes: remaining, reserved: reserved, copy: true)
        }
        let fd = openat(parent, leaf, O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw OperationFailure("export.create-file") }
        writer = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
      }
      remaining -= cloned ? CloneExport.estimate(f.length) : f.length
      fullRemaining -= f.length
      let output = writer.fileDescriptor
      guard let digest = expected[f.id] else { throw missing }
      let stage: ExportStage = cloned ? .cloning : .writing
      report(stage)
      try check()
      if !cloned, let reader {
        var copied: Int64 = 0
        while let bytes = try reader.verificationChunk(upToCount: 1 << 20, step: "snapshot.read"), !bytes.isEmpty {
          try check()
          guard Int64(bytes.count) <= f.length - copied else { throw missing }
          if untilSpaceCheck < bytes.count {
            let free = try free()
            try requireSpace(free, bytes: Int64(bytes.count), reserved: reserved)
            untilSpaceCheck = min(16 << 20, free - reserve - reserved)
          }
          untilSpaceCheck -= Int64(bytes.count)
          try OperationFailure.performing("export.write") { try writer.write(contentsOf: bytes) }
          copied += Int64(bytes.count)
          ioUnits += Double(bytes.count) * 0.5
          report(stage)
        }
        guard copied == f.length else { throw missing }
      }
      try check()
      report(.synchronizing)
      let flags = try autoreleasepool { try quarantine(output) }
      observedQuarantine.insert(flags)
      if cloned {
        cloneCount += 1
        try requireSpace(free(), bytes: 0, reserved: reserved)
        untilSpaceCheck = 0
      } else {
        copyCount += 1
      }
      try DurableFile.flush(output)
      try OperationFailure.performing("export.seek") { try writer.seek(toOffset: 0) }
      var destHash = SHA256()
      report(.readingBack)
      while let bytes = try writer.verificationChunk(upToCount: 1 << 20, step: "export.readback"), !bytes.isEmpty
      {
        try check()
        destHash.update(data: bytes)
        ioUnits += Double(bytes.count) * (cloned ? 1 : 0.5)
        report(.readingBack)
      }
      guard digest == destHash.finalize() else { throw TransferError("書き出し後のSHA-256が一致しません。") }
      var saved = stat(), current = stat()
      guard fstat(output, &saved) == 0, fstatat(parent, leaf, &current, AT_SYMLINK_NOFOLLOW) == 0,
        saved.st_dev == current.st_dev, saved.st_ino == current.st_ino, saved.st_nlink == 1,
        saved.st_size == f.length, !cloned || CloneExport.eligible(output, output: true)
      else { throw TransferError("照合中に保存先のファイルまたは属性が変更されました。") }
      receipt.digests[f.id] = hex(digest)
      try DurableFile.syncDirectory(parent)
      try OperationFailure.performing("export.close") { try writer.close() }
    }
    try check()
    guard let final = try FileIdentity.at(base, m.name) else {
      throw OperationFailure("export.lookup-final", ENOENT)
    }
    progress(.init(stage: .publishing, fraction: 0.99))
    receipt.final = final
    receipt.cloneCount = cloneCount
    receipt.copyCount = copyCount
    receipt.quarantineFlags = observedQuarantine.sorted().map { String(format: "%04x", $0) }.joined(separator: " / ")
    try OperationFailure.performing("export.save-receipt") { try receipt.save(receiptURL) }
    try check()
    try requireSpace(free(), bytes: 0, reserved: reserved)
    guard renameatx_np(base, m.name, dest, name, UInt32(RENAME_EXCL)) == 0 else {
      if errno == EEXIST { throw OperationFailure("export.publish", EEXIST) }
      if errno == ENOTSUP || errno == EOPNOTSUPP { throw DestinationVolume.exclusiveRenameError }
      throw OperationFailure("export.publish")
    }
    try DurableFile.syncDirectory(dest)
    try DurableFile.syncDirectory(base)
    progress(.init(stage: .publishing, fraction: 1))
  }

  @discardableResult
  static func quarantine(_ fd: Int32) throws -> UInt16 {
    if let flags = Quarantine.flags(fd: fd) {
      guard flags & 0x0040 == 0 else {
        throw TransferError("検疫属性が承認済みのため保存を中止しました。")
      }
      if Quarantine.protected(flags) { return flags }
    }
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
    try OperationFailure.performing("export.quarantine") {
      try url.setResourceValue(properties, forKey: .quarantinePropertiesKey)
    }
    guard let flags = Quarantine.flags(fd: fd), Quarantine.protected(flags) else {
      throw TransferError("保存先の検疫属性を確認できません。")
    }
    return flags
  }
}
