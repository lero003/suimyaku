import AppKit
import SwiftUI

struct MenuBarLabelView: View {
  let queue: TransferQueue
  let commands: AppCommandsState

  @Environment(\.openWindow) private var openWindow

  var body: some View {
    HStack(spacing: 4) {
      Image(systemName: queue.seedingOnly ? "arrow.up.circle.fill"
        : (queue.hasWorkers ? "arrow.down.circle.fill" : "water.waves"))
      if queue.hasWorkers {
        let down = queue.totalDownRate
        let up = queue.totalUpRate
        let text = down > 0 ? "↓ \(UIFormat.rate(down))" : up > 0
          ? "↑ \(UIFormat.rate(up))" : "\(queue.jobs.filter { TransferFilter.active.matches($0) }.count)"
        MetricText(value: text, sample: "↓ 888.8 MB/s")
          .font(.system(size: 11, weight: .medium).monospacedDigit())
      }
    }
    .onAppear {
      commands.openMainWindow = {
        NSApp.activate(ignoringOtherApps: true)
        openWindow(id: "main")
      }
    }
  }
}

struct MenuBarPopoverView: View {
  let queue: TransferQueue
  let commands: AppCommandsState

  @Environment(\.openWindow) private var openWindow
  @Environment(\.openSettings) private var openSettings
  @Environment(\.uiFontScale) private var fontScale

  private var visibleJobs: [TransferJob] {
    let active = queue.jobs.filter { TransferFilter.active.matches($0) }
    if !active.isEmpty { return Array(active.prefix(5)) }
    return Array(queue.jobs.prefix(5))
  }

  var body: some View {
    VStack(spacing: 0) {
      HStack {
        HStack(spacing: 6) {
          if let icon = appIconImage() {
            Image(nsImage: icon)
              .resizable()
              .frame(width: 18, height: 18)
          }
          Text("Suimyaku")
            .uiFont(.headline)
        }
        Spacer()
        if queue.hasWorkers {
          HStack(spacing: 8) {
            TransferRate(direction: .down, bytes: queue.totalDownRate)
              .foregroundStyle(SuimyakuTheme.stream)
            TransferRate(direction: .up, bytes: queue.totalUpRate)
              .foregroundStyle(.secondary)
          }
          .uiFont(.caption, monospacedDigit: true)
        } else {
          Text("待機中")
            .uiFont(.caption)
            .foregroundStyle(.secondary)
        }
      }
      .padding(.horizontal, 14)
      .padding(.vertical, 10)

      Divider()

      if visibleJobs.isEmpty {
        VStack(spacing: 6) {
          Image(systemName: "arrow.down.circle")
            .uiFont(.title2)
            .foregroundStyle(.secondary)
          Text("アクティブな転送はありません")
            .uiFont(.caption)
            .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 24)
      } else {
        VStack(spacing: 8) {
          ForEach(visibleJobs) { job in
            menuRow(job)
          }
        }
        .padding(10)
      }

      Divider()

      bandwidthPresetStrip
      if let daily = queue.settings.daily {
        let actual = queue.settings.effectiveLimits()
        let range = DailyBandwidth.clock(daily.start) + "〜" + DailyBandwidth.clock(daily.end)
        let caps = "↓ " + UIFormat.bandwidth(actual.down * 1024) + " · ↑ " + UIFormat.bandwidth(actual.up * 1024)
        Text(actual.scheduled ? "時間帯上限を適用中  \(caps)" : "時間帯上限  \(range)")
          .uiFont(.caption2).foregroundStyle(.secondary)
          .padding(.bottom, 6)
      }

      Divider()

      VStack(spacing: 4) {
        HStack(spacing: 6) {
          Button {
            bringMainWindow()
          } label: {
            Label("ウィンドウを開く", systemImage: "macwindow")
              .frame(maxWidth: .infinity)
          }
          .controlSize(.small)

          Button {
            bringMainWindow()
            commands.openMagnetSheet()
          } label: {
            Label("Magnet", systemImage: "link")
          }
          .controlSize(.small)
        }

        HStack(spacing: 6) {
          if queue.canPauseAny {
            Button {
              queue.pauseAll()
            } label: {
              Label("すべて一時停止", systemImage: "pause.fill")
                .frame(maxWidth: .infinity)
            }
            .controlSize(.small)
          } else if queue.canResumeAny {
            Button {
              queue.resumeAll()
            } label: {
              Label("すべて再開", systemImage: "play.fill")
                .frame(maxWidth: .infinity)
            }
            .controlSize(.small)
          }

          Button {
            NSApp.activate(ignoringOtherApps: true)
            openSettings()
          } label: {
            Image(systemName: "gearshape")
          }
          .controlSize(.small)
          .help("設定 (⌘,)")
          .accessibilityLabel("設定")

          Button {
            NSApp.terminate(nil)
          } label: {
            Image(systemName: "power")
          }
          .controlSize(.small)
          .help("Suimyakuを終了 (⌘Q)")
          .accessibilityLabel("Suimyakuを終了")
        }
      }
      .padding(10)
    }
    .frame(width: (320 * (1 + (fontScale - 1) * 0.55)).rounded())
    .uiFont(.callout)
  }

