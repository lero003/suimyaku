import CryptoKit
import Darwin
import Foundation
import os

extension TransferChecks {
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
  }
}
