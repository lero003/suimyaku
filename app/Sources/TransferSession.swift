import Darwin
import Foundation

struct WorkerLimits: Encodable, Sendable, Equatable {
  let down, up: Int
}

struct WorkerPlan: Codable, Sendable {
  let hash: String
  let magnet: String
  let selected: [String]
  let downBPS, upBPS: Int
  let listenPort: Int
  let discovery: Bool
  let publicMagnet: Bool
  let peerEncryption: PeerEncryption
  var socks5Port: UInt16 = 0
  var resume = false
  var connectionLoad: ConnectionLoad = .standard
}

// Numeric, transient and scoped to the network inspector.
struct WorkerPerformance: Decodable, Equatable, Sendable {
  struct ReceiveWindow: Decodable, Equatable, Sendable {
    let Slots, Dirty, Requested, Ready, Choked: Int

    var used: Int? {
      guard Slots > 0, Dirty >= 0, Requested >= 0, Ready >= 0, Choked >= 0,
        Dirty <= Slots, Requested <= Slots - Dirty else { return nil }
      return Dirty + Requested
    }
  }

  var Window: ReceiveWindow?
  let Down, Up: Int64
  let Pending, Dialing, Sending, TCP, UTP: Int
  let Tracker, DHT, PEX, Incoming, Other: Int
  let HashQueue, Hashing: Int
  let Failures, Timeouts, Denied: Int64
  let Hits, Misses, LockUS, QueueUS, BrokerUS: Int64
  let ReadBytes, WriteBytes, ReadUS, WriteUS: Int64
}

struct WorkerStatus: Decodable, Sendable {
  let version: Int
  let jobID, result: String
  let Completed, Uploaded, Downloaded: Int64
  let Peers: Int
  let PeerAddresses: [String]?
  let TrackerHost, TrackerState: String?
  let torrentBytes: Int?
  var pendingLayers: Int?
  var Performance: WorkerPerformance?
  var SampleNS: Int64?
  var exchange: ClosedRange<SuspendingClock.Instant>?
  var resolved: Data?
  var peerSession: UInt64?  // Local request context, never decoded from a reply.

  enum CodingKeys: String, CodingKey {
    case version, jobID, result, Completed, Uploaded, Downloaded, Peers
    case PeerAddresses, TrackerHost, TrackerState, torrentBytes, pendingLayers, Performance, SampleNS
  }

  func expectedBytes(job: String, magnet: Bool) throws -> Int {
    guard version == 1, jobID == job else { throw ProbeError.reply }
    if let pendingLayers {
      guard magnet, result == "metadata", (1...50_000).contains(pendingLayers) else { throw ProbeError.reply }
    }
    if result == "resolved" {
      guard magnet, let torrentBytes, (1...TorrentMetadata.maxBytes).contains(torrentBytes)
      else { throw ProbeError.reply }
      return torrentBytes
    }
    guard torrentBytes == nil else { throw ProbeError.reply }
    return 0
  }
}

enum TransferSession {
  struct MetadataTimeout: Error {}

  static func checkMetadataWait(_ elapsed: Duration, status: String) throws {
    guard elapsed >= .seconds(180), status == "metadata" || status == "retryTracker" else { return }
    throw MetadataTimeout()
  }