  private func menuRow(_ job: TransferJob) -> some View {
    let m = queue.metrics[job.id]
    let progress: Double
    if job.phase == .complete {
      progress = 1
    } else if job.phase == .verifying {
      progress = UIFormat.exportFraction(job, m)
    } else if job.phase == .checking && job.stagingCleared == true {
      progress = m?.verification ?? 0
    } else {
      progress = job.total > 0 ? Double(min(job.completed, job.total)) / Double(job.total) : 0
    }
    return VStack(alignment: .leading, spacing: 4) {
      HStack(spacing: 6) {
        Text(job.title)
          .uiFont(.caption, weight: .medium)
          .lineLimit(1)
          .truncationMode(.middle)
        Spacer()
        if job.phase == .complete && job.bookmark != nil {
          Button {
            queue.revealInFinder(job.id)
          } label: {
            Image(systemName: "folder")
              .uiFont(.caption)
          }
          .buttonStyle(.borderless)
          .help("Finderで表示")
        } else if job.canPause {
          Button {
            queue.pause(job.id)
          } label: {
            Image(systemName: "pause.fill")
              .uiFont(.caption2)
          }
          .buttonStyle(.borderless)
          .accessibilityLabel("一時停止")
        } else if job.canStart && !queue.isRunning(job.id) && job.phase != .configure {
          Button {
            queue.start(job.id)
          } label: {
            Image(systemName: "play.fill")
              .uiFont(.caption2)
          }
          .buttonStyle(.borderless)
          .accessibilityLabel("開始・再開")
        }
      }

      SlimProgressBar(
        progress: progress,
        color: SuimyakuTheme.tint(for: job.phase),
        gradient: SuimyakuTheme.gradient(for: job.phase),
        indeterminate: job.phase == .metadata || job.phase == .cleanup
      )

      MenuTransferStatus(job: job, metrics: m, isRunning: queue.isRunning(job.id))
    }
    .padding(8)
    .background(Color.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 7))
  }

  private var bandwidthPresetStrip: some View {
    let presets: [(title: String, down: Int, up: Int)] = [
      ("無制限", 0, 0),
      ("5 MiB/s", 5120, 1024),
      ("1 MiB/s", 1024, 256),
    ]
    let current = (queue.settings.downKiB, queue.settings.upKiB)
    let isCustom = !presets.contains { $0.down == current.0 && $0.up == current.1 }
    return HStack(spacing: 6) {
      Label(queue.settings.daily == nil ? "帯域" : "通常", systemImage: "speedometer")
        .uiFont(.caption2)
        .foregroundStyle(.secondary)
      if isCustom {
        Text("カスタム")
          .uiFont(.caption2)
          .foregroundStyle(SuimyakuTheme.stream)
          .help("下り \(current.0 == 0 ? "無制限" : "\(current.0) KiB/s") · 上り \(current.1 == 0 ? "無制限" : "\(current.1) KiB/s")")
      }
      Spacer(minLength: 4)
      ForEach(presets, id: \.title) { preset in
        let active = current.0 == preset.down && current.1 == preset.up
        Button {
          applyBandwidthPreset(down: preset.down, up: preset.up)
        } label: {
          Text(preset.title)
            .uiFont(.caption2, weight: active ? .semibold : .regular)
            .foregroundStyle(active ? Color.white : Color.primary)
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .background(
              active ? SuimyakuTheme.stream : Color.primary.opacity(0.06),
              in: Capsule()
            )
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(active ? .isSelected : [])
        .help((preset.down == 0 ? "通常の上限を解除" : "下り \(preset.down) KiB/s・上り \(preset.up) KiB/s")
          + (queue.settings.daily == nil ? "" : "（時間帯上限は維持）"))
      }
    }
    .padding(.horizontal, 12)
    .padding(.vertical, 7)
  }

  private func applyBandwidthPreset(down: Int, up: Int) {
    var updated = queue.settings
    updated.downKiB = down
    updated.upKiB = up
    guard updated != queue.settings else { return }
    do {
      try queue.applySettings(updated)
    } catch {
      queue.notice = error.localizedDescription
    }
  }

  private func bringMainWindow() {
    NSApp.activate(ignoringOtherApps: true)
    openWindow(id: "main")
  }
}

struct MenuTransferStatus: View {
  let job: TransferJob
  let metrics: TransferMetrics?
  let isRunning: Bool

  enum Detail: Equatable {
    case waiting(String, upload: Int64?)
    case rates(down: Int64, up: Int64)
    case size(String)
  }

  var detail: Detail {
    if let wait = UIFormat.waitSummary(job, metrics), let metrics {
      return .waiting(wait, upload: metrics.up > 0 ? metrics.up : nil)
    }
    if isRunning, let metrics, [.downloading, .metadata, .seeding].contains(job.phase) {
      return .rates(down: metrics.down, up: metrics.up)
    }
    return .size(job.magnet == nil ? UIFormat.bytes(job.total) : "容量未確定")
  }

  var body: some View {
    let badge = Text(SuimyakuTheme.badgeLabel(for: job, metrics: metrics, isActive: isRunning))
      .foregroundStyle(SuimyakuTheme.tint(for: job.phase))
    Group {
      switch detail {
      case let .waiting(wait, .some(up)):
        let upload = TransferRate(direction: .up, bytes: up)
        ViewThatFits(in: .horizontal) {
          HStack { badge; Spacer(); Text(wait); upload }
          VStack(alignment: .trailing, spacing: 2) {
            HStack { badge; Spacer(); upload }
            Text(wait)
          }
        }
      case let .rates(down, up):
        HStack {
          badge
          Spacer()
          TransferRate(direction: .down, bytes: down)
          TransferRate(direction: .up, bytes: up)
        }
      case let .waiting(text, nil), let .size(text):
        HStack { badge; Spacer(); Text(text) }
      }
    }
    .foregroundStyle(.secondary)
    .uiFont(.caption2, monospacedDigit: true)
  }
}
