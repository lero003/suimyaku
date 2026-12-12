// Headless, loopback-only benchmark. Log cumulative useful bytes and
// confirmed allocations by ordinal, including the final reply of each job.
import AppKit

@main @MainActor struct LimitsTrial {
  static var ids: [UUID] = []
  static var start = ContinuousClock.now
  static var upload = false
  static var delaying: UUID?

  // In this trial only, guarantee the other worker gets a chance to ask
  // for more before the queue processes the reply that frees its share.
  static func delayReduction(_ id: UUID) async throws {
    if delaying == id {
      delaying = nil
      try await Task.sleep(for: .milliseconds(100))
    }
  }

  static func log(_ event: String, _ index: Int, _ bytes: Int64, _ limit: Int) {
    let delta = start.duration(to: .now).components
    print(upload ? "up" : "down", Double(delta.seconds) + Double(delta.attoseconds) / 1e18,
      event, index, bytes, limit)
  }

  static func record(_ id: UUID, _ status: WorkerStatus, _ applied: WorkerLimits) {
    guard let index = ids.firstIndex(of: id) else { return }
    log(status.result, index, upload ? status.Uploaded : status.Downloaded, upload ? applied.up : applied.down)
  }

  static func main() async throws {
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.prohibited)
    umask(0o077)
    var inputs = CommandLine.arguments.dropFirst()
    let mode = inputs.first?.hasPrefix("--") == true ? inputs.removeFirst() : ""
    let split = ["--front", "--all", "--wide"].contains(mode)
    let available = mode == "--wide" ? 512 : 256
    let rebalance = mode == "--rebalance"
    guard Bundle.main.bundleIdentifier == "dev.suimyaku.limitsbench",
      split ? inputs.count == 1 : (rebalance ? inputs.count == 2 : mode.isEmpty && [1, 3, 8].contains(inputs.count))
    else { throw ProbeError.request }
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try fm.createDirectory(at: root, withIntermediateDirectories: false)
    defer { try? fm.removeItem(at: root) }
    let queue = TransferQueue(root: root.appendingPathComponent("journal"))
    queue.load()
    var settings = QueueSettings(concurrency: inputs.count, discovery: false, peerEncryption: .disabled)
    var metadata: [TorrentMetadata] = []
    for (i, encoded) in inputs.enumerated() {
      guard let data = Data(base64Encoded: encoded) else { throw ProbeError.request }
      let meta = try TorrentMetadata(data)
      guard meta.name == "trial-\(i)", meta.files.count == (split ? 2 : 1),
        meta.size == Int64(split ? available + 192 : rebalance ? 64 : 16) << 20 else { throw ProbeError.request }
      let url = root.appendingPathComponent("\(i).torrent")
      try data.write(to: url)
      ids.append(try await queue.importTorrent(url))
      metadata.append(meta)
    }
    do {
      if split || rebalance {
        settings.downKiB = rebalance ? 10 * 1024 : 0
        try queue.applySettings(settings)
        start = .now
        for (i, id) in ids.enumerated() {
          try await queue.configure(id, metadata: metadata[i], selection: split && mode != "--front" ? [0, 1] : [0],
            folder: root, up: 0, down: 0)
        }
        if rebalance {
          try await Task.sleep(until: start + .seconds(3), clock: .continuous)
          delaying = ids[0]
          log("set", 0, 0, 1 << 20)
          queue.setLimits(ids[0], down: 1024, up: 0)
          try await Task.sleep(until: start + .seconds(7), clock: .continuous)
        } else {
          while start.duration(to: .now) < .seconds(16) {
            guard let job = queue.job(ids[0]), job.phase != .failed else { throw ProbeError.content }
            if mode == "--front" ? job.phase == .complete : job.completed == Int64(available) << 20 { break }
            try await Task.sleep(for: .milliseconds(50))
          }
          guard let job = queue.job(ids[0]), job.phase != .failed else { throw ProbeError.content }
          log(job.phase == .complete ? "saved" : "partial", 0, job.completed, 0)
        }
        queue.pauseAll()
        await queue.waitForQuit()
        for id in ids { try await queue.remove(id, staging: true) }
        return
      }
      for sending in [false, true] {
        upload = sending
        start = .now
        func change(_ kib: Int) throws {
          settings.downKiB = sending ? 0 : kib * inputs.count
          settings.upKiB = sending ? kib * inputs.count : 0
          log("set", -1, 0, kib * 1024 * inputs.count)
          try queue.applySettings(settings)
        }
        try change(1024)
        for (i, id) in ids.enumerated() {
          if sending { queue.startSeed(id, limit: .ratio) }
          else { try await queue.configure(id, metadata: metadata[i], selection: [0], folder: root, up: 0, down: 0) }
        }
        try await Task.sleep(until: start + .milliseconds(5950), clock: .continuous)
        try change(512)
        try await Task.sleep(until: start + .milliseconds(10500), clock: .continuous)
        try change(0)
        while queue.hasWorkers, start.duration(to: .now) < .seconds(35) {
          try await Task.sleep(for: .milliseconds(50))
        }
        let bytes = Int64(ids.count) << 24
        guard !queue.hasWorkers, queue.notice == nil, queue.history.count == ids.count,
          queue.jobs.allSatisfy({ $0.phase == .complete && $0.stagingCleared == true }),
          queue.totals.down == bytes, queue.totals.up == (sending ? bytes : 0),
          queue.totals.seeded == queue.totals.up else { throw ProbeError.content }
        log("done", -1, bytes, 0)
      }
    } catch {
      queue.prepareToQuit()
      await queue.waitForQuit()
      throw error
    }
  }
}
