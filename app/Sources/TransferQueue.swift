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
  case cleanup = "受信データを整理中"
  case checking = "再ハッシュ中"
  case paused = "一時停止"
  case complete = "完了"
  case failed = "停止"
}

struct TransferJob: Identifiable, Codable, Sendable, Equatable {
  var id = UUID()
  // A btmh-only Magnet retains its 256-bit pin when it resolves to a
  // hybrid and adopts the same canonical key as an imported .torrent.
  var hash: String
  var hybridV2Hash: String?
  var title: String
  var magnet: String?
  // Adding btih to a pending btmh must not switch the original swarm.
  // New dual-topic and legacy links keep their v1 lookup by default.
  var keepV2Lookup: Bool?
  var workerHash: String {
    if magnet != nil, keepV2Lookup == true, let hybridV2Hash { return hybridV2Hash }
    return hash
  }

  var magnetRetryAt: Date?
  var magnetRetryMinutes: Int?

  var v2Identity: String? { hash.utf8.count == 64 ? hash : hybridV2Hash }

  func overlaps(_ magnet: MagnetInput) -> Bool {
    hash == magnet.hash || (magnet.v2Hash != nil && v2Identity == magnet.v2Hash)
  }

  mutating func adoptIdentity(_ metadata: TorrentMetadata) {
    keepV2Lookup = nil
    hash = metadata.hash
    hybridV2Hash = metadata.isV2Only ? nil : metadata.v2Hash
  }

  // Only a scheduled retry carries the previous delay into the next search.
  mutating func scheduleMagnetRetry(after previousMinutes: Int?, now: Date = Date()) {
    let minutes = switch previousMinutes {
    case 10: 20
    case 20: 40
    case 40, 60: 60
    default: 10
    }
    phase = .queued
    magnetRetryMinutes = minutes
    magnetRetryAt = now.addingTimeInterval(TimeInterval(minutes * 60))
    message = nil
  }

  var publicMagnet: Bool?
  var autoReceiveAll: Bool? // Missing on older Magnets: keep manual selection.
  var offlineCheck: Bool?
  var bookmark: Data?
  var destinationName: String?
  var outputName: String?
  var destinationIdentity: FileIdentity?
  var previousExports: [PreviousExport]?
  var destinationMount: String?
  var waitingForVolume: Bool?
  var stagingSize: Int64?
  var outputReservation: Int64?
  var startedAt: Date?
  var lastReceivedAt: Date?
  var selectableCount: Int?
  var selected: Set<Int> = []
  var total: Int64 = 0
  var phase: JobPhase = .configure {
    didSet {
      if phase != .failed { failureStage = nil }
      magnetRetryAt = nil
      magnetRetryMinutes = nil
    }
  }
  var failureStage: FailureStage?
  var priority: QueuePriority?
  var published = false
  var downLimit = 0, upLimit = 0
  var completed: Int64 = 0, uploaded: Int64 = 0, downloaded: Int64 = 0
  var readyToExport: Bool?
  var stagingCleared: Bool?
  var exportSummary: ExportSummary?
  var diagnostics: [String]?
  var message: String?
  var partialSelection: Bool {
    guard let selectableCount, !selected.isEmpty else { return false }
    return selected.count < selectableCount
  }
  var canRevealStaging: Bool {
    guard magnet == nil, !published, stagingCleared != true else { return false }
    switch phase {
    case .downloading, .checking, .paused, .failed, .verifying: return true
    case .queued: return completed > 0 || downloaded > 0
    default: return false
    }
  }
  var canPlanSeed: Bool {
    !partialSelection && !published && magnet == nil && bookmark != nil && total > 0 && !selected.isEmpty && offlineCheck != true
      && [.queued, .checking, .downloading, .verifying].contains(phase)
  }
  var canSeed: Bool {
    !partialSelection && published && phase == .complete && stagingCleared == true && bookmark != nil && magnet == nil
      && total > 0 && !selected.isEmpty
  }
  var canPause: Bool {
    if published { return stagingCleared == true && (phase == .checking || phase == .seeding) }
    return [.queued, .downloading, .metadata, .checking, .verifying].contains(phase)
  }
  var canStart: Bool {
    [.paused, .failed, .configure].contains(phase) && stagingCleared != true
  }
  var canResume: Bool {
    canStart && phase != .configure && (bookmark != nil || magnet != nil)
  }
}

enum PeerEncryption: String, Codable, CaseIterable, Sendable {
  case enabled, required, disabled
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
  var peerEncryption: PeerEncryption = .enabled
  var socks5Enabled = false
  var socks5Port: UInt16 = 1080
  var daily: DailyBandwidth?
  var reduceUpdates = false
  var connectionLoad: ConnectionLoad = .standard

  var activeProxyPort: UInt16 { socks5Enabled ? socks5Port : 0 }
  var allowDiscovery: Bool { discovery && !socks5Enabled }

  func requiresReconnect(from old: Self) -> Bool {
    slots != old.slots || basePort != old.basePort || discovery != old.discovery
      || peerEncryption != old.peerEncryption || activeProxyPort != old.activeProxyPort
  }

  var slots: Int { max(1, min(Self.maxConcurrency, concurrency)) }

  // Rate 0 means unlimited. At most eight jobs share a minimum nonzero budget of 1024 B/s.
  static func bandwidthShares(globalKiB: Int, capsKiB: [Int]) -> [Int] {
    func bytes(_ value: Int) -> Int { min(max(0, value), 1_000_000) * 1024 }
    var budget = bytes(globalKiB)
    var shares = capsKiB.map(bytes)
    guard budget > 0 else { return shares }
    // Satisfy small individual limits first, then split the remaining budget evenly.
    var count = shares.count
    for cap in shares.filter({ $0 > 0 }).sorted() {
      guard cap < budget / count else { break }
      budget -= cap
      count -= 1
    }
    guard count > 0 else { return shares }
    let fair = budget / count
    for index in shares.indices where shares[index] == 0 || shares[index] > fair {
      shares[index] = fair
    }
    return shares
  }
}

// Only pre-v0.5 journals omit the policy. Never turn an unrecognized value
// (including null) into permission to fall back to plaintext.
extension QueueSettings {
  init(from decoder: Decoder) throws {
    let values = try decoder.container(keyedBy: CodingKeys.self)
    concurrency = try values.decode(Int.self, forKey: .concurrency)
    basePort = try values.decodeIfPresent(Int.self, forKey: .basePort)
    downKiB = try values.decode(Int.self, forKey: .downKiB)
    upKiB = try values.decode(Int.self, forKey: .upKiB)
    discovery = try values.decode(Bool.self, forKey: .discovery)
    preventSleep = try values.decode(Bool.self, forKey: .preventSleep)
    daily = try values.decodeIfPresent(DailyBandwidth.self, forKey: .daily)
    guard daily?.valid != false else { throw TransferError("時間帯別の設定が不正です。") }
    connectionLoad = try values.decodeIfPresent(ConnectionLoad.self, forKey: .connectionLoad) ?? .standard
    reduceUpdates = try values.decodeIfPresent(Bool.self, forKey: .reduceUpdates) ?? false
    if values.contains(.socks5Enabled) || values.contains(.socks5Port) {
      socks5Enabled = try values.decode(Bool.self, forKey: .socks5Enabled)
      socks5Port = try values.decode(UInt16.self, forKey: .socks5Port)
      guard socks5Port > 0 else { throw TransferError("SOCKS5のポートが不正です。") }
    }
    if values.contains(.peerEncryption) {
      peerEncryption = try values.decode(PeerEncryption.self, forKey: .peerEncryption)
    }
  }
}

struct TransferMetrics: Equatable {
  var down: Int64 = 0, up: Int64 = 0
  var peers = 0
  var pendingLayers: Int?
  var verification = 0.0
  var performance: WorkerPerformance?
  var peerAddresses: [String] = []
  var trackerHost: String?
  var trackerState: String?
  var exportStage: ExportStage?
  var saveEstimate: SaveEstimate?
  var idleSince: SuspendingClock.Instant?
  var waitingSeconds: Int64?
  var seedMinutes: Int64?

  // Use the existing worker samples. A zero rounded rate can still mean data arrived.
  mutating func updateWait(previous: Self?, received: Int64, now: SuspendingClock.Instant) {
    guard received == 0 else { idleSince = nil; waitingSeconds = nil; return }
    let start = previous?.idleSince ?? now
    idleSince = start
    let seconds = start.duration(to: now).components.seconds
    waitingSeconds = seconds < 6 ? nil : (seconds < 60 ? seconds : seconds / 60 * 60)
  }
}
@Observable @MainActor
final class TransferQueue {
  private(set) var jobs: [TransferJob] = []
  var settings = QueueSettings()
  private(set) var history: [DownloadRecord] = []
  private(set) var totals = SessionTotals()
  private(set) var speeds: [UUID: SpeedSeries] = [:]
  // Only high-frequency progress notifications are coalesced. The model,
  // journal and control plane always read the latest values.
  @ObservationIgnored private var windowVisible = true
  @ObservationIgnored private var peerDetailID: UUID?
  @ObservationIgnored private var peerSession: UInt64 = 0
  @ObservationIgnored private var lastDisplay = SuspendingClock.now
  private struct DisplayChanges: OptionSet {
    let rawValue: UInt8
    static let progress = Self(rawValue: 1)
    static let metrics = Self(rawValue: 2)
    static let speeds = Self(rawValue: 4)
  }
  @ObservationIgnored private var displayPending: DisplayChanges = []

  func setPresentation(visible: Bool, peerDetail: UUID?) {
    if windowVisible && !visible { lastDisplay = .now }
    if visible && !windowVisible { for poll in polls.values { poll.resumePolling() } }
    windowVisible = visible
    let next = visible ? peerDetail : nil
    if next != peerDetailID {
      // A brief A → B → A can occur entirely inside one worker exchange.
      // Invalidate that reply and start fresh counters even if B never polled.
      peerSession &+= 1
      let previous = peerDetailID
      peerDetailID = next
      if let previous {
        if var old = metrics[previous] {
          old.performance = nil
          old.peerAddresses = []
          metrics[previous] = old
        }
        polls[previous]?.request()
      }
      if let next { polls[next]?.request() }
    }
    if visible { flushDisplay() }
  }

  func wantsPeers(_ id: UUID) -> Bool { peerDetailID == id }

  private func flushDisplay() {
    let changes = displayPending
    displayPending = []
    if changes.contains(.progress) {
      withMutation(keyPath: \.jobs) {}
      withMutation(keyPath: \.totals) {}
    }
    if changes.contains(.metrics) { withMutation(keyPath: \.metrics) {} }
    if changes.contains(.speeds) { withMutation(keyPath: \.speeds) {} }
  }