  // Only the IPC endpoint lives in the group. Data stays in the main sandbox.
  static var shared: URL {
    get throws {
      try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
        appropriateFor: nil, create: true).appendingPathComponent("Suimyaku/Staging")
    }
  }
  static var ipc: URL {
    get throws {
      guard let group = Bundle.main.object(forInfoDictionaryKey: "SuimyakuGroup") as? String
      else { return try legacy }
      guard let url = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: group)
      else { throw ProbeError.setup }
      return url
    }
  }
  static var legacy: URL {
    get throws {
      guard let user = getpwuid(getuid()) else { throw ProbeError.setup }
      return URL(fileURLWithPath: String(cString: user.pointee.pw_dir)).appendingPathComponent(
        "Library/SuimyakuStaging")
    }
  }
  static func receive(
    id: UUID, input: Data?, metadata: TorrentMetadata?, selection: Set<Int>, plan: WorkerPlan, rehash: Bool = false,
    seed: SavedSeedSource? = nil, poll: WorkerPoll? = nil,
    statusOptions: @Sendable () async -> (WorkerLimits?, UInt64?) = { (nil, nil) },
    update: @Sendable (WorkerStatus) async throws -> Bool
  ) async throws {
    struct Command: Encodable {
      let version = 1
      let op, jobID: String
      let planBytes, torrentBytes: Int
      let limits: WorkerLimits?
      let includePeers: Bool?
      let peerSession: UInt64?
    }
    let shared = try shared
    let key = id.uuidString.lowercased()

    try FileManager.default.createDirectory(
      at: shared, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    let magnet = !plan.magnet.isEmpty
    guard seed == nil || (!magnet && !rehash), magnet == (input == nil),
      input.map({ (1...TorrentMetadata.maxBytes).contains($0.count) }) ?? !rehash
    else { throw ProbeError.request }
    let endpoint = try ipc
    try FileManager.default.createDirectory(at: endpoint, withIntermediateDirectories: true,
      attributes: [.posixPermissions: 0o700])
    let broker = try await BlockingIO.run { _ in
      if let seed { return StorageBroker(seed: seed) }
      return try StorageBroker(root: shared, id: id, metadata: metadata, selection: selection, readOnly: rehash)
    }
    var request = plan
    request.resume = broker.hasPriorData
    let encoded = try JSONEncoder().encode(request)
    guard encoded.count <= 4 * 1024 * 1024 else { throw ProbeError.request }
    try await WorkerProbe.withWorker(shared: endpoint) { socket, _ in
      let channel = try broker.connect(socket)
      async let _: Void = broker.serve(channel)
      defer { shutdown(channel.connection, SHUT_RDWR) }
      let started = SuspendingClock.now
      var lastLimits: WorkerLimits? = WorkerLimits(down: plan.downBPS, up: plan.upBPS)
      var op = seed != nil ? "seed" : (rehash ? "rehash" : "download")
      var cursor = 0
      while true {
        try Task.checkCancellation()
        let initial = op != "status"
        if let seed {
          let start = cursor
          cursor = try await BlockingIO.run { _ in try seed.checkFiles(from: start) }
          try Task.checkCancellation()
        }
        let (limits, details) = initial || rehash ? (nil, nil) : await statusOptions()
        let command = Command(
          op: op, jobID: key, planBytes: initial ? encoded.count : 0,
          torrentBytes: initial ? (input?.count ?? 0) : 0,
          limits: limits == lastLimits ? nil : limits, includePeers: details != nil ? true : nil, peerSession: details)
        if let limits { lastLimits = limits }
        let requested = SuspendingClock.now
        let (status, body) = try await socket.exchange(
          command, sending: initial ? [encoded, input ?? Data()] : []
        ) { (response: WorkerStatus) in
          try response.expectedBytes(job: key, magnet: magnet)
        }
        var reply = status
        reply.peerSession = details
        reply.exchange = requested...SuspendingClock.now
        if !body.isEmpty { reply.resolved = body }
        if magnet {
          try checkMetadataWait(started.duration(to: .now), status: reply.result)
        }
        switch reply.result {
        case "stagingChanged": throw VerifiedExport.stagingChanged
        case "seedChanged": throw TransferError("保存済みデータを検証できないためシードを停止しました。")
        case "resolved", "ready", "receiving", "metadata", "checking", "checked", "retryTracker", "seeding":
          guard reply.result == "retryTracker" || (reply.result == "seeding") == (seed != nil)
          else { throw ProbeError.reply }
          if try await !update(reply) { return }
        case "space": throw TransferError("Stagingの空き容量が2 GiB未満です。")
        case "proxyFailed" where plan.socks5Port != 0, "trackerFailed" where plan.socks5Port != 0:
          throw TransferError("SOCKS5経由で接続できません。ローカルプロキシ、ポート、トラッカーを確認してください。")
        case "trackerFailed": throw TransferError("指定トラッカーに接続できません。時間をおいて再開してください。")
        case "noTracker" where plan.socks5Port != 0:
          throw TransferError("SOCKS5ではHTTPまたはHTTPSトラッカーが必要です。UDPやDHTには接続しません。")
        case "noTracker":
          throw TransferError("使用できるトラッカーがありません。トラッカー付きのリンクか同じTorrentファイルを追加してください。")
        case "hybridMismatch": throw HybridMerkle.mismatch
        case "invalid": throw TransferError("ワーカーがメタデータを受理できませんでした。")
        case "writeFailed":
          throw TransferError("受信データの書き込みに失敗しました。空き容量とアクセス権を確認して再開してください。（staging.write）")
        case "storage": throw TransferError("Stagingの読み書きに失敗しました。空き容量とアクセス権を確認してください。（staging.io）")
        default: throw TransferError("ワーカーの接続に失敗しました。")
        }
        op = "status"
        if let poll { try await poll.wait() }
        else { try await Task.sleep(for: .milliseconds(800)) }
      }
    }
  }

  /// Verifies local SOCKS5 + DoH reachability through the sandboxed worker without opening sockets in the main app.
  static func checkProxy(port: UInt16) async throws {
    guard port > 0 else { throw TransferError("SOCKS5のポートが不正です。") }
    struct Command: Encodable {
      let version = 1
      let op, jobID: String
      let planBytes: Int
    }
    struct Payload: Encodable {
      let socks5Port: UInt16
    }
    struct Reply: Decodable, Sendable {
      let version: Int
      let jobID, result: String
    }
    let endpoint = try ipc
    try FileManager.default.createDirectory(at: endpoint, withIntermediateDirectories: true,
      attributes: [.posixPermissions: 0o700])
    let key = UUID().uuidString.lowercased()
    let encoded = try JSONEncoder().encode(Payload(socks5Port: port))
    try await WorkerProbe.withWorker(shared: endpoint) { socket, _ in
      try StorageBroker.connectEmpty(socket)
      let command = Command(op: "checkProxy", jobID: key, planBytes: encoded.count)
      let (reply, _): (Reply, Data) = try await socket.exchange(command, sending: [encoded]) { r in
        guard r.version == 1, r.jobID == key else { throw ProbeError.reply }
        return 0
      }
      switch reply.result {
      case "proxyOK":
        return
      case "proxyFailed":
        throw TransferError("127.0.0.1:\(port) 経由でDoHサーバー（1.1.1.1 / 1.0.0.1:443）に接続できません。プロキシの起動状態とポートを確認してください。")
      default:
        throw ProbeError.reply
      }
    }
  }
}

