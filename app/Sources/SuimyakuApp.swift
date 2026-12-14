import SwiftUI

@main
enum EntryPoint {
  @MainActor static func main() async {
    umask(0o077)
    #if SUIMYAKU_PROBE
      let args = Array(CommandLine.arguments.dropFirst())
      if let mode = args.first, ["--check-worker", "--check-disconnect"].contains(mode) {
        do {
          if args.count == 1 && mode == "--check-worker" {
            try await WorkerProbe.run()
          } else if args.count == 2, let id = UUID(uuidString: args[1]) {
            try await WorkerProbe.run(jobID: id, checkCanaries: mode == "--check-worker") { pid in
              if mode == "--check-disconnect" {
                try FileHandle.standardOutput.write(contentsOf: Data("worker \(pid)\n".utf8))
                _ = try FileHandle.standardInput.read(upToCount: 1)
              }
            }
          } else {
            throw ProbeError.request
          }
          print("OK: 106496 peer bytes, APFS clone hash, sandbox denial and worker exit")
        } catch {
          FileHandle.standardError.write(
            Data(
              "Worker probe failed (\((error as? ProbeError)?.rawValue ?? String(describing: type(of: error)))).\n"
                .utf8))
          exit(1)
        }
        return
      }
      exit(2)
    #else
      SuimyakuApp.main()
    #endif
  }
}

@MainActor private final class AppDelegate: NSObject, NSApplicationDelegate {
  let queue = TransferQueue()
  let commands = AppCommandsState()
  private lazy var notifications = TransferNotifications(queue: queue, commands: commands)
  func applicationWillFinishLaunching(_ notification: Notification) {
    AppAppearance.saved().apply()
    notifications.register()
    if let icon = appIconImage() { NSApp.applicationIconImage = icon }
  }
  func applicationDidFinishLaunching(_ notification: Notification) {
    if let icon = appIconImage() { NSApp.applicationIconImage = icon }
    queue.load()
  }
  func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
    false
  }
  func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
    guard queue.hasWorkers || queue.cleaningStaging else { return .terminateNow }
    let alert = NSAlert()
    alert.messageText = queue.cleaningStaging ? "受信データを整理中です。Suimyakuを終了しますか？" : "処理中の転送があります。Suimyakuを終了しますか？"
    alert.informativeText = "終了すると現在の処理を中断します。受信済みのデータは再開用に保持します。"
    alert.addButton(withTitle: "転送を続ける")
    alert.addButton(withTitle: "終了").hasDestructiveAction = true
    guard alert.runModal() == .alertSecondButtonReturn else { return .terminateCancel }
    queue.prepareToQuit()
    Task {
      await queue.waitForQuit()
      sender.reply(toApplicationShouldTerminate: true)
    }
    return .terminateLater
  }
  func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
    if !flag {
      commands.openMainWindow?()
    }
    return true
  }
  func applicationWillTerminate(_ notification: Notification) {
    NSApp.dockTile.badgeLabel = nil
    queue.checkpoint()
  }
}

private struct SuimyakuApp: App {
  @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
  @AppStorage("suimyaku.showMenuBar") private var showMenuBar = true
  @AppStorage(UIFontScale.storageKey) private var fontScale = 1.0

  private var clampedFontScale: CGFloat {
    CGFloat(UIFontScale.clamp(fontScale))
  }

  var body: some Scene {
    Window("Suimyaku", id: "main") {
      TransfersView(queue: delegate.queue, commands: delegate.commands)
        .environment(\.uiFontScale, clampedFontScale)
    }
    .defaultSize(width: 960, height: 580)
    .windowToolbarStyle(.unified)
    .windowResizability(.contentMinSize)
    .commands {
      SuimyakuCommands(queue: delegate.queue, commands: delegate.commands, fontScale: $fontScale)
    }

    Window("Suimyakuについて", id: "about") {
      AboutView()
        .environment(\.uiFontScale, clampedFontScale)
    }
    .windowResizability(.contentSize)
    .restorationBehavior(.disabled)
    .defaultLaunchBehavior(.suppressed)
    .commandsRemoved()

    Window("Suimyakuの使い方とトラブル対処", id: "help") {
      SuimyakuHelpView()
        .environment(\.uiFontScale, clampedFontScale)
    }
    .defaultSize(width: 550, height: 580)
    .windowResizability(.contentMinSize)
    .restorationBehavior(.disabled)
    .defaultLaunchBehavior(.suppressed)
    .commandsRemoved()

    Settings {
      QueuePreferencesView(queue: delegate.queue)
        .environment(\.uiFontScale, clampedFontScale)
    }

    MenuBarExtra(
      isInserted: Binding(
        get: { showMenuBar },
        set: { newValue in
          guard showMenuBar != newValue else { return }
          showMenuBar = newValue
        }
      )
    ) {
      MenuBarPopoverView(queue: delegate.queue, commands: delegate.commands)
        .environment(\.uiFontScale, clampedFontScale)
    } label: {
      MenuBarLabelView(queue: delegate.queue, commands: delegate.commands)
    }
    .menuBarExtraStyle(.window)
  }
}

