import AppKit
import Foundation
import Observation

enum JobPhase: String, Codable {
  case configure = "ファイル選択待ち"
  case queued = "待機中"
  case downloading = "Stagingに受信中"
  case metadata = "メタデータ取得中"
  case verifying = "検証・保存中"
  case seeding = "シード中"
  case checking = "再ハッシュ中"
  case paused = "一時停止"
  case complete = "完了"
  case failed = "停止"
}

struct TransferJob: Identifiable, Codable, Sendable {
  var id = UUID()
  let hash: String
  var title: String
  var magnet: String?
  var publicMagnet: Bool?
  var offlineCheck: Bool?
  var bookmark: Data?
  var destinationName: String?
  var selected: Set<Int> = []
  var total: Int64 = 0
  var phase: JobPhase = .configure
  var published = false
  var downLimit = 0, upLimit = 0
  var completed: Int64 = 0, uploaded: Int64 = 0, downloaded: Int64 = 0
  var seedSeconds: Double = 0
  var message: String?
  var shouldStopSeeding: Bool { uploaded >= total || seedSeconds >= 24 * 3600 }
}

struct QueueSettings: Codable {
  var concurrency = 3
  var basePort: Int?
  var downKiB = 0, upKiB = 0
  var discovery = true, preventSleep = true

  func bytesPerSecond(jobKiB: Int, globalKiB: Int) -> Int {
    let local = min(max(0, jobKiB), 1_000_000) * 1024
    let share = min(max(0, globalKiB), 1_000_000) * 1024 / max(1, min(3, concurrency))
    return local == 0 ? share : (share == 0 ? local : min(share, local))
  }
}
struct TransferMetrics {
  var down: Int64 = 0, up: Int64 = 0
  var peers = 0
  var verification = 0.0
  var peerAddresses: [String] = []
  var trackerHost: String?
}
private struct Journal: Codable {
  let jobs: [TransferJob]
  let settings: QueueSettings
}

