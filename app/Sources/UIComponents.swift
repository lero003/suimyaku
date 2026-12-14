import AppKit
import Observation
import SwiftUI

enum AppAppearance: String, CaseIterable {
  case system, light, dark

  static let storageKey = "suimyaku.appearance"

  static func saved(in defaults: UserDefaults = .standard) -> Self {
    defaults.string(forKey: storageKey).flatMap(Self.init(rawValue:)) ?? .system
  }

  var title: String {
    switch self {
    case .system: "システムに合わせる"
    case .light: "ライト"
    case .dark: "ダーク"
    }
  }

  // Keep SwiftUI windows, sheets and AppKit panels on the same appearance.
  @MainActor func apply() {
    NSApp.appearance = switch self {
    case .system: nil
    case .light: NSAppearance(named: .aqua)
    case .dark: NSAppearance(named: .darkAqua)
    }
  }
}

enum SuimyakuTheme {
  static let supportingText = Color.primary.opacity(0.74)
  // Small text needs a deeper blue than the progress gradient in light mode.
  static let streamText = Color(
    nsColor: NSColor(name: nil) { appearance in
      appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        ? NSColor(srgbRed: 0.46, green: 0.89, blue: 1.0, alpha: 1)
        : NSColor(srgbRed: 0.01, green: 0.40, blue: 0.55, alpha: 1)
    }
  )
  static let onStream = Color(nsColor: .textBackgroundColor)
  static let stream = Color(
    nsColor: NSColor(name: nil) { appearance in
      appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        ? NSColor(srgbRed: 0.22, green: 0.77, blue: 0.94, alpha: 1)
        : NSColor(srgbRed: 0.05, green: 0.54, blue: 0.74, alpha: 1)
    }
  )
  static let streamHighlight = Color(
    nsColor: NSColor(name: nil) { appearance in
      appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        ? NSColor(srgbRed: 0.46, green: 0.89, blue: 1.0, alpha: 1)
        : NSColor(srgbRed: 0.14, green: 0.71, blue: 0.87, alpha: 1)
    }
  )
  static let verify = Color.blue
  static let verifyHighlight = Color(
    nsColor: NSColor(name: nil) { appearance in
      appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        ? NSColor(srgbRed: 0.45, green: 0.68, blue: 1.0, alpha: 1)
        : NSColor(srgbRed: 0.28, green: 0.56, blue: 0.98, alpha: 1)
    }
  )
  static let complete = Color.green
  static let attention = Color.orange
  static let failure = Color.red

  static func gradient(for phase: JobPhase) -> LinearGradient {
    switch phase {
    case .downloading, .metadata, .seeding:
      return LinearGradient(colors: [stream, streamHighlight], startPoint: .leading, endPoint: .trailing)
    case .verifying, .checking, .cleanup:
      return LinearGradient(colors: [verify, verifyHighlight], startPoint: .leading, endPoint: .trailing)
    default:
      let base = tint(for: phase)
      return LinearGradient(colors: [base, base], startPoint: .leading, endPoint: .trailing)
    }
  }

  static func tint(for phase: JobPhase) -> Color {
    switch phase {
    case .downloading, .metadata, .seeding: return stream
    case .verifying, .checking, .cleanup: return verify
    case .complete: return complete
    case .configure: return attention
    case .failed: return failure
    case .queued, .paused: return .secondary
    }
  }

  static func symbol(for phase: JobPhase) -> String {
    switch phase {
    case .configure: return "checklist"
    case .queued: return "clock"
    case .downloading: return "arrow.down.circle.fill"
    case .metadata: return "doc.text.magnifyingglass"
    case .verifying: return "checkmark.shield.fill"
    case .cleanup: return "sparkles"
    case .checking: return "shield.lefthalf.filled"
    case .seeding: return "arrow.up.circle.fill"
    case .paused: return "pause.circle.fill"
    case .complete: return "checkmark.circle.fill"
    case .failed: return "exclamationmark.triangle.fill"
    }
  }

