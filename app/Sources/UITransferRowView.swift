import AppKit
import SwiftUI

struct TransferRowView: View, Equatable {
  // Actions in the list are bound to the same queue and job throughout a row's lifetime.
  nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
    lhs.isSelected == rhs.isSelected && lhs.isRunning == rhs.isRunning
      && lhs.job == rhs.job && lhs.metrics == rhs.metrics && lhs.speedSeries == rhs.speedSeries
  }

  let job: TransferJob
  let metrics: TransferMetrics?
  var speedSeries: SpeedSeries? = nil
  let isRunning: Bool
  let isSelected: Bool
  let onPrimaryAction: () -> Void
  let onConfigure: () -> Void
  let onReveal: () -> Void

  @Environment(\.uiFontScale) private var fontScale
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @State private var hoveringAction = false

  private var accentColor: Color { SuimyakuTheme.tint(for: job.phase) }
  private var detailColor: Color { isSelected ? .primary : SuimyakuTheme.supportingText }
  private var rateColor: Color { isSelected ? .primary : SuimyakuTheme.streamText }

  private var iconBoxSize: CGFloat {
    (34 * (1 + (fontScale - 1) * 0.4)).rounded()
  }

  private var actionCircleSize: CGFloat {
    (28 * (1 + (fontScale - 1) * 0.35)).rounded()
  }

  private var progressFraction: Double {
    switch job.phase {
    case .verifying:
      return UIFormat.exportFraction(job, metrics)
    case .checking:
      if job.stagingCleared == true { return metrics?.verification ?? 0 }
      return job.total > 0 ? Double(min(job.completed, job.total)) / Double(job.total) : 0
    default:
      guard job.total > 0 else { return 0 }
      return Double(min(job.completed, job.total)) / Double(job.total)
    }
  }

  private var isIndeterminate: Bool {
    job.phase == .metadata || job.phase == .cleanup
      || (job.phase == .checking && job.stagingCleared != true && job.completed == 0)
  }

  private var leftSummary: String {
    if job.waitingForVolume == true { return "元のドライブの再接続を待っています。" }
    switch job.phase {
    case .configure:
      return job.total > 0
        ? "総容量 \(UIFormat.bytes(job.total)) · ファイルと保存先を選んでください"
        : "ファイルと保存先を選んでください"
    case .metadata:
      return UIFormat.waitingReason(job, metrics) ?? "ピアからメタデータを取得しています…"
    case .complete:
      var parts = [UIFormat.bytes(job.total)]
      if let saved = UIFormat.selectionSummary(job) { parts.insert(saved, at: 0) }
      if let dest = job.destinationName { parts.append("保存先: \(dest)") }
      return parts.joined(separator: " · ")
    case .verifying:
      return metrics?.exportStage?.rawValue ?? "独立検証の準備中"
    case .cleanup:
      return "保存完了 · Stagingの受信データを削除しています…"
    case .checking:
      return job.stagingCleared == true
        ? "保存先ファイルのSHA-256を照合中…"
        : "\(UIFormat.bytes(job.completed)) / \(UIFormat.bytes(job.total)) 確認済"
    case .failed:
      if let msg = job.message, !msg.isEmpty { return msg }
      return UIFormat.byteProgress(job)
    case .seeding:
      if let message = job.message { return message }
      return "送信合計 \(UIFormat.bytes(job.uploaded))"
    case .downloading, .queued, .paused:
      if job.magnet != nil {
        if job.phase == .paused { return "メタデータ取得を一時停止中" }
        if let date = job.magnetRetryAt { return UIFormat.magnetRetrySummary(date) }
        return isRunning ? "メタデータ取得の準備中" : "メタデータ取得の順番待ち"
      }
      let base = "\(UIFormat.byteProgress(job)) (\(UIFormat.percent(progressFraction)))"
      if let wait = UIFormat.waitSummary(job, metrics) { return "\(base) · \(wait)" }
      if job.phase == .queued, let message = job.message { return "\(base) · \(message)" }
      if job.phase == .queued && job.readyToExport == true && !isRunning {
        return "\(base) · 再検証・保存の順番待ち"
      }
      if let eta = UIFormat.receptionEstimate(job, series: speedSeries, compact: true) {
        return "\(base) · 受信\(eta)"
      }
      if let dest = job.destinationName { return "\(base) · \(dest)" }
      return base
    }
  }

  private var showsRates: Bool {
    isRunning && [.downloading, .metadata, .seeding].contains(job.phase)
  }

  var body: some View {
    HStack(spacing: 12) {
      ZStack {
        RoundedRectangle(cornerRadius: 8, style: .continuous)
          .fill(accentColor.opacity(0.13))
          .frame(width: iconBoxSize, height: iconBoxSize)
        phaseIcon
      }

      VStack(alignment: .leading, spacing: 6) {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
          if !job.published && job.queuePriority != .normal {
            Image(systemName: job.queuePriority == .high ? "chevron.up.2" : "chevron.down.2")
              .foregroundStyle(job.queuePriority == .high ? rateColor : detailColor)
              .accessibilityLabel("開始の優先度 " + job.queuePriority.title)
              .help("開始の優先度 " + job.queuePriority.title)
          }
          Text(job.title)
            .uiFont(.body, weight: .semibold)
            .lineLimit(1)
            .truncationMode(.middle)
          Spacer(minLength: 8)
          PhaseBadge(job: job, metrics: metrics, isActive: isRunning)
        }

        if job.phase != .complete {
          SlimProgressBar(
            progress: progressFraction,
            color: accentColor,
            gradient: SuimyakuTheme.gradient(for: job.phase),
            indeterminate: isIndeterminate
          )
        }

        details.frame(minHeight: 14, alignment: .leading)
      }
      // Preserve the progress track and its extra stack spacing on completion.
      .padding(.vertical, job.phase == .complete ? (5 + 6) / 2.0 : 0)

      quickAction
        .frame(minWidth: actionCircleSize, alignment: .trailing)
    }
    .padding(.vertical, 8)
    .padding(.horizontal, 4)
    .contentShape(Rectangle())
    .listRowSeparator(.hidden)
  }

  @ViewBuilder
  private var details: some View {
    let summary = leftSummary
    let detail = Text(summary)
      .help(summary)
      .uiFont(.caption, monospacedDigit: true)
      .foregroundStyle(job.phase == .failed ? Color.primary : detailColor)
    if job.phase == .metadata, let m = metrics, let remaining = m.pendingLayers {
      HStack(spacing: 8) {
        Text("v2ピース層を取得中 · 残り\(remaining)件")
        Spacer(minLength: 0)
        Text("\(m.peers)ピア").fixedSize()
      }
      .help(summary)
      .uiFont(.caption, monospacedDigit: true)
      .foregroundStyle(detailColor)
    } else if let m = metrics, let wait = UIFormat.waitSummary(job, m) {
      HStack(spacing: 8) {
        ViewThatFits(in: .horizontal) {
          detail
          Text("\(UIFormat.byteProgress(job)) · \(wait)")
          VStack(alignment: .leading) {
            Text(UIFormat.byteProgress(job))
            Text(wait)
          }
        }
        .lineLimit(1)
        Spacer(minLength: 0)
        if m.up > 0 { TransferRate(direction: .up, bytes: m.up).fixedSize() }
        Text("\(m.peers)ピア").fixedSize()
      }
      .uiFont(.caption, monospacedDigit: true)
      .foregroundStyle(detailColor)
    } else if showsRates, let m = metrics {
      let rates = HStack(spacing: 8) {
        TransferRate(direction: .down, bytes: m.down)
          .foregroundStyle(m.down > 0 ? rateColor : detailColor)
        TransferRate(direction: .up, bytes: m.up)
          .foregroundStyle(m.up > 0 ? Color.primary : detailColor)
        MetricText(value: "\(m.peers)ピア", sample: "88ピア")
          .foregroundStyle(detailColor)
      }
      .uiFont(.caption, monospacedDigit: true)
      .lineLimit(1)
      HStack(spacing: 4) {
        if let speedSeries, speedSeries.samples.count >= 2, job.phase == .downloading {
          let percent = UIFormat.percent(progressFraction)
          let eta = UIFormat.receptionEstimate(job, series: speedSeries, compact: true)
          let compact = eta.map { percent + " · 受信" + $0 } ?? percent
          let sparkline = MiniSparkline(samples: speedSeries.samples).equatable()
          ViewThatFits(in: .horizontal) {
            HStack(spacing: 4) {
              Text(summary)
              Spacer(minLength: 0)
              sparkline
            }
            HStack(spacing: 4) {
              Text(compact)
              Spacer(minLength: 0)
              sparkline
            }
            Text(compact)
            Text(percent).minimumScaleFactor(0.7)
          }
          .lineLimit(1)
          .uiFont(.caption, monospacedDigit: true)
          .foregroundStyle(detailColor)
          .help(summary)
        } else {
          detail.lineLimit(1)
        }
        Spacer(minLength: 0)
        rates.fixedSize(horizontal: true, vertical: false).layoutPriority(1)
      }
    } else {
      HStack(spacing: 8) {
        detail.lineLimit(1)
        Spacer(minLength: 8)
        if job.phase == .complete, let msg = job.message, !msg.isEmpty {
          Text(msg)
            .uiFont(.caption)
            .foregroundStyle(detailColor)
            .lineLimit(1)
            .help(msg)
        }
      }
    }
  }

  @ViewBuilder
  private var phaseIcon: some View {
    let icon = Image(systemName: SuimyakuTheme.symbol(for: job.phase))
      .uiFont(size: 15, weight: .semibold)
      .foregroundStyle(accentColor)
    if job.phase == .complete {
      icon.symbolEffect(.bounce, value: job.phase == .complete && !reduceMotion)
    } else {
      icon
    }
  }

  @ViewBuilder
  private var quickAction: some View {
    if job.phase == .configure || (job.canRenameAfterConflict && !isRunning) {
      Button(job.canRenameAfterConflict ? "保存名を変更…" : "選択…") { onConfigure() }
        .buttonStyle(.borderedProminent)
        .controlSize(.small)
        .tint(SuimyakuTheme.stream)
        .uiFont(.caption, weight: .medium)
    } else if job.phase == .complete && job.bookmark != nil {
      Button {
        onReveal()
      } label: {
        Label("Finder", systemImage: "folder")
          .uiFont(.caption, weight: .medium)
      }
      .buttonStyle(.bordered)
      .controlSize(.small)
      .help("Finderで表示 (⇧⌘R)")
    } else if job.phase == .verifying || job.phase == .cleanup {
      HStack(spacing: 5) {
        ProgressView()
          .controlSize(.small)
        Text(job.phase == .verifying ? "保存中" : "整理中")
          .uiFont(.caption2, weight: .medium)
          .foregroundStyle(detailColor)
      }
    } else if job.canPause || (job.canStart && !isRunning) {
      let isOn = job.canPause
      Button {
        onPrimaryAction()
      } label: {
        ZStack {
          Circle()
            .fill(
              isOn
                ? SuimyakuTheme.stream.opacity(hoveringAction ? 0.24 : 0.14)
                : Color.primary.opacity(hoveringAction ? 0.14 : 0.08)
            )
            .overlay(
              Circle()
                .strokeBorder(
                  isOn ? SuimyakuTheme.stream.opacity(0.35) : Color.primary.opacity(0.12),
                  lineWidth: 1
                )
            )
          Image(systemName: isOn ? "pause.fill" : "play.fill")
            .uiFont(size: 11, weight: .semibold)
            .foregroundStyle(isOn ? rateColor : Color.primary)
            .offset(x: isOn ? 0 : 0.5)
        }
        .frame(width: actionCircleSize, height: actionCircleSize)
        .contentShape(Circle())
      }
      .buttonStyle(.plain)
      .onHover { hoveringAction = $0 }
      .accessibilityLabel(isOn ? "一時停止" : "開始・再開")
      .help(isOn ? "一時停止 (Space)" : "開始・再開 (Space)")
    } else {
      Color.clear.frame(width: 24, height: 24)
    }
  }
}
