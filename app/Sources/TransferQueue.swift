import AppKit
import Foundation
import Observation

enum JobPhase: String, Codable {
  case configure = "ファイル選択待ち"
  case queued = "待機中"
  case downloading = "Stagingに受信中"
  case metadata = "メタデータ取得中"
  case verifying = "検証・保存中"
  // Retained for journals written before automatic Staging cleanup.
  case seeding = "シード中"
  case cleanup = "受信データを整理中"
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
  var readyToExport: Bool?
  var stagingCleared: Bool?
  var diagnostics: [String]?
  var message: String?
  var canPause: Bool {
    if published { return stagingCleared == true && phase == .checking }
    return [.queued, .downloading, .metadata, .checking, .verifying].contains(phase)
  }
  var canStart: Bool {
    [.paused, .failed, .configure].contains(phase) && stagingCleared != true
  }
  var canResume: Bool {
    canStart && phase != .configure && (bookmark != nil || magnet != nil)
  }
}

struct QueueSettings: Codable, Equatable {
  static let maxConcurrency = 8
  static func maxFixedBasePort(for concurrency: Int) -> Int {
    65536 - max(1, min(maxConcurrency, concurrency))
  }

  var concurrency = 3
  var basePort: Int?
  var downKiB = 0, upKiB = 0
  var discovery = true, preventSleep = true

  var slots: Int { max(1, min(Self.maxConcurrency, concurrency)) }