  static func badgeLabel(for job: TransferJob, metrics: TransferMetrics?, isActive: Bool) -> String {
    switch job.phase {
    case .configure: return "選択待ち"
    case .queued where job.magnetRetryAt != nil: return "再検索待ち"
    case .queued: return isActive ? "事前確認" : "転送枠待ち"
    case .metadata: return "メタデータ取得"
    case .downloading:
      guard let metrics, metrics.waitingSeconds != nil else { return "受信中" }
      return metrics.peers > 0 ? "データ待ち" : "ピア待ち"
    case .verifying:
      let pct = Int(UIFormat.exportFraction(job, metrics) * 100)
      return pct > 0 && pct < 100 ? "検証・保存 \(pct)%" : "検証・保存中"
    case .cleanup: return "原本整理中"
    case .checking:
      if job.stagingCleared == true {
        let pct = Int(((metrics?.verification ?? 0) * 100).rounded())
        return pct > 0 && pct < 100 ? "再ハッシュ \(pct)%" : "保存先を再ハッシュ"
      }
      return "再ハッシュ中"
    case .seeding: return "シード中"
    case .paused: return job.waitingForVolume == true ? "ドライブ待ち" : "一時停止"
    case .complete: return "保存完了"
    case .failed: return job.failureStage.map { "\($0.title)で停止" } ?? "停止"
    }
  }
}

/// The sample follows the surrounding font and fixes the column width, even
/// when the actual value changes units. Only the real value is accessible.
struct MetricText: View {
  let value: String
  var sample = "888.8 MB/s"

  var body: some View {
    Text(verbatim: sample)
      .fixedSize(horizontal: true, vertical: false)
      .hidden()
      .overlay(alignment: .leading) {
        Text(verbatim: value)
          .minimumScaleFactor(0.75)
      }
      .lineLimit(1)
      .monospacedDigit()
      .accessibilityElement(children: .ignore)
      .accessibilityLabel(Text(verbatim: value))
  }
}

struct TransferRate: View {
  enum Direction { case down, up }
  let direction: Direction
  let bytes: Int64

  var body: some View {
    let value = UIFormat.rate(bytes)
    HStack(spacing: 4) {
      Image(systemName: direction == .down ? "arrow.down" : "arrow.up")
      MetricText(value: value)
    }
    .accessibilityElement(children: .ignore)
    .accessibilityLabel(direction == .down ? "下り" : "上り")
    .accessibilityValue(value)
  }
}

enum UIFormat {
  static func magnetRetrySummary(_ date: Date) -> String {
    "メタデータを\(date.formatted(date: .omitted, time: .shortened))以降に再検索"
  }

  static func exportFraction(_ job: TransferJob, _ metrics: TransferMetrics?) -> Double {
    min(metrics?.verification ?? 0, job.published ? 1 : 0.999)
  }

  static func waitingReason(_ job: TransferJob, _ metrics: TransferMetrics?) -> String? {
    guard [.downloading, .metadata].contains(job.phase), let metrics, metrics.down == 0 else { return nil }
    if job.phase == .metadata, let count = metrics.pendingLayers {
      return "v2のピース層を取得中（残り\(count)件）。同じ配布の完全なTorrentファイルでも補えます。"
    }
    if job.phase == .metadata, metrics.peers > 0 {
      return "ピアからのメタデータを待っています。届かない場合は、同じ配布のTorrentファイルを開いてください。"
    }
    if job.phase == .downloading && metrics.waitingSeconds == nil { return nil }
    if metrics.peers > 0 { return "ピアに接続済みです。データの到着を待っています。" }
    switch metrics.trackerState {
    case "waiting": return "トラッカーに問い合わせています。応答をお待ちください。"
    case "retrying": return "トラッカーに再接続しています。自動で再試行します。"
    default: return "接続中のピアはありません。ピアが見つかるまで待機します。"
    }
  }

