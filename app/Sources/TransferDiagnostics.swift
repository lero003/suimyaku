import Foundation

// A checkpoint describes the last operation, never the torrent, URL, or path.
// Old queue journals have no active list and retain their original recovery rules.
struct ActiveTransfer: Codable, Sendable {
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

extension TransferJob {
  var diagnosticText: String { (diagnostics ?? []).joined(separator: "\n") }

  mutating func recordFailure(_ detail: String, active: ActiveTransfer) {
    let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev"
    let os = ProcessInfo.processInfo.operatingSystemVersion
    let record = "\(Date().ISO8601Format()) v\(version) macOS \(os.majorVersion).\(os.minorVersion) · "
      + phase.rawValue + active.context + " · " + detail
    diagnostics = Array(((diagnostics ?? []) + [record]).suffix(16))
    message = detail
    phase = .failed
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
