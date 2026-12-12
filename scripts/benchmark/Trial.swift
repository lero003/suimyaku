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
    guard let encoded = CommandLine.arguments.dropFirst().first(where: { $0.count > 100 }),
      let raw = Data(base64Encoded: encoded) else { throw TransferError("missing fixture") }
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: root) }
    let input = root.appendingPathComponent("local.torrent")
    try raw.write(to: input)
    let metadata = try TorrentMetadata(raw)
    guard metadata.name == "local.bin", metadata.files.count == 1 else { throw ProbeError.request }
    let hide = CommandLine.arguments.contains("--hidden")
    try queue.applySettings(QueueSettings(concurrency: 1, discovery: false, peerEncryption: .disabled))
    // A failed visibility assertion may have left this benchmark fixture behind.
    for prior in queue.jobs where prior.hash == metadata.hash && prior.title == "local.bin" {
      try await queue.remove(prior.id, staging: true)
    }
    let id = try await queue.importTorrent(input)
    commands.selectedJobID = id
    commands.openInspector(tab: .overview)
    window.setContentSize(NSSize(width: 960, height: 580))
    if window.isMiniaturized { window.deminiaturize(nil) }
    NSApp.activate()
    window.makeKeyAndOrderFront(nil)
    try await Task.sleep(for: .seconds(1))
    markTrial("start")
    try await queue.configure(id, metadata: metadata, selection: [0], folder: root, up: 0, down: 0)
    var stage = 0
    let deadline = ContinuousClock.now + .seconds(100)
    while let job = queue.job(id), ContinuousClock.now < deadline {
      if job.phase == .failed { throw TransferError(job.message ?? "failed") }
      if job.phase == .complete && !queue.isRunning(id) {
        guard stage == 3, job.stagingCleared == true, job.completed == metadata.size else { throw ProbeError.content }
        markTrial("done \(job.completed)")
        try await queue.remove(id, staging: true)
        return
      }
      if stage == 0 && job.downloaded > 0 {
        guard window.occlusionState.contains(.visible) else { throw TransferError("not visible") }
        markTrial("visible")
        stage = 1
      } else if stage == 1 && job.downloaded >= job.total / 3 {
        if hide { window.orderOut(nil) } else { window.miniaturize(nil) }
        markTrial(hide ? "hidden" : "minimized")
        stage = 2
      } else if stage == 2 && job.downloaded >= 2 * job.total / 3 {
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
