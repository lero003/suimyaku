import AppKit
import CryptoKit
import Darwin
import Foundation

// Deliberately linked only into the checks bundle. No user bookmarks or job data.
extension TransferChecks {
  // Opt-in interactive test. Keep the output for independent xattr/ACL inspection.
  @MainActor static func runExternalClone() {
    let app = NSApplication.shared
    app.setActivationPolicy(.regular)
    Task { @MainActor in
      do {
        try await checkExternalClone()
        exit(0)
      } catch {
        print("External clone check failed: \(error)")
        exit(1)
      }
    }
    app.run()
  }

  @MainActor private static func checkExternalClone() async throws {
    NSApplication.shared.activate()
    let panel = NSOpenPanel()
    panel.message = "同じAPFSボリュームにあるコンテナ外の試験用フォルダを選んでください。32 MiBの検証ファイルを1件保存します。"
    panel.prompt = "試験用の保存先に指定"
    panel.canChooseDirectories = true
    panel.canChooseFiles = false
    guard await panel.begin() == .OK, let dest = panel.url else { throw CancellationError() }
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try fm.createDirectory(at: root, withIntermediateDirectories: false)
    defer { try? fm.removeItem(at: root) }
    let name = "suimyaku-check-" + UUID().uuidString + ".bin"
    let block = Data(repeating: 0x37, count: 1 << 20)
    var raw = Data("d4:infod6:lengthi33554432e4:name\(name.utf8.count):\(name)12:piece lengthi1048576e6:pieces640:".utf8)
    for _ in 0..<32 { raw.append(contentsOf: Insecure.SHA1.hash(data: block)) }
    raw += Data("ee".utf8)
    let input = root.appendingPathComponent("fixture.torrent")
    try raw.write(to: input)
    let meta = try TorrentMetadata(raw)
    let queue = TransferQueue(root: root.appendingPathComponent("journal"))
    try queue.applySettings(QueueSettings(concurrency: 1, discovery: false))
    let id = try await queue.importTorrent(input)
    let stage = try TransferSession.shared.appendingPathComponent(id.uuidString.lowercased())
    let payload = stage.appendingPathComponent("payload")
    try fm.createDirectory(at: payload, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: stage) }
    let original = payload.appendingPathComponent(meta.files[0].storageName)
    let fd = open(original.path, O_CREAT | O_EXCL | O_RDWR, 0o600)
    guard fd >= 0 else { throw OperationFailure("trial.original") }
    let staged = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    defer { try? staged.close() }
    for _ in 0..<32 { try staged.write(contentsOf: block) }
    try DurableFile.flush(fd)
    try await queue.configure(id, metadata: meta, selection: [0], folder: dest, up: 0, down: 0)
    try await wait(queue, id: id) { _ in !queue.hasWorkers }
    guard let job = queue.job(id), job.phase == .complete, job.stagingCleared == true,
      let bookmark = job.bookmark else { throw TransferError(queue.job(id)?.message ?? "external export failed") }
    let (folder, _) = try DestinationVolume.resolve(bookmark, expected: job.destinationIdentity)
    guard folder.startAccessingSecurityScopedResource() else { throw DestinationUnavailable() }
    defer { folder.stopAccessingSecurityScopedResource() }
    let saved = try FileHandle(forReadingFrom: folder.appendingPathComponent(name))
    defer { try? saved.close() }
    let out = saved.fileDescriptor
    try require(try cloneID(fd) == cloneID(out) && CloneExport.eligible(out, output: true)
      && Quarantine.flags(fd: out).map(Quarantine.protected) == true, "expected a protected external clone")
    for _ in 0..<32 { try require(try saved.read(upToCount: block.count) == block, "incorrect external bytes") }
    print("OK: external bookmark, matching APFS clone IDs, mode 0600, no ACL, quarantine, content, Staging cleanup. Output: \(name)")
  }

  static func cloneID(_ fd: Int32) throws -> UInt64 {
    var attrs = attrlist()
    attrs.bitmapcount = UInt16(ATTR_BIT_MAP_COUNT)
    attrs.forkattr = UInt32(ATTR_CMNEXT_CLONEID)
    var value = (length: UInt32(0), lo: UInt32(0), hi: UInt32(0))
    guard fgetattrlist(fd, &attrs, &value, 12, UInt32(FSOPT_ATTR_CMN_EXTENDED)) == 0,
      value.length == 12 else { throw OperationFailure("trial.clone-id") }
    return UInt64(value.lo) | (UInt64(value.hi) << 32)
  }

  static func checkClonePolicy(_ folder: URL) throws {
    for word in ["0082", "0083", "0086", "0087"] {
      let flags = Quarantine.flags(Array((word + ";test").utf8))
      try require(flags.map(Quarantine.canClone) == true, "unexpected sandbox flag rejection")
    }
    for word in ["00c1", "00C7", "8086", "0080", "xyz", "", "+086", "00086"] {
      let flags = Quarantine.flags(Array((word + ";test").utf8))
      try require(flags.map(Quarantine.canClone) != true && flags.map(Quarantine.protected) != true,
        "unsafe quarantine \(word)")
    }
    try require(Quarantine.protected(0x83) && !Quarantine.protected(0x86), "required quarantine bit")
    let dir = folder.appendingPathComponent("attribute-fixture")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: dir) }
    let parent = open(dir.path, O_RDONLY | O_DIRECTORY)
    guard parent >= 0 else { throw OperationFailure("trial.parent") }
    defer { close(parent) }
    let fd = openat(parent, "source", O_CREAT | O_EXCL | O_RDWR, 0o600)
    guard fd >= 0 else { throw OperationFailure("trial.source") }
    defer { close(fd) }
    try require(CloneExport.eligible(fd), "plain file rejected")
    try require(fchflags(fd, UInt32(UF_HIDDEN)) == 0 && !CloneExport.eligible(fd)
      && fchflags(fd, 0) == 0, "BSD flag handling")
    try require(linkat(parent, "source", parent, "link", 0) == 0 && !CloneExport.eligible(fd)
      && unlinkat(parent, "link", 0) == 0, "hardlink handling")
    guard let acl = acl_from_text("!#acl 1\ngroup:ABCDEFAB-CDEF-ABCD-EFAB-CDEF0000000C:everyone:12:allow:readattr\n")
    else { throw OperationFailure("trial.acl") }
    defer { acl_free(UnsafeMutableRawPointer(acl)) }
    try require(acl_set_fd_np(fd, acl, ACL_TYPE_EXTENDED) == 0, "set source ACL")
    guard case .copyFile = try CloneExport.create(source: fd, parent: parent, leaf: "out", length: 0)
    else { throw TransferError("source ACL allowed clone") }
    try require(acl_set_fd_np(parent, acl, ACL_TYPE_EXTENDED) == 0, "set parent ACL")
    guard case .copyRemaining = try CloneExport.create(source: fd, parent: parent, leaf: "out", length: 0)
    else { throw TransferError("parent ACL did not switch remaining copies") }
    do {
      try VerifiedExport.requireSpace(VerifiedExport.reserve + 500, bytes: 1000, reserved: 120, copy: true)
      throw TransferError("missing reservation failure")
    } catch let e as TransferError {
      try require(e.message.contains("書込予定 1000 B") && e.message.contains("120 B") && e.message.contains("620 B"),
        "inaccurate copy capacity error")
    }
    print("OK: ACL, hard link, flags, quarantine and reservation checks")
  }

  static func checkTightVolume(_ root: URL) throws {
    let payload = root.appendingPathComponent("payload")
    try FileManager.default.createDirectory(at: payload, withIntermediateDirectories: false)
    let count = 200
    let length = Int64(count << 20)
    let free = try VerifiedExport.available(root)
    let plan = CapacityForecast.estimate(stagingFree: free, outputFree: free, sameVolume: true,
      receiving: length, writing: length, stagingReservations: 0, outputReservations: 0,
      cloneEstimate: CloneExport.estimate(length))
    try plan.requireSpace()
    try require(plan.volumes[0].required + plan.extraForCopy > free, "copy fits in tight fixture")
    var raw = Data("d4:infod6:lengthi\(length)e4:name4:test12:piece lengthi1048576e6:pieces\(count * 20):".utf8)
    let block = Data(repeating: 31, count: 1 << 20)
    let digest = Insecure.SHA1.hash(data: block)
    for _ in 0..<count { raw.append(contentsOf: digest) }
    raw += Data("ee".utf8)
    let meta = try TorrentMetadata(raw)
    let original = payload.appendingPathComponent(meta.files[0].storageName)
    let fd = open(original.path, O_CREAT | O_EXCL | O_RDWR, 0o600)
    guard fd >= 0 else { throw OperationFailure("tight.create") }
    let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    for _ in 0..<count { try file.write(contentsOf: block) }
    try DurableFile.flush(fd)
    let before = try VerifiedExport.available(root)
    try require(before - VerifiedExport.reserve < length, "copy still fits after staging")
    func export() throws {
      try VerifiedExport.run(metadata: meta, selected: [0], staging: root, privateRoot: root,
        destination: root) { _ in }
    }
    try require(fsetxattr(fd, "org.suimyaku.test", "x", 1, 0, 0) == 0, "mark source")
    do {
      try export()
      throw TransferError("copy crossed reserve")
    } catch let error as TransferError where error.localizedDescription.contains("通常コピー") {}
    try require(try file.seekToEnd() == UInt64(length)
      && !FileManager.default.fileExists(atPath: root.appendingPathComponent("test").path), "lost source or published")
    try require(fremovexattr(fd, "org.suimyaku.test", 0) == 0, "unmark source")
    try export()
    try file.seek(toOffset: 0)
    try file.write(contentsOf: Data([0]))
    let saved = try FileHandle(forReadingFrom: root.appendingPathComponent("test"))
    try require(try saved.read(upToCount: block.count) == block && VerifiedExport.available(root) >= VerifiedExport.reserve,
      "shared writes or reserve lost")
    print("OK: 200 MiB APFS export without room for a second copy, fallback stopped safely, COW intact")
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
    try require(CloneExport.eligible(fd), "unsupported trial metadata")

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
      try require(CloneExport.eligible(output.fileDescriptor, output: true), "unexpected output attributes")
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
    try require(!CloneExport.eligible(fd), "executable eligible")
    try require(fchmod(fd, 0o600) == 0, "trial reset")
    try require(fsetxattr(fd, "org.suimyaku.test", "x", 1, 0, 0) == 0, "trial set attribute")
    try require(!CloneExport.eligible(fd), "unexpected attribute eligible")
    print("OK: sandbox clone, quarantine, hash, COW, executable and xattr rejection")
  }
}
