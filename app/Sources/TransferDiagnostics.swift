import Foundation

// A checkpoint describes the last operation, never the torrent, URL, or path.
// Old queue journals have no active list and retain their original recovery rules.
struct ActiveTransfer: Codable, Sendable, Equatable {
  let id: UUID
  let stage: String?
  let percent: Int?

  init(id: UUID, metrics: TransferMetrics?) {
    self.id = id
    stage = metrics?.exportStage?.rawValue
    if stage != nil, let fraction = metrics?.verification, fraction.isFinite {
      percent = Int(min(1, max(0, fraction)) * 100)
    } else { percent = nil }
  }

  var context: String {
    guard let stage, let valid = ExportStage(rawValue: stage) else { return "" }
    let progress = percent.flatMap { (0...100).contains($0) ? " \($0)%" : nil } ?? ""
    return " · " + valid.rawValue + progress
  }
}

// Persist only a stable classification. A legacy failure without one stays unknown.
enum FailureStage: String, Codable, Sendable {
  case preflight, metadata, receiving, verifying, saving, cleanup, rehash, checkingName, publishingName

  var title: String {
    switch self {
    case .preflight: "事前確認"
    case .metadata: "メタデータ取得"
    case .receiving: "受信"
    case .verifying: "独立検証"
    case .saving: "保存"
    case .cleanup: "原本整理"
    case .rehash: "再ハッシュ"
    case .checkingName: "保存名の確認"
    case .publishingName: "保存確定"
    }
  }

  init?(phase: JobPhase, active: ActiveTransfer, cause: Error?) {
    switch phase {
    case .queued where cause != nil: self = .preflight
    case .metadata: self = .metadata
    case .downloading: self = .receiving
    case .checking: self = .rehash
    case .cleanup: self = .cleanup
    case .verifying:
      // A destination preflight or a final space check can fail while the last
      // displayed progress still describes a snapshot or piece verification.
      if let cause, VerifiedExport.requiresStagingRecheck(cause) { self = .verifying; return }
      if let operation = cause as? OperationFailure, operation.step.hasPrefix("export.") {
        if operation.domain == "errno" && operation.code == EEXIST {
          if operation.step == "export.check-name" { self = .checkingName; return }
          if operation.step == "export.publish" { self = .publishingName; return }
        }
        self = .saving
        return
      }
      if cause is TransferError { self = .saving; return }
      switch active.stage.flatMap(ExportStage.init(rawValue:)) {
      case .snapshot, .verifying: self = .verifying
      case .cloning, .writing, .synchronizing, .readingBack, .publishing: self = .saving
      case nil: return nil
      }
    default: return nil
    }
  }
}

extension TransferJob {
  var diagnosticText: String { (diagnostics ?? []).joined(separator: "\n") }

  var canRenameAfterConflict: Bool {
    phase == .failed && !published && readyToExport == true && stagingCleared != true
      && (failureStage == .checkingName || failureStage == .publishingName)
  }

  mutating func recordFailure(_ detail: String, active: ActiveTransfer, cause: Error? = nil) {
    failureStage = FailureStage(phase: phase, active: active, cause: cause)
    let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev"
    let os = ProcessInfo.processInfo.operatingSystemVersion
    let record = "\(Date().ISO8601Format()) v\(version) macOS \(os.majorVersion).\(os.minorVersion) · "
      + (failureStage?.title ?? phase.rawValue) + active.context + " · " + detail
    diagnostics = Array(((diagnostics ?? []) + [record]).suffix(16))
    phase = .failed
    message = canRenameAfterConflict
      ? "同名の項目があり保存できません。受信データは保持しています。"
      : detail
  }

  mutating func interruptIfActive(_ snapshot: ActiveTransfer?) -> Bool {
    guard let snapshot, snapshot.id == id,
      [.queued, .checking, .metadata, .downloading, .verifying, .cleanup].contains(phase)
    else { return false }
    let action = stagingCleared == true ? "再ハッシュしてください。" : "診断を確認してから再開してください。"
    recordFailure("前回の処理が正常に終了しませんでした（session.interrupted）。" + action, active: snapshot)
    offlineCheck = nil
    waitingForVolume = nil
    return true
  }
}