  static func waitSummary(_ job: TransferJob, _ metrics: TransferMetrics?, now: Date = Date()) -> String? {
    guard job.phase == .downloading, let seconds = metrics?.waitingSeconds else { return nil }
    func duration(_ value: Int64) -> String {
      if value < 60 { return "\(value)秒" }
      if value < 3600 { return "\(value / 60)分" }
      if value < 86400 { return "\(value / 3600)時間\(value % 3600 / 60)分" }
      return "\(value / 86400)日\(value % 86400 / 3600)時間"
    }
    if let last = job.lastReceivedAt, let elapsed = Int64(exactly: now.timeIntervalSince(last).rounded(.down)),
      elapsed >= seconds {
      return "最終受信 \(duration(elapsed))前"
    }
    return "待機 \(duration(seconds))"
  }

  static func byteProgress(_ job: TransferJob) -> String {
    if job.magnet != nil { return "メタデータ取得後に確定" }
    return "\(bytes(job.completed)) / \(bytes(job.total))"
  }

  static func selectionSummary(_ job: TransferJob) -> String? {
    guard job.partialSelection, let count = job.selectableCount else { return nil }
    return "全\(count)件中\(job.selected.count)件を" + (job.published ? "保存済み" : "選択")
  }

  static func bytes(_ value: Int64) -> String {
    value == 0 ? "0 B" : ByteCountFormatter.string(fromByteCount: value, countStyle: .file)
  }

  static func rate(_ bytesPerSecond: Int64) -> String {
    bytesPerSecond < 1000 ? "\(max(0, bytesPerSecond)) B/s" : bytes(bytesPerSecond) + "/s"
  }

  static let bandwidthUnits = "一覧の速度は10進表記です。上限の5 MiB/s（5,120 KiB/s）は、一覧では約5.2 MB/sです。"

  static func bandwidth(_ bps: Int) -> String {
    guard bps > 0 else { return "無制限" }
    if bps.isMultiple(of: 1 << 20) { return "\(bps >> 20) MiB/s" }
    if bps.isMultiple(of: 1024) { return "\(bps / 1024) KiB/s" }
    if bps >= 1 << 20 { return String(format: "%.1f MiB/s", Double(bps) / 1_048_576) }
    if bps >= 1024 { return String(format: "%.1f KiB/s", Double(bps) / 1024) }
    return "\(bps) B/s"
  }

  static func percent(_ fraction: Double) -> String {
    let clamped = min(max(fraction, 0), 1)
    return String(format: "%.1f%%", clamped * 100)
  }

  static func receptionEstimate(_ job: TransferJob, series: SpeedSeries?, compact: Bool = false) -> String? {
    guard job.phase == .downloading, let series, let sample = series.samples.last,
      let end = series.receptionEnd(remaining: job.total - job.completed) else { return nil }
    let seconds = Int(end.timeIntervalSince(sample.time).rounded(.up))
    if seconds < 60 { return "あと\(max(1, seconds))秒" }
    let minutes = Int((Double(seconds) / 60).rounded())
    let hours = minutes / 60
    let duration = hours == 0 ? "\(minutes)分"
      : "\(hours)時間" + (minutes % 60 == 0 ? "" : "\(minutes % 60)分")
    if compact { return "あと約\(duration)" }
    let today = Calendar.current.isDate(sample.time, inSameDayAs: end)
    let clock = end.formatted(date: today ? .omitted : .numeric, time: .shortened)
    return "あと約\(duration)（\(clock)頃）"
  }

  static func fileSymbol(for path: String) -> String {
    let ext = URL(fileURLWithPath: path).pathExtension.lowercased()
    switch ext {
    case "iso", "img", "dmg", "pkg": return "opticaldiscdrive"
    case "zip", "tar", "gz", "xz", "bz2", "zst", "7z", "rar": return "doc.zipper"
    case "mp4", "mkv", "mov", "avi", "webm": return "film"
    case "mp3", "flac", "wav", "aac", "m4a", "ogg": return "music.note"
    case "png", "jpg", "jpeg", "webp", "gif", "svg", "heic": return "photo"
    case "pdf", "txt", "md", "rtf", "epub": return "doc.text"
    case "sha256", "sha512", "asc", "sig", "gpg": return "checkmark.seal"
    default: return "doc"
    }
  }
}

enum TransferFilter: String, CaseIterable, Identifiable {
  case all = "すべて"
  case active = "進行中"
  case paused = "一時停止"
  case attention = "要確認"
  case complete = "完了"

