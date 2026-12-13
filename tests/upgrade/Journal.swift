import CryptoKit
import Foundation

// Compile once with the old tag and once with current sources. Never launch
// the installed application, create a download worker, or open its container.
@main struct UpgradeTrial {
  @MainActor static func main() async throws {
    let root = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
    let id = UUID(uuidString: "01100000-0010-0000-0000-000000000099")!
    let mID = UUID(uuidString: "02200000-0020-0000-0000-000000000099")!
    let queue = TransferQueue(root: root)
    let bytes = Data("abc".utf8)
    let sha1 = Data(Insecure.SHA1.hash(data: bytes))
    let rootHash = Data(SHA256.hash(data: bytes))
    var raw = Data("d4:infod9:file treed1:ad0:d6:lengthi3e11:pieces root32:".utf8)
    raw += rootHash + Data("ee1:bd0:d6:lengthi0eeee".utf8)
    raw += Data("5:filesld6:lengthi3e4:pathl1:aeed6:lengthi0e4:pathl1:beee".utf8)
    raw += Data("12:meta versioni2e4:name5:Trial12:piece lengthi16384e6:pieces20:".utf8)
    raw += sha1 + Data("e12:piece layersdee".utf8)
    let meta = try TorrentMetadata(raw)
    let magnetHash = String(repeating: "e", count: 40)
    let v2Link = "magnet:?xt=urn:btmh:1220" + String(repeating: "a", count: 64)
    let link = "magnet:?xt=urn:btih:" + magnetHash + "&" + v2Link.dropFirst(8)
    #if WRITE_LEGACY
      try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
      var paused = TransferJob(id: id, hash: meta.hash, title: meta.name)
      paused.phase = .paused
      paused.selected = [0]
      paused.selectableCount = 2
      paused.total = 3
      paused.completed = 2
      paused.downloaded = 5
      paused.uploaded = 1
      paused.downLimit = 128
      paused.upLimit = 32
      paused.bookmark = Data("opaque-test-bookmark".utf8)
      paused.outputName = "Selected"
      var pending = TransferJob(id: mID, hash: magnetHash, title: "Magnet")
      pending.magnet = link
      pending.phase = .paused
      try raw.write(to: queue.inputURL(id), options: .withoutOverwriting)
      var settings = QueueSettings(discovery: false)
      settings.socks5Enabled = true
      settings.socks5Port = 1082
      settings.peerEncryption = .required
      try JournalWriter(root: root).commit(Journal(jobs: [paused, pending],
        settings: settings, pendingRemovals: nil, active: nil,
        privateStaging: true, history: nil))
      print("OK: legacy paused hybrid and Magnet journal written")
    #else
      queue.load()
      guard !queue.hasWorkers, !queue.settings.discovery, queue.jobs.count == 2,
        queue.settings.activeProxyPort == 1082, !queue.settings.allowDiscovery, queue.settings.peerEncryption == .required,
        let paused = queue.job(id), paused.phase == .paused, paused.hash == meta.hash,
        paused.completed == 2, paused.downloaded == 5, paused.uploaded == 1, !paused.canSeed,
        paused.bookmark == Data("opaque-test-bookmark".utf8), paused.outputName == "Selected",
        paused.downLimit == 128, paused.upLimit == 32, paused.selected == [0], paused.partialSelection,
        queue.job(mID)?.phase == .paused, queue.job(mID)?.magnet == link,
        queue.job(mID)?.hybridV2Hash == String(repeating: "a", count: 64),
        try await queue.importMagnet(v2Link) == mID, queue.job(mID)?.phase == .paused,
        try await queue.metadata(id).v2Hash == meta.v2Hash,
        queue.job(id)?.hybridV2Hash == meta.v2Hash, let alias = meta.v2Hash,
        try await queue.importMagnet("magnet:?xt=urn:btmh:1220" + alias) == id,
        try await queue.importTorrent(queue.inputURL(id)) == id,
        queue.job(id)?.phase == .paused, !queue.hasWorkers
      else { throw TransferError("legacy state changed") }
      let journal = try JSONDecoder().decode(Journal.self,
        from: Data(contentsOf: root.appendingPathComponent("queue.json")))
      guard journal.jobs.first(where: { $0.id == id })?.hybridV2Hash == alias
      else { throw TransferError("legacy alias not saved before checkpoint") }
      queue.checkpoint()
      guard queue.notice == nil else { throw TransferError("checkpoint failed") }
      print("OK: paused states, IDs, partial progress, selection, limits, SOCKS5, encryption, bookmark bytes, hashes and duplicate import")
    #endif
  }
}
