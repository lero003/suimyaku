import CryptoKit
import Darwin
import os
import Foundation

/// The shell fixture controls two disposable APFS images. Keep the controller's
/// journal on its original volume while the destination gets a new device ID.
struct RemountChecks {
  private let committed = UUID(uuidString: "AFD0F09A-EC7D-4F57-92FE-F4E1AA1B49A2")!
  private let pending = UUID(uuidString: "14DB8A5C-B62C-4C50-A16B-29F9FE47A86A")!
  private let bytes = Data("remount fixture".utf8)
  let state: URL
  let volume: URL

  // Start with a pre-0.8.1 queue and terminate the test process after the
  // receipt is durable but before RENAME_EXCL. No production queue is opened.
  @MainActor func redirect(prepare: Bool) async throws {
    let fm = FileManager.default
    let old = volume.appendingPathComponent(state.lastPathComponent)
    let new = state.appendingPathComponent("out")
    let raw = TransferChecks.encoded("Set", [("file.bin", bytes)])
    let m = try TorrentMetadata(raw)
    let pending: UUID
    if prepare {
      pending = UUID()
    } else {
      let data = try Data(contentsOf: state.appendingPathComponent("queue.json"))
      guard let id = try JSONDecoder().decode(Journal.self, from: data).jobs.first?.id else {
        throw TransferError("missing interrupted job")
      }
      pending = id
    }
    let receiptURL = ExportReceipt.location(state, pending)
    let staging = try TransferSession.shared.appendingPathComponent(pending.uuidString.lowercased())
    let payload = staging.appendingPathComponent("payload")
    if prepare {
      try fm.createDirectory(at: new, withIntermediateDirectories: true)
      try fm.createDirectory(at: old, withIntermediateDirectories: false)
      try TransferChecks.require(try !DestinationVolume.identity(old).sameVolume(as: DestinationVolume.identity(new)),
        "redirect requires two volumes")
      try fm.createDirectory(at: payload, withIntermediateDirectories: true)
      try bytes.write(to: payload.appendingPathComponent(m.files[0].storageName), options: .withoutOverwriting)
      try raw.write(to: state.appendingPathComponent(pending.uuidString + ".torrent"))
      var job = TransferJob(id: pending, hash: m.hash, title: m.name)
      job.bookmark = try old.bookmarkData(options: .withSecurityScope, includingResourceValuesForKeys: nil, relativeTo: nil)
      job.destinationIdentity = try DestinationVolume.identity(old)
      job.selected = [0]
      job.total = m.selectableBytes
      job.completed = job.total
      job.readyToExport = true
      job.phase = .verifying
      try JournalWriter(root: state).commit(Journal(jobs: [job], settings: QueueSettings(discovery: false),
        pendingRemovals: nil, active: [ActiveTransfer(id: pending, metrics: TransferMetrics(exportStage: .publishing))],
        privateStaging: true, history: nil))
      try VerifiedExport.run(metadata: m, selected: [0], staging: staging, privateRoot: state,
        destination: old, id: pending, check: {
          if try ExportReceipt.read(receiptURL)?.final != nil { Darwin._exit(0) }
        }) { _ in }
      throw TransferError("missed redirect checkpoint")
    }
    guard let receipt = try ExportReceipt.read(receiptURL), receipt.final != nil else {
      throw TransferError("missing redirect receipt")
    }
    let temp = old.appendingPathComponent(receipt.tempName)
    let occupied = old.appendingPathComponent(m.name)
    let unrelated = old.appendingPathComponent(".suimyaku-" + UUID().uuidString)
    try Data([42]).write(to: occupied, options: .withoutOverwriting)
    try Data([17]).write(to: unrelated, options: .withoutOverwriting)
    let queue = TransferQueue(root: state)
    queue.load()
    #if SUIMYAKU_CHECKS
      var workerStarted = false
      queue.onReceive = { _ in workerStarted = true }
    #endif
    try TransferChecks.require(queue.job(pending)?.phase == .failed && !queue.isRunning(pending)
      && queue.job(pending)?.readyToExport == true, "lost interrupted queue on upgrade")
    let input = queue.inputURL(pending)
    try fm.removeItem(at: input)
    queue.start(pending)
    try await TransferChecks.wait(queue, id: pending) { $0.phase == .failed && !queue.isRunning(pending) }
    try TransferChecks.require(queue.job(pending)?.failureStage == .preflight, "lost metadata preflight stage")
    try raw.write(to: input)
    queue.start(pending)
    try await TransferChecks.wait(queue, id: pending) { $0.phase == .failed && !queue.isRunning(pending) }
    try TransferChecks.require(try queue.job(pending)?.canRenameAfterConflict == true
      && Data(contentsOf: temp.appendingPathComponent("Set/file.bin")) == bytes,
      "collision did not preserve verified temporary output")
    let swapped = state.lastPathComponent == "swapped"
    let original = old.appendingPathComponent("original")
    let marker = temp.appendingPathComponent("user.txt")
    if swapped {
      try fm.moveItem(at: temp, to: original)
      try fm.createDirectory(at: temp, withIntermediateDirectories: false)
      try bytes.write(to: marker)
    }
    try await queue.configure(pending, metadata: m, selection: [0], folder: new, up: 0, down: 0)
    try await TransferChecks.wait(queue, id: pending) { $0.phase == .complete && !queue.isRunning(pending) }
    try TransferChecks.require(try Data(contentsOf: occupied) == Data([42]) && Data(contentsOf: unrelated) == Data([17])
      && Data(contentsOf: new.appendingPathComponent("Set/file.bin")) == bytes
      && ExportReceipt.read(receiptURL)?.destination.matches(DestinationVolume.identity(new)) == true,
      "redirect modified unrelated data or lost new output")
    if swapped {
      try TransferChecks.require(try Data(contentsOf: marker) == bytes && queue.job(pending)?.previousExports?.count == 1,
        "deleted substitute directory or forgot pending cleanup")
      try fm.moveItem(at: temp, to: old.appendingPathComponent("substitute"))
      try fm.moveItem(at: original, to: temp)
      let leaf = temp.appendingPathComponent("Set/file.bin")
      let edited = Data(repeating: 42, count: bytes.count)
      try edited.write(to: leaf)
      queue.rehash(pending)
      try await TransferChecks.wait(queue, id: pending) { $0.phase == .complete && !queue.isRunning(pending) }
      try TransferChecks.require(try Data(contentsOf: leaf) == edited && queue.job(pending)?.previousExports?.count == 1,
        "deleted changed bytes or lost previous receipt")
      try bytes.write(to: leaf)
      try bytes.write(to: marker)
      queue.rehash(pending)
      try await TransferChecks.wait(queue, id: pending) { $0.phase == .complete && !queue.isRunning(pending) }
      try TransferChecks.require(try !fm.fileExists(atPath: leaf.path) && Data(contentsOf: marker) == bytes,
        "failed to retire verified bytes selectively")
      print("OK: replacement and edited files preserved, selective cleanup retried on rehash")
    } else {
      try TransferChecks.require(!fm.fileExists(atPath: temp.path), "orphaned verified temporary after volume change")
    }
    try TransferChecks.require(queue.job(pending)?.previousExports == nil, "obsolete bookmark retained")
    #if SUIMYAKU_CHECKS
      try TransferChecks.require(!workerStarted, "redirect started a receive worker")
    #endif
    print("OK: interrupted queue, name collision, new volume and previous temporary cleanup")
  }