  func bytesPerSecond(jobKiB: Int, globalKiB: Int) -> Int {
    let local = min(max(0, jobKiB), 1_000_000) * 1024
    let share = min(max(0, globalKiB), 1_000_000) * 1024 / slots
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
private struct PendingRemoval: Codable {
  let id: UUID
  let staging: Bool
}
private struct Journal: Codable {
  let jobs: [TransferJob]
  let settings: QueueSettings
  let pendingRemovals: [PendingRemoval]?
}

@Observable @MainActor
final class TransferQueue {
  private(set) var jobs: [TransferJob] = []
  var settings = QueueSettings()
  var metrics: [UUID: TransferMetrics] = [:]
  var notice: String?
  private(set) var usageRevision = 0
  var hasWorkers: Bool { !running.isEmpty }
  var activeWorkerCount: Int { running.count }
  var totalDownRate: Int64 { metrics.values.reduce(0) { $0 + $1.down } }
  var totalUpRate: Int64 { metrics.values.reduce(0) { $0 + $1.up } }
  var canPauseAny: Bool { jobs.contains { $0.canPause } }
  var canResumeAny: Bool { jobs.contains { $0.canResume } }
  private var running: [UUID: Task<Void, Never>] = [:]
  @ObservationIgnored private var ports: [UUID: Int] = [:]
  @ObservationIgnored private var assertions: [UUID: NSObjectProtocol] = [:]
  @ObservationIgnored private var lastTick:
    [UUID: (time: SuspendingClock.Instant, down: Int64, up: Int64)] = [:]
  @ObservationIgnored private var loaded = false
  @ObservationIgnored private var lastSave = SuspendingClock.now
  @ObservationIgnored private var journalLock: FileHandle?
  @ObservationIgnored private var pendingRemovals: [PendingRemoval] = []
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
      let fd = open(
        root.appendingPathComponent("queue.lock").path, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC,
        0o600)
      guard fd >= 0 else { throw OperationFailure("queue.open-lock") }
      let lock = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
      guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { throw OperationFailure("queue.lock") }
      let url = root.appendingPathComponent("queue.json")
      if FileManager.default.fileExists(atPath: url.path) {
        let state = try JSONDecoder().decode(Journal.self, from: Data(contentsOf: url))
        jobs = state.jobs
        settings = state.settings
        let liveIDs = Set(jobs.map(\.id))
        pendingRemovals = (state.pendingRemovals ?? []).filter { !liveIDs.contains($0.id) }
        for i in jobs.indices {
          if jobs[i].published {
            // Older journals may have stopped seeding with the original still present.
            if jobs[i].stagingCleared != true {
              jobs[i].phase = .queued
            } else if jobs[i].phase == .checking {
              jobs[i].phase = .complete
            }
            jobs[i].offlineCheck = nil
          } else if jobs[i].offlineCheck == true {
            jobs[i].phase = .paused
            jobs[i].offlineCheck = nil
          } else if [.downloading, .metadata, .seeding, .verifying, .checking].contains(
            jobs[i].phase)
          {
            jobs[i].phase = .queued
          }
        }
      }
      for child in try FileManager.default.contentsOfDirectory(
        at: root, includingPropertiesForKeys: nil)
      {
        let name = child.lastPathComponent
        if name.hasPrefix("verify-"), UUID(uuidString: String(name.dropFirst(7))) != nil {
          try FileManager.default.removeItem(at: child)
        }
      }
      journalLock = lock
      loaded = true
      recoverRemovals()
      schedule()
    } catch { notice = "キューを開けません。保存済みのデータを確認してください。" }
  }
  private func persist() throws {
    guard loaded else { throw TransferError("キューが使用できません。") }
    let journal = Journal(
      jobs: jobs, settings: settings,
      pendingRemovals: pendingRemovals.isEmpty ? nil : pendingRemovals)
    try JSONEncoder().encode(journal).write(
      to: root.appendingPathComponent("queue.json"), options: .atomic)
  }
  func checkpoint() { if loaded { save() } }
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
    let (raw, m) = try await BlockingIO.run { _ in
      let raw = try readBoundedFile(url, limit: TorrentMetadata.maxBytes)
      return (raw, try TorrentMetadata(raw))
    }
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
    guard let i = index(id), running[id] == nil, !jobs[i].published, !selection.isEmpty else {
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
    try Self.validateDestination(folder)
    try VerifiedExport.requireSpace(VerifiedExport.available(folder), bytes: total)
    let shared = try TransferSession.shared
    try FileManager.default.createDirectory(
      at: shared, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    let previousBytes = jobs[i].selected == selection ? jobs[i].completed : 0
    try VerifiedExport.requireSpace(
      VerifiedExport.available(shared), bytes: max(0, total - previousBytes), volume: "Staging")
    guard !FileManager.default.fileExists(atPath: folder.appendingPathComponent(metadata.name).path)
    else {
      throw TransferError("保存先に同名の項目があります。別のフォルダを選んでください。")
    }
    let bookmark = try folder.bookmarkData(
      options: .withSecurityScope, includingResourceValuesForKeys: nil, relativeTo: nil)
    let previous = jobs[i]
    jobs[i].bookmark = bookmark
    jobs[i].destinationName = folder.lastPathComponent
    if jobs[i].selected != selection { jobs[i].readyToExport = nil }
    jobs[i].completed = previousBytes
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
    guard let i = index(id), running[id] == nil, jobs[i].canStart else { return }
    jobs[i].phase = jobs[i].bookmark != nil || jobs[i].magnet != nil ? .queued : .configure
    jobs[i].message = nil
    save()
    schedule()
  }
  func rehash(_ id: UUID) {
    guard let i = index(id), running[id] == nil, jobs[i].bookmark != nil else { return }
    guard running.count < settings.slots else {
      notice = "転送枠が空いてから再ハッシュしてください。"
      return
    }
    jobs[i].offlineCheck = true
    jobs[i].phase = .checking
    jobs[i].message = nil
    save()
    let item = jobs[i]
    running[id] = Task { await execute(item, checkOnly: true) }
  }
  func pause(_ id: UUID) {
    guard let i = index(id), jobs[i].canPause else { return }
    pauseJob(at: i)
    save()
  }
  private func pauseJob(at i: Int) {
    if jobs[i].published {
      jobs[i].phase = .complete
      jobs[i].message = "保存済みファイルの再ハッシュを中止しました。"
    } else {
      jobs[i].phase = .paused
    }
    metrics.removeValue(forKey: jobs[i].id)
    running[jobs[i].id]?.cancel()
  }
  func pauseAll() {
    guard canPauseAny else { return }
    for i in jobs.indices where jobs[i].canPause {
      pauseJob(at: i)
    }
    save()
  }
  func resumeAll() {
    guard canResumeAny else { return }
    for i in jobs.indices where jobs[i].canResume {
      // A cancelled worker may still be exiting. schedule() starts its replacement after teardown.
      jobs[i].phase = .queued
      jobs[i].offlineCheck = nil
      jobs[i].message = nil
    }
    save()
    schedule()
  }
  func revealInFinder(_ id: UUID) {
    guard let job = job(id), let bookmark = job.bookmark else {
      notice = "保存先が設定されていません。"
      return
    }
    var stale = false
    let dest: URL
    do {
      dest = try URL(
        resolvingBookmarkData: bookmark, options: [.withSecurityScope, .withoutUI], relativeTo: nil,
        bookmarkDataIsStale: &stale)
    } catch {
      notice = "保存先を開けません（\((error as NSError).code)）。ドライブの接続を確認してください。"
      return
    }
    guard dest.startAccessingSecurityScopedResource() else {
      notice = "保存先フォルダへのアクセス権を復元できません。"
      return
    }
    defer { dest.stopAccessingSecurityScopedResource() }
    if stale, let i = index(id),
      let refreshed = try? dest.bookmarkData(
        options: .withSecurityScope, includingResourceValuesForKeys: nil, relativeTo: nil)
    {
      jobs[i].bookmark = refreshed
      save()
    }
    if job.published, let m = try? metadata(id) {
      let target = dest.appendingPathComponent(m.name)
      if FileManager.default.fileExists(atPath: target.path) {
        NSWorkspace.shared.activateFileViewerSelecting([target])
        return
      }
    }
    NSWorkspace.shared.activateFileViewerSelecting([dest])
  }
  func prioritize(_ id: UUID) {
    guard let i = index(id) else { return }
    jobs.insert(jobs.remove(at: i), at: 0)
    save()
    schedule()
  }
  func move(fromOffsets source: IndexSet, toOffset destination: Int) {
    let items = source.sorted().map { jobs[$0] }
    var adjusted = destination
    for idx in source.sorted(by: >) {
      if idx < adjusted { adjusted -= 1 }
      jobs.remove(at: idx)
    }
    let target = max(0, min(adjusted, jobs.count))
    jobs.insert(contentsOf: items, at: target)
    save()
    schedule()
  }
  func remove(_ id: UUID, staging: Bool) throws {
    guard running[id] == nil, let i = index(id) else { throw TransferError("停止処理が完了してから削除してください。") }
    let removal = PendingRemoval(id: id, staging: staging)
    let removed = jobs.remove(at: i)
    pendingRemovals.append(removal)
    do { try persist() } catch {
      pendingRemovals.removeLast()
      jobs.insert(removed, at: i)
      throw error
    }
    metrics.removeValue(forKey: id)
    usageRevision += 1
    do { try deleteJobFiles(removal) } catch {
      throw TransferError("ジョブを一覧から削除しました。残った作業ファイルの削除は次回起動時に再試行します。")
    }
    pendingRemovals.removeLast()
    save()
  }
  private func deleteJobFiles(_ removal: PendingRemoval) throws {
    if removal.staging {
      try Self.removeIfPresent(
        TransferSession.shared.appendingPathComponent(removal.id.uuidString.lowercased()))
    }
    try Self.removeIfPresent(inputURL(removal.id))
    try Self.removeIfPresent(ExportReceipt.location(root, removal.id))
  }
  private func recoverRemovals() {
    guard !pendingRemovals.isEmpty else { return }
    pendingRemovals = pendingRemovals.filter { removal in
      do {
        try deleteJobFiles(removal)
        return false
      } catch { return true }
    }
    if !pendingRemovals.isEmpty {
      notice = "削除済みジョブの作業ファイルが残っています。次回起動時に削除を再試行します。"
    }
    save()
  }
  func setLimits(_ id: UUID, down: Int, up: Int) {
    guard let i = index(id), !jobs[i].published else { return }
    jobs[i].downLimit = max(0, down)
    jobs[i].upLimit = max(0, up)
    if let task = running[id], jobs[i].offlineCheck != true,
      [.queued, .metadata, .downloading, .checking].contains(jobs[i].phase)
    {
      jobs[i].phase = .queued
      task.cancel()
    }
    save()
    schedule()
  }
  func applySettings(_ value: QueueSettings) {
    load()
    guard loaded else { return }
    var previous = settings
    previous.preventSleep = value.preventSleep
    settings = value
    settings.concurrency = value.slots
    for (id, task) in running {
      updateAssertion(id)
      if previous != settings, let i = index(id), jobs[i].offlineCheck != true, !jobs[i].published,
        [.queued, .metadata, .downloading, .checking].contains(jobs[i].phase)
      {
        jobs[i].phase = .queued
        task.cancel()
      }
    }
    save()
    schedule()
  }
  private func updateAssertion(_ id: UUID) {
    if settings.preventSleep {
      if assertions[id] == nil {
        assertions[id] = ProcessInfo.processInfo.beginActivity(
          options: .idleSystemSleepDisabled, reason: "Suimyaku transfer")
      }
    } else if let token = assertions.removeValue(forKey: id) {
      ProcessInfo.processInfo.endActivity(token)
    }
  }
  private func schedule() {
    for item in jobs
    where running.count < settings.slots && item.phase == .queued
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
      usageRevision += 1
      save()
      schedule()
    }
    guard index(job.id) != nil, !Task.isCancelled else { return }
    usageRevision += 1
    updateAssertion(job.id)
    do {
      let input = inputURL(job.id)
      let (raw, m, names) = try await BlockingIO.run { _ -> (Data?, TorrentMetadata?, [String]) in
        guard job.magnet == nil else { return (nil, nil, []) }
        let data = try readBoundedFile(input, limit: TorrentMetadata.maxBytes)
        let metadata = try TorrentMetadata(data)
        guard metadata.hash == job.hash else { throw TransferError("保存したメタデータが一致しません。") }
        return (
          data, metadata,
          metadata.files.filter { job.selected.contains($0.id) && !$0.padding }.map(\.storageName)
        )
      }
      try Task.checkCancellation()
      guard let i = index(job.id) else { return }
      if job.published || (job.readyToExport == true && !checkOnly), let m {
        try await finish(job, metadata: m, checkOnly: checkOnly)
        return
      }
      var port = 0
      if !checkOnly, let first = settings.basePort {
        guard (1024...QueueSettings.maxFixedBasePort(for: settings.slots)).contains(first) else {
          throw TransferError("同時転送数に合わせて待受開始ポートを設定し直してください。")
        }
        let available = first..<(first + settings.slots)
        guard let free = available.first(where: { !ports.values.contains($0) }) else {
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
      try await TransferSession.receive(id: job.id, input: raw, plan: plan, rehash: checkOnly) {
        [self] status in
        try await consume(status, job: job, metadata: m)
      }
      try Task.checkCancellation()
      if let current = index(job.id), jobs[current].phase == .verifying, let m {
        jobs[current].readyToExport = true
        try persist()
        try await finish(job, metadata: m, checkOnly: false)
      }
    } catch {
      guard let i = index(job.id) else { return }
      let recheckStaging = VerifiedExport.requiresStagingRecheck(error)
      if recheckStaging, !jobs[i].published {
        jobs[i].readyToExport = nil
        jobs[i].completed = 0
      }
      if !Task.isCancelled || jobs[i].phase == .cleanup {
        let detail: String
        if recheckStaging || error is OperationFailure {
          detail = error.localizedDescription
        } else if let transfer = error as? TransferError {
          detail = transfer.message
        } else if let probe = error as? ProbeError {
          detail = "ワーカー通信（" + probe.rawValue + "）"
        } else {
          let ns = error as NSError
          let domain =
            [NSCocoaErrorDomain, NSPOSIXErrorDomain, NSOSStatusErrorDomain].contains(ns.domain)
            ? ns.domain : "system"
          detail = "処理に失敗しました（" + domain + " " + String(ns.code) + "）。"
        }
        // Never store URLs, tracker query strings, peer addresses or NSError.userInfo.
        let record = Date().ISO8601Format() + " " + jobs[i].phase.rawValue + " " + detail
        jobs[i].diagnostics = Array(((jobs[i].diagnostics ?? []) + [record]).suffix(16))
        jobs[i].message = detail
        jobs[i].phase = .failed
      }
    }
  }

  nonisolated private static func removeIfPresent(_ url: URL) throws {
    do { try FileManager.default.removeItem(at: url) } catch let e as NSError
      where e.domain == NSCocoaErrorDomain && e.code == NSFileNoSuchFileError
    {}
  }

  private static func validateDestination(_ folder: URL) throws {
    let shared = try TransferSession.shared.resolvingSymlinksInPath().standardizedFileURL.path + "/"
    let path = folder.resolvingSymlinksInPath().standardizedFileURL.path + "/"
    guard !path.hasPrefix(shared) else { throw TransferError("保存先にはStagingの外のフォルダを選んでください。") }
    let directory = open(folder.path, O_RDONLY | O_NOFOLLOW | O_DIRECTORY | O_CLOEXEC)
    guard directory >= 0 else { throw OperationFailure("destination.open") }
    close(directory)
  }

  private func finish(_ job: TransferJob, metadata: TorrentMetadata, checkOnly: Bool) async throws {
    guard let i = index(job.id), let bookmark = job.bookmark else {
      throw TransferError("保存先を選択してください。")
    }
    var stale = false
    let dest: URL
    do {
      dest = try URL(
        resolvingBookmarkData: bookmark, options: [.withSecurityScope, .withoutUI], relativeTo: nil,
        bookmarkDataIsStale: &stale)
    } catch {
      throw TransferError(
        "保存先のブックマークを復元できません（" + String((error as NSError).code) + "）。保存先の接続を確認してください。")
    }
    guard dest.startAccessingSecurityScopedResource() else {
      throw TransferError("保存先のブックマークにアクセスできません。保存先の権限を確認してください。")
    }
    defer { dest.stopAccessingSecurityScopedResource() }
    try Self.validateDestination(dest)
    if stale {
      jobs[i].bookmark = try dest.bookmarkData(
        options: .withSecurityScope, includingResourceValuesForKeys: nil, relativeTo: nil)
    }
    let root = self.root
    let stage = try TransferSession.shared.appendingPathComponent(job.id.uuidString.lowercased())
    if job.stagingCleared == true {
      guard checkOnly else { return }
      try await withVerificationProgress(for: job.id, phase: .checking) { check, progress in
        guard let receipt = try ExportReceipt.read(ExportReceipt.location(root, job.id)),
          receipt.selected == job.selected
        else { throw TransferError("保存時の検証記録がありません。") }
        let fd = open(dest.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw OperationFailure("verify.open-destination") }
        defer { close(fd) }
        try receipt.verifyOutput(metadata, parent: fd, check: check, progress: progress)
      }
      try Task.checkCancellation()
      if let current = index(job.id) {
        jobs[current].phase = .complete
        jobs[current].message = "保存済みファイルのSHA-256が一致しました。"
      }
      return
    }
    jobs[i].phase = .verifying
    save()
    try await withVerificationProgress(for: job.id, phase: .verifying) { check, progress in
      try VerifiedExport.run(
        metadata: metadata, selected: job.selected, staging: stage, privateRoot: root,
        destination: dest, id: job.id, legacyPublished: job.published, check: check,
        progress: progress)
    }
    // Once rename has committed, finish this transaction even if pause races it.
    guard let current = index(job.id) else { return }
    jobs[current].published = true
    jobs[current].completed = job.total
    jobs[current].phase = .cleanup
    try persist()
    try await withCheckedThrowingContinuation { (done: CheckedContinuation<Void, Error>) in
      DispatchQueue.global(qos: .utility).async {
        done.resume(with: Result { try Self.removeIfPresent(stage) })
      }
    }
    if let current = index(job.id) {
      jobs[current].stagingCleared = true
      jobs[current].phase = .complete
      jobs[current].message = nil
      try persist()
    }
  }

  private func withVerificationProgress(
    for id: UUID, phase: JobPhase,
    _ operation: @escaping @Sendable (BlockingIO.Check, @Sendable (Double) -> Void) throws -> Void
  ) async throws {
    let (updates, sender) = AsyncStream<Double>.makeStream(bufferingPolicy: .bufferingNewest(1))
    try await withThrowingTaskGroup(of: Void.self) { group in
      group.addTask {
        defer { sender.finish() }
        try await BlockingIO.run { check in
          try operation(check) { fraction in sender.yield(fraction) }
        }
      }
      for await fraction in updates where job(id)?.phase == phase {
        metrics[id, default: TransferMetrics()].verification = fraction
      }
      try await group.waitForAll()
    }
  }

  private func consume(_ status: WorkerStatus, job: TransferJob, metadata: TorrentMetadata?)
    async throws -> Bool
  {
    try Task.checkCancellation()
    guard let i = index(job.id) else { return false }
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
      metrics.removeValue(forKey: job.id)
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
      jobs[i].readyToExport = status.Completed == job.total
      jobs[i].phase = .paused
      jobs[i].message =
        "再ハッシュ済み " + ByteCountFormatter.string(fromByteCount: status.Completed, countStyle: .file)
      return false
    }
    if status.result == "checking" { jobs[i].phase = .checking }
    if status.result == "receiving" { jobs[i].phase = .downloading }
    let now = SuspendingClock.now
    let previous = lastTick[job.id]
    let interval = previous?.time.duration(to: now).components
    let elapsed = interval.map { Double($0.seconds) + Double($0.attoseconds) / 1e18 } ?? 0
    let down = max(0, status.Downloaded - (previous?.down ?? 0))
    let up = max(0, status.Uploaded - (previous?.up ?? 0))
    func rate(_ delta: Int64) -> Int64 {
      elapsed < 0.25 ? 0 : Int64(min(Double(Int64.max / 2), Double(delta) / elapsed))
    }
    metrics[job.id] = TransferMetrics(
      down: rate(down), up: rate(up), peers: status.Peers,
      peerAddresses: status.PeerAddresses ?? [], trackerHost: status.TrackerHost)
    lastTick[job.id] = (now, status.Downloaded, status.Uploaded)
    jobs[i].completed = status.Completed
    jobs[i].downloaded = min(Int64.max / 2, jobs[i].downloaded + down)
    jobs[i].uploaded = min(Int64.max / 2, jobs[i].uploaded + up)
    if status.result == "ready" {
      guard metadata != nil, status.Completed == job.total else { throw ProbeError.reply }
      metrics.removeValue(forKey: job.id)
      jobs[i].phase = .verifying
      save()
      return false
    }
    if oldPhase != jobs[i].phase || lastSave.duration(to: now) >= .seconds(5) {
      lastSave = now
      save()
    }
    return true
  }
}
