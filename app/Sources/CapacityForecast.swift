import Darwin
import Foundation

struct VolumeSpaceEstimate: Sendable {
  let label: String
  let available, required: Int64
  let reserved: Int64
  let requested: Int64
  let total: Int64?
  var used: Int64? { total.flatMap { $0 >= available ? $0 - available : nil } }
  var remaining: Int64 { max(0, available - required) }
  var shortfall: Int64 { max(0, required - available) }
}

struct CapacityForecast: Sendable {
  let volumes: [VolumeSpaceEstimate]
  let destinationReserved: Int64
  var extraForCopy: Int64 = 0

  func requireSpace() throws {
    let insufficient = volumes.filter { $0.shortfall > 0 }
    guard insufficient.isEmpty else {
      throw TransferError(
        insufficient.map {
          "\($0.label)容量不足（空き \($0.available) B、必要 \($0.required) B、"
            + "うち他ジョブ予約分（停止中を含む） \($0.reserved) B、不足 \($0.shortfall) B、確保分 2 GiB（\(VerifiedExport.reserve) B））。"
        }.joined(separator: "\n"))
    }
  }

  static func add(_ lhs: Int64, _ rhs: Int64) -> Int64 {
    lhs + min(rhs, Int64.max - lhs)
  }

  static func estimate(
    stagingFree: Int64, outputFree: Int64, sameVolume: Bool,
    receiving: Int64, writing: Int64, stagingReservations: Int64, outputReservations: Int64,
    cloneEstimate: Int64? = nil, stagingTotal: Int64? = nil, outputTotal: Int64? = nil
  ) -> Self {
    let stage = add(receiving, stagingReservations)
    let saving = sameVolume ? (cloneEstimate ?? writing) : writing
    let output = add(saving, outputReservations)
    if sameVolume {
      return Self(volumes: [
        .init(
          label: "Staging・保存先", available: min(stagingFree, outputFree),
          required: add(VerifiedExport.reserve, add(stage, output)),
          reserved: add(stagingReservations, outputReservations),
          requested: add(receiving, saving), total: stagingTotal)
      ], destinationReserved: add(stagingReservations, outputReservations), extraForCopy: writing - (cloneEstimate ?? writing))
    }
    return Self(volumes: [
      .init(label: "Staging", available: stagingFree, required: add(VerifiedExport.reserve, stage),
        reserved: stagingReservations, requested: receiving, total: stagingTotal),
      .init(label: "保存先", available: outputFree, required: add(VerifiedExport.reserve, output),
        reserved: outputReservations, requested: saving, total: outputTotal),
    ], destinationReserved: outputReservations)
  }
}

struct SelectionSize: Sendable {
  let output: Int64
  let staging: Int64
  let cloneEstimate: Int64

  init(metadata: TorrentMetadata, selected: Set<Int>) throws {
    var output: Int64 = 0
    var clone: Int64 = 0
    var found = 0
    var pieces = IndexSet()
    for file in metadata.files where selected.contains(file.id) && !file.padding {
      found += 1
      output += file.length
      clone += CloneExport.estimate(file.length)
      if file.length > 0 {
        pieces.insert(
          integersIn: Int(
            file.offset / metadata.pieceLength)...Int(
              (file.offset + file.length - 1) / metadata.pieceLength))
      }
    }
    guard found > 0, found == selected.count else { throw TransferError("保存するファイルを選択してください。") }
    // Count every non-padding byte in the union of requested pieces, including adjacent files.
    var bytes: Int64 = 0
    var ranges = pieces.rangeView.makeIterator()
    var current = ranges.next()
    for file in metadata.files where !file.padding && file.length > 0 {
      let end = file.offset + file.length
      while let range = current {
        let start = Int64(range.lowerBound) * metadata.pieceLength
        if start >= end { break }
        let limit = min(metadata.size, Int64(range.upperBound) * metadata.pieceLength)
        bytes += max(0, min(end, limit) - max(file.offset, start))
        if limit > end { break }
        current = ranges.next()
      }
    }
    self.output = output
    self.cloneEstimate = clone
    self.staging = bytes
  }
}

enum ExportStage: String, Sendable {
  case snapshot = "検証用クローンを準備"
  case verifying = "piece検証"
  case cloning = "APFSクローンを作成・照合"
  case writing = "保存先へ書き出し"
  case synchronizing = "ディスクへ同期"
  case readingBack = "SHA-256読み戻し"
  case publishing = "保存を確定"
}

struct ExportProgress: Sendable {
  static let ioEnd = 0.98
  let stage: ExportStage
  let fraction: Double
}

enum TransferEvent { case metadataReady, saved, failed }

struct DestinationUnavailable: LocalizedError {
  var errorDescription: String? { "元の保存先に接続できません。同じドライブの再接続を待つか、保存先を選び直してください。" }
}

struct DestinationVolume {
  static let exclusiveRenameError = TransferError(
    "この保存先では同名の項目を上書きせずに保存を確定できません。APFSなど、別の保存先を選んでください。")

  // Older or remote filesystems may not advertise this capability. In that
  // case let the exclusive rename itself decide. Never retry with plain rename.
  static func requireExclusiveRename(_ fd: Int32) throws {
    var attributes = attrlist()
    attributes.bitmapcount = UInt16(ATTR_BIT_MAP_COUNT)
    attributes.volattr = UInt32(ATTR_VOL_INFO) | UInt32(ATTR_VOL_CAPABILITIES)
    var result = (length: UInt32(0), volume: vol_capabilities_attr_t())
    let count = MemoryLayout.size(ofValue: result)
    let bit = UInt32(VOL_CAP_INT_RENAME_EXCL)
    // Tuple index 1 is VOL_CAPABILITIES_INTERFACES.
    if fgetattrlist(fd, &attributes, &result, count, 0) == 0, result.length == count,
      result.volume.valid.1 & bit != 0, result.volume.capabilities.1 & bit == 0 {
      throw exclusiveRenameError
    }
  }

  static func identity(_ url: URL) throws -> FileIdentity {
    let fd = open(url.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
    guard fd >= 0 else { throw OperationFailure("destination.open") }
    defer { close(fd) }
    return try FileIdentity(fd: fd)
  }

  static func resolve(_ bookmark: Data, expected: FileIdentity?) throws -> (URL, Bool) {
    var stale = false
    let url: URL
    do {
      url = try URL(
        resolvingBookmarkData: bookmark,
        options: [.withSecurityScope, .withoutUI, .withoutMounting], relativeTo: nil,
        bookmarkDataIsStale: &stale)
    } catch let e as NSError {
      if [NSFileNoSuchFileError, NSFileReadNoSuchFileError].contains(e.code)
        || e.domain == NSOSStatusErrorDomain && e.code == -43
      {
        throw DestinationUnavailable()
      }
      throw TransferError("保存先の権限を復元できません（\(e.code)）。保存先を選び直してください。")
    }
    guard url.startAccessingSecurityScopedResource() else {
      throw TransferError("保存先へのアクセス権を復元できません。保存先を選び直してください。")
    }
    defer { url.stopAccessingSecurityScopedResource() }
    if let expected {
      let current: FileIdentity
      do { current = try identity(url) } catch let e as OperationFailure
        where [ENOENT, ENXIO, ENODEV, ESTALE].contains(Int32(e.code))
      {
        throw DestinationUnavailable()
      }
      guard expected.matches(current) else { throw DestinationUnavailable() }
    }
    return (url, stale)
  }
}