  var id: Self { self }

  func matches(_ job: TransferJob) -> Bool {
    switch self {
    case .all: return true
    case .active:
      return [.queued, .metadata, .downloading, .verifying, .cleanup, .checking, .seeding]
        .contains(job.phase)
    case .paused:
      return job.phase == .paused && job.waitingForVolume != true
    case .attention:
      return [.configure, .failed].contains(job.phase) || (job.phase == .paused && job.waitingForVolume == true)
    case .complete:
      return job.phase == .complete
    }
  }
}

enum InspectorTab: String, CaseIterable, Identifiable {
  case overview = "概要"
  case files = "ファイル"
  case network = "通信"
  case diagnostics = "診断"

  var id: Self { self }

  var symbol: String {
    switch self {
    case .overview: return "info.circle"
    case .files: return "doc.on.doc"
    case .network: return "network"
    case .diagnostics: return "stethoscope"
    }
  }
}

enum UIFontScale {
  static let storageKey = "suimyaku.fontScale"
  static let min: Double = 1.0
  static let max: Double = 1.5
  static let step: Double = 0.1

  static func clamp(_ value: Double) -> Double {
    let clamped = Swift.min(Swift.max(value, min), max)
    return (clamped * 10).rounded() / 10
  }
}

enum UITextStyle {
  case title2, title3, headline, body, callout, caption, caption2, mono, monoSmall

  var baseSize: CGFloat {
    switch self {
    case .title2: return 17
    case .title3: return 15
    case .headline: return 13.5
    case .body: return 13
    case .callout: return 12
    case .caption: return 11
    case .caption2: return 10
    case .mono: return 11.5
    case .monoSmall: return 10.5
    }
  }

  var defaultWeight: Font.Weight {
    switch self {
    case .title2, .title3, .headline: return .semibold
    default: return .regular
    }
  }

  var design: Font.Design {
    switch self {
    case .mono, .monoSmall: return .monospaced
    default: return .default
    }
  }
}

private struct UIFontScaleKey: EnvironmentKey {
  static let defaultValue: CGFloat = 1.0
}

extension EnvironmentValues {
  var uiFontScale: CGFloat {
    get { self[UIFontScaleKey.self] }
    set { self[UIFontScaleKey.self] = CGFloat(UIFontScale.clamp(Double(newValue))) }
  }
}

private struct ScaledFontModifier: ViewModifier {
  @Environment(\.uiFontScale) private var scale
  let base: CGFloat
  let weight: Font.Weight
  let design: Font.Design
  let monospacedDigit: Bool

  func body(content: Content) -> some View {
    let font = Font.system(
      size: (base * scale * 2).rounded() / 2,
      weight: weight,
      design: design
    )
    if monospacedDigit {
      content.font(font.monospacedDigit())
    } else {
      content.font(font)
    }
  }
}

extension View {
  func uiFont(
    _ style: UITextStyle,
    weight: Font.Weight? = nil,
    design: Font.Design? = nil,
    monospacedDigit: Bool = false
  ) -> some View {
    modifier(
      ScaledFontModifier(
        base: style.baseSize,
        weight: weight ?? style.defaultWeight,
        design: design ?? style.design,
        monospacedDigit: monospacedDigit
      )
    )
  }

  func uiFont(
    size: CGFloat,
    weight: Font.Weight = .regular,
    design: Font.Design = .default,
    monospacedDigit: Bool = false
  ) -> some View {
    modifier(
      ScaledFontModifier(
        base: size,
        weight: weight,
        design: design,
        monospacedDigit: monospacedDigit
      )
    )
  }
}

