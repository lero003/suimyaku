import AppKit
import SwiftUI

struct TransferRowView: View {
  let job: TransferJob
  let metrics: TransferMetrics?
  let isRunning: Bool
  let isSelected: Bool
  let onPrimaryAction: () -> Void
  let onConfigure: () -> Void
  let onReveal: () -> Void

  @Environment(\.uiFontScale) private var fontScale

  private var accentColor: Color { SuimyakuTheme.tint(for: job.phase) }

  private var iconBoxSize: CGFloat {
    (34 * (1 + (fontScale - 1) * 0.4)).rounded()
  }

  private var progressFraction: Double {
    switch job.phase {
    case .complete:
      return 1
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
    if let reason = UIFormat.waitingReason(job, metrics) { return reason }
    switch job.phase {
    case .configure:
      return job.total > 0
        ? "総容量 \(UIFormat.bytes(job.total)) · ファイルと保存先を選んでください"
        : "ファイルと保存先を選んでください"
    case .metadata:
      return "ピアまたはトラッカーからメタデータを取得しています…"
    case .complete:
      var parts = [UIFormat.bytes(job.total)]
      if let dest = job.destinationName { parts.append("保存先: \(dest)") }
      if job.stagingCleared == true { parts.append("Staging整理済") }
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
      return "\(UIFormat.bytes(job.completed)) / \(UIFormat.bytes(job.total))"
    case .downloading, .queued, .paused, .seeding:
      let base =
        "\(UIFormat.bytes(job.completed)) / \(UIFormat.bytes(job.total)) (\(UIFormat.percent(progressFraction)))"
      if job.phase == .downloading, let down = metrics?.down,
        let eta = UIFormat.eta(remaining: max(0, job.total - job.completed), downRate: down)
      {
        return "\(base) · \(eta)"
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
        Image(systemName: SuimyakuTheme.symbol(for: job.phase))
          .uiFont(size: 15, weight: .semibold)
          .foregroundStyle(accentColor)
      }

      VStack(alignment: .leading, spacing: 6) {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
          Text(job.title)
            .uiFont(.body, weight: .semibold)
            .lineLimit(1)
            .truncationMode(.middle)
          Spacer(minLength: 8)
          PhaseBadge(job: job, metrics: metrics)
        }

        SlimProgressBar(
          progress: progressFraction,
          color: accentColor,
          indeterminate: isIndeterminate
        )

        HStack(spacing: 8) {
          Text(leftSummary)
            .uiFont(.caption, monospacedDigit: true)
            .foregroundStyle(job.phase == .failed ? Color.red : Color.secondary)
            .lineLimit(1)
            .truncationMode(.tail)

          Spacer(minLength: 8)

          if showsRates, let m = metrics {
            HStack(spacing: 8) {
              Label(UIFormat.rate(m.down), systemImage: "arrow.down")
                .foregroundStyle(m.down > 0 ? SuimyakuTheme.stream : .secondary)
              Label(UIFormat.rate(m.up), systemImage: "arrow.up")
                .foregroundStyle(m.up > 0 ? Color.primary : Color.secondary)
              if m.peers > 0 {
                Text("\(m.peers)ピア")
                  .foregroundStyle(.secondary)
              }
            }
            .labelStyle(.titleAndIcon)
            .uiFont(.caption, monospacedDigit: true)
          } else if job.phase == .complete, let msg = job.message, !msg.isEmpty {
            Text(msg)
              .uiFont(.caption)
              .foregroundStyle(.green)
              .lineLimit(1)
          }
        }
      }

      quickAction
        .frame(minWidth: (84 * (1 + (fontScale - 1) * 0.45)).rounded(), alignment: .trailing)
    }
    .padding(.vertical, 8)
    .padding(.horizontal, 4)
    .contentShape(Rectangle())
  }

  @ViewBuilder
  private var quickAction: some View {
    if job.phase == .configure {
      Button("選択…") { onConfigure() }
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
          .foregroundStyle(SuimyakuTheme.verify)
      }
    } else if job.canPause || (job.canStart && !isRunning) {
      let isOn = job.canPause
      HStack(spacing: 5) {
        Text(isOn ? "ON" : "OFF")
          .uiFont(.caption2, weight: .semibold)
          .foregroundStyle(isOn ? SuimyakuTheme.stream : .secondary)
          .frame(minWidth: (24 * fontScale).rounded(), alignment: .trailing)
        Toggle(
          "転送を有効にする",
          isOn: Binding(
            get: { isOn },
            set: { newValue in
              guard newValue != isOn else { return }
              onPrimaryAction()
            }
          )
        )
        .labelsHidden()
        .toggleStyle(.switch)
        .controlSize(.small)
        .tint(SuimyakuTheme.stream)
      }
      .help(isOn ? "ON（クリックで一時停止）" : "OFF（クリックで開始・再開）")
    } else {
      Color.clear.frame(width: 24, height: 24)
    }
  }
}
