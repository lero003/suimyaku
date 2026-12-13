// Disposable loopback bundle. Input is synthetic metainfo from check-libtorrent.py.
// Resolve via Magnet, compare the complete identity, then consume a selected file.
import AppKit

@main @MainActor struct InteropTrial {
  static func main() async {
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.prohibited)
    umask(0o077)
    do { try await run() }
    catch { print("Interop failed", error); exit(1) }
  }

  static func run() async throws {
    guard Bundle.main.bundleIdentifier == "dev.suimyaku.interopbench", CommandLine.arguments.count == 3
    else { throw ProbeError.request }
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try fm.createDirectory(at: root, withIntermediateDirectories: false)
    defer { try? fm.removeItem(at: root) }
    let queue = TransferQueue(root: root.appendingPathComponent("journal"))
    queue.load()
    try queue.applySettings(QueueSettings(discovery: false, peerEncryption: .required))
    func wait(_ id: UUID, for phase: JobPhase) async throws {
      let deadline = ContinuousClock.now + .seconds(30)
      while ContinuousClock.now < deadline, let job = queue.job(id) {
        if job.phase == phase && !queue.isRunning(id) { return }
        if job.phase == .failed { throw TransferError(job.message ?? "failed") }
        try await Task.sleep(for: .milliseconds(50))
      }
      throw TransferError("Waiting for \(phase.rawValue) from \(queue.job(id)?.phase.rawValue ?? "missing")")
    }
    for encoded in CommandLine.arguments.dropFirst() {
      guard let raw = Data(base64Encoded: encoded) else { throw ProbeError.request }
      let meta = try TorrentMetadata(raw)
      guard let v2 = meta.v2Hash, let tracker = meta.trackers.first?.first,
        tracker.hasPrefix("http://127.0.0.1:"), meta.name == (meta.isV2Only ? "v2" : "hybrid")
      else { throw ProbeError.request }
      let id = try await queue.importMagnet("magnet:?xt=urn:btmh:1220" + v2 + "&tr=" + tracker)
      let input = root.appendingPathComponent("input.torrent")
      try raw.write(to: input)
      if meta.isPrivate {
        // Private peers can decline metadata requests. Supply the complete
        // file on the same pending job and check that it cancels cleanly.
        try await Task.sleep(for: .seconds(1))
        guard try await queue.importTorrent(input) == id else { throw ProbeError.content }
      }
      try await wait(id, for: .configure)
      let resolved = try await queue.metadata(id)
      guard resolved.hash == meta.hash, resolved.v2Hash == v2, resolved.hasV2PieceHashes,
        let file = resolved.selectableFiles.first(where: { $0.components.last == "b" })
      else { throw ProbeError.content }
      guard try await queue.importTorrent(input) == id else { throw ProbeError.content }
      try await queue.configure(id, metadata: resolved, selection: [file.id], folder: root, up: 0, down: 0)
      try await wait(id, for: .complete)
      let folder = root.appendingPathComponent(meta.name)
      let output = try Data(contentsOf: folder.appendingPathComponent("b"))
      guard queue.job(id)?.stagingCleared == true, queue.job(id)?.completed == 65795,
        try fm.contentsOfDirectory(atPath: folder.path) == ["b"], output.count == 65795,
        output.prefix(65792).enumerated().allSatisfy({ UInt8(truncatingIfNeeded: $0.offset) == $0.element }),
        output.suffix(3) == Data("end".utf8)
      else { throw ProbeError.content }
      try await queue.remove(id, staging: true)
      let mode = meta.isPrivate ? "private manual metadata" : "peer metadata"
      print("OK: \(meta.name) btmh, \(mode), authenticated layers, encrypted partial receive, 65795 bytes verified on disk, staging cleared")
    }
  }
}