  func run(_ phase: String) throws {
    let fm = FileManager.default
    if ["--crash-copy", "--disconnect-copy", "--retry-copy"].contains(phase) {
      try copyRecovery(phase)
      return
    }
    let metadata = try TorrentMetadata(TransferChecks.encoded("Set", [("file.bin", bytes)]))
    let staging = state.appendingPathComponent("staging")
    let payload = staging.appendingPathComponent("payload")
    let completeFolder = volume.appendingPathComponent("committed")
    let pendingFolder = volume.appendingPathComponent("pending")
    let pendingReceipt = ExportReceipt.location(state, pending)
    let deviceRecord = state.appendingPathComponent("device")
    var st = stat()
    try TransferChecks.require(stat(volume.path, &st) == 0, "missing mounted test volume")

    func export(_ id: UUID, _ dest: URL, source: URL, check: BlockingIO.Check = {}) throws {
      let identityURL = state.appendingPathComponent(id.uuidString + ".folder")
      let expected: FileIdentity
      if phase == "--prepare-remount" {
        expected = try DestinationVolume.identity(dest)
        try JSONEncoder().encode(expected).write(to: identityURL, options: .atomic)
      } else {
        expected = try JSONDecoder().decode(FileIdentity.self, from: Data(contentsOf: identityURL))
      }
      try VerifiedExport.run(
        metadata: metadata, selected: [0], staging: source, privateRoot: state,
        destination: dest, id: id, outputName: "Saved Set", expectedDestination: expected, check: check
      ) { _ in }
    }
    switch phase {
    case "--prepare-remount":
      try fm.createDirectory(at: payload, withIntermediateDirectories: true)
      try bytes.write(
        to: payload.appendingPathComponent(metadata.files[0].storageName),
        options: .withoutOverwriting)
      try fm.createDirectory(at: completeFolder, withIntermediateDirectories: false)
      try fm.createDirectory(at: pendingFolder, withIntermediateDirectories: false)
      try String(st.st_dev).write(to: deviceRecord, atomically: true, encoding: .utf8)
      try export(committed, completeFolder, source: staging)
      let record =
        try JSONSerialization.jsonObject(
          with: Data(contentsOf: ExportReceipt.location(state, committed))) as! [String: Any]
      try TransferChecks.require(
        (record["destination"] as? [String: Any])?["volumeUUID"] is String,
        "no volume UUID in APFS receipt")

      try export(pending, pendingFolder, source: staging) {
        // Simulate process loss with a verified temporary output just before rename.
        if let receipt = try ExportReceipt.read(pendingReceipt), receipt.final != nil {
          Darwin._exit(0)
        }
      }
      throw TransferError("missed pre-rename checkpoint")

    case "--reject-substitute":
      for (id, folder) in [(committed, completeFolder), (pending, pendingFolder)] {
        try fm.createDirectory(at: folder, withIntermediateDirectories: false)
        let receipt = ExportReceipt.location(state, id)
        let before = try Data(contentsOf: receipt)
        do {
          try export(id, folder, source: staging)
          throw TransferError("published to a substitute at the original mount point")
        } catch is DestinationUnavailable {}
        try TransferChecks.require(try fm.contentsOfDirectory(atPath: folder.path).isEmpty
          && Data(contentsOf: receipt) == before, "substitute changed output or receipt")
      }
      let staged = payload.appendingPathComponent(metadata.files[0].storageName)
      try TransferChecks.require(try Data(contentsOf: staged) == bytes, "substitute changed staging")
      print("OK: same mount path and name, substitute APFS volume rejected; receipts and staging preserved")

    case "--recover-remount":
      let oldDevice = try String(contentsOf: deviceRecord, encoding: .utf8)
      try TransferChecks.require(
        String(st.st_dev) != oldDevice, "remount must change the device ID")
      guard let receipt = try ExportReceipt.read(pendingReceipt) else {
        throw TransferError("missing receipt")
      }
      let substitute = state.appendingPathComponent("committed")
      try fm.createDirectory(at: substitute, withIntermediateDirectories: false)
      do {
        try export(committed, substitute, source: staging)
        throw TransferError("accepted a same-named folder on a different volume")
      } catch is DestinationUnavailable {}
      try TransferChecks.require(try fm.contentsOfDirectory(atPath: substitute.path).isEmpty,
        "wrote into substitute volume")
      let oldTemp = pendingFolder.appendingPathComponent(receipt.tempName)
      try TransferChecks.require(
        fm.fileExists(atPath: oldTemp.path), "missing pre-rename temporary directory")
      // With no source at this path the first call can only succeed by adopting
      // the previously verified final output through its original receipt.
      try export(committed, completeFolder, source: state.appendingPathComponent("absent"))
      let other = pendingFolder.appendingPathComponent(".suimyaku-" + UUID().uuidString)
      try fm.createDirectory(at: other, withIntermediateDirectories: false)
      try TransferChecks.expectError("accepted an unverified source after remount") {
        try export(pending, pendingFolder, source: state.appendingPathComponent("absent"))
      }
      try TransferChecks.require(
        fm.fileExists(atPath: oldTemp.path),
        "discarded verified temporary output with missing Staging")
      try export(pending, pendingFolder, source: staging)
      for folder in [completeFolder, pendingFolder] {
        try TransferChecks.require(
          try Data(contentsOf: folder.appendingPathComponent("Saved Set/file.bin")) == bytes,
          "incorrect recovered content")
      }
      try TransferChecks.require(
        !fm.fileExists(atPath: oldTemp.path) && fm.fileExists(atPath: other.path),
        "incorrect temporary cleanup after remount")
      print(
        "OK: APFS device ID changed; committed output recovered and interrupted temporary directory reclaimed"
      )

    default: throw TransferError("unknown remount test")
    }
  }

