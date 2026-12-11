import Darwin
import Foundation

struct VolumeSpaceEstimate: Sendable {
  let label: String
  let available, required: Int64
  let reserved: Int64
  var shortfall: Int64 { max(0, required - available) }
}

struct CapacityForecast: Sendable {
  let volumes: [VolumeSpaceEstimate]

  func requireSpace() throws {
    let insufficient = volumes.filter { $0.shortfall > 0 }
    guard insufficient.isEmpty else {
      throw TransferError(
        insufficient.map {
          "\($0.label)容量不足（空き \($0.available) B、必要 \($0.required) B、"
            + "不足 \($0.shortfall) B、確保分 2 GiB（\(VerifiedExport.reserve) B））。"
        }.joined(separator: "\n"))
    }
  }

  static func add(_ lhs: Int64, _ rhs: Int64) -> Int64 {
    lhs + min(rhs, Int64.max - lhs)
  }

  static func estimate(
    stagingFree: Int64, outputFree: Int64, sameVolume: Bool,
    receiving: Int64, writing: Int64, stagingReservations: Int64, outputReservations: Int64
  ) -> Self {
    let stage = add(receiving, stagingReservations)
    let output = add(writing, outputReservations)
    if sameVolume {
      return Self(volumes: [
        .init(
          label: "Staging・保存先", available: min(stagingFree, outputFree),
          required: add(VerifiedExport.reserve, add(stage, output)), reserved: add(stagingReservations, outputReservations))
      ])
    }
    return Self(volumes: [
      .init(label: "Staging", available: stagingFree, required: add(VerifiedExport.reserve, stage), reserved: stagingReservations),
      .init(label: "保存先", available: outputFree, required: add(VerifiedExport.reserve, output), reserved: outputReservations),
    ])
  }
}

struct SelectionSize: Sendable {
  let output: Int64
  let staging: Int64

  init(metadata: TorrentMetadata, selected: Set<Int>) throws {
    var output: Int64 = 0
    var found = 0
    var pieces = IndexSet()
    for file in metadata.files where selected.contains(file.id) && !file.padding {
      found += 1
      output += file.length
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
    self.staging = bytes
  }
}

enum ExportStage: String, Sendable {
  case snapshot = "検証用クローンを準備"
  case verifying = "piece検証"
  case writing = "保存先へ書き出し"
  case synchronizing = "ディスクへ同期"
  case readingBack = "SHA-256読み戻し"
  case publishing = "保存を確定"
}

struct ExportProgress: Sendable {
  let stage: ExportStage
  let fraction: Double
}

enum TransferEvent { case metadataReady, saved, failed }

struct DestinationUnavailable: LocalizedError {
  var errorDescription: String? { "元の保存先に接続できません。同じドライブの再接続を待つか、保存先を選び直してください。" }
}

struct DestinationVolume {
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
