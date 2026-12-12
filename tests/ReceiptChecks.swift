import CryptoKit
import Darwin
import Foundation
import os

extension TransferChecks {
  @MainActor static func checkMagnetDestination(_ root: URL) async throws {
    let fm = FileManager.default
    let folder = root.appendingPathComponent("magnet-output")
    let journal = root.appendingPathComponent("magnet-journal")
    try fm.createDirectory(at: folder, withIntermediateDirectories: false)
    let raw = encoded("magnet-test", [("a.txt", Data("test".utf8))])
    let metadata = try TorrentMetadata(raw)
    let magnet = "magnet:?xt=urn:btih:" + metadata.hash
    let identity = try DestinationVolume.identity(folder)
    var queue: TransferQueue! = TransferQueue(root: journal)
    queue.load()
    let id = try await queue.importMagnet(magnet, folder: folder, expectedDestination: identity)
    // Pause before the first suspension so this fixture never contacts a tracker.
    queue.pause(id)
    try await wait(queue, id: id) { _ in !queue.isRunning(id) }
    try require(queue.job(id)?.destinationIdentity?.matches(identity) == true,
      "Magnet lost its chosen destination")
    queue.rehash(id)
    try require(!queue.isRunning(id), "started a rehash before metadata was available")
    do {
      _ = try await queue.importMagnet(magnet, folder: root, expectedDestination: identity)
      throw TransferError("ignored a substituted Magnet destination")
    } catch is DestinationUnavailable {}
    let torrent = root.appendingPathComponent("magnet-replacement.torrent")
    try raw.write(to: torrent)
    try require(try await queue.importTorrent(torrent) == id, "failed to resolve existing job")
    queue.start(id)
    queue.rehash(id)
    try require(queue.job(id)?.phase == .configure && !queue.isRunning(id),
      "folder bookmark allowed transfer before user file selection")
    queue = nil
    queue = TransferQueue(root: journal)
    queue.load()
    _ = try await queue.importMagnet(magnet, folder: root)
    try require(queue.job(id)?.bookmark != nil && queue.job(id)?.destinationIdentity?.matches(identity) == true,
      "duplicate Magnet replaced a resolved job destination")
    for _ in 0..<8 {
      queue.metrics[UUID()] = TransferMetrics(down: Int64.max / 2, up: Int64.max / 2)
    }
    try require(queue.totalDownRate == Int64.max && queue.totalUpRate == Int64.max,
      "aggregate rate overflow")
  }