private struct SuimyakuCommands: Commands {
  let queue: TransferQueue
  let commands: AppCommandsState
  @Binding var fontScale: Double
  @Environment(\.openWindow) private var openWindow

  private var selectedJob: TransferJob? {
    queue.job(commands.selectedJobID)
  }

  var body: some Commands {
    CommandGroup(replacing: .appInfo) {
      Button("Suimyakuについて") { openWindow(id: "about") }
    }

    CommandGroup(replacing: .help) {
      Button("Suimyakuの使い方とトラブル対処") { openWindow(id: "help") }
        .keyboardShortcut("?", modifiers: .command)
    }

    CommandGroup(replacing: .newItem) {
      Button("Torrentファイルを開く…") {
        commands.openMainWindow?()
        commands.openTorrentPicker()
      }
      .keyboardShortcut("o", modifiers: .command)

      Button("Magnetリンクを追加…") {
        commands.openMainWindow?()
        commands.openMagnetSheet()
      }
      .keyboardShortcut("u", modifiers: .command)

      Button("クリップボードからMagnetを追加") {
        commands.openMainWindow?()
        commands.openMagnetSheet(prefill: commands.clipboardMagnet())
      }
      .keyboardShortcut("v", modifiers: [.command, .shift])
    }

    CommandMenu("転送") {
      Button(commands.startTitle) { commands.runSelection(.start, in: queue) }
        .keyboardShortcut("r", modifiers: .command)
        .disabled(!commands.canStartSelection(in: queue))

      Button(commands.pauseTitle) { commands.runSelection(.pause, in: queue) }
        .keyboardShortcut(".", modifiers: .command)
        .disabled(!commands.canPauseSelection(in: queue))

      Divider()

      Button("ファイルと保存先を選ぶ…") {
        commands.requestConfigureSelected()
      }
      .disabled(
        selectedJob == nil || selectedJob?.magnet != nil || selectedJob?.published == true
          || selectedJob.map { queue.isRunning($0.id) } == true
      )

      Button("帯域上限を設定…") {
        commands.requestBandwidthSelected()
      }
      .disabled(selectedJob == nil)

      Button(selectedJob?.finderAction ?? "Finderで表示") {
        if let id = selectedJob?.id { queue.revealInFinder(id) }
      }
      .keyboardShortcut("r", modifiers: [.command, .shift])
      .disabled(selectedJob?.bookmark == nil)

      Button("再ハッシュ") {
        if let id = selectedJob?.id { queue.rehash(id) }
      }
      .keyboardShortcut("r", modifiers: [.command, .option])
      .disabled(
        selectedJob == nil || selectedJob?.bookmark == nil || selectedJob?.magnet != nil || selectedJob?.phase == .configure
          || selectedJob.map { queue.isRunning($0.id) } == true
      )

      Menu("開始の優先度") {
        ForEach(QueuePriority.allCases, id: \.self) { value in
          Button(value.title) { queue.setPriority(value, for: commands.selectedJobIDs) }
        }
      }
      .disabled(!queue.jobs.contains { !$0.published && commands.selectedJobIDs.contains($0.id) })

      Button("一覧の先頭に移動") {
        if let id = selectedJob?.id { queue.prioritize(id) }
      }
      .keyboardShortcut(.upArrow, modifiers: .command)
      .disabled(selectedJob == nil)

      Divider()

      Button("すべて一時停止") {
        queue.pauseAll()
      }
      .disabled(!queue.canPauseAny)

      Button("すべて再開") {
        queue.resumeAll()
      }
      .disabled(!queue.canResumeAny)

      Divider()

      Button("ダウンロード履歴…") {
        commands.openMainWindow?()
        commands.showHistory = true
      }
      .keyboardShortcut("h", modifiers: [.command, .shift])
      .disabled(commands.showHistory)

      Divider()

      Button("削除…") {
        commands.requestDeleteSelected()
      }
      .keyboardShortcut(.delete, modifiers: .command)
      .disabled(!queue.canRemove(commands.selectedJobIDs))
    }

    CommandGroup(after: .sidebar) {
      Button(commands.showInspector ? "詳細を隠す" : "詳細を表示") {
        commands.toggleInspector()
      }
      .keyboardShortcut("i", modifiers: .command)

      Button("転送を検索") {
        commands.focusSearch()
      }
      .keyboardShortcut("f", modifiers: .command)

      Divider()

      Button("文字を大きく") {
        fontScale = UIFontScale.clamp(fontScale + UIFontScale.step)
      }
      .keyboardShortcut("+", modifiers: .command)
      .disabled(UIFontScale.clamp(fontScale) >= UIFontScale.max)

      Button("文字を小さく") {
        fontScale = UIFontScale.clamp(fontScale - UIFontScale.step)
      }
      .keyboardShortcut("-", modifiers: .command)
      .disabled(UIFontScale.clamp(fontScale) <= UIFontScale.min)

      Button("文字サイズを標準に戻す") {
        fontScale = 1.0
      }
      .keyboardShortcut("0", modifiers: .command)
      .disabled(UIFontScale.clamp(fontScale) == 1.0)
    }
  }
}