  // The controller owns only the temporary disk image. Both the source and
  // recovery record remain on the internal volume across the interruption.
  private func copyRecovery(_ phase: String) throws {
    let fm = FileManager.default
    let data = Data(repeating: 0x51, count: 4 << 20)
    var raw = Data("d4:infod6:lengthi4194304e4:name4:copy12:piece lengthi4194304e6:pieces20:".utf8)
    raw.append(contentsOf: Insecure.SHA1.hash(data: data))
    raw.append(contentsOf: "ee".utf8)
    let metadata = try TorrentMetadata(raw)
    let staging = state.appendingPathComponent("source")
    let payload = staging.appendingPathComponent("payload")
    let source = payload.appendingPathComponent(metadata.files[0].storageName)
    let identity = state.appendingPathComponent("destination.json")
    let destination = volume.appendingPathComponent(state.lastPathComponent)
    let output = destination.appendingPathComponent("copy")
    let retry = phase == "--retry-copy"
    let receiptURL = ExportReceipt.location(state, pending)
    let signal = state.appendingPathComponent("writing")
    let detached = state.appendingPathComponent("detached")
    if retry {
      try TransferChecks.require(try Data(contentsOf: source) == data && !fm.fileExists(atPath: output.path),
        "copy interruption damaged source or published partial output")
      let previous = try ExportReceipt.read(receiptURL)
      try TransferChecks.require(previous != nil && previous?.final == nil, "missing partial export receipt")
    } else {
      try fm.createDirectory(at: payload, withIntermediateDirectories: true)
      try data.write(to: source, options: .withoutOverwriting)
      try fm.createDirectory(at: destination, withIntermediateDirectories: false)
      try JSONEncoder().encode(DestinationVolume.identity(destination)).write(to: identity)
    }
    let expected = try JSONDecoder().decode(FileIdentity.self, from: Data(contentsOf: identity))
    let interrupted = OSAllocatedUnfairLock(initialState: false)
    do {
      try VerifiedExport.run(metadata: metadata, selected: [0], staging: staging, privateRoot: state,
        destination: destination, id: pending, expectedDestination: expected) { progress in
        guard !retry, progress.stage == .writing, progress.fraction > 0.32,
          !interrupted.withLock({ $0 }) else { return }
        if phase == "--crash-copy" { Darwin._exit(0) }
        guard FileManager.default.createFile(atPath: signal.path, contents: nil) else { Darwin._exit(2) }
        let deadline = ContinuousClock.now + .seconds(30)
        while !FileManager.default.fileExists(atPath: detached.path) {
          guard ContinuousClock.now < deadline else { Darwin._exit(3) }
          usleep(50_000)
        }
        interrupted.withLock { $0 = true }
      }
    } catch {
      guard phase == "--disconnect-copy", interrupted.withLock({ $0 }),
        try Data(contentsOf: source) == data else { throw error }
      print("OK: lost HFS+ destination during copy, source retained")
      return
    }
    let receipt = try ExportReceipt.read(receiptURL)
    try TransferChecks.require(try retry && Data(contentsOf: output) == data
      && receipt?.copyCount == 1 && receipt?.quarantineFlags != nil
      && fm.contentsOfDirectory(atPath: destination.path) == ["copy"], "unsafe partial copy recovery")
    print("OK: HFS+ copy reverified and published after interruption")
  }
}
