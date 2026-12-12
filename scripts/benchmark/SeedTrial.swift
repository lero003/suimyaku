// Compiled only in a disposable app with the loopback-only worker.
import AppKit

@main struct SeedTrial {
  @MainActor static func main() async {
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.prohibited)
    umask(0o077)
    do {
      try await run()
    } catch {
      print("Seed trial failed:", error)
      exit(1)
    }
  }

  @MainActor static func run() async throws {
    guard Bundle.main.bundleIdentifier == "dev.suimyaku.seedbench", CommandLine.arguments.count == 2,
      let raw = Data(base64Encoded: CommandLine.arguments[1]) else { throw ProbeError.request }
    let meta = try TorrentMetadata(raw)
    guard meta.name == "local.bin", meta.files.count == 1, meta.size == 8 << 20 else { throw ProbeError.request }
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try fm.createDirectory(at: root, withIntermediateDirectories: false)
    defer { try? fm.removeItem(at: root) }
    let input = root.appendingPathComponent("local.torrent")
    try raw.write(to: input)
    let queue = TransferQueue(root: root.appendingPathComponent("journal"))
    queue.load()
    try queue.applySettings(QueueSettings(concurrency: 1, discovery: false, peerEncryption: .disabled))
    let id = try await queue.importTorrent(input)
    let stage = try TransferSession.shared.appendingPathComponent(id.uuidString.lowercased())
    defer { try? fm.removeItem(at: stage) }
    try await queue.configure(id, metadata: meta, selection: [0], folder: root, up: 2048, down: 0)
    queue.planSeed(id, limit: .ratio)
    let deadline = ContinuousClock.now + .seconds(50)
    while queue.hasWorkers && ContinuousClock.now < deadline {
      try await Task.sleep(for: .milliseconds(100))
    }
    guard let job = queue.job(id), !queue.hasWorkers, job.phase == .complete, job.stagingCleared == true,
      job.message?.contains("保存容量に達した") == true,
      !fm.fileExists(atPath: stage.path), queue.history.count == 1, queue.notice == nil,
      queue.totals.down == meta.size, queue.totals.up == meta.size, queue.totals.seeded == meta.size
    else {
      print(queue.notice ?? queue.job(id)?.message ?? "incomplete", queue.totals)
      queue.prepareToQuit()
      await queue.waitForQuit()
      throw ProbeError.content
    }
    print("OK: 8 MiB received, published, staging cleared, seeded and stopped at 1.0")
  }
}