@Observable @MainActor
final class TransferQueue {
  private(set) var jobs: [TransferJob] = []
  var settings = QueueSettings()
  var metrics: [UUID: TransferMetrics] = [:]
  var notice: String?
  private var running: [UUID: Task<Void, Never>] = [:]
  @ObservationIgnored private var ports: [UUID: Int] = [:]
  @ObservationIgnored private var assertions: [UUID: NSObjectProtocol] = [:]
  @ObservationIgnored private var lastTick: [UUID: (time: Date, down: Int64, up: Int64)] = [:]
  @ObservationIgnored private var loaded = false
  @ObservationIgnored private var lastSave = Date.distantPast
  let root: URL
  init(root: URL? = nil) {
    self.root =
      root
      ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
      .appendingPathComponent("Suimyaku/Transfers")
  }
  func load() {
    guard !loaded else { return }
    do {
      try FileManager.default.createDirectory(
        at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
      let url = root.appendingPathComponent("queue.json")
      if FileManager.default.fileExists(atPath: url.path) {
        let state = try JSONDecoder().decode(Journal.self, from: Data(contentsOf: url))
        jobs = state.jobs
        settings = state.settings
        for i in jobs.indices {
          if jobs[i].offlineCheck == true {
            jobs[i].phase = .paused
            jobs[i].offlineCheck = nil
          } else if [.downloading, .metadata, .seeding, .verifying, .checking].contains(
            jobs[i].phase)
          {
            jobs[i].phase = .queued
          }
        }
      }
      loaded = true
      schedule()
    } catch { notice = "キューを開けません。保存済みのデータを確認してください。" }
  }
  private func persist() throws {
    guard loaded else { throw TransferError("キューが使用できません。") }
    try JSONEncoder().encode(Journal(jobs: jobs, settings: settings)).write(
      to: root.appendingPathComponent("queue.json"), options: .atomic)
  }
  private func save() { do { try persist() } catch { notice = "キューの保存に失敗しました。" } }
  private func index(_ id: UUID) -> Int? { jobs.firstIndex { $0.id == id } }
  func job(_ id: UUID?) -> TransferJob? { jobs.first { $0.id == id } }
  func inputURL(_ id: UUID) -> URL { root.appendingPathComponent(id.uuidString + ".torrent") }
  func metadata(_ id: UUID) throws -> TorrentMetadata {
    try TorrentMetadata(readBoundedFile(inputURL(id), limit: TorrentMetadata.maxBytes))
  }
  func isRunning(_ id: UUID) -> Bool { running[id] != nil }
  func importTorrent(_ url: URL) async throws -> UUID {
    let access = url.startAccessingSecurityScopedResource()
    defer { if access { url.stopAccessingSecurityScopedResource() } }
    let (raw, m) = try await Task.detached {
      let raw = try readBoundedFile(url, limit: TorrentMetadata.maxBytes)
      return (raw, try TorrentMetadata(raw))
    }.value
    if let i = jobs.firstIndex(where: { $0.hash == m.hash }) {
      let id = jobs[i].id
      if jobs[i].magnet != nil {
        try raw.write(to: inputURL(id), options: .atomic)
        running[id]?.cancel()
        jobs[i].magnet = nil
        jobs[i].phase = .configure
        jobs[i].title = m.name
        jobs[i].selected = Set(m.files.filter { !$0.padding }.map(\.id))
        jobs[i].total = m.size
        jobs[i].message = nil
        try persist()
      }
      return id
    }
    let job = TransferJob(
      hash: m.hash, title: m.name, selected: Set(m.files.filter { !$0.padding }.map(\.id)),
      total: m.size)
    try raw.write(to: inputURL(job.id), options: .withoutOverwriting)
    do { try add(job) } catch {
      try? FileManager.default.removeItem(at: inputURL(job.id))
      throw error
    }
    return job.id
  }
  func importMagnet(_ raw: String, publicDiscovery: Bool = false) throws -> UUID {
    let magnet = try MagnetInput(raw)
    if let i = jobs.firstIndex(where: { $0.hash == magnet.hash }) {
      let id = jobs[i].id
      if jobs[i].magnet != nil {
        jobs[i].magnet = raw
        jobs[i].publicMagnet = publicDiscovery
        jobs[i].phase = .queued
        jobs[i].message = nil
        running[id]?.cancel()
        try persist()
        schedule()
      }
      return id
    }
    let job = TransferJob(
      hash: magnet.hash, title: magnet.name, magnet: raw, publicMagnet: publicDiscovery,
      phase: .queued)
    try add(job)
    schedule()
    return job.id
  }
  private func add(_ job: TransferJob) throws {
    jobs.append(job)
    do { try persist() } catch {
      jobs.removeLast()
      throw error
    }
  }
  func configure(
    _ id: UUID, metadata: TorrentMetadata, selection: Set<Int>, folder: URL, up: Int, down: Int
  ) throws {
    guard let i = index(id), running[id] == nil, !selection.isEmpty else {
      throw TransferError("ファイルを選択してください。")
    }
    guard metadata.hash == jobs[i].hash,
      selection.isSubset(of: Set(metadata.files.filter { !$0.padding }.map(\.id)))
    else {
      throw TransferError("ファイルの選択内容がメタデータと一致しません。")
    }
    let access = folder.startAccessingSecurityScopedResource()
    defer { if access { folder.stopAccessingSecurityScopedResource() } }
    let total = metadata.files.filter { selection.contains($0.id) && !$0.padding }.reduce(Int64(0))
    { $0 + $1.length }
    guard try VerifiedExport.available(folder) - (2 << 30) >= total else {
      throw TransferError("保存先の空き容量が不足しています。")
    }
    let shared = try TransferSession.shared
    try FileManager.default.createDirectory(
      at: shared, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    guard try VerifiedExport.available(shared) - (2 << 30) >= max(0, total - jobs[i].completed)
    else { throw TransferError("Stagingの空き容量が不足しています。") }
    let path = folder.resolvingSymlinksInPath().standardizedFileURL.path + "/"
    guard !(path.hasPrefix(shared.resolvingSymlinksInPath().standardizedFileURL.path + "/")) else {
      throw TransferError("保存先にはStagingの外のフォルダを選んでください。")
    }
    guard !FileManager.default.fileExists(atPath: folder.appendingPathComponent(metadata.name).path)
    else {
      throw TransferError("保存先に同名の項目があります。別のフォルダを選んでください。")
    }
    let bookmark = try folder.bookmarkData(
      options: .withSecurityScope, includingResourceValuesForKeys: nil, relativeTo: nil)
    let previous = jobs[i]
    jobs[i].bookmark = bookmark
    jobs[i].destinationName = folder.lastPathComponent
    jobs[i].selected = selection
    jobs[i].total = total
    jobs[i].upLimit = up
    jobs[i].downLimit = down
    jobs[i].phase = .queued
    jobs[i].published = false
    jobs[i].message = nil
    do { try persist() } catch {
      jobs[i] = previous
      throw error
    }
    schedule()
  }
  func start(_ id: UUID) {
    guard let i = index(id), running[id] == nil else { return }
    jobs[i].phase = jobs[i].bookmark != nil || jobs[i].magnet != nil ? .queued : .configure
    jobs[i].message = nil
    save()
    schedule()
  }
  func rehash(_ id: UUID) {
    guard let i = index(id), running[id] == nil, jobs[i].bookmark != nil else { return }
    guard running.count < settings.concurrency else {
      notice = "転送枠が空いてから再ハッシュしてください。"
      return
    }
    jobs[i].offlineCheck = true
    jobs[i].phase = .checking
    save()
    let item = jobs[i]
    running[id] = Task { await execute(item, checkOnly: true) }
  }
  func pause(_ id: UUID) {
    guard let i = index(id) else { return }
    jobs[i].phase = .paused
    running[id]?.cancel()
    save()
  }
  func prioritize(_ id: UUID) {
    guard let i = index(id) else { return }
    jobs.insert(jobs.remove(at: i), at: 0)
    save()
    schedule()
  }
  func remove(_ id: UUID, staging: Bool) throws {
    guard running[id] == nil, let i = index(id) else { throw TransferError("停止処理が完了してから削除してください。") }
    if staging {
      let url = try TransferSession.shared.appendingPathComponent(id.uuidString.lowercased())
      if FileManager.default.fileExists(atPath: url.path) {
        try FileManager.default.removeItem(at: url)
      }
    }
    let removed = jobs.remove(at: i)
    do { try persist() } catch {
      jobs.insert(removed, at: i)
      throw error
    }
    try? FileManager.default.removeItem(at: inputURL(id))
    metrics.removeValue(forKey: id)
  }
  func setLimits(_ id: UUID, down: Int, up: Int) {
    guard let i = index(id) else { return }
    jobs[i].downLimit = max(0, down)
    jobs[i].upLimit = max(0, up)
    if let task = running[id], jobs[i].offlineCheck != true {
      jobs[i].phase = .queued
      task.cancel()
    }
    save()
    schedule()
  }
  func applySettings(_ value: QueueSettings) {
    settings = value
    for (id, task) in running {
      if let i = index(id) { jobs[i].phase = jobs[i].offlineCheck == true ? .paused : .queued }
      task.cancel()
    }
    save()
    schedule()
  }
  private func schedule() {
    for item in jobs
    where running.count < max(1, min(settings.concurrency, 3)) && item.phase == .queued
      && running[item.id] == nil
    {
      running[item.id] = Task { await execute(item) }
    }
  }
  private func execute(_ job: TransferJob, checkOnly: Bool = false) async {
    defer {
      if let token = assertions.removeValue(forKey: job.id) {
        ProcessInfo.processInfo.endActivity(token)
      }
      ports.removeValue(forKey: job.id)
      lastTick.removeValue(forKey: job.id)
      metrics.removeValue(forKey: job.id)
      if let i = index(job.id) { jobs[i].offlineCheck = nil }
      running.removeValue(forKey: job.id)
      save()
      schedule()
    }
    guard index(job.id) != nil, !Task.isCancelled else { return }
    do {
      let input = inputURL(job.id)
      let (raw, m, names) = try await Task.detached { () -> (Data?, TorrentMetadata?, [String]) in
        guard job.magnet == nil else { return (nil, nil, []) }
        let data = try readBoundedFile(input, limit: TorrentMetadata.maxBytes)
        let metadata = try TorrentMetadata(data)
        guard metadata.hash == job.hash else { throw TransferError("保存したメタデータが一致しません。") }
        return (
          data, metadata,
          metadata.files.filter { job.selected.contains($0.id) && !$0.padding }.map(\.storageName)
        )
      }.value
      try Task.checkCancellation()
      guard let i = index(job.id) else { return }
      var port = 0
      if !checkOnly, let first = settings.basePort, (1024...65533).contains(first) {
        guard let free = (first...first + 2).first(where: { !ports.values.contains($0) }) else {
          throw TransferError("待受ポートに空きがありません。")
        }
        port = free
        ports[job.id] = free
      }
      let plan = WorkerPlan(
        hash: job.hash, magnet: job.magnet ?? "", selected: names,
        downBPS: settings.bytesPerSecond(jobKiB: job.downLimit, globalKiB: settings.downKiB),
        upBPS: settings.bytesPerSecond(jobKiB: job.upLimit, globalKiB: settings.upKiB),
        listenPort: port, discovery: settings.discovery, publicMagnet: job.publicMagnet ?? false)
      jobs[i].phase = checkOnly ? .checking : (m == nil ? .metadata : .downloading)
      save()
      if settings.preventSleep {
        assertions[job.id] = ProcessInfo.processInfo.beginActivity(
          options: .idleSystemSleepDisabled, reason: "Suimyaku transfer")
      }
      try await TransferSession.receive(id: job.id, input: raw, plan: plan, rehash: checkOnly) {
        [self] status in
        try await consume(status, job: job, metadata: m)
      }
    } catch {
      if let i = index(job.id), !Task.isCancelled {
        jobs[i].phase = .failed
        if let transfer = error as? TransferError {
          jobs[i].message = transfer.message
        } else if let probe = error as? ProbeError {
          jobs[i].message = "ワーカーとの通信が中断されました（\(probe.rawValue)）。再開すると受信済みデータを確認します。"
        } else {
          let detail = error as NSError
          jobs[i].message = "転送または保存に失敗しました（\(detail.domain) \(detail.code)）。保存先を確認してください。"
        }
      }
    }
  }
  private func consume(_ status: WorkerStatus, job: TransferJob, metadata: TorrentMetadata?)
    async throws -> Bool
  {
    try Task.checkCancellation()
    guard let i = index(job.id) else { return false }
    let staging = try TransferSession.shared.appendingPathComponent(job.id.uuidString.lowercased())
    if status.result == "resolved" {
      let bytes = try StagingDirectory(shared: TransferSession.shared, id: job.id).resolved()
      let parsed = try TorrentMetadata(bytes)
      guard parsed.hash == job.hash else { throw TransferError("MagnetのInfoHashと一致しません。") }
      try bytes.write(to: inputURL(job.id), options: .atomic)
      jobs[i].title = parsed.name
      jobs[i].magnet = nil
      jobs[i].phase = .configure
      jobs[i].selected = Set(parsed.files.filter { !$0.padding }.map(\.id))
      jobs[i].total = parsed.size
      return false
    }
    if status.result == "retryTracker" {
      jobs[i].message = "次の指定トラッカーに接続します。"
      lastTick.removeValue(forKey: job.id)
      return true
    }
    jobs[i].message = nil
    let oldPhase = jobs[i].phase
    guard status.Completed >= 0, status.Completed <= job.total,
      (0...(Int64.max / 4)).contains(status.Downloaded),
      (0...(Int64.max / 4)).contains(status.Uploaded),
      (0...256).contains(status.Peers)
    else { throw ProbeError.reply }
    if status.result == "checked" {
      jobs[i].completed = status.Completed
      jobs[i].phase = .paused
      jobs[i].message =
        "再ハッシュ済み " + ByteCountFormatter.string(fromByteCount: status.Completed, countStyle: .file)
      return false
    }
    if status.result == "checking" { jobs[i].phase = .checking }
    if status.result == "receiving" { jobs[i].phase = .downloading }
    let now = Date()
    let previous = lastTick[job.id] ?? (time: now, down: 0, up: 0)
    let elapsed = max(0.01, now.timeIntervalSince(previous.time))
    let down = max(0, status.Downloaded - previous.down)
    let up = max(0, status.Uploaded - previous.up)
    metrics[job.id] = TransferMetrics(
      down: Int64(Double(down) / elapsed), up: Int64(Double(up) / elapsed), peers: status.Peers,
      peerAddresses: status.PeerAddresses ?? [], trackerHost: status.TrackerHost)
    lastTick[job.id] = (now, status.Downloaded, status.Uploaded)
    jobs[i].completed = status.Completed
    jobs[i].downloaded = min(Int64.max / 2, jobs[i].downloaded + down)
    jobs[i].uploaded = min(Int64.max / 2, jobs[i].uploaded + up)
    if jobs[i].phase == .seeding { jobs[i].seedSeconds += elapsed }
    if status.result == "ready", let metadata {
      if !jobs[i].published {
        guard let bookmark = job.bookmark else { throw TransferError("保存先を選択してください。") }
        var stale = false
        let dest: URL
        do {
          dest = try URL(
            resolvingBookmarkData: bookmark, options: [.withSecurityScope, .withoutUI],
            relativeTo: nil, bookmarkDataIsStale: &stale)
        } catch {
          throw TransferError(
            "保存先へのアクセスを復元できません（\((error as NSError).code)）。フォルダを接続し、保存先を選び直してください。")
        }
        let access = dest.startAccessingSecurityScopedResource()
        defer { if access { dest.stopAccessingSecurityScopedResource() } }
        if stale {
          jobs[i].bookmark = try dest.bookmarkData(
            options: .withSecurityScope, includingResourceValuesForKeys: nil, relativeTo: nil)
        }
        jobs[i].phase = .verifying
        save()
        let root = self.root
        try await Self.export(metadata, job: job, staging: staging, root: root, dest: dest) {
          percent in
          Task { @MainActor in
            self.metrics[job.id, default: TransferMetrics()].verification = percent
          }
        }
        guard let current = index(job.id) else { return false }
        jobs[current].published = true
        save()
        if Task.isCancelled { return false }
      }
      guard let current = index(job.id) else { return false }
      jobs[current].phase = .seeding
      if jobs[current].shouldStopSeeding {
        jobs[current].phase = .complete
        return false
      }
    }
    if oldPhase != self.job(job.id)?.phase || now.timeIntervalSince(lastSave) >= 5 {
      lastSave = now
      save()
    }
    return true
  }
  nonisolated private static func export(
    _ metadata: TorrentMetadata, job: TransferJob, staging: URL, root: URL,
    dest: URL, progress: @Sendable (Double) -> Void
  ) async throws {
    try VerifiedExport.run(
      metadata: metadata, selected: job.selected, staging: staging, privateRoot: root,
      destination: dest, progress: progress)
  }
}