struct MagnetInput: Equatable {
  let hash, name: String
  let v2Hash: String?

  var v1Hash: String? { hash == v2Hash ? nil : hash }
  var hybridV2Hash: String? { v1Hash == nil ? nil : v2Hash }

  func addMissingTopic(to raw: String, previous: MagnetInput) throws -> String {
    guard let v1Hash, let v2Hash, var parts = URLComponents(string: raw),
      let query = parts.percentEncodedQuery else { throw TransferError("Magnetの識別子を追加できません。") }
    let topic = previous.v1Hash == nil ? "btih:" + v1Hash : "btmh:1220" + v2Hash
    parts.percentEncodedQuery = query + "&xt=urn:" + topic
    guard let combined = parts.string, combined.utf8.count <= 16 * 1024 else {
      throw TransferError("識別子を追加するとMagnetが16 KiBを超えます。")
    }
    return combined
  }

  func validate(_ metadata: TorrentMetadata) throws {
    // A btmh-only link can resolve to a hybrid. Never weaken a btih pin
    // when both topics are present.
    let matches = hash == v2Hash ? hash == metadata.v2Hash : hash == metadata.hash
    guard matches, v2Hash == nil || v2Hash == metadata.v2Hash else {
      throw TransferError("MagnetのInfoHashと一致しません。")
    }
  }

  init(_ input: String) throws {
    let error = TransferError("v1またはv2のInfoHashを含む有効なMagnetリンクを入力してください。")
    guard input.utf8.count <= 16 * 1024 else { throw TransferError("Magnetリンクは16 KiB以内で入力してください。") }
    guard let c = URLComponents(string: input), c.scheme?.lowercased() == "magnet"
    else { throw TransferError("magnet:? で始まるリンクを入力してください。") }
    let trackers = (c.queryItems ?? []).filter { $0.name == "tr" }
    guard trackers.count <= 256, trackers.allSatisfy({ ($0.value?.utf8.count ?? 0) <= 8192 })
    else { throw TransferError("トラッカーは256件まで、各URLは8192バイトまで指定できます。") }
    let topics = (c.queryItems ?? []).filter { $0.name == "xt" }.compactMap(\.value)
    let hashes = topics.filter { $0.lowercased().hasPrefix("urn:btih:") }
    let v2 = topics.map { $0.lowercased() }.filter { $0.hasPrefix("urn:btmh:") }
    if let topic = v2.first {
      let prefix = "urn:btmh:1220"
      let digest = String(topic.dropFirst(prefix.count))
      guard v2.count == 1, topic.hasPrefix(prefix), digest.utf8.count == 64,
        digest.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) })
      else { throw TransferError("v2のInfoHash（btmh）が不正または重複しています。") }
      v2Hash = digest
    } else {
      v2Hash = nil
    }
    if hashes.isEmpty, let v2Hash {
      hash = v2Hash
    } else {
      guard hashes.count == 1 else { throw error }
      hash = try Self.decodeV1(String(hashes[0].dropFirst(9)).lowercased(), error: error)
    }
    let display = (c.queryItems ?? []).first { $0.name == "dn" }?.value ?? ""
    guard display.utf8.count <= 255,
      !display.unicodeScalars.contains(where: {
        CharacterSet.controlCharacters.contains($0) || $0.properties.isBidiControl
      })
    else { throw TransferError("Magnetの表示名に使用できない文字または長さです。") }
    name = display.isEmpty ? hash : display
  }

  private static func decodeV1(_ raw: String, error: TransferError) throws -> String {
    if raw.utf8.count == 40,
      raw.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) })
    {
      return raw
    } else if raw.utf8.count == 32 {
      var result = Data()
      var bits = 0
      var buffer = 0
      let alphabet = Array("abcdefghijklmnopqrstuvwxyz234567".utf8)
      for c in raw.utf8 {
        guard let i = alphabet.firstIndex(of: c) else { throw error }
        buffer = (buffer << 5) | i
        bits += 5
        if bits >= 8 {
          bits -= 8
          result.append(UInt8(buffer >> bits))
          buffer &= (1 << bits) - 1
        }
      }
      return hex(result)
    }
    throw error
  }
}
