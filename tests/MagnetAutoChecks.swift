#if SUIMYAKU_CHECKS
import Foundation

extension TransferChecks {
  @MainActor static func checkMagnetAutoReceive(_ root: URL) async throws {
    let fm = FileManager.default
    let queue = TransferQueue(root: root.appendingPathComponent("auto-journal"))
    try queue.applySettings(QueueSettings(discovery: false))
    let folder = root.appendingPathComponent("auto-destination")
    try fm.createDirectory(at: folder, withIntermediateDirectories: false)
    let environment = ProcessInfo.processInfo.environment
    if environment["SUIMYAKU_EXPECT_LOW_SPACE"] == "1", let mount = environment["SUIMYAKU_TEST_VOLUME"] {
      let bytes = encoded("auto-low-space", [("a", Data([1]))])
      let metadata = try TorrentMetadata(bytes)
      queue.magnetFixture = bytes
      let ticket = try await queue.importMagnet("magnet:?xt=urn:btih:" + metadata.hash,
        folder: URL(fileURLWithPath: mount), autoReceiveAll: true)
      try await wait(queue, id: ticket) { _ in !queue.isRunning(ticket) }
      try require(queue.job(ticket)?.phase == .configure && queue.job(ticket)?.message?.contains("容量不足") == true,
        "automatic transfer started without space")
      print("OK: Magnet automatic reception refused a low-space destination")
    }
    var prompts = 0
    queue.onEvent = { _, event in if event == .metadataReady { prompts += 1 } }
    for name in ["manual", "conflict", "wrong-hash", "auto"] {
      let raw = encoded(name, [("first", Data([1, 2])), ("last", Data([3, 4, 5]))])
      let meta = try TorrentMetadata(raw)
      let url = folder.appendingPathComponent(name)
      if name == "conflict" { try Data([9]).write(to: url) }
      queue.magnetFixture = name == "wrong-hash" ? encoded("other", [("a", Data([1]))]) : raw
      let id = try await queue.importMagnet("magnet:?xt=urn:btih:" + meta.hash,
        folder: folder, autoReceiveAll: name != "manual")
      let stage = try TransferSession.shared.appendingPathComponent(id.uuidString.lowercased())
      defer { try? fm.removeItem(at: stage) }
      if name == "auto" {
        // The only mock is the metadata response. Run the real worker with no tracker or discovery.
        try await wait(queue, id: id) { $0.phase == .downloading && queue.metrics[id] != nil }
        let job = queue.job(id)
        try require(job?.selected == [0, 1] && job?.total == 5 && job?.stagingSize == 5 &&
          job?.autoReceiveAll == nil && job?.magnet == nil && prompts == 2, "auto receive did not select all")
        queue.pause(id)
      }
      try await wait(queue, id: id) { _ in !queue.isRunning(id) }
      if name == "wrong-hash" {
        try require(queue.job(id)?.phase == .failed && queue.job(id)?.magnet != nil, "wrong InfoHash accepted")
      } else if name != "auto" {
        try require(queue.job(id)?.phase == .configure && queue.job(id)?.stagingSize == nil,
          "manual or conflicting job started receiving")
        if name == "conflict" {
          try require(try Data(contentsOf: url) == Data([9]) && queue.job(id)?.message != nil, "collision lost")
        }
      }
    }
    print("OK: Magnet auto receive, manual selection, same-name refusal, InfoHash mismatch")
  }
}
#endif
