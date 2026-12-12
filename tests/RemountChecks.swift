import Darwin
import Foundation

/// The shell fixture controls two disposable APFS images. Keep the controller's
/// journal on its original volume while the destination gets a new device ID.
struct RemountChecks {
  private let committed = UUID(uuidString: "AFD0F09A-EC7D-4F57-92FE-F4E1AA1B49A2")!
  private let pending = UUID(uuidString: "14DB8A5C-B62C-4C50-A16B-29F9FE47A86A")!
  private let bytes = Data("remount fixture".utf8)
  let state: URL
  let volume: URL

  func run(_ phase: String) throws {
    let fm = FileManager.default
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
}
