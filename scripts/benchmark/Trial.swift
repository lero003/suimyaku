// Compiled only into the disposable local benchmark bundle.
import AppKit
import Foundation

func markTrial(_ event: String) {
  print("BENCH", ProcessInfo.processInfo.systemUptime, event)
  fflush(nil)
}

@MainActor
func runTrial(_ queue: TransferQueue, _ commands: AppCommandsState) async {
  do {
    try await Task.sleep(for: .seconds(1))
    commands.openMainWindow?()
    try await Task.sleep(for: .seconds(1))
    guard let window = NSApp.windows.first(where: { $0.canBecomeMain && $0.contentView != nil })
    else { throw TransferError("no main window") }
    let fixtures = CommandLine.arguments.dropFirst().filter { $0.count > 100 }
    guard (1...8).contains(fixtures.count) else { throw TransferError("missing fixture") }
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: root) }
    let sharing = CommandLine.arguments.contains("--sharing")
    let steady = CommandLine.arguments.contains("--steady")
    let fast = steady || sharing || CommandLine.arguments.contains("--uncapped")
    let hide = CommandLine.arguments.contains("--hidden")
    let waitForData = CommandLine.arguments.contains("--wait")
    let reduced = CommandLine.arguments.contains("--reduced")
    var settings = QueueSettings(concurrency: fixtures.count, discovery: false, peerEncryption: .disabled)
    if sharing { settings.downKiB = 30 * 1024 }
    if CommandLine.arguments.contains("--high") { settings.connectionLoad = .high }
    settings.reduceUpdates = reduced
    try queue.applySettings(settings)
    var trials: [(UUID, TorrentMetadata)] = []
    for (index, encoded) in fixtures.enumerated() {
      guard let raw = Data(base64Encoded: encoded) else { throw ProbeError.request }
      let metadata = try TorrentMetadata(raw)
      let name = index == 0 ? "local.bin" : "local-\(index).bin"
      guard metadata.name == name, metadata.files.count == (CommandLine.arguments.contains("--many") ? 192 : 1) else { throw ProbeError.request }
      let input = root.appendingPathComponent("\(index).torrent")
      try raw.write(to: input)
      for prior in queue.jobs where prior.hash == metadata.hash && prior.title == name {
        try await queue.remove(prior.id, staging: true)
      }
      trials.append((try await queue.importTorrent(input), metadata))
    }
    commands.selectedJobID = trials[0].0
    if !CommandLine.arguments.contains("--list") { commands.openInspector(tab: .overview) }
    window.setContentSize(NSSize(width: 960, height: 580))
    if window.isMiniaturized { window.deminiaturize(nil) }
    func showWindow() {
      NSApp.activate()
      window.makeKeyAndOrderFront(nil)
    }
    if waitForData || (fast && hide) { window.orderOut(nil) } else { showWindow() }
    try await Task.sleep(for: .seconds(1))
    markTrial("start")
    for (id, metadata) in trials {
      try await queue.configure(id, metadata: metadata, selection: Set(metadata.files.indices), folder: root, up: 0, down: 0)
    }
    var stage = 0
    var firstDone = false
    let deadline = ContinuousClock.now + .seconds(steady ? 1700 : (waitForData ? 180 : 100))
    if waitForData {
      // Populate the graph offscreen. Show it only for the measured wait
      // and transfer, leaving time for the window to settle before sampling.
      try await Task.sleep(for: .seconds(59))
      showWindow()
      try await Task.sleep(for: .seconds(1))
      markTrial("shown")
    }
    while ContinuousClock.now < deadline {
      let jobs = trials.compactMap { queue.job($0.0) }
      guard jobs.count == trials.count else { throw ProbeError.content }
      if let failed = jobs.first(where: { $0.phase == .failed }) { throw TransferError(failed.message ?? "failed") }
      if jobs.allSatisfy({ $0.phase == .complete && !queue.isRunning($0.id) }) {
        guard fast || stage == 3, zip(jobs, trials).allSatisfy({ $0.stagingCleared == true && $0.completed == $1.1.size })
        else { throw ProbeError.content }
        markTrial("done")
        try await Task.sleep(for: .seconds(3))
        for job in jobs { try await queue.remove(job.id, staging: true) }
        return
      }
      if sharing && !firstDone && jobs[0].completed == jobs[0].total {
        markTrial("first-job")
        firstDone = true
      }
      if fast {
        guard hide ? !window.isVisible : window.occlusionState.contains(.visible) else {
          throw TransferError("unexpected visibility")
        }
        try await Task.sleep(for: .milliseconds(steady ? 250 : 30))
        continue
      }
      if stage <= 1 && !window.occlusionState.contains(.visible) { throw TransferError("not visible") }
      if stage == 0 && jobs.allSatisfy({ $0.downloaded > 0 }) {
        markTrial("visible")
        stage = 1
      } else if stage == 1 && jobs.allSatisfy({ $0.downloaded >= $0.total / 3 }) {
        if hide { window.orderOut(nil) } else { window.miniaturize(nil) }
        markTrial(hide ? "hidden" : "minimized")
        stage = 2
      } else if stage == 2 && jobs.allSatisfy({ $0.downloaded >= 2 * $0.total / 3 }) {
        guard hide ? !window.isVisible : window.isMiniaturized else {
          throw TransferError(hide ? "not hidden" : "not minimized")
        }
        window.close()
        markTrial("closed")
        stage = 3
      }
      try await Task.sleep(for: .milliseconds(200))
    }
    throw ProbeError.timeout
  } catch {
    markTrial("failed \(error)")
    exit(1)
  }
}