@Observable @MainActor
final class AppCommandsState {
  let dockBadge = DockCompletionBadge()
  #if SUIMYAKU_SELECTION_STRESS
    @ObservationIgnored var removalCandidates: Set<UUID>?
  #endif
  var filter: TransferFilter = .all
  var searchText = ""
  var selectedJobIDs = Set<UUID>()
  var selectedJobID: UUID? {
    get { selectedJobIDs.count == 1 ? selectedJobIDs.first : nil }
    set { selectedJobIDs = newValue.map { [$0] } ?? [] }
  }
  var notificationJobID: UUID?
  private static let inspectorKey = "suimyaku.showInspector"
  var showInspector = UserDefaults.standard.bool(forKey: AppCommandsState.inspectorKey) {
    didSet { UserDefaults.standard.set(showInspector, forKey: Self.inspectorKey) }
  }
  var inspectorTab: InspectorTab = .overview
  var showTorrentPicker = false
  private(set) var torrentPickerTarget: UUID?
  var showHistory = false
  var showMagnetSheet = false
  var magnetInput = ""
  var publicMagnet = false
  var requestFocusSearchCount = 0
  var requestDeleteCount = 0
  var requestConfigureSelectedCount = 0
  var requestBandwidthSelectedCount = 0
  @ObservationIgnored var openMainWindow: (() -> Void)?

  func openTorrentPicker(forMagnet target: UUID? = nil) {
    guard !showTorrentPicker else { return }
    torrentPickerTarget = target
    showTorrentPicker = true
  }

  func openMagnetSheet(prefill: String? = nil, publicDiscovery: Bool = false) {
    magnetInput = prefill ?? ""
    publicMagnet = publicDiscovery
    showMagnetSheet = true
  }

  func toggleInspector() {
    showInspector.toggle()
  }

  func openInspector(tab: InspectorTab) {
    inspectorTab = tab
    showInspector = true
  }

  func focusSearch() {
    requestFocusSearchCount += 1
  }

  func visibleJobs(in jobs: [TransferJob]) -> [TransferJob] {
    let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
    if filter == .all && q.isEmpty { return jobs }
    return jobs.filter { job in
      guard filter.matches(job) else { return false }
      return q.isEmpty || job.title.localizedCaseInsensitiveContains(q)
        || job.hash.localizedCaseInsensitiveContains(q)
        || job.hybridV2Hash?.localizedCaseInsensitiveContains(q) == true
        || (job.destinationName?.localizedCaseInsensitiveContains(q) ?? false)
    }
  }

  var startTitle: String { selectedJobIDs.count > 1 ? "選択した転送を再開" : "開始・再開" }
  var pauseTitle: String { selectedJobIDs.count > 1 ? "選択した転送を一時停止" : "一時停止" }

  func canStartSelection(in queue: TransferQueue) -> Bool {
    if let id = selectedJobID { return queue.job(id)?.canStart == true && !queue.isRunning(id) }
    return selectedJobIDs.count > 1 && queue.jobs.contains { selectedJobIDs.contains($0.id) && $0.canResume }
  }

  func canPauseSelection(in queue: TransferQueue) -> Bool {
    !selectedJobIDs.isEmpty && queue.jobs.contains { selectedJobIDs.contains($0.id) && $0.canPause }
  }

  enum RunAction { case start, pause, toggle }

  func runSelection(_ action: RunAction, in queue: TransferQueue) {
    // The menu can fire before SwiftUI has pruned a newly hidden selection.
    let ids = selectedJobIDs
    guard !ids.isEmpty, ids.isSubset(of: visibleJobs(in: queue.jobs).map(\.id)) else { return }
    if action == .pause || (action == .toggle && canPauseSelection(in: queue)) {
      queue.pause(ids)
    } else if let job = queue.job(selectedJobID) {
      guard job.canStart, !queue.isRunning(job.id) else { return }
      if job.phase == .configure || (action == .toggle && job.canRenameAfterConflict) {
        requestConfigureSelected()
      } else {
        queue.start(job.id)
      }
    } else {
      queue.resume(ids)
    }
  }

  func requestDeleteSelected() {
    guard !selectedJobIDs.isEmpty else { return }
    requestDeleteCount += 1
  }

  func requestConfigureSelected() {
    guard selectedJobID != nil else { return }
    requestConfigureSelectedCount += 1
  }

  func requestBandwidthSelected() {
    guard selectedJobID != nil else { return }
    requestBandwidthSelectedCount += 1
  }

  static let suggestClipboardKey = "suimyaku.suggestClipboardMagnet"