  static func checkReceipt(_ root: URL) throws {
    let fm = FileManager.default
    let folder = root.appendingPathComponent("receipt-checks")
    let staging = folder.appendingPathComponent("stage")
    let payload = staging.appendingPathComponent("payload")
    let destination = folder.appendingPathComponent("out")
    try fm.createDirectory(at: payload, withIntermediateDirectories: true)
    try fm.createDirectory(at: destination, withIntermediateDirectories: false)
    let bytes = Data(repeating: 17, count: 3 << 20)
    var raw = Data("d4:infod6:lengthi3145728e4:name4:test12:piece lengthi4194304e6:pieces20:".utf8)
    raw.append(contentsOf: Insecure.SHA1.hash(data: bytes))
    raw += Data("ee".utf8)
    let metadata = try TorrentMetadata(raw)
    try bytes.write(to: payload.appendingPathComponent(metadata.files[0].storageName))
    let original = payload.appendingPathComponent(metadata.files[0].storageName)
    try require(chmod(original.path, 0o600) == 0, "staging permissions")
    // The name is still available at preflight and taken just before the exclusive rename.
    let conflict = destination.appendingPathComponent("conflict.bin")
    var stopped = TransferJob(hash: metadata.hash, title: metadata.name)
    stopped.phase = .verifying
    stopped.readyToExport = true
    do {
      try VerifiedExport.run(metadata: metadata, selected: [0], staging: staging, privateRoot: folder,
        destination: destination, id: stopped.id, outputName: "conflict.bin") { update in
          if update.stage == .publishing && update.fraction < 1 {
            try? Data([42]).write(to: conflict, options: .withoutOverwriting)
          }
        }
      throw TransferError("late collision overwrote destination")
    } catch let failure as OperationFailure {
      stopped.recordFailure(failure.localizedDescription, active: ActiveTransfer(id: stopped.id, metrics: nil),
        cause: failure)
    }
    let restored = try JSONDecoder().decode(TransferJob.self, from: JSONEncoder().encode(stopped))
    try require(try restored.failureStage == .publishingName && restored.canRenameAfterConflict
      && restored.diagnosticText.contains("export.publish") && Data(contentsOf: conflict) == Data([42])
      && Data(contentsOf: original) == bytes, "wrong phase or data lost after late collision")
    try fm.removeItem(at: conflict)
    try fm.removeItem(at: ExportReceipt.location(folder, stopped.id))
    var legacyJob = restored
    legacyJob.failureStage = nil
    let old = try JSONDecoder().decode(TransferJob.self, from: JSONEncoder().encode(legacyJob))
    try require(old.phase == .failed && old.readyToExport == true && old.failureStage == nil
      && !old.canRenameAfterConflict, "guessed legacy failure from checkpoint or diagnostic text")
    let stale = ActiveTransfer(id: stopped.id, metrics: TransferMetrics(exportStage: .verifying))
    do {
      try VerifiedExport.requireSpace(0, bytes: 1)
      throw TransferError("missed output space error")
    } catch let failure as TransferError {
      try require(failure.message.contains("容量不足")
        && FailureStage(phase: .verifying, active: stale, cause: failure) == .saving,
        "capacity error assigned to previous verification stage")
    }
    let group = [("first", Data([1, 2])), ("empty", Data()), ("last", Data([3, 4, 5, 6, 7]))]
    let grouped = try TorrentMetadata(encoded("spanning", group))
    for f in grouped.files where f.length > 0 {
      try group[f.id].1.write(to: payload.appendingPathComponent(f.storageName))
    }
    let groupID = UUID()
    let transitions = OSAllocatedUnfairLock(initialState: [ExportStage]())
    try VerifiedExport.run(metadata: grouped, selected: [0, 1, 2], staging: staging, privateRoot: folder,
      destination: destination, id: groupID) { progress in
        transitions.withLock { if $0.last != progress.stage { $0.append(progress.stage) } }
      }
    let stages = transitions.withLock { $0 }
    try require(stages.filter { $0 == .synchronizing }.count == group.count &&
      stages.filter { $0 == .readingBack }.count == group.count, "dropped later flush or readback")
    var display = VerificationDisplay()
    let start = SuspendingClock.now
    let epoch = Date()
    func update(_ stage: ExportStage, _ fraction: Double, _ ms: Int) -> TransferMetrics? {
      display.update(ExportProgress(stage: stage, fraction: fraction), phase: .verifying,
        now: start.advanced(by: .milliseconds(ms)), date: epoch.addingTimeInterval(Double(ms) / 1000))
    }
    _ = update(.writing, 0.35, 0)
    _ = update(.synchronizing, 0.36, 10)
    for i in 1...4 { _ = update(.readingBack, 0.36 + Double(i) * 0.02, i * 1000) }
    let prediction = update(.readingBack, 0.46, 5000)
    try require(prediction?.saveEstimate != nil && update(.readingBack, 0.47, 5010) == nil,
      "missing prediction or unthrottled percentage")
    _ = update(.writing, 0.48, 5020)
    let syncing = update(.synchronizing, 0.49, 5030)
    try require(syncing?.exportStage == .synchronizing && syncing?.saveEstimate == nil,
      "stale prediction during second flush")
    try require(update(.readingBack, 0.50, 12000)?.saveEstimate == nil, "stale prediction after long flush")
    print("OK: per-file sync and readback transitions bypass percentage throttling")
    let groupReceipt = try ExportReceipt.read(ExportReceipt.location(folder, groupID))
    for f in grouped.files {
      let expected = SHA256.hash(data: group[f.id].1).map { String(format: "%02x", $0) }.joined()
      try require(groupReceipt?.digests[f.id] == expected, "digest crossed a file boundary")
    }
    try fm.removeItem(at: destination.appendingPathComponent("spanning"))
    try fm.removeItem(at: ExportReceipt.location(folder, groupID))
    let checks = OSAllocatedUnfairLock(initialState: 0)
    let wide = encoded("many", (0..<1_024).map { (String($0), Data([1])) })
    do {
      _ = try TorrentMetadata(wide) {
        let count = checks.withLock { $0 += 1; return $0 }
        if count == 2 { throw CancellationError() }
      }
      throw TransferError("large metadata parse ignored cancellation")
    } catch is CancellationError {}
    let sizes = try SelectionSize(metadata: TorrentMetadata(encoded("Group", [
      ("a", Data(count: 2)), ("b", Data(count: 4)), ("c", Data(count: 3))
    ])), selected: [1])
    try require(sizes.output == 4 && sizes.staging == 8, "adjacent piece bytes missing from forecast")
    let combined = CapacityForecast.estimate(stagingFree: VerifiedExport.reserve + 22,
      outputFree: VerifiedExport.reserve + 22, sameVolume: true, receiving: 8, writing: 4,
      stagingReservations: 6, outputReservations: 5, stagingTotal: VerifiedExport.reserve + 70)
    try require(combined.volumes.count == 1 && combined.volumes[0].shortfall == 1,
      "same-volume peak and reservations")
    let shared = combined.volumes[0]
    try require(shared.used == 48 && shared.requested == 12 && shared.reserved == 11 && shared.remaining == 0,
      "same-volume breakdown double-counted free space")
    let separate = CapacityForecast.estimate(stagingFree: VerifiedExport.reserve + 14,
      outputFree: VerifiedExport.reserve + 7, sameVolume: false, receiving: 8, writing: 4,
      stagingReservations: 6, outputReservations: 5)
    try require(separate.volumes.map(\.shortfall) == [0, 2], "per-volume shortfalls")
    let cloned = CapacityForecast.estimate(stagingFree: VerifiedExport.reserve + 30,
      outputFree: VerifiedExport.reserve + 32, sameVolume: true, receiving: 8, writing: 10,
      stagingReservations: 6, outputReservations: 5, cloneEstimate: 2)
    try require(cloned.volumes[0].requested == 10 && cloned.volumes[0].remaining == 9 && cloned.extraForCopy == 8,
      "clone savings or reserve missing from forecast")

    // A same-size change between piece verification and export must never
    // become the reference digest, even if the destination matches it exactly.
    let changed = OSAllocatedUnfairLock(initialState: false)
    try expectError("published bytes changed after piece verification") {
      try VerifiedExport.run(metadata: metadata, selected: [0], staging: staging, privateRoot: folder,
        destination: destination, outputName: "changed.bin") { update in
          guard update.stage == .verifying, update.fraction >= 0.32,
            let entries = try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil),
            let snapshot = entries.first(where: { $0.lastPathComponent.hasPrefix("verify-") })
          else { return }
          do {
            let writer = try FileHandle(forWritingTo: snapshot.appendingPathComponent("0"))
            try writer.write(contentsOf: Data([0]))
            try writer.close()
            changed.withLock { $0 = true }
          } catch { return }
        }
    }
    try require(changed.withLock { $0 } && !fm.fileExists(atPath: destination.appendingPathComponent("changed.bin").path)
      && (try Data(contentsOf: original)) == bytes, "snapshot mutation fixture or cleanup failed")

