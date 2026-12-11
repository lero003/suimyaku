import AppKit
import SwiftUI

struct MenuBarLabelView: View {
  let queue: TransferQueue
  let commands: AppCommandsState

  @Environment(\.openWindow) private var openWindow

  var body: some View {
    HStack(spacing: 4) {
      Image(systemName: queue.hasWorkers ? "arrow.down.circle.fill" : "water.waves")
      if queue.hasWorkers {
        let down = queue.totalDownRate
        let up = queue.totalUpRate
        if down > 0 {
          Text("↓ \(UIFormat.compactRate(down))")
            .font(.system(size: 11, weight: .medium).monospacedDigit())
        } else if up > 0 {
          Text("↑ \(UIFormat.compactRate(up))")
            .font(.system(size: 11, weight: .medium).monospacedDigit())
        } else {
          Text("\(queue.jobs.filter { TransferFilter.active.matches($0) }.count)")
            .font(.system(size: 11, weight: .medium).monospacedDigit())
        }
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
            Text("↓ \(UIFormat.rate(queue.totalDownRate))")
              .foregroundStyle(SuimyakuTheme.stream)
            Text("↑ \(UIFormat.rate(queue.totalUpRate))")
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
        indeterminate: job.phase == .metadata || job.phase == .cleanup
      )

      HStack {
        Text(SuimyakuTheme.badgeLabel(for: job, metrics: m))
          .foregroundStyle(SuimyakuTheme.tint(for: job.phase))
        Spacer()
        if queue.isRunning(job.id), let m, m.down > 0 || m.up > 0 {
          Text("↓ \(UIFormat.rate(m.down)) · ↑ \(UIFormat.rate(m.up))")
            .foregroundStyle(.secondary)
        } else {
          Text(UIFormat.bytes(job.total))
            .foregroundStyle(.secondary)
        }
      }
      .uiFont(.caption2, monospacedDigit: true)
    }
    .padding(8)
    .background(Color.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 7))
  }

  private func bringMainWindow() {
    NSApp.activate(ignoringOtherApps: true)
    openWindow(id: "main")
  }
}