  func clipboardMagnet() -> String? {
    guard let text = NSPasteboard.general.string(forType: .string), text.utf8.count <= 16 * 1024
    else { return nil }
    let raw = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard raw.prefix(8).lowercased() == "magnet:?"
    else { return nil }
    return raw
  }
}

struct PhaseBadge: View {
  let job: TransferJob
  let metrics: TransferMetrics?
  var isActive: Bool = false

  var body: some View {
    let color = SuimyakuTheme.tint(for: job.phase)
    let label = SuimyakuTheme.badgeLabel(for: job, metrics: metrics, isActive: isActive)
    Text(label)
      .uiFont(.caption2, weight: .medium, monospacedDigit: true)
      .foregroundStyle(.primary)
      .padding(.horizontal, 7)
      .padding(.vertical, 2.5)
      .background(color.opacity(0.12), in: Capsule())
  }
}

struct SlimProgressBar: View {
  let progress: Double
  let color: Color
  var gradient: LinearGradient? = nil
  var indeterminate: Bool = false

  var body: some View {
    if indeterminate {
      ProgressView()
        .progressViewStyle(.linear)
        .tint(color)
        .scaleEffect(x: 1, y: 0.7, anchor: .center)
        .frame(height: 5)
    } else {
      GeometryReader { proxy in
        let clamped = min(max(progress, 0), 1)
        let fill = gradient ?? LinearGradient(colors: [color, color], startPoint: .leading, endPoint: .trailing)
        ZStack(alignment: .leading) {
          Capsule()
            .fill(Color.primary.opacity(0.09))
          Capsule()
            .fill(fill)
            .frame(width: clamped > 0 ? max(5, proxy.size.width * clamped) : 0)
            .shadow(
              color: clamped > 0 && clamped < 1 ? color.opacity(0.28) : .clear,
              radius: 3, x: 0, y: 0
            )
        }
      }
      .frame(height: 5)
    }
  }
}

struct InfoHashText: View {
  let hash: String
  var style: UITextStyle = .mono
  @Environment(\.uiFontScale) private var fontScale

  var body: some View {
    // Constrain the column width, leaving the selectable string intact.
    let font = NSFont.monospacedSystemFont(ofSize: (style.baseSize * fontScale * 2).rounded() / 2, weight: .regular)
    let advance = ("0" as NSString).size(withAttributes: [.font: font]).width
    return ViewThatFits(in: .horizontal) {
      Text(verbatim: hash).fixedSize()
      if hash.utf8.count == 64 {
        Text(verbatim: hash).frame(width: ceil(32 * advance))
      }
      Text(verbatim: hash).frame(width: ceil((hash.utf8.count == 64 ? 16 : 20) * advance))
    }
    .font(Font(font))
    .fixedSize(horizontal: false, vertical: true)
    .textSelection(.enabled)
    .frame(maxWidth: .infinity, alignment: .leading)
  }
}

struct CopyFeedbackButton: View {
  let title: String
  let value: String
  var compact: Bool = false
  @State private var copied = false

  var body: some View {
    Button {
      NSPasteboard.general.clearContents()
      NSPasteboard.general.setString(value, forType: .string)
      copied = true
      Task {
        try? await Task.sleep(for: .seconds(1.4))
        copied = false
      }
    } label: {
      Label(
        copied ? "コピー済" : title,
        systemImage: copied ? "checkmark" : "doc.on.doc"
      )
      .uiFont(compact ? .caption : .callout)
      .foregroundStyle(copied ? Color.green : Color.accentColor)
    }
    .buttonStyle(.borderless)
  }
}

struct SecurityPipelineView: View {
  let job: TransferJob
  let exportStage: ExportStage?
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  private struct Stage: Identifiable {
    let id: Int
    let title: String
    let symbol: String
  }

  private let stages: [Stage] = [
    Stage(id: 0, title: "Staging受信", symbol: "tray.and.arrow.down"),
    Stage(id: 1, title: "独立検証", symbol: "checkmark.shield"),
    Stage(id: 2, title: "検疫保存", symbol: "externaldrive.badge.checkmark"),
    Stage(id: 3, title: "原本整理", symbol: "sparkles"),
  ]