    let cancelID = UUID()
    let cancel = OSAllocatedUnfairLock(initialState: false)
    do {
      try VerifiedExport.run(metadata: metadata, selected: [0], staging: staging, privateRoot: folder,
        destination: destination, id: cancelID, outputName: "interrupted.bin",
        check: {
          if cancel.withLock({ $0 }) { throw CancellationError() }
        }) { update in
          if update.stage == .cloning && update.fraction > 0.32 { cancel.withLock { $0 = true } }
        }
      throw TransferError("export ignored cancellation during writing")
    } catch is CancellationError {}
    try require(try fm.contentsOfDirectory(atPath: destination.path).isEmpty
      && fm.fileExists(atPath: payload.appendingPathComponent(metadata.files[0].storageName).path),
      "interrupted export published output or discarded source")
    try VerifiedExport.run(metadata: metadata, selected: [0], staging: staging, privateRoot: folder,
      destination: destination, id: cancelID, outputName: "interrupted.bin") { _ in }
    try require(try Data(contentsOf: destination.appendingPathComponent("interrupted.bin")) == bytes,
      "explicit export retry failed")

    try require(setxattr(original.path, "org.suimyaku.test", "x", 1, 0, 0) == 0, "set fixture xattr")
    cancel.withLock { $0 = false }
    do {
      try VerifiedExport.run(metadata: metadata, selected: [0], staging: staging, privateRoot: folder,
        destination: destination, outputName: "cancel-copy.bin", check: {
          if cancel.withLock({ $0 }) { throw CancellationError() }
        }) { update in
          if update.stage == .writing && update.fraction > 0.32 { cancel.withLock { $0 = true } }
        }
      throw TransferError("ignored cancellation during fallback copy")
    } catch is CancellationError {}
    try require(!fm.fileExists(atPath: destination.appendingPathComponent("cancel-copy.bin").path),
      "cancelled copy published")
    let copyID = UUID()
    let copyProgress = OSAllocatedUnfairLock(initialState: Set<ExportStage>())
    try VerifiedExport.run(metadata: metadata, selected: [0], staging: staging, privateRoot: folder,
      destination: destination, id: copyID, outputName: "copy.bin") { update in
      copyProgress.withLock { _ = $0.insert(update.stage) }
    }
    let copy = destination.appendingPathComponent("copy.bin")
    try require(try copyProgress.withLock { $0.contains(.writing) && !$0.contains(.cloning) }
      && Data(contentsOf: copy) == bytes
      && getxattr(copy.path, "org.suimyaku.test", nil, 0, 0, 0) < 0 && errno == ENOATTR,
      "unexpected attribute propagated")
    guard let copyReceipt = try ExportReceipt.read(ExportReceipt.location(folder, copyID)) else {
      throw TransferError("missing fallback copy receipt")
    }
    try require(
      copyReceipt.cloneCount == 0 && copyReceipt.copyCount == 1
        && copyReceipt.summary?.method == .copied && copyReceipt.quarantineFlags != nil,
      "copy export provenance not recorded")
    try require(removexattr(original.path, "org.suimyaku.test", 0) == 0, "remove fixture xattr")
    try fm.removeItem(at: copy)
    try? fm.removeItem(at: ExportReceipt.location(folder, copyID))
    let alternate = "renamed.bin"
    let aliasID = UUID()
    let progress = OSAllocatedUnfairLock(initialState: [ExportProgress]())
    try VerifiedExport.run(metadata: metadata, selected: [0], staging: staging, privateRoot: folder,
      destination: destination, id: aliasID, outputName: alternate) { update in
      progress.withLock { $0.append(update) }
    }
    let updates = progress.withLock { $0 }
    try require(updates.first(where: { $0.stage == .readingBack })?.fraction == 0.5,
      "clone advanced progress for nonexistent copy pass")
    try require(updates.map(\.fraction) == updates.map(\.fraction).sorted()
      && updates.last?.fraction == 1 && updates.dropLast().allSatisfy { $0.fraction < 1 }
      && Set(updates.map(\.stage)) == [.snapshot, .verifying, .cloning, .synchronizing, .readingBack, .publishing],
      "export stages or premature completion")
    guard let alias = try ExportReceipt.read(ExportReceipt.location(folder, aliasID)) else {
      throw TransferError("missing alternate-name receipt")
    }
    try require(alias.outputName == alternate, "alternate name not recorded")
    try require(
      alias.cloneCount == 1 && alias.copyCount == 0
        && alias.summary?.method == .cloned && alias.quarantineFlags != nil,
      "clone export provenance not recorded")
    let wrongFolder = folder.appendingPathComponent("other-volume-or-directory")
    try fm.createDirectory(at: wrongFolder, withIntermediateDirectories: false)
    let expected = try DestinationVolume.identity(destination)
    try expectError("accepted a substituted destination directory") {
      try VerifiedExport.run(metadata: metadata, selected: [0], staging: staging, privateRoot: folder,
        destination: wrongFolder, outputName: alternate, expectedDestination: expected) { _ in }
    }
    try require(try fm.contentsOfDirectory(atPath: wrongFolder.path).isEmpty, "wrote into a replacement")
    try expectError("overwrote an existing alias") {
      try VerifiedExport.run(metadata: metadata, selected: [0], staging: staging, privateRoot: folder,
        destination: destination, outputName: alternate) { _ in }
    }
    try VerifiedExport.run(metadata: metadata, selected: [0], staging: wrongFolder, privateRoot: folder,
      destination: destination, id: aliasID, outputName: alternate) { _ in }
    try require(try Data(contentsOf: destination.appendingPathComponent(alternate)) == bytes,
      "alternate name failed recovery")