  private func publishProgress(
    now: SuspendingClock.Instant, jobsChanged: Bool = false, metricsChanged: Bool = true,
    graphChanged: Bool = false
  ) {
    if jobsChanged { displayPending.insert(.progress) }
    if metricsChanged { displayPending.insert(.metrics) }
    if graphChanged { displayPending.insert(.speeds) }
    guard !displayPending.isEmpty else { return }

    // Workers poll every 800 ms. Piggyback batched display updates on those
    // polls instead of waking a timer per job. Phase changes bypass this path.
    let interval: Duration
    if !windowVisible { interval = .seconds(5) }
    else if settings.reduceUpdates { interval = .seconds(2) }
    else if running.count > 1 { interval = .milliseconds(400) }
    else { interval = .zero }
    if lastDisplay.duration(to: now) >= interval {
      lastDisplay = now
      flushDisplay()
    }
  }

  var metrics: [UUID: TransferMetrics] = [:]
  var notice: String?
  private(set) var usageRevision = 0
  private(set) var metadataRevision = 0
  @ObservationIgnored private var supplementing = Set<UUID>()
  var seedingOnly: Bool {
    !running.isEmpty && running.keys.allSatisfy { job($0)?.phase == .seeding }
  }
  var hasWorkers: Bool { !running.isEmpty }
  var activeWorkerCount: Int { running.count }
  var totalDownRate: Int64 { metrics.values.reduce(0) { $0 + min(Int64.max - $0, $1.down) } }
  var totalUpRate: Int64 { metrics.values.reduce(0) { $0 + min(Int64.max - $0, $1.up) } }
  var canPauseAny: Bool { jobs.contains { $0.canPause } }
  var canResumeAny: Bool { jobs.contains { $0.canResume } }
  var completedRemovableIDs: Set<UUID> {
    Set(jobs.lazy.filter {
      $0.published && $0.phase == .complete && $0.stagingCleared == true && self.running[$0.id] == nil
    }.map(\.id))
  }
  private var running: [UUID: Task<Void, Never>] = [:]
  @ObservationIgnored private var automaticMagnet: UUID?
  @ObservationIgnored private var magnetWake: Task<Void, Never>?
  private var networkJobs = Set<UUID>()
  @ObservationIgnored private var reservations = BandwidthReservations()
  @ObservationIgnored private var downloadDemand: [UUID: BandwidthDemand] = [:]
  @ObservationIgnored private var uploadDemand: [UUID: BandwidthDemand] = [:]
  @ObservationIgnored private var ports: [UUID: Int] = [:]
  @ObservationIgnored private var assertions: [UUID: NSObjectProtocol] = [:]
  @ObservationIgnored private var lastTick: [UUID: TransferTicks] = [:]
  @ObservationIgnored private var polls: [UUID: WorkerPoll] = [:]
  @ObservationIgnored private(set) var loaded = false
  #if SUIMYAKU_CHECKS
    @ObservationIgnored var onReceive: ((UUID) -> Void)?
    @ObservationIgnored var magnetFixture: Data?
    @ObservationIgnored var simulateMetadataTimeout = false
    @ObservationIgnored var seedPollFixture: WorkerStatus?
    func consumeFixture(_ status: WorkerStatus, job: TransferJob) async throws -> Bool {
      try await consume(status, job: job, metadata: nil)
    }
  #endif
  @ObservationIgnored var onEvent: ((UUID, TransferEvent) -> Void)?
  @ObservationIgnored private var capacityRevision = 0
  @ObservationIgnored private var connectionMonitor: ConnectionMonitor?
  @ObservationIgnored private var recovery = ConnectionRecovery()
  @ObservationIgnored private var volumeMonitor: VolumeMonitor?
  @ObservationIgnored private var finderTask: Task<Void, Never>?
  @ObservationIgnored private var lastSave = SuspendingClock.now
  @ObservationIgnored private var journalLock: FileHandle?
  @ObservationIgnored private var pendingRemovals: [PendingRemoval] = []
  let root: URL
  private let writer: JournalWriter
  init(root: URL? = nil) {
    let directory =
      root
      ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
      .appendingPathComponent("Suimyaku/Transfers")
    self.root = directory
    writer = JournalWriter(root: directory)
  }
  isolated deinit { magnetWake?.cancel() }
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
      if ownsSharedStaging { try StagingDirectory.migrate(in: TransferSession.shared) }
      var interrupted = 0
      let url = root.appendingPathComponent("queue.json")
      if FileManager.default.fileExists(atPath: url.path) {
        let state = try JSONDecoder().decode(Journal.self, from: Data(contentsOf: url))
        needsMigration = ownsSharedStaging && state.privateStaging != true
          && (state.jobs.contains { $0.stagingCleared != true } || !(state.pendingRemovals ?? []).isEmpty)
        jobs = state.jobs
        settings = state.settings
        history = state.history ?? []
        let liveIDs = Set(jobs.map(\.id))
        pendingRemovals = (state.pendingRemovals ?? []).filter { !liveIDs.contains($0.id) }
        for i in jobs.indices {
          let id = jobs[i].id
          // Pre-0.9.9 journals only kept a pending hybrid's v2 pin in its URI.
          if let raw = jobs[i].magnet, let link = try? MagnetInput(raw), link.hash == jobs[i].hash {
            jobs[i].hybridV2Hash = link.hybridV2Hash
          }
          if jobs[i].interruptIfActive(state.active?.first { $0.id == id }) {
            interrupted += 1
            continue
          }
          if jobs[i].published {
            if jobs[i].phase == .failed { continue }
            // Older journals may have stopped seeding with the original still present.
            if jobs[i].stagingCleared != true {
              jobs[i].phase = jobs[i].waitingForVolume == true ? .paused : .queued
            } else if jobs[i].phase == .checking || jobs[i].phase == .seeding {
              if jobs[i].phase == .seeding { jobs[i].message = nil }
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
      if interrupted > 0 {
        notice = "前回の終了時に処理中だったジョブを\(interrupted)件停止しました。各ジョブの「診断」で最後の工程を確認できます。"
        save()
      }
      if !needsMigration { recoverRemovals() }
      volumeMonitor = VolumeMonitor(wake: { [weak self] in
        guard let self else { return }
        resumeMountedJobs()
        schedule()
        connectionChanged(available: connectionMonitor?.offline == false)
      }) { [weak self] url, mounted in
        if mounted { self?.resumeMountedJobs() } else { self?.pauseForUnmount(url) }
      }
      resumeMountedJobs()
      schedule()
    } catch ProbeError.staging {
      notice = "旧版の一時ファイルを整理できません。Stagingのアクセス権を確認してから再起動してください。"
    } catch { notice = "キューを開けません。保存済みのデータを確認してください。" }
  }
  private func snapshot(cleanExit: Bool = false) throws -> Journal {
    guard loaded else { throw TransferError("キューが使用できません。") }
    return Journal(
      jobs: jobs, settings: settings,
      pendingRemovals: pendingRemovals.isEmpty ? nil : pendingRemovals,
      active: cleanExit || running.isEmpty ? nil : running.keys.map {
        ActiveTransfer(id: $0, metrics: metrics[$0])
      }, privateStaging: !needsMigration, history: history.isEmpty ? nil : history)
  }
  private func persist(cleanExit: Bool = false) throws {
    try writer.commit(snapshot(cleanExit: cleanExit))
  }
  private func saveProgress() async {
    do { try await writer.progress(snapshot()) }
    catch { notice = "進捗の保存に失敗しました。" }
  }
  func checkpoint() {
    guard loaded else { return }
    do { try persist(cleanExit: !hasWorkers) } catch { notice = "キューの保存に失敗しました。" }
  }
  private func save() { do { try persist() } catch { notice = "キューの保存に失敗しました。" } }
  private func index(_ id: UUID) -> Int? { jobs.firstIndex { $0.id == id } }
  func job(_ id: UUID?) -> TransferJob? { jobs.first { $0.id == id } }
  func inputURL(_ id: UUID) -> URL { root.appendingPathComponent(id.uuidString + ".torrent") }
  // Both the inspector and the worker preparation path already parsed and
  // authenticated info. Persist a newly learned alias on the journal FIFO.
  private func learnMetadata(_ metadata: TorrentMetadata, at i: Int) async throws {
    if jobs[i].selectableCount == nil { jobs[i].selectableCount = metadata.selectableFiles.count }
    guard jobs[i].magnet == nil, jobs[i].hybridV2Hash == nil, !metadata.isV2Only,
      let alias = metadata.v2Hash else { return }
    let id = jobs[i].id
    jobs[i].hybridV2Hash = alias
    await saveProgress()
    try Task.checkCancellation()
    guard job(id)?.hybridV2Hash == alias else { throw CancellationError() }
  }

  func metadata(_ id: UUID) async throws -> TorrentMetadata {
    guard let expected = job(id)?.hash else { throw TransferError("ジョブが見つかりません。") }
    let url = inputURL(id)
    let metadata = try await BlockingIO.run { check in
      let bytes = try readBoundedFile(url, limit: TorrentMetadata.maxBytes)
      try check()
      return try TorrentMetadata(bytes, allowMissingLayers: true, check: check)
    }
    try Task.checkCancellation()
    guard let current = job(id), current.hash == metadata.hash, expected == metadata.hash,
      current.hybridV2Hash == nil || current.hybridV2Hash == metadata.v2Hash else {
      throw TransferError("保存されたメタデータが一致しません。")
    }
    if let i = index(id) { try await learnMetadata(metadata, at: i) }
    return metadata
  }
  func exportReceipt(_ id: UUID) async throws -> ExportReceipt? {
    guard let item = job(id), item.published else { return nil }
    let url = ExportReceipt.location(root, id)
    let receipt = try await BlockingIO.run { _ -> ExportReceipt? in
      guard let saved = try ExportReceipt.read(url, allowInvalid: true),
        saved.final != nil, saved.hash == item.hash, saved.selected == item.selected,
        (saved.outputName ?? item.title) == (item.outputName ?? item.title),
        Set(saved.digests.keys) == item.selected, saved.digests.values.allSatisfy({
          $0.utf8.count == 64 && $0.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
        })
      else { return nil }
      return saved
    }
    try Task.checkCancellation()
    guard job(id)?.published == true else { return nil }
    return receipt
  }
  func isRunning(_ id: UUID) -> Bool { running[id] != nil }
  // Only the primary app has an authoritative queue for this account's Staging.
  private var ownsSharedStaging: Bool { Bundle.main.bundleIdentifier == "dev.suimyaku.app" }
  private(set) var needsMigration = false
  private(set) var cleaningStaging = false
  private var terminating = false
  var canCleanStaging: Bool { loaded && ownsSharedStaging && !hasWorkers && !cleaningStaging && !terminating }
  func migrateStaging(_ old: URL?) async throws -> String? {
    guard canCleanStaging else { throw TransferError("転送と整理が停止してからお試しください。") }
    cleaningStaging = true
    defer { cleaningStaging = false; schedule() }
    var report: StagingDirectory.Migration?
    if let old {
      defer { usageRevision += 1 }
      report = try await BlockingIO.run { check in
        let access = old.startAccessingSecurityScopedResource()
        defer { if access { old.stopAccessingSecurityScopedResource() } }
        guard old.resolvingSymlinksInPath().standardizedFileURL.path == (try TransferSession.legacy.resolvingSymlinksInPath().standardizedFileURL.path)
        else { throw TransferError("ホームの Library/SuimyakuStaging を選択してください。") }
        return try StagingDirectory.relocate(from: old, to: TransferSession.shared, check: check)
      }
    }
    let previousJobs = jobs
    let previous = needsMigration
    for i in jobs.indices where jobs[i].stagingCleared != true && jobs[i].magnet == nil {
      guard old == nil || report?.unknown.contains(jobs[i].id) == true else { continue }
      if !jobs[i].published {
        jobs[i].readyToExport = nil
        jobs[i].completed = 0
      }
      if jobs[i].phase == .queued { jobs[i].phase = .paused }
      if jobs[i].published || report != nil {
        jobs[i].waitingForVolume = nil
        jobs[i].message = "旧版の受信データを引き継いでいません。再開前にStagingから移行してください。"
      }
    }
    needsMigration = false
    do { try persist() } catch { jobs = previousJobs; needsMigration = previous; throw error }
    recoverRemovals()
    if old != nil { resumeMountedJobs() }
    return report?.summary
  }

  func prepareToQuit() {
    terminating = true
    magnetWake?.cancel()
    for task in running.values { task.cancel() }
  }
  func waitForQuit() async {
    let deadline = ContinuousClock.now + .seconds(6)
    while (hasWorkers || cleaningStaging) && ContinuousClock.now < deadline {
      try? await Task.sleep(for: .milliseconds(50))
    }
  }
  func discardStaging(_ item: StagingDirectory.Usage) async throws {
    guard canCleanStaging, !needsMigration, job(item.id) == nil else { throw ProbeError.staging }
    cleaningStaging = true
    defer { cleaningStaging = false; schedule() }
    let protected = Set(jobs.map(\.id))
    try await BlockingIO.run { _ in
      try StagingDirectory.discard(item, in: TransferSession.shared, protected: protected)
    }
    usageRevision += 1
  }
  func importTorrent(_ url: URL, forMagnet target: UUID? = nil) async throws -> UUID {
    let access = url.startAccessingSecurityScopedResource()
    defer { if access { url.stopAccessingSecurityScopedResource() } }
    guard loaded else { throw TransferError("キューが使用できません。") }
    let temp = root.appendingPathComponent("verify-" + UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: temp) }
    let (m, selection, incoming) = try await BlockingIO.run { check in
      let raw = try readBoundedFile(url, limit: TorrentMetadata.maxBytes)
      let parsed = try TorrentMetadata(raw, allowMissingLayers: false, check: check)
      let selection = Set(parsed.files.lazy.filter { !$0.padding }.map(\.id))
      try check()
      try DurableFile.replace(raw, at: temp, exclusive: true)
      return (parsed, selection, raw)
    }
    try Task.checkCancellation()
    let canonical = jobs.firstIndex { $0.hash == m.hash }
    let pendingV2 = jobs.firstIndex { m.v2Hash != nil && $0.v2Identity == m.v2Hash }
    // The picker may have stayed open while metadata arrived or the job was removed.
    if let target {
      guard let item = job(target), item.magnet != nil else {
        throw TransferError("このMagnetの取得待ちは終了しました。一覧で転送状況を確認してください。")
      }
      guard let match = canonical ?? pendingV2, jobs[match].id == target else {
        throw TransferError("選択したMagnetとInfoHashが一致しません。同じ配布のTorrentファイルを選んでください。")
      }
    }
    if let canonical, let pendingV2, canonical != pendingV2 {
      throw TransferError("両方のInfoHashに別々のジョブがあります。追加済みのジョブを確認してください。")
    }
    if let i = canonical ?? pendingV2 {
      let id = jobs[i].id
      if let pending = jobs[i].magnet {
        try MagnetInput(pending).validate(m)
        try DurableFile.publish(temp, at: inputURL(id), exclusive: false)
        let previous = jobs[i]
        jobs[i].adoptIdentity(m)
        jobs[i].magnet = nil
        jobs[i].autoReceiveAll = nil
        jobs[i].phase = .configure
        jobs[i].title = m.name
        jobs[i].selectableCount = selection.count
        jobs[i].selected = selection
        jobs[i].total = m.selectableBytes
        jobs[i].message = nil
        do { try persist() } catch { jobs[i] = previous; throw error }
        running[id]?.cancel()
        schedule()
      } else {
        try await supplementMetadata(id, metadata: m, incoming: incoming, temp: temp)
      }
      return id
    }
    var job = TransferJob(
      hash: m.hash, title: m.name, selectableCount: selection.count, selected: selection,
      total: m.selectableBytes)
    job.adoptIdentity(m)
    try DurableFile.publish(temp, at: inputURL(job.id), exclusive: true)
    do { try add(job) } catch {
      try? FileManager.default.removeItem(at: inputURL(job.id))
      throw error
    }
    return job.id
  }

  private func supplementMetadata(_ id: UUID, metadata: TorrentMetadata, incoming: Data, temp: URL)
    async throws
  {
    guard supplementing.insert(id).inserted else { throw TransferError("メタデータを更新中です。") }
    defer { supplementing.remove(id) }
    let target = inputURL(id)
    let updated = try await BlockingIO.run { check in
      let old = try readBoundedFile(target, limit: TorrentMetadata.maxBytes)
      guard let merged = try metadata.supplement(old, from: incoming, check: check) else { return false }
      try check()
      try DurableFile.replace(merged, at: temp)
      return true
    }
    try Task.checkCancellation()
    guard let i = index(id), jobs[i].magnet == nil else { throw TransferError("ジョブが見つかりません。") }
    guard updated else { return }
    let previous = jobs[i]
    guard !terminating, !cleaningStaging, !needsMigration, previous.offlineCheck != true,
      ![.verifying, .cleanup, .seeding].contains(previous.phase),
      !(previous.published && running[id] != nil)
    else { throw TransferError("実行中の検証・保存・シードなどが終わってから、もう一度追加してください。") }

    // Invalidate a v1-only shortcut before the atomic rename. A crash between
    // commits can only cause an extra recheck. Never wake a paused job.
    let restart = running[id] != nil && [.queued, .checking, .downloading].contains(previous.phase)
    if restart { jobs[i].phase = .queued }
    if !previous.published { jobs[i].readyToExport = nil }
    do {
      try persist()
    } catch {
      jobs[i] = previous
      throw error
    }
    // The worker gets immutable metadata over IPC. Its existing slot remains
    // occupied until execute finishes teardown and schedules the new session.
    defer {
      if restart { running[id]?.cancel() }
      schedule()
    }
    try DurableFile.publish(temp, at: target, exclusive: false)
    metadataRevision += 1
  }

  func importMagnet(
    _ raw: String, publicDiscovery: Bool = false, folder: URL? = nil,
    expectedDestination: FileIdentity? = nil, autoReceiveAll: Bool = false
  ) async throws -> UUID {
    guard loaded else { throw TransferError("キューが使用できません。") }
    let magnet = try MagnetInput(raw)
    func existingID(_ id: UUID) async throws -> UUID {
      if magnet.v2Hash != nil { try magnet.validate(await metadata(id)) }
      return id
    }
    if let known = jobs.first(where: { $0.overlaps(magnet) && $0.magnet == nil }) {
      return try await existingID(known.id)
    }
    var destination: (Data, FileIdentity, String?)?
    if let folder {
      destination = try await BlockingIO.run { _ in
        let access = folder.startAccessingSecurityScopedResource()
        defer { if access { folder.stopAccessingSecurityScopedResource() } }
        try Self.validateDestination(folder)
        let identity = try DestinationVolume.identity(folder)
        if let expectedDestination, !expectedDestination.matches(identity) { throw DestinationUnavailable() }
        let data = try folder.bookmarkData(options: .withSecurityScope,
          includingResourceValuesForKeys: nil, relativeTo: nil)
        let mount = try folder.resourceValues(forKeys: [.volumeURLKey]).volume?.standardizedFileURL.path
        return (data, identity, mount)
      }
      try Task.checkCancellation()
    }
    // Recheck both topics after resolving a destination. A combined link
    // cannot choose between two previously independent jobs and their settings.
    let matches = jobs.indices.filter { jobs[$0].overlaps(magnet) }
    guard matches.count <= 1 else {
      throw TransferError("両方のInfoHashに別々のジョブがあります。追加済みのジョブを確認してください。")
    }
    let existing = matches.first
    if let existing {
      let previous = jobs[existing]
      guard let old = previous.magnet else { return try await existingID(previous.id) }
      let pinned = try MagnetInput(old)
      if let a = pinned.v1Hash, let b = magnet.v1Hash, a != b {
        throw TransferError("追加済みのMagnetとv1のInfoHashが一致しません。")
      }
      if let a = pinned.v2Hash, let b = magnet.v2Hash, a != b {
        throw TransferError("追加済みのMagnetとv2のInfoHashが一致しません。")
      }
      // A subset must never replace a stronger link. For a new second
      // pin, retain the original trackers, permissions and paused state.
      if pinned.hybridV2Hash != magnet.hybridV2Hash {
        guard let alias = magnet.hybridV2Hash else { return previous.id }
        let combined = try magnet.addMissingTopic(to: old, previous: pinned)
        jobs[existing].keepV2Lookup = pinned.v1Hash == nil ? true : nil
        jobs[existing].magnet = combined
        jobs[existing].hash = magnet.hash
        jobs[existing].hybridV2Hash = alias
        if previous.phase == .metadata { jobs[existing].phase = .queued }
        do { try persist() } catch { jobs[existing] = previous; throw error }
        running[previous.id]?.cancel()
        schedule()
        return previous.id
      }
    }
    var item = existing.map { jobs[$0] } ?? TransferJob(hash: magnet.hash, title: magnet.name)
    item.hybridV2Hash = magnet.hybridV2Hash
    if let destination, let folder {
      item.bookmark = destination.0
      item.destinationName = folder.lastPathComponent
      item.destinationIdentity = destination.1
      item.destinationMount = destination.2
    }
    item.magnet = raw
    item.publicMagnet = publicDiscovery
    item.autoReceiveAll = autoReceiveAll && destination != nil
    item.phase = .queued
    item.message = nil
    item.waitingForVolume = nil
    if let existing {
      let previous = jobs[existing]
      jobs[existing] = item
      do { try persist() } catch { jobs[existing] = previous; throw error }
      running[item.id]?.cancel()
    } else {
      try add(item)
    }
    schedule()
    return item.id
  }
  private func add(_ job: TransferJob) throws {
    jobs.append(job)
    do { try persist() } catch {
      jobs.removeLast()
      throw error
    }
  }
  private struct CapacityPlan: Sendable {
    let forecast: CapacityForecast
    let size: SelectionSize
    let destination: FileIdentity
    let mount: String?
  }

  func capacityForecast(id: UUID, metadata: TorrentMetadata, selection: Set<Int>, folder: URL)
    async throws -> CapacityForecast
  {
    try await capacityPlan(id: id, metadata: metadata, selected: selection, folder: folder).forecast
  }

  private func capacityPlan(id: UUID, metadata: TorrentMetadata, selected: Set<Int>, folder: URL)
    async throws -> CapacityPlan
  {
    guard let item = job(id), item.hash == metadata.hash || (item.magnet != nil && item.hash == metadata.v2Hash)
    else { throw TransferError("ジョブが一致しません。") }
    let others = jobs.filter {
      $0.id != id && !$0.published && $0.bookmark != nil && $0.magnet == nil && $0.phase != .configure
    }
    let privateRoot = root
    return try await BlockingIO.run { check in
      let access = folder.startAccessingSecurityScopedResource()
      defer { if access { folder.stopAccessingSecurityScopedResource() } }
      try Self.validateDestination(folder, forPublication: !item.published)
      let target = try DestinationVolume.identity(folder)
      let stage = try TransferSession.shared
      try FileManager.default.createDirectory(at: stage, withIntermediateDirectories: true,
        attributes: [.posixPermissions: 0o700])
      let stageVolume = try DestinationVolume.identity(stage)
      let sameVolume = stageVolume.sameVolume(as: target)
      let size = try SelectionSize(metadata: metadata, selected: selected)
      let already = item.selected == selected ? min(size.staging, max(0, item.completed)) : 0
      var stageReserved: Int64 = 0
      var destReserved: Int64 = 0
      for other in others {
        try check()
        let estimated: Int64
        if let bytes = other.stagingSize {
          estimated = bytes
        } else {
          // v0.1 journals did not record the bytes in the boundary pieces.
          let path = privateRoot.appendingPathComponent(other.id.uuidString + ".torrent")
          if let data = try? readBoundedFile(path, limit: TorrentMetadata.maxBytes),
             let meta = try? TorrentMetadata(data, allowMissingLayers: true, check: check), meta.hash == other.hash,
             let old = try? SelectionSize(metadata: meta, selected: other.selected) {
            estimated = old.staging
          } else {
            estimated = other.total
          }
        }
        let remaining = other.readyToExport == true ? 0 : max(0, estimated - max(0, other.completed))
        stageReserved = CapacityForecast.add(stageReserved, remaining)
        var volume = other.destinationIdentity
        if volume == nil, let bookmark = other.bookmark,
           let (url, _) = try? DestinationVolume.resolve(bookmark, expected: nil) {
          let access = url.startAccessingSecurityScopedResource()
          defer { if access { url.stopAccessingSecurityScopedResource() } }
          volume = try? DestinationVolume.identity(url)
        }
        if let volume, volume.sameVolume(as: stageVolume) {
          stageReserved = CapacityForecast.add(stageReserved, max(0, other.outputReservation ?? other.total))
        } else if let volume, volume.sameVolume(as: target) {
          destReserved = CapacityForecast.add(destReserved, other.total)
        }
      }
      try check()
      let stagingSpace = try VerifiedExport.space(stage)
      let outputSpace = try VerifiedExport.space(folder)
      let forecast = CapacityForecast.estimate(
        stagingFree: stagingSpace.free, outputFree: outputSpace.free,
        sameVolume: sameVolume, receiving: item.selected == selected && item.readyToExport == true ? 0 : size.staging - already,
        writing: size.output, stagingReservations: stageReserved, outputReservations: destReserved,
        cloneEstimate: sameVolume && CloneExport.supports(folder) ? size.cloneEstimate : nil,
        stagingTotal: stagingSpace.total, outputTotal: outputSpace.total)
      let mount = try folder.resourceValues(forKeys: [.volumeURLKey]).volume?.standardizedFileURL.path
      return CapacityPlan(forecast: forecast, size: size, destination: target, mount: mount)
    }
  }

  func configure(
    _ id: UUID, metadata: TorrentMetadata, selection: Set<Int>, folder: URL, up: Int, down: Int,
    outputName: String? = nil, expectedDestination: FileIdentity? = nil,
    resolving: TransferJob? = nil
  ) async throws {
    let name = outputName ?? metadata.name
    guard TorrentMetadata.isValidComponent(name) else { throw TransferError("保存名に使用できない文字または長さです。") }
    let access = folder.startAccessingSecurityScopedResource()
    defer { if access { folder.stopAccessingSecurityScopedResource() } }
    var plan: CapacityPlan
    var bookmark: Data
    var previousExport: PreviousExport?
    let receiptURL = ExportReceipt.location(root, id)
    var revision: Int
    repeat {
      revision = capacityRevision
      plan = try await capacityPlan(id: id, metadata: metadata, selected: selection, folder: folder)
      if let expectedDestination, !expectedDestination.matches(plan.destination) { throw DestinationUnavailable() }
      try plan.forecast.requireSpace()
      let destination = plan.destination
      let prior = job(id)
      (bookmark, previousExport) = try await BlockingIO.run { _ -> (Data, PreviousExport?) in
        let fd = open(folder.path, O_RDONLY | O_NOFOLLOW | O_DIRECTORY | O_CLOEXEC)
        guard fd >= 0 else { throw OperationFailure("destination.open") }
        defer { close(fd) }
        guard try destination.matches(FileIdentity(fd: fd)) else { throw DestinationUnavailable() }
        var entry = stat()
        if fstatat(fd, name, &entry, AT_SYMLINK_NOFOLLOW) == 0 {
          throw TransferError("保存先に同名の項目があります。別の名前またはフォルダを選んでください。")
        }
        guard errno == ENOENT else { throw OperationFailure("destination.check-name") }
        let data = try folder.bookmarkData(
          options: .withSecurityScope, includingResourceValuesForKeys: nil, relativeTo: nil)
        guard let prior, prior.bookmark != nil, !destination.matches(prior.destinationIdentity),
          let receipt = try ExportReceipt.read(receiptURL, allowInvalid: true)
        else { return (data, nil) }
        return (data, PreviousExport(job: prior, receipt: receipt))
      }
      try Task.checkCancellation()
    } while revision != capacityRevision
    guard let i = index(id), !jobs[i].published, !terminating else { throw CancellationError() }
    let previous = jobs[i]
    if let resolving {
      // The original worker still owns its slot until IPC teardown. Never
      // override a pause, replacement link or a changed destination.
      guard previous.magnet != nil, previous.magnet == resolving.magnet,
        previous.autoReceiveAll == true, previous.bookmark == resolving.bookmark,
        previous.phase == .metadata else { throw CancellationError() }
      try ensureUniqueIdentity(metadata, id: id)
      jobs[i].adoptIdentity(metadata)
      jobs[i].magnet = nil
      jobs[i].autoReceiveAll = nil
      jobs[i].title = metadata.name
    } else if previous.magnet != nil || (running[id] != nil && previous.phase != .configure) {
      throw TransferError("転送の停止を待ってから保存先を設定してください。")
    }
    // Commit the old cleanup authority atomically with the new bookmark.
    if let previousExport, previous.previousExports?.contains(where: { $0.token == previousExport.token }) != true {
      jobs[i].previousExports = (previous.previousExports ?? []) + [previousExport]
    }
    jobs[i].bookmark = bookmark
    jobs[i].destinationName = folder.lastPathComponent
    jobs[i].destinationIdentity = plan.destination
    jobs[i].destinationMount = plan.mount
    jobs[i].waitingForVolume = nil
    jobs[i].outputName = name == metadata.name ? nil : name
    if jobs[i].selected != selection {
      jobs[i].readyToExport = nil
      jobs[i].startedAt = nil
      jobs[i].lastReceivedAt = nil
      jobs[i].completed = 0
    }
    jobs[i].selectableCount = metadata.selectableFiles.count
    jobs[i].selected = selection
    if jobs[i].startedAt == nil { jobs[i].startedAt = Date() }
    jobs[i].total = plan.size.output
    jobs[i].outputReservation = plan.size.output - plan.forecast.extraForCopy
    jobs[i].stagingSize = plan.size.staging
    if resolving == nil {
      jobs[i].upLimit = up
      jobs[i].downLimit = down
    }
    jobs[i].phase = .queued
    jobs[i].published = false
    jobs[i].message = nil
    do { try persist() } catch {
      jobs[i] = previous
      throw error
    }
    plannedSeeds[id] = nil
    capacityRevision += 1
    schedule()
  }
  func start(_ id: UUID) {
    guard let i = index(id), running[id] == nil, jobs[i].canStart, jobs[i].phase != .configure else { return }
    jobs[i].waitingForVolume = nil
    jobs[i].phase = jobs[i].bookmark != nil || jobs[i].magnet != nil ? .queued : .configure
    jobs[i].message = nil
    save()
    schedule()
  }
  func retryMagnetNow(_ id: UUID) {
    guard let i = index(id), running[id] == nil, jobs[i].phase == .queued,
      jobs[i].magnet != nil, jobs[i].magnetRetryAt != nil else { return }
    jobs[i].magnetRetryAt = nil
    jobs[i].magnetRetryMinutes = nil
    save()
    schedule()
  }
  func rehash(_ id: UUID) {
    guard !cleaningStaging, !terminating, !needsMigration else { return }
    guard let i = index(id), running[id] == nil, jobs[i].bookmark != nil, jobs[i].magnet == nil,
      jobs[i].phase != .configure else { return }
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
  enum SeedLimit: String, CaseIterable, Sendable {
    case hour = "1時間"
    case ratio = "今回の送信量が保存容量に到達"
    case manual = "手動で停止"
  }
  private(set) var seedSessions: [UUID: (start: ContinuousClock.Instant, limit: SeedLimit, initial: Int64)] = [:]

  // One-time consent is bound to the current selection and destination.
  // It must not survive a pause, a new configuration, or an app restart.
  private(set) var plannedSeeds: [UUID: SeedLimit] = [:]

  func planSeed(_ id: UUID, limit: SeedLimit?) {
    guard let item = job(id), item.canPlanSeed || limit == nil else { return }
    plannedSeeds[id] = limit
  }

  func startSeed(_ id: UUID, limit: SeedLimit) {
    guard !cleaningStaging, !terminating, !needsMigration,
      let i = index(id), jobs[i].canSeed, running[id] == nil else { return }
    guard running.count < settings.slots else {
      notice = "同時転送数の上限です。空きができてからシードを開始してください。"
      return
    }
    jobs[i].phase = .seeding
    jobs[i].message = nil
    let item = jobs[i]
    running[id] = Task { await execute(item, seedLimit: limit) }
  }

  func pause(_ id: UUID) {
    guard let i = index(id), jobs[i].canPause else { return }
    pauseJob(at: i)
    save()
    schedule()
  }
  private func pauseJob(at i: Int) {
    plannedSeeds[jobs[i].id] = nil
    if jobs[i].published {
      jobs[i].message = jobs[i].phase == .seeding ? "シードを停止しました。" : "保存済みファイルの再ハッシュを中止しました。"
      jobs[i].phase = .complete
    } else {
      jobs[i].phase = .paused
    }
    metrics.removeValue(forKey: jobs[i].id)
    running[jobs[i].id]?.cancel()
  }
  func pauseAll() {
    plannedSeeds.removeAll()
    pause(Set(jobs.map(\.id)))
  }
  func pause(_ ids: Set<UUID>) {
    var changed = false
    for i in jobs.indices where ids.contains(jobs[i].id) && jobs[i].canPause {
      pauseJob(at: i)
      changed = true
    }
    guard changed else { return }
    save()
    schedule()
  }
  func resumeAll() {
    resume(Set(jobs.map(\.id)))
  }
  func resume(_ ids: Set<UUID>) {
    var changed = false
    for i in jobs.indices where ids.contains(jobs[i].id) && jobs[i].canResume {
      // A cancelled worker may still be exiting. schedule() starts its replacement after teardown.
      jobs[i].phase = .queued
      jobs[i].offlineCheck = nil
      jobs[i].waitingForVolume = nil
      jobs[i].message = nil
      changed = true
    }
    guard changed else { return }
    save()
    schedule()
  }
  private func canShowStaging(_ id: UUID) -> Bool {
    !Task.isCancelled && !terminating && !needsMigration && !cleaningStaging && job(id)?.canRevealStaging == true
  }

  func revealStagingInFinder(_ id: UUID) {
    finderTask?.cancel()
    guard canShowStaging(id) else { return }
    finderTask = Task {
      do {
        let target = try await BlockingIO.run { _ in
          try StagingDirectory.existingPayload(in: TransferSession.shared, id: id)
        }
        try await presentStaging(target) {
          NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: $0.path)
        }
      } catch {
        guard canShowStaging(id) else { return }
        switch error {
        case StagingDirectory.FinderError.missing:
          notice = "受信フォルダはまだ作成されていないか、すでに整理されています。受信開始後にもう一度お試しください。"
        case StagingDirectory.FinderError.changed:
          notice = "受信フォルダが変わったため、Finderでの表示を中止しました。"
        default:
          notice = "この転送のStagingフォルダにアクセスできません。"
        }
      }
    }
  }

  func presentStaging(_ target: StagingDirectory.FinderTarget, open: (URL) -> Bool) async throws {
    guard canShowStaging(target.id) else { return }
    defer { withExtendedLifetime(target) {} }
    let folder = try await BlockingIO.run { _ in try target.revalidatedURL() }
    guard canShowStaging(target.id) else { return }
    if !open(folder) { notice = "StagingフォルダをFinderで表示できませんでした。" }
  }

  func revealInFinder(_ id: UUID, onFailure: (@MainActor () -> Void)? = nil) {
    finderTask?.cancel()
    guard let job = job(id), let bookmark = job.bookmark else {
      onFailure?()
      notice = "保存先が設定されていません。"
      return
    }
    finderTask = Task {
      do {
        let (dest, stale) = try await BlockingIO.run { _ in
          try DestinationVolume.resolve(bookmark, expected: job.destinationIdentity)
        }
        guard !Task.isCancelled, self.job(id)?.bookmark == bookmark else { return }
        guard dest.startAccessingSecurityScopedResource() else { throw DestinationUnavailable() }
        defer { dest.stopAccessingSecurityScopedResource() }
        if stale, let i = index(id), let refreshed = try? dest.bookmarkData(
          options: .withSecurityScope, includingResourceValuesForKeys: nil, relativeTo: nil) {
          jobs[i].bookmark = refreshed
          save()
        }
        let name = job.outputName ?? job.title
        if job.published, TorrentMetadata.isValidComponent(name) {
          let target = dest.appendingPathComponent(name)
          if FileManager.default.fileExists(atPath: target.path) {
            NSWorkspace.shared.activateFileViewerSelecting([target])
            return
          }
        }
        NSWorkspace.shared.activateFileViewerSelecting([dest])
      } catch {
        if !Task.isCancelled, self.job(id)?.bookmark == bookmark {
          notice = error.localizedDescription
          onFailure?()
        }
      }
    }
  }
  func connectionChanged(available: Bool, now: SuspendingClock.Instant = .now) {
    guard !terminating else { return }
    let eligible = networkJobs.filter { job($0)?.phase == .downloading && lastTick[$0] != nil }
    if available { for id in eligible { polls[id]?.resumePolling() } }
    recovery.changed(eligible: available ? eligible : [], now: now)
  }

  private func pauseForUnmount(_ mount: URL) {
    let path = mount.standardizedFileURL.path
    var changed = false
    for i in jobs.indices where jobs[i].destinationMount == path && (!jobs[i].published || jobs[i].phase == .seeding)
      && jobs[i].magnet == nil && jobs[i].canPause && jobs[i].offlineCheck != true {
      pauseJob(at: i)
      if jobs[i].published {
        jobs[i].message = "保存先ドライブの取り出しに伴いシードを停止しました。"
        changed = true
        continue
      }
      jobs[i].waitingForVolume = true
      jobs[i].message = DestinationUnavailable().localizedDescription
      onEvent?(jobs[i].id, .failed)
      changed = true
    }
    if changed { save() }
  }

  private func resumeMountedJobs() {
    guard !needsMigration, !terminating else { return }
    for item in jobs where item.waitingForVolume == true {
      guard let bookmark = item.bookmark else { continue }
      Task {
        guard (try? await BlockingIO.run({ _ in
          try DestinationVolume.resolve(bookmark, expected: item.destinationIdentity)
        })) != nil, !terminating, !needsMigration, let i = index(item.id), jobs[i].bookmark == bookmark,
        jobs[i].waitingForVolume == true else { return }
        jobs[i].waitingForVolume = nil
        jobs[i].message = nil
        jobs[i].phase = .queued
        save()
        schedule()
      }
    }
  }

  func setPriority(_ priority: QueuePriority, for ids: Set<UUID>) {
    let previous = jobs
    for i in jobs.indices where ids.contains(jobs[i].id) && !jobs[i].published {
      jobs[i].priority = priority == .normal ? nil : priority
    }
    do { try persist() } catch {
      jobs = previous
      notice = "優先度を保存できませんでした。"
      return
    }
    schedule()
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
  func canRemove(_ ids: Set<UUID>) -> Bool {
    !ids.isEmpty && !cleaningStaging && !needsMigration
      && ids.isDisjoint(with: running.keys) && ids.isSubset(of: jobs.lazy.map(\.id))
  }

  func remove(_ id: UUID, staging: Bool) async throws {
    try await removeJobs([id], staging: staging)
  }

  func clearCompleted(_ confirmed: Set<UUID>) async throws {
    let ids = completedRemovableIDs.intersection(confirmed)
    if !ids.isEmpty { try await removeFromList(ids) }
  }

  func removeFromList(_ ids: Set<UUID>) async throws {
    try await removeJobs(ids, staging: false)
  }

  private func removeJobs(_ targetIDs: Set<UUID>, staging: Bool) async throws {
    guard !cleaningStaging, !needsMigration else { throw TransferError("Stagingの整理・移行を完了してください。") }
    guard canRemove(targetIDs) else { throw TransferError("選択したジョブを確認し、停止処理が完了してから削除してください。") }
    let removals = targetIDs.map { PendingRemoval(id: $0, staging: staging) }
    let previousJobs = jobs
    let previousRemovals = pendingRemovals
    jobs.removeAll { targetIDs.contains($0.id) }
    pendingRemovals.append(contentsOf: removals)
    do { try persist() } catch {
      jobs = previousJobs
      pendingRemovals = previousRemovals
      throw error
    }
    for id in targetIDs {
      plannedSeeds[id] = nil
      metrics.removeValue(forKey: id)
      speeds.removeValue(forKey: id)
    }
    schedule()
    usageRevision += 1
    let base = root
    var failed = false
    for removal in removals {
      do {
        try await BlockingIO.run { _ in try Self.deleteJobFiles(removal, root: base) }
        pendingRemovals.removeAll { $0.id == removal.id }
      } catch {
        failed = true
      }
    }
    usageRevision += 1
    save()
    if failed {
      throw TransferError("ジョブを一覧から削除しました。一部の作業ファイルの削除は次回起動時に再試行します。")
    }
  }
  nonisolated private static func deleteJobFiles(_ removal: PendingRemoval, root: URL) throws {
    if removal.staging {
      try Self.removeIfPresent(
        TransferSession.shared.appendingPathComponent(removal.id.uuidString.lowercased()))
    }
    try Self.removeIfPresent(root.appendingPathComponent(removal.id.uuidString + ".torrent"))
    try Self.removeIfPresent(ExportReceipt.location(root, removal.id))
  }
  private func recoverRemovals() {
    guard !pendingRemovals.isEmpty else { return }
    let pending = pendingRemovals
    let base = root
    Task {
      for removal in pending {
        do {
          try await BlockingIO.run { _ in try Self.deleteJobFiles(removal, root: base) }
          pendingRemovals.removeAll { $0.id == removal.id }
        } catch { notice = "削除済みジョブの作業ファイルが残っています。次回起動時に削除を再試行します。" }
      }
      usageRevision += 1
      save()
    }
  }

  func clearHistory() throws {
    let previous = history
    history = []
    do { try persist() } catch {
      history = previous
      throw error
    }
  }

  private func statusOptions(for id: UUID) -> (WorkerLimits?, UInt64?) {
    (limits(for: id, reserve: true), wantsPeers(id) ? peerSession : nil)
  }

  func limits(for id: UUID, reserve: Bool = false) -> WorkerLimits? {
    guard let target = job(id) else { return nil }
    let limits = settings.effectiveLimits()
    let rates: WorkerLimits
    if limits.down == 0 && limits.up == 0 {
      rates = WorkerLimits(down: target.published ? 0 : min(max(0, target.downLimit), 1_000_000) * 1024,
        up: min(max(0, target.upLimit), 1_000_000) * 1024)
    } else {
      let active = networkJobs.subtracting([id]).compactMap { job($0) } + [target]
      let downloads = active.filter { !$0.published }
      rates = WorkerLimits(
        down: target.published ? 0 : BandwidthDemand.shares(globalKiB: limits.down,
          capsKiB: downloads.map(\.downLimit), demand: downloads.map { downloadDemand[$0.id] ?? .init() }).last!,
        up: BandwidthDemand.shares(globalKiB: limits.up, capsKiB: active.map(\.upLimit),
          demand: active.map { uploadDemand[$0.id] ?? .init() }).last!)
    }
    guard reserve else { return rates }
    return reservations.reserve(id, target: rates, downKiB: limits.down, upKiB: limits.up, seed: target.published)
  }

  private func initialRates(_ id: UUID, checkOnly: Bool) async throws -> WorkerLimits {
    if checkOnly { return WorkerLimits(down: 0, up: 0) }
    while !Task.isCancelled, job(id) != nil {
      if let rates = limits(for: id, reserve: true) { return rates }
      // A running worker still owns the budget. Never start with a zero
      // (unlimited) rate while its reduction is being acknowledged.
      try await Task.sleep(for: .milliseconds(100))
    }
    throw CancellationError()
  }

  private func refreshSharedLimits() {
    let limits = settings.effectiveLimits()
    if limits.down > 0 || limits.up > 0 {
      for poll in polls.values { poll.request() }
    }
  }

  func setLimits(_ id: UUID, down: Int, up: Int) {
    guard let i = index(id) else { return }
    if !jobs[i].published { jobs[i].downLimit = min(1_000_000, max(0, down)) }
    jobs[i].upLimit = min(1_000_000, max(0, up))
    save()
    if let poll = polls[id] {
      poll.request()
      refreshSharedLimits()
    }
  }
  func applySettings(_ value: QueueSettings) throws {
    load()
    guard loaded else { throw TransferError("キューが使用できません。") }
    guard value.daily?.valid != false else { throw TransferError("時間帯別の設定が不正です。") }
    guard value.socks5Port != 0 else { throw TransferError("SOCKS5のポートが不正です。") }
    // Do not display a new route while old sockets (including stopped
    // announces) can still be active.
    if settings.activeProxyPort != value.activeProxyPort && hasWorkers {
      throw TransferError("すべての転送を一時停止し、終了処理が済んでからSOCKS5を変更してください。")
    }
    let previous = settings
    let previousJobs = jobs
    settings = value
    settings.concurrency = value.slots
    var restart = Set<UUID>()
    if settings.requiresReconnect(from: previous) {
      for i in jobs.indices where running[jobs[i].id] != nil && jobs[i].offlineCheck != true
        && !jobs[i].published && [.queued, .metadata, .downloading, .checking].contains(jobs[i].phase) {
        restart.insert(jobs[i].id)
        jobs[i].phase = .queued
      }
    }
    // Commit the policy and the affected jobs together before touching live connections.
    do { try persist() } catch {
      settings = previous
      jobs = previousJobs
      throw TransferError("設定を保存できませんでした。変更は適用されていません。空き容量とアクセス権を確認してください。")
    }
    if previous.downKiB != settings.downKiB || previous.upKiB != settings.upKiB || previous.daily != settings.daily {
      for poll in polls.values { poll.request() }
    }
    if previous.reduceUpdates && !settings.reduceUpdates { flushDisplay() }
    if settings.requiresReconnect(from: previous) { plannedSeeds.removeAll() }
    for (id, task) in running {
      updateAssertion(id)
      if restart.contains(id) { task.cancel() }
      if settings.requiresReconnect(from: previous), let i = index(id), jobs[i].phase == .seeding {
        pauseJob(at: i)
        jobs[i].message = "設定変更に伴いシードを停止しました。"
      }
    }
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
    guard !cleaningStaging, !terminating, !needsMigration else { return }
    magnetWake?.cancel()
    magnetWake = nil
    // A manually started seed must never hold the last slot indefinitely.
    if running.count >= settings.slots, jobs.contains(where: {
      $0.phase == .queued && $0.magnetRetryAt == nil && running[$0.id] == nil
    }),
      seedingOnly, !running.values.contains(where: { $0.isCancelled }),
      let i = jobs.lastIndex(where: { $0.phase == .seeding && running[$0.id] != nil }) {
      pauseJob(at: i)
      jobs[i].message = "受信待ちのジョブに転送枠を譲るためシードを停止しました。"
    }
    // Within each priority, preserve the user-defined order. Active jobs
    // retain their slots and fair bandwidth allocation.
    for priority in QueuePriority.allCases {
      guard running.count < settings.slots else { break }
      for item in jobs where item.phase == .queued && item.magnetRetryAt == nil
        && item.queuePriority == priority && running[item.id] == nil {
        running[item.id] = Task { await execute(item) }
        if running.count == settings.slots { break }
      }
    }
    // Start at most one automatic metadata search. Its teardown schedules
    // the next one. Manual retries and new jobs still use the normal queue.
    guard running.count < settings.slots, automaticMagnet == nil else { return }
    let pending = jobs.lazy.compactMap { item -> (UUID, Date)? in
      guard item.phase == .queued, item.magnet != nil, let date = item.magnetRetryAt,
        self.running[item.id] == nil else { return nil }
      return (item.id, date)
    }.min { $0.1 < $1.1 }
    guard let (id, date) = pending, let i = index(id) else { return }
    if date > Date() {
      magnetWake = Task { [weak self] in
        do { try await Task.sleep(for: .seconds(max(0, date.timeIntervalSinceNow))) }
        catch { return }
        guard !Task.isCancelled else { return }
        self?.schedule()
      }
      return
    }
    automaticMagnet = id
    jobs[i].magnetRetryAt = nil
    let item = jobs[i]
    running[id] = Task { await execute(item) }
  }
  private func execute(_ job: TransferJob, checkOnly: Bool = false, seedLimit: SeedLimit? = nil) async {
    var seedFolder: URL?
    var saved = false
    defer {
      seedFolder?.stopAccessingSecurityScopedResource()
      if seedLimit != nil, let i = index(job.id) {
        seedSessions.removeValue(forKey: job.id)
        jobs[i].phase = .complete
        if jobs[i].message == nil { jobs[i].message = "シードを停止しました。" }
      }
      if let token = assertions.removeValue(forKey: job.id) {
        ProcessInfo.processInfo.endActivity(token)
      }
      ports.removeValue(forKey: job.id)
      speeds.removeValue(forKey: job.id)
      lastTick.removeValue(forKey: job.id)
      metrics.removeValue(forKey: job.id)
      if let i = index(job.id) { jobs[i].offlineCheck = nil }
      if automaticMagnet == job.id { automaticMagnet = nil }
      running.removeValue(forKey: job.id)
      if running.isEmpty { flushDisplay() }
      usageRevision += 1
      // Checkpoint completion before admitting any new worker.
      save()
      // Let waiting downloads take the free slot before consuming one-time consent.
      schedule()
      if saved, let limit = plannedSeeds.removeValue(forKey: job.id),
        !Task.isCancelled, !terminating, let i = index(job.id) {
        if running.count >= settings.slots {
          jobs[i].message = "受信待ちのジョブを優先したため、予約したシードは開始しませんでした。"
          notice = jobs[i].message
          save()
        } else {
          startSeed(job.id, limit: limit)
        }
      } else if self.job(job.id)?.phase != .queued {
        plannedSeeds[job.id] = nil
      }
    }
    guard index(job.id) != nil, !Task.isCancelled else { return }
    usageRevision += 1
    updateAssertion(job.id)
    do {
      try persist()
      let input = inputURL(job.id)
      let (raw, m, names) = try await BlockingIO.run { check -> (Data?, TorrentMetadata?, [String]) in
        guard job.magnet == nil else { return (nil, nil, []) }
        let data = try readBoundedFile(input, limit: TorrentMetadata.maxBytes)
        let metadata = try TorrentMetadata(data, allowMissingLayers: true, check: check)
        guard metadata.hash == job.hash, job.hybridV2Hash == nil || job.hybridV2Hash == metadata.v2Hash
        else { throw TransferError("保存したメタデータが一致しません。") }
        var names: [String] = []
        names.reserveCapacity(job.selected.count)
        for f in metadata.files {
          if f.id.isMultiple(of: 128) { try check() }
          if !f.padding && job.selected.contains(f.id) { names.append(f.storageName) }
        }
        return (data, metadata, names)
      }
      try Task.checkCancellation()
      if let m, let i = index(job.id) { try await learnMetadata(m, at: i) }
      if job.magnet == nil, let bookmark = job.bookmark, !checkOnly || job.published {
        let (directory, identity, mount, refreshed) = try await BlockingIO.run { _ in
          let (folder, stale) = try DestinationVolume.resolve(bookmark, expected: job.destinationIdentity)
          guard folder.startAccessingSecurityScopedResource() else { throw DestinationUnavailable() }
          defer { folder.stopAccessingSecurityScopedResource() }
          if !checkOnly && !job.published { try Self.validateDestination(folder) }
          let refreshed = stale ? try folder.bookmarkData(options: .withSecurityScope,
            includingResourceValuesForKeys: nil, relativeTo: nil) : nil
          let mount = try folder.resourceValues(forKeys: [.volumeURLKey]).volume?.standardizedFileURL.path
          return try (folder, DestinationVolume.identity(folder), mount, refreshed)
        }
        try Task.checkCancellation()
        guard let i = index(job.id) else { return }
        jobs[i].destinationIdentity = identity
        jobs[i].destinationMount = mount
        if let refreshed { jobs[i].bookmark = refreshed }
        if seedLimit != nil {
          guard mount != nil, directory.startAccessingSecurityScopedResource() else { throw DestinationUnavailable() }
          seedFolder = directory
        }
      }
      var seed: SavedSeedSource?
      if seedLimit != nil {
        guard let m, let folder = seedFolder, let receipt = try await exportReceipt(job.id),
          m.selectableBytes == job.total, receipt.selected == Set(m.selectableFiles.map(\.id)),
          (receipt.outputName ?? m.name) == (job.outputName ?? m.name)
        else { throw TransferError("シードには全ファイルの保存とSHA-256記録が必要です。") }
        try Task.checkCancellation()
        seed = try await withVerificationProgress(for: job.id, phase: .seeding) { check, progress in
          try SavedSeedSource(m, receipt: receipt, directory: folder, check: check) { fraction in
            progress(.init(stage: .readingBack, fraction: fraction))
          }
        }
        try Task.checkCancellation()
      } else if job.published || (job.readyToExport == true && !checkOnly), let m {
        try await finish(job, metadata: m, checkOnly: checkOnly)
        saved = !checkOnly && !job.published
        return
      }
      var port = 0
      if !checkOnly, !settings.socks5Enabled, let first = settings.basePort {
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
      do {
        if !checkOnly {
          networkJobs.insert(job.id)
          refreshSharedLimits()
          if connectionMonitor == nil {
            connectionMonitor = ConnectionMonitor { [weak self] available in
              self?.connectionChanged(available: available)
            }
          }
        }
        defer {
          recovery.forget(job.id)
          polls[job.id] = nil
          networkJobs.remove(job.id)
          reservations.remove(job.id)
          downloadDemand[job.id] = nil
          uploadDemand[job.id] = nil
          if networkJobs.isEmpty { connectionMonitor = nil }
          else if !checkOnly { refreshSharedLimits() }
        }
        let rates = try await initialRates(job.id, checkOnly: checkOnly)
        let poll = checkOnly ? nil : WorkerPoll()
        polls[job.id] = poll
        let plan = WorkerPlan(
          hash: job.workerHash, magnet: job.magnet ?? "", selected: names,
          downBPS: rates.down, upBPS: rates.up,
          listenPort: port, discovery: settings.allowDiscovery,
          publicMagnet: settings.allowDiscovery && job.publicMagnet == true,
          peerEncryption: settings.peerEncryption, socks5Port: settings.activeProxyPort,
          connectionLoad: settings.connectionLoad)
        guard let i = index(job.id) else { return }
        if let seedLimit {
          seedSessions[job.id] = (.now, seedLimit, job.uploaded)
          metrics.removeValue(forKey: job.id)
          jobs[i].message = nil
        } else {
          jobs[i].phase = checkOnly ? .checking : (m == nil ? .metadata : .downloading)
        }
        save()
        #if SUIMYAKU_CHECKS
          if let seedLimit, let seedPollFixture {
            seedSessions[job.id] = (.now - .seconds(3600), seedLimit, job.uploaded)
            _ = try await consume(seedPollFixture, job: job, metadata: m)
            return
          }
          if job.magnet != nil, simulateMetadataTimeout {
            try TransferSession.checkMetadataWait(.seconds(180), status: "metadata")
          }
          if job.magnet != nil, let magnetFixture {
            try await resolveMagnet(job, bytes: magnetFixture)
            return
          }
          onReceive?(job.id)
        #endif
        try await TransferSession.receive(
          id: job.id, input: raw, metadata: m, selection: job.selected, plan: plan, rehash: checkOnly, seed: seed, poll: poll,
          statusOptions: { [self] in await statusOptions(for: job.id) }
        ) {
          [self] status in
          try await consume(status, job: job, metadata: m)
        }
      }
      try Task.checkCancellation()
      if let current = index(job.id), jobs[current].phase == .verifying, let m {
        jobs[current].readyToExport = true
        try persist()
        try await finish(job, metadata: m, checkOnly: false)
        saved = true
      }
    } catch {
      guard let i = index(job.id) else { return }
      if error is TransferSession.MetadataTimeout, !Task.isCancelled, !terminating,
        job.magnet != nil, jobs[i].magnet == job.magnet, jobs[i].phase == .metadata {
        jobs[i].scheduleMagnetRetry(after: job.magnetRetryMinutes)
        return
      }
      if seedLimit != nil {
        if !Task.isCancelled {
          jobs[i].message = error is DestinationUnavailable || Self.isLostVolume(error)
            ? "保存先ドライブにアクセスできないためシードを停止しました。"
            : "シードを開始または継続できません。"
          notice = (jobs[i].message ?? "") + "\n" + error.localizedDescription
        }
        return
      }
      // A queued automatic transfer must fail closed if its predecessor did
      // not exit. Only a manual selection can safely remain pending here.
      if job.magnet != nil, jobs[i].magnet == nil, jobs[i].phase == .configure,
        error as? ProbeError == .shutdown {
        notice = "メタデータ取得後のワーカー終了に時間がかかりました。"
        return
      }
      if (!Task.isCancelled || jobs[i].phase == .cleanup), jobs[i].stagingCleared != true, jobs[i].offlineCheck != true,
        error is DestinationUnavailable || Self.isLostVolume(error) {
        jobs[i].phase = .paused
        jobs[i].waitingForVolume = true
        jobs[i].message = DestinationUnavailable().localizedDescription
        onEvent?(job.id, .failed)
        return
      }
      let recheckStaging = VerifiedExport.requiresStagingRecheck(error)
      if recheckStaging, !jobs[i].published {
        jobs[i].readyToExport = nil
        jobs[i].completed = 0
      }
      // A metadata upgrade queues the replacement before cancelling this task.
      // Don't let deferred scheduling reuse the job while the old worker may still be alive.
      let unconfirmedRestart = jobs[i].phase == .queued && error as? ProbeError == .shutdown
      if !Task.isCancelled || jobs[i].phase == .cleanup || unconfirmedRestart {
        let detail: String
        if unconfirmedRestart {
          detail = "前のワーカーの終了を確認できないため、自動再開を停止しました。終了を確認してから再開してください。（shutdown）"
        } else if let failure = error as? OperationFailure, failure.step.hasPrefix("ipc.") {
          let cause = failure.code == ETIMEDOUT ? "ワーカーの応答がありません。" : "ワーカーとの通信に失敗しました。"
          detail = cause + "もう一度再開してください。" + failure.localizedDescription
        } else if recheckStaging || error is OperationFailure {
          detail = error.localizedDescription
        } else if let transfer = error as? TransferError {
          detail = transfer.message
        } else if error as? ProbeError == .pathLength {
          detail = "ホームのパスが長すぎてワーカー通信用のソケットを作成できません。（ipc.pathLength）"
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
        jobs[i].recordFailure(detail, active: ActiveTransfer(id: job.id, metrics: metrics[job.id]), cause: error)
        save()
        onEvent?(job.id, .failed)
      }
    }
  }

  nonisolated private static func isLostVolume(_ error: Error) -> Bool {
    guard let cause = error as? OperationFailure, cause.domain == "errno",
      cause.step.hasPrefix("export.") || cause.step.hasPrefix("destination.")
    else { return false }
    if [ENXIO, ENODEV, ESTALE].contains(Int32(cause.code)) { return true }
    return ["destination.open", "export.open-destination"].contains(cause.step) && cause.code == Int(ENOENT)
  }

  nonisolated private static func removeIfPresent(_ url: URL) throws {
    do { try FileManager.default.removeItem(at: url) } catch let e as NSError
      where e.domain == NSCocoaErrorDomain && e.code == NSFileNoSuchFileError
    {}
  }

  nonisolated static func validateDestination(_ folder: URL, forPublication: Bool = true) throws {
    let shared = try TransferSession.shared.resolvingSymlinksInPath().standardizedFileURL.path + "/"
    let path = folder.resolvingSymlinksInPath().standardizedFileURL.path + "/"
    let old = try TransferSession.legacy.resolvingSymlinksInPath().standardizedFileURL.path + "/"
    let group = try TransferSession.ipc.resolvingSymlinksInPath().standardizedFileURL.path + "/"
    guard !path.hasPrefix(shared), !path.hasPrefix(old), !path.hasPrefix(group) else { throw TransferError("保存先にはStagingの外のフォルダを選んでください。") }
    let directory = open(folder.path, O_RDONLY | O_NOFOLLOW | O_DIRECTORY | O_CLOEXEC)
    guard directory >= 0 else { throw OperationFailure("destination.open") }
    defer { close(directory) }
    if forPublication { try DestinationVolume.requireExclusiveRename(directory) }
  }

  private func retirePreviousExports(
    _ job: TransferJob, metadata: TorrentMetadata, saved: ExportReceipt, destination: URL
  ) async {
    guard let previous = job.previousExports else { return }
    let remaining = (try? await BlockingIO.run { check in
      let parent = open(destination.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
      guard parent >= 0 else { return previous }
      defer { close(parent) }
      return previous.filter { item in
        do {
          try check()
          try item.retire(metadata, saved: saved, check: check) {
            guard try saved.destination.matches(FileIdentity(fd: parent)),
              try saved.final?.matches(FileIdentity.at(parent, job.outputName ?? metadata.name)) == true
            else { throw DestinationUnavailable() }
          }
          return false
        } catch { return true }
      }
    }) ?? previous
    if let i = index(job.id) {
      jobs[i].previousExports = remaining.isEmpty ? nil : remaining
    }
  }

  private func finish(_ job: TransferJob, metadata: TorrentMetadata, checkOnly: Bool) async throws {
    guard let i = index(job.id), let bookmark = jobs[i].bookmark else {
      throw TransferError("保存先を選択してください。")
    }
    let expectedDestination = jobs[i].destinationIdentity
    let (dest, refreshed) = try await BlockingIO.run { _ -> (URL, Data?) in
      let (url, stale) = try DestinationVolume.resolve(bookmark, expected: expectedDestination)
      guard url.startAccessingSecurityScopedResource() else { throw DestinationUnavailable() }
      defer { url.stopAccessingSecurityScopedResource() }
      try Self.validateDestination(url, forPublication: false)
      let data = stale ? try url.bookmarkData(
        options: .withSecurityScope, includingResourceValuesForKeys: nil, relativeTo: nil) : nil
      return (url, data)
    }
    try Task.checkCancellation()
    guard let i = index(job.id), dest.startAccessingSecurityScopedResource() else { throw DestinationUnavailable() }
    defer { dest.stopAccessingSecurityScopedResource() }
    if let refreshed { jobs[i].bookmark = refreshed }
    let root = self.root
    let stage = try TransferSession.shared.appendingPathComponent(job.id.uuidString.lowercased())
    if job.stagingCleared == true {
      guard checkOnly else { return }
      let saved = try await withVerificationProgress(for: job.id, phase: .checking) { check, progress in
        guard let receipt = try ExportReceipt.read(ExportReceipt.location(root, job.id)),
          receipt.selected == job.selected, (receipt.outputName ?? metadata.name) == (job.outputName ?? metadata.name)
        else { throw TransferError("保存時の検証記録がありません。") }
        let fd = open(dest.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw OperationFailure("verify.open-destination") }
        defer { close(fd) }
        try receipt.verifyOutput(metadata, parent: fd, check: check) { fraction in
          progress(.init(stage: .readingBack, fraction: fraction))
        }
        return receipt
      }
      await retirePreviousExports(job, metadata: metadata, saved: saved, destination: dest)
      try Task.checkCancellation()
      if let current = index(job.id) {
        jobs[current].phase = .complete
        jobs[current].message = jobs[current].previousExports == nil
          ? "保存済みファイルのSHA-256が一致しました。" : PreviousExport.pendingMessage
      }
      return
    }
    jobs[i].phase = .verifying
    save()
    let forecast = try await capacityForecast(
      id: job.id, metadata: metadata, selection: job.selected, folder: dest)
    let reserved = forecast.destinationReserved
    try await withVerificationProgress(for: job.id, phase: .verifying) { check, progress in
      try VerifiedExport.run(
        metadata: metadata, selected: job.selected, staging: stage, privateRoot: root,
        destination: dest, id: job.id, legacyPublished: job.published, outputName: job.outputName,
        expectedDestination: expectedDestination, reserved: reserved, check: check,
        progress: progress)
    }
    // Once rename has committed, finish this transaction even if pause races it.
    guard let current = index(job.id) else { return }
    if !jobs[current].published {
      history.insert(DownloadRecord(job: jobs[current], finished: Date()), at: 0)
      if history.count > 100 { history.removeLast(history.count - 100) }
    }
    jobs[current].published = true
    jobs[current].completed = job.total
    metrics.removeValue(forKey: job.id)
    jobs[current].phase = .cleanup
    jobs[current].waitingForVolume = nil
    try persist()
    // If a volume vanished across publication, retain Staging until the receipt is checked on remount.
    // Finish this committed transaction even if a pause arrives during cleanup.
    let saved: ExportReceipt = try await Task {
      try await BlockingIO.run { _ in
        let parent = open(dest.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard parent >= 0 else { throw OperationFailure("destination.open") }
        defer { close(parent) }
        guard let receipt = try ExportReceipt.read(ExportReceipt.location(root, job.id)), let saved = receipt.final
        else { throw TransferError("保存記録を確認できないため、受信データを保持します。") }
        guard try receipt.destination.matches(FileIdentity(fd: parent)) else { throw DestinationUnavailable() }
        guard try saved.matches(FileIdentity.at(parent, job.outputName ?? metadata.name)) else {
          throw TransferError("確定した項目が変わったため、受信データを保持します。")
        }
        try DurableFile.syncDirectory(parent)
        try Self.removeIfPresent(stage)
        return receipt
      }
    }.value
    await retirePreviousExports(job, metadata: metadata, saved: saved, destination: dest)
    if let current = index(job.id) {
      jobs[current].stagingCleared = true
      jobs[current].exportSummary = saved.summary ?? jobs[current].exportSummary
      jobs[current].phase = .complete
      jobs[current].waitingForVolume = nil
      jobs[current].message = jobs[current].previousExports == nil ? nil : PreviousExport.pendingMessage
      try persist()
      onEvent?(job.id, .saved)
    }
  }

  private func withVerificationProgress<T: Sendable>(
    for id: UUID, phase: JobPhase,
    _ operation: @escaping @Sendable (BlockingIO.Check, @Sendable (ExportProgress) -> Void) throws -> T
  ) async throws -> T {
    let (updates, sender) = AsyncStream<ExportProgress>.makeStream(bufferingPolicy: .bufferingNewest(1))
    return try await withThrowingTaskGroup(of: T.self) { group in
      group.addTask {
        defer { sender.finish() }
        return try await BlockingIO.run { check in
          try operation(check) { fraction in sender.yield(fraction) }
        }
      }
      var display = VerificationDisplay()
      var lastCheckpoint: SuspendingClock.Instant?
      var seen: Set<ExportStage> = []
      var lastProgress: ExportProgress?
      for await progress in updates where job(id)?.phase == phase {
        lastProgress = progress
        let now = SuspendingClock.now
        guard let next = display.update(progress, phase: phase, now: now) else { continue }
        let first = seen.insert(progress.stage).inserted
        if windowVisible && _metrics[id]?.saveEstimate != nil && next.saveEstimate == nil {
          // Do not leave an invalid estimate visible until the next low-power refresh.
          metrics[id] = next
        } else {
          _metrics[id] = next
          publishProgress(now: now)
        }
        if first || lastCheckpoint.map({ $0.duration(to: now) >= .seconds(10) }) != false {
          lastCheckpoint = now
          await saveProgress()
        }
      }
      do {
        return try await group.next()!
      } catch {
        // The last update may have been throttled for display. Preserve it for diagnostics.
        if let lastProgress, job(id)?.phase == phase {
          _metrics[id] = TransferMetrics(verification: lastProgress.fraction, exportStage: lastProgress.stage)
        }
        throw error
      }
    }
  }

  // A btih and a btmh can be queued independently before either resolves.
  // Recheck after any suspension and never start two workers for the payload.
  private func ensureUniqueIdentity(_ metadata: TorrentMetadata, id: UUID) throws {
    if jobs.contains(where: { $0.id != id && $0.hash == metadata.hash }) {
      throw TransferError("同じ配布のジョブがすでにあります。既存のジョブを確認してください。")
    }
  }

  private func resolveMagnet(_ job: TransferJob, bytes: Data) async throws {
    let temp = root.appendingPathComponent("verify-" + UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: temp) }
    let (metadata, selection, reviewNames) = try await BlockingIO.run { check in
      let m = try TorrentMetadata(bytes, allowMissingLayers: true, check: check)
      guard let link = job.magnet, let magnet = try? MagnetInput(link), magnet.hash == job.hash
      else { throw TransferError("MagnetのInfoHashと一致しません。") }
      try magnet.validate(m)
      try check()
      try DurableFile.replace(bytes, at: temp, exclusive: true)
      let review = job.autoReceiveAll == true && m.selectableFiles.contains(where: FileTree.needsNameReview)
      return (m, Set(m.selectableFiles.map(\.id)), review)
    }
    try Task.checkCancellation()
    guard let current = index(job.id), jobs[current].magnet == job.magnet else { return }
    try ensureUniqueIdentity(metadata, id: job.id)
    try DurableFile.publish(temp, at: inputURL(job.id), exclusive: false)
    var reason: String?
    if reviewNames {
      reason = "自動受信を保留しました。注意マークのある項目と配布元を確認してから、受信するファイルを選んでください。"
    } else if job.autoReceiveAll == true, let bookmark = job.bookmark, let identity = job.destinationIdentity {
      do {
        let (folder, _) = try await BlockingIO.run { _ in
          try DestinationVolume.resolve(bookmark, expected: identity)
        }
        try Task.checkCancellation()
        try await configure(job.id, metadata: metadata, selection: selection, folder: folder,
          up: job.upLimit, down: job.downLimit, expectedDestination: identity, resolving: job)
        return
      } catch is CancellationError { throw CancellationError() } catch {
        reason = (error as? TransferError)?.message ?? "自動受信できません。保存先とアクセス権を確認してください。"
      }
    }
    try Task.checkCancellation()
    guard let i = index(job.id), jobs[i].magnet == job.magnet, jobs[i].phase == .metadata else { return }
    try ensureUniqueIdentity(metadata, id: job.id)
    jobs[i].adoptIdentity(metadata)
    jobs[i].title = metadata.name
    jobs[i].magnet = nil
    jobs[i].autoReceiveAll = nil
    jobs[i].phase = .configure
    jobs[i].selectableCount = selection.count
    jobs[i].selected = selection
    jobs[i].total = metadata.selectableBytes
    jobs[i].message = reason
    try persist()
    onEvent?(job.id, .metadataReady)
  }

  private func consume(_ status: WorkerStatus, job: TransferJob, metadata: TorrentMetadata?)
    async throws -> Bool
  {
    try Task.checkCancellation()
    guard let i = index(job.id), jobs[i].magnet == job.magnet else { return false }
    let session = seedSessions[job.id]
    if session != nil {
      guard status.Downloaded == 0, status.Completed == 0 else { throw ProbeError.reply }
    }
    if status.result == "resolved" {
      guard let bytes = status.resolved else { throw ProbeError.reading }
      try await resolveMagnet(job, bytes: bytes)
      return false
    }
    if status.result != "receiving" && status.result != "retryTracker" { recovery.forget(job.id) }
    if jobs[i].message != nil { jobs[i].message = nil }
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
    if status.result == "checking", oldPhase != .checking { jobs[i].phase = .checking }
    if status.result == "receiving", oldPhase != .downloading { jobs[i].phase = .downloading }
    let now = SuspendingClock.now
    let applied = reservations.confirm(job.id) { [polls] in polls[$0]?.request() }
    let (down, up, sample) = lastTick[job.id, default: TransferTicks()].record(
      at: now, down: status.Downloaded, up: status.Uploaded, limits: applied,
      exchange: status.exchange, workerNS: status.SampleNS)
    let downRate = sample.map { $0.rate($0.down) } ?? metrics[job.id]?.down ?? 0
    let upRate = sample.map { $0.rate($0.up) } ?? metrics[job.id]?.up ?? 0
    // Use @Observable's backing storage only here and for export progress.
    // Notify once for the batch, never defer a phase change or a checkpoint.
    var graphChanged = false
    if (status.result == "receiving" || status.result == "seeding"), let sample {
      if let applied, networkJobs.count > 1 {
        if applied.down > 0 {
          if let limit = sample.downLimit {
            downloadDemand[job.id, default: .init()].observe(bytes: sample.down, seconds: sample.seconds, limit: limit)
          }
        } else { downloadDemand[job.id] = nil }
        if applied.up > 0 {
          if let limit = sample.upLimit {
            uploadDemand[job.id, default: .init()].observe(bytes: sample.up, seconds: sample.seconds, limit: limit)
          }
        } else { uploadDemand[job.id] = nil }
      } else {
        downloadDemand[job.id] = nil
        uploadDemand[job.id] = nil
      }
      graphChanged = _speeds[job.id, default: SpeedSeries()].append(down: downRate, up: upRate, elapsed: sample.seconds)
    }
    let showPeers = wantsPeers(job.id) && status.peerSession == peerSession
    var next = TransferMetrics(
      down: downRate, up: upRate, peers: status.Peers, pendingLayers: status.pendingLayers,
      performance: showPeers ? status.Performance : nil,
      peerAddresses: showPeers ? status.PeerAddresses ?? [] : [], trackerHost: status.TrackerHost, trackerState: status.TrackerState)
    if status.result == "receiving" {
      next.updateWait(previous: metrics[job.id], received: down, now: now)
    }
    if let session = seedSessions[job.id] {
      next.seedMinutes = session.start.duration(to: .now).components.seconds / 60
    }
    let metricsChanged = next != metrics[job.id]
    if metricsChanged { _metrics[job.id] = next }
    let retrying = status.result == "retryTracker"
    let completed = retrying ? jobs[i].completed : (session != nil ? job.total : status.Completed)
    let jobsChanged = jobs[i].completed != completed || down != 0 || up != 0
    polls[job.id]?.updateIdleWait(hidden: !windowVisible, metrics: next, progressed: jobsChanged,
      limits: applied, scheduled: settings.daily != nil, networkJobs: networkJobs.count,
      remaining: status.result == "receiving" && down > 0 && (sample?.seconds ?? 6) <= 5
        ? job.total - status.Completed : nil)
    if recovery.shouldReconnect(job.id, progressed: jobsChanged, peers: status.Peers,
      tracker: retrying ? "retrying" : status.TrackerState, now: now) {
      // Normal teardown waits for the worker before reusing its port and slot.
      jobs[i].phase = .queued
      jobs[i].message = "接続の復旧後もピアが見つからないため、再接続します。"
      save()
      return false
    }
    if jobsChanged {
      var updated = jobs[i]
      updated.completed = completed
      // The final poll before a tracker switch can include useful peer data.
      if down > 0 && (status.result == "receiving" || status.result == "ready" || retrying) {
        updated.lastReceivedAt = Date()
      }
      updated.downloaded = min(Int64.max / 2, updated.downloaded + down)
      updated.uploaded = min(Int64.max / 2, updated.uploaded + up)
      _totals.add(down: down, up: up, seed: session != nil)
      _jobs[i] = updated
    }
    publishProgress(now: now, jobsChanged: jobsChanged, metricsChanged: metricsChanged, graphChanged: graphChanged)
    if let session {
      if session.limit == .hour && session.start.duration(to: .now) >= .seconds(3600) {
        jobs[i].message = "1時間が経過したためシードを停止しました。"
        return false
      }
      if session.limit == .ratio && jobs[i].uploaded - session.initial >= job.total {
        jobs[i].message = "今回の送信量が保存容量に達したためシードを停止しました。"
        return false
      }
    }
    if retrying {
      jobs[i].message = "次の指定トラッカーに接続します。"
      speeds.removeValue(forKey: job.id)
      lastTick.removeValue(forKey: job.id)
      metrics[job.id] = TransferMetrics(trackerState: "retrying")
      return true
    }
    if status.result == "ready" {
      guard metadata != nil, status.Completed == job.total else { throw ProbeError.reply }
      metrics.removeValue(forKey: job.id)
      jobs[i].phase = .verifying
      save()
      return false
    }
    if oldPhase != jobs[i].phase {
      lastSave = now
      save()
    } else if lastSave.duration(to: now) >= .seconds(5) {
      lastSave = now
      await saveProgress()
    }
    return true
  }
}