  private var activeIndex: Int? {
    if job.phase == .failed {
      switch job.failureStage {
      case .receiving: return 0
      case .verifying: return 1
      case .checkingName, .publishingName, .saving: return 2
      case .cleanup: return 3
      case .preflight, .metadata, .rehash, nil: return nil
      }
    }
    if job.stagingCleared == true { return 4 }
    switch job.phase {
    case .complete: return 4
    case .cleanup: return 3
    case .verifying:
      switch exportStage {
      case .cloning, .writing, .synchronizing, .readingBack, .publishing: return 2
      case .snapshot, .verifying, nil: return 1
      }
    case .seeding: return 2
    case .metadata, .configure, .failed: return nil
    case .downloading, .queued, .paused, .checking:
      if job.published { return 2 }
      if job.readyToExport == true { return 1 }
      return job.magnet == nil ? 0 : nil
    }
  }

  private var isLive: Bool {
    [.downloading, .verifying, .cleanup, .checking, .seeding].contains(job.phase)
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 8) {
      HStack(alignment: .top, spacing: 0) {
        ForEach(stages) { stage in
          // The destination can fail its preflight before any independent verification.
          let unconfirmed = stage.id == 1 && (job.failureStage == .checkingName || job.failureStage == .saving)
          let done = !unconfirmed && (activeIndex.map { stage.id < $0 } ?? false)
          let current = stage.id == activeIndex && job.phase != .queued && job.phase != .paused
          let failedHere = current && job.phase == .failed
          let color: Color =
            failedHere
            ? .red
            : (done ? .green : (current ? SuimyakuTheme.stream : .secondary.opacity(0.45)))

          VStack(spacing: 4) {
            ZStack {
              if current && !failedHere && isLive {
                Circle()
                  .stroke(color.opacity(0.45), lineWidth: 1.5)
                  .frame(width: 24, height: 24)
              }
              Circle()
                .fill(color.opacity(done || current ? 0.16 : 0.08))
                .frame(width: 24, height: 24)
              Image(
                systemName: done
                  ? "checkmark" : (failedHere ? "exclamationmark" : stage.symbol)
              )
              .font(.system(size: 10, weight: .semibold))
              .foregroundStyle(color)
            }
            Text(stage.title)
              .uiFont(size: 9.5, weight: current ? .semibold : .regular)
              .foregroundStyle(done || current ? .primary : .secondary)
              .multilineTextAlignment(.center)
              .fixedSize(horizontal: false, vertical: true)
          }
          .frame(maxWidth: .infinity)

          if stage.id < stages.count - 1 {
            let nextCurrent = (stage.id + 1) == activeIndex && isLive
            Capsule()
              .fill(
                done
                  ? AnyShapeStyle(
                    nextCurrent
                      ? LinearGradient(colors: [.green.opacity(0.65), SuimyakuTheme.stream.opacity(0.85)], startPoint: .leading, endPoint: .trailing)
                      : LinearGradient(colors: [.green.opacity(0.6), .green.opacity(0.6)], startPoint: .leading, endPoint: .trailing)
                  )
                  : AnyShapeStyle(Color.secondary.opacity(0.2))
              )
              .frame(height: 2)
              .frame(maxWidth: 18)
              .padding(.top, 11)
          }
        }
      }
      if job.phase == .failed, job.failureStage == nil {
        Text("停止した工程は不明です。").uiFont(.caption).foregroundStyle(.secondary)
      }
    }
    .padding(.vertical, 4)
    .animation(reduceMotion ? nil : .easeInOut(duration: 0.25), value: activeIndex)
  }
}

@MainActor private var cachedAppIcon: NSImage?
@MainActor private var cachedAppIconLoaded = false

@MainActor func appIconImage() -> NSImage? {
  if !cachedAppIconLoaded {
    cachedAppIconLoaded = true
    if let url = Bundle.main.url(forResource: "Suimyaku", withExtension: "icns"),
      let img = NSImage(contentsOf: url)
    {
      cachedAppIcon = img
    }
  }
  return cachedAppIcon ?? NSApp.applicationIconImage
}