    let id = UUID()
    try VerifiedExport.run(
      metadata: metadata, selected: [0], staging: staging, privateRoot: folder,
      destination: destination, id: id
    ) { _ in }
    guard let receipt = try ExportReceipt.read(ExportReceipt.location(folder, id)) else {
      throw TransferError("missing test receipt")
    }
    let directory = open(destination.path, O_DIRECTORY | O_RDONLY | O_NOFOLLOW)
    guard directory >= 0 else { throw OperationFailure("test.open") }
    defer { close(directory) }
    try alias.verifyOutput(metadata, parent: directory, check: {})
    let current = try FileIdentity(fd: directory)
    var legacy =
      try JSONSerialization.jsonObject(with: JSONEncoder().encode(receipt.destination))
      as! [String: Any]
    var different = legacy
    different["volumeUUID"] = UUID().uuidString
    func identity(_ fields: [String: Any]) throws -> FileIdentity {
      try JSONDecoder().decode(
        FileIdentity.self, from: JSONSerialization.data(withJSONObject: fields))
    }
    try require(
      !((try identity(different)).matches(current)),
      "accepted a different volume UUID for the same inode")
    legacy.removeValue(forKey: "volumeUUID")
    legacy.removeValue(forKey: "filesystemID")
    try require(try identity(legacy).matches(current), "legacy receipt failed on original device")
    legacy["device"] = -1
    try require(
      !(try identity(legacy).matches(current)), "guessed legacy identity on another device")

    // Receipts from before volume UUIDs existed can be migrated for a job
    // already recorded as published, after revalidating its original and output.
    let receiptURL = ExportReceipt.location(folder, id)
    var oldReceipt =
      try JSONSerialization.jsonObject(with: Data(contentsOf: receiptURL)) as! [String: Any]
    for key in ["destination", "temporary", "final"] {
      guard var fingerprint = oldReceipt[key] as? [String: Any] else { continue }
      fingerprint.removeValue(forKey: "volumeUUID")
      fingerprint.removeValue(forKey: "filesystemID")
      fingerprint["device"] = -1
      oldReceipt[key] = fingerprint
    }
    let oldData = try JSONSerialization.data(withJSONObject: oldReceipt)
    try oldData.write(to: receiptURL, options: .atomic)
    try expectError("adopted an uncommitted legacy output solely by its name") {
      try VerifiedExport.run(
        metadata: metadata, selected: [0], staging: staging, privateRoot: folder,
        destination: destination, id: id
      ) { _ in }
    }
    try require(try Data(contentsOf: receiptURL) == oldData, "collision replaced original receipt")
    try VerifiedExport.run(
      metadata: metadata, selected: [0], staging: staging, privateRoot: folder,
      destination: destination, id: id, legacyPublished: true
    ) { _ in }
    guard let migrated = try ExportReceipt.read(receiptURL) else {
      throw TransferError("missing migrated receipt")
    }
    try require(migrated.destination.matches(current), "failed to upgrade published legacy receipt")
    let samples = OSAllocatedUnfairLock(initialState: [Double]())
    let record: @Sendable (Double) -> Void = { fraction in samples.withLock { $0.append(fraction) }
    }
    do {
      try receipt.verifyOutput(
        metadata, parent: directory,
        check: {
          if samples.withLock({ $0.contains { $0 > 0 && $0 < 1 } }) { throw CancellationError() }
        }, progress: record)
      throw TransferError("verification ignored cancellation between reads")
    } catch is CancellationError {}
    try require(!samples.withLock({ $0.contains(1) }), "cancelled verification reported success")
    samples.withLock { $0.removeAll() }
    try receipt.verifyOutput(metadata, parent: directory, check: {}, progress: record)
    let values = samples.withLock { $0 }
    try require(
      values.first == 0 && values.last == 1 && values == values.sorted() && values.count > 2,
      "saved-file rehash progress is not monotonic")

    try checkChecksumVerification(destination: destination)
  }

  static func checkChecksumVerification(destination: URL) throws {
    let digestA = String(repeating: "a1", count: 32)
    let digestB = String(repeating: "b2", count: 32)
    let otherDigest = String(repeating: "c3", count: 32)
    let destID = try DestinationVolume.identity(destination)
    let meta = try TorrentMetadata(encoded("Release", [
      ("ubuntu-24.04.iso", Data(repeating: 1, count: 16)),
      ("readme.txt", Data(repeating: 2, count: 8)),
    ]))
    let fileA = meta.files[0]
    let fileB = meta.files[1]
    let receipt = ExportReceipt(
      token: UUID(), hash: meta.hash, selected: [fileA.id, fileB.id],
      destination: destID, outputName: "Release", temporary: destID, final: destID,
      digests: [fileA.id: digestA, fileB.id: digestB],
      cloneCount: 1, copyCount: 1, quarantineFlags: "0083"
    )
    let matchA = ChecksumMatch(fileID: fileA.id, path: fileA.path, digest: digestA)
    let matchB = ChecksumMatch(fileID: fileB.id, path: fileB.path, digest: digestB)

    try require(receipt.summary == ExportSummary(method: .mixed, quarantineFlags: "0083"), "mixed summary")
    try require(
      ChecksumVerification.verify(input: "   \n ", receipt: receipt, files: meta.files) == .invalid,
      "empty checksum")
    try require(
      ChecksumVerification.verify(input: "not-a-valid-hash", receipt: receipt, files: meta.files) == .invalid,
      "invalid checksum")
    try require(
      ChecksumVerification.verify(input: digestA, receipt: receipt, files: meta.files) == .matched([matchA]),
      "raw lowercase checksum")
    try require(
      ChecksumVerification.verify(input: "  \(digestB.uppercased())\n", receipt: receipt, files: meta.files)
        == .matched([matchB]),
      "raw uppercase checksum")

    let gnuMulti = """
      \(otherDigest)  unrelated.tar.gz
      \(digestA)  ubuntu-24.04.iso
      \(digestB) *./readme.txt
      """
    try require(
      ChecksumVerification.verify(input: gnuMulti, receipt: receipt, files: meta.files)
        == .matched([matchA, matchB]),
      "GNU multi-line SHA256SUMS"
    )

    let bsd = "SHA256 (ubuntu-24.04.iso) = \(digestA.uppercased())"
    try require(
      ChecksumVerification.verify(input: bsd, receipt: receipt, files: meta.files) == .matched([matchA]),
      "BSD SHA256 line")

    let mismatch = "\(otherDigest)  ubuntu-24.04.iso"
    try require(
      ChecksumVerification.verify(input: mismatch, receipt: receipt, files: meta.files)
        == .mismatch(path: fileA.path, expected: otherDigest, actual: digestA),
      "filename match with wrong digest must report mismatch"
    )
    try require(
      ChecksumVerification.verify(input: otherDigest, receipt: receipt, files: meta.files) == .noMatch,
      "unrelated 64-hex must report noMatch"
    )
    for input in ["\(digestB)  ubuntu-24.04.iso", "\(digestB)  readme.txt\n\(digestB)  ubuntu-24.04.iso"] {
      try require(ChecksumVerification.verify(input: input, receipt: receipt, files: meta.files)
        == .mismatch(path: fileA.path, expected: digestB, actual: digestA),
        "a matching digest for another file hid a mismatch")
    }
    try require(ChecksumVerification.verify(input: "\(digestA)  other/ubuntu-24.04.iso",
      receipt: receipt, files: meta.files) == .noMatch, "wrong path accepted")
    try require(ChecksumVerification.verify(input: "\(bsd)\ninvalid  readme.txt",
      receipt: receipt, files: meta.files) == .invalid, "malformed line ignored")
    let nested = ["a", "b"].enumerated().map { id, folder in
      TorrentFile(id: id, components: ["Release", folder, "same.txt"], offset: 0, length: 1, padding: false)
    }
    try require(ChecksumVerification.verify(input: "\(digestA)  same.txt",
      receipt: receipt, files: nested) == .ambiguous("same.txt"), "ambiguous basename accepted")
    try require(ChecksumVerification.verify(input: "\(digestB)  a/same.txt",
      receipt: receipt, files: nested) == .mismatch(path: nested[0].path, expected: digestB, actual: digestA),
      "relative path ignored")
    try require(ChecksumVerification.verify(input: "\(digestB) *./New/b/same.txt",
      receipt: receipt, files: nested, outputName: "New")
      == .matched([ChecksumMatch(fileID: 1, path: nested[1].path, digest: digestB)]), "renamed root")
    print("OK: export provenance metadata and saved-file SHA-256 verification (raw/GNU/BSD)")
  }
}
