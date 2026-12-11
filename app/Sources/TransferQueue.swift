import AppKit
import Foundation
import Observation

enum JobPhase: String, Codable {
    case configure = "ファイル選択待ち", queued = "待機中", downloading = "Stagingに受信中"
    case metadata = "メタデータ取得中", verifying = "検証・保存中", seeding = "シード中"
    case paused = "一時停止", complete = "完了", failed = "停止"
}

struct TransferJob: Identifiable, Codable, Sendable {
    var id = UUID()
    let hash: String
    var title: String
    var magnet: String?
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
}

struct QueueSettings: Codable {
    var concurrency = 3
    var downKiB = 0, upKiB = 0
    var discovery = true, preventSleep = true
}
struct TransferMetrics {
    var down: Int64 = 0, up: Int64 = 0
    var peers = 0
    var verification = 0.0
}
private struct Journal: Codable { let jobs: [TransferJob]; let settings: QueueSettings }

@Observable @MainActor
final class TransferQueue {
    private(set) var jobs: [TransferJob] = []
    var settings = QueueSettings()
    var metrics: [UUID: TransferMetrics] = [:]
    var notice: String?
    var revision = 0
    @ObservationIgnored private var running: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored private var assertions: [UUID: NSObjectProtocol] = [:]
    @ObservationIgnored private var lastTick: [UUID: (time: Date, down: Int64, up: Int64)] = [:]
    @ObservationIgnored private var loaded = false
    let root: URL
    init(root: URL? = nil) {
        self.root = root ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Suimyaku/Transfers")
    }
    func load() {
        guard !loaded else { return }
        do {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            let url = root.appendingPathComponent("queue.json")
            if FileManager.default.fileExists(atPath: url.path) {
                let state = try JSONDecoder().decode(Journal.self, from: Data(contentsOf: url))
                jobs = state.jobs; settings = state.settings
                for i in jobs.indices where [.downloading,.metadata,.seeding,.verifying].contains(jobs[i].phase) { jobs[i].phase = .queued }
            }
            loaded = true; schedule()
        } catch { notice = "キューを開けません。保存済みのデータを確認してください。" }
    }
    private func persist() throws {
        guard loaded else { throw TransferError("キューが使用できません。") }
        try JSONEncoder().encode(Journal(jobs: jobs, settings: settings)).write(to: root.appendingPathComponent("queue.json"), options: .atomic)
    }
    private func save() { do { try persist() } catch { notice = "キューの保存に失敗しました。" } }
    private func index(_ id: UUID) -> Int? { jobs.firstIndex { $0.id == id } }
    func job(_ id: UUID?) -> TransferJob? { jobs.first { $0.id == id } }
    func inputURL(_ id: UUID) -> URL { root.appendingPathComponent(id.uuidString + ".torrent") }
    func metadata(_ id: UUID) throws -> TorrentMetadata { try TorrentMetadata(readBoundedFile(inputURL(id), limit: TorrentMetadata.maxBytes)) }
    func isRunning(_ id: UUID) -> Bool { running[id] != nil }
    func importTorrent(_ url: URL) async throws -> UUID {
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        let (raw, m) = try await Task.detached {
            let raw = try readBoundedFile(url, limit: TorrentMetadata.maxBytes)
            return (raw, try TorrentMetadata(raw))
        }.value
        if let previous = jobs.first(where: { $0.hash == m.hash }) { return previous.id }
        let job = TransferJob(hash: m.hash, title: m.name, selected: Set(m.files.filter { !$0.padding }.map(\.id)), total: m.size)
        try raw.write(to: inputURL(job.id), options: .withoutOverwriting)
        do { try add(job) } catch { try? FileManager.default.removeItem(at: inputURL(job.id)); throw error }
        return job.id
    }
    func importMagnet(_ raw: String) throws -> UUID {
        let magnet = try MagnetInput(raw)
        if let previous = jobs.first(where: { $0.hash == magnet.hash }) { return previous.id }
        let job = TransferJob(hash: magnet.hash, title: magnet.name, magnet: raw, phase: .queued)
        try add(job); schedule(); return job.id
    }
    private func add(_ job: TransferJob) throws {
        jobs.append(job)
        do { try persist() } catch { jobs.removeLast(); throw error }
    }
    func configure(_ id: UUID, metadata: TorrentMetadata, selection: Set<Int>, folder: URL, up: Int, down: Int) throws {
        guard let i = index(id), running[id] == nil, !selection.isEmpty else { throw TransferError("ファイルを選択してください。") }
        let access = folder.startAccessingSecurityScopedResource()
        defer { if access { folder.stopAccessingSecurityScopedResource() } }
        let total = metadata.files.filter { selection.contains($0.id) && !$0.padding }.reduce(Int64(0)) { $0 + $1.length }
        guard try VerifiedExport.available(folder) - (2 << 30) >= total else { throw TransferError("保存先の空き容量が不足しています。") }
        let shared = try TransferSession.shared
        try FileManager.default.createDirectory(at: shared, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        guard try VerifiedExport.available(shared) - (2 << 30) >= max(0, total - jobs[i].completed) else { throw TransferError("Stagingの空き容量が不足しています。") }
        let path = folder.resolvingSymlinksInPath().standardizedFileURL.path + "/"
        guard !(path.hasPrefix(shared.resolvingSymlinksInPath().standardizedFileURL.path + "/")) else {
            throw TransferError("保存先にはStagingの外のフォルダを選んでください。")
        }
        guard !FileManager.default.fileExists(atPath: folder.appendingPathComponent(metadata.name).path) else {
            throw TransferError("保存先に同名の項目があります。別のフォルダを選んでください。")
        }
        let bookmark = try folder.bookmarkData(options: .withSecurityScope, includingResourceValuesForKeys: nil, relativeTo: nil)
        jobs[i].bookmark = bookmark; jobs[i].destinationName = folder.lastPathComponent
        jobs[i].selected = selection; jobs[i].total = total; jobs[i].upLimit = up; jobs[i].downLimit = down
        jobs[i].phase = .queued; jobs[i].published = false; jobs[i].message = nil
        try persist(); schedule()
    }
    func start(_ id: UUID) {
        guard let i = index(id), running[id] == nil else { return }
        jobs[i].phase = jobs[i].bookmark != nil || jobs[i].magnet != nil ? .queued : .configure
        jobs[i].message = nil; save(); schedule()
    }
    func pause(_ id: UUID) {
        guard let i = index(id) else { return }
        jobs[i].phase = .paused; running[id]?.cancel(); save()
    }
    func prioritize(_ id: UUID) {
        guard let i = index(id) else { return }; jobs.insert(jobs.remove(at: i), at: 0); save(); schedule()
    }
    func remove(_ id: UUID, staging: Bool) throws {
        guard running[id] == nil, let i = index(id) else { throw TransferError("停止処理が完了してから削除してください。") }
        if staging {
            let url = try TransferSession.shared.appendingPathComponent(id.uuidString.lowercased())
            if FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }
        }
        let removed = jobs.remove(at: i)
        do { try persist() } catch { jobs.insert(removed, at: i); throw error }
        try? FileManager.default.removeItem(at: inputURL(id))
        metrics.removeValue(forKey: id)
    }
    func applySettings(_ value: QueueSettings) {
        settings = value
        for (id,task) in running { if let i = index(id) { jobs[i].phase = .queued }; task.cancel() }
        save(); schedule()
    }
    private func schedule() {
        for item in jobs where running.count < max(1,min(settings.concurrency,3)) && item.phase == .queued && running[item.id] == nil {
            running[item.id] = Task { await execute(item) }
        }
    }
    private func execute(_ job: TransferJob) async {
        defer {
            if let token = assertions.removeValue(forKey: job.id) { ProcessInfo.processInfo.endActivity(token) }
            lastTick.removeValue(forKey: job.id); metrics.removeValue(forKey: job.id)
            running.removeValue(forKey: job.id); revision += 1; save(); schedule()
        }
        guard let i = index(job.id), !Task.isCancelled else { return }
        do {
            let raw: Data? = try job.magnet == nil ? readBoundedFile(inputURL(job.id), limit: TorrentMetadata.maxBytes) : nil
            let m = try raw.map(TorrentMetadata.init)
            guard m?.hash == job.hash || job.magnet != nil else { throw TransferError("保存したメタデータが一致しません。") }
            let names = m?.files.filter { job.selected.contains($0.id) && !$0.padding }.map(\.storageName) ?? []
            func limit(_ local: Int, _ global: Int) -> Int {
                let share = global == 0 ? 0 : max(1,global / max(1,settings.concurrency))
                return local == 0 ? share : (share == 0 ? local : min(share,local))
            }
            let plan = WorkerPlan(hash: job.hash, magnet: job.magnet ?? "", selected: names,
                                  downKiB: limit(job.downLimit,settings.downKiB), upKiB: limit(job.upLimit,settings.upKiB),
                                  discovery: settings.discovery)
            jobs[i].phase = m == nil ? .metadata : .downloading
            save()
            if settings.preventSleep { assertions[job.id] = ProcessInfo.processInfo.beginActivity(options: .idleSystemSleepDisabled, reason: "Suimyaku transfer") }
            try await TransferSession.receive(id: job.id,input: raw,plan: plan) { [self] status in
                try await consume(status, job: job, metadata: m)
            }
        } catch {
            if let i = index(job.id), !Task.isCancelled {
                jobs[i].phase = .failed; jobs[i].message = (error as? TransferError)?.message ?? "転送または保存に失敗しました。保存先と接続を確認してください。"
            }
        }
    }
    private func consume(_ status: WorkerStatus, job: TransferJob, metadata: TorrentMetadata?) async throws -> Bool {
        try Task.checkCancellation()
        guard let i = index(job.id) else { return false }
        let staging = try TransferSession.shared.appendingPathComponent(job.id.uuidString.lowercased())
        if status.result == "resolved" {
            let bytes = try readBoundedFile(staging.appendingPathComponent("resolved.torrent"), limit: TorrentMetadata.maxBytes)
            let parsed = try TorrentMetadata(bytes)
            guard parsed.hash == job.hash else { throw TransferError("MagnetのInfoHashと一致しません。") }
            try bytes.write(to: inputURL(job.id), options: .atomic)
            jobs[i].title = parsed.name; jobs[i].magnet = nil; jobs[i].phase = .configure
            jobs[i].selected = Set(parsed.files.filter { !$0.padding }.map(\.id)); jobs[i].total = parsed.size
            return false
        }
        let now = Date()
        let previous = lastTick[job.id] ?? (time: now, down: 0, up: 0)
        let elapsed = max(0.01,now.timeIntervalSince(previous.time))
        let down = max(0,status.Downloaded - previous.down), up = max(0,status.Uploaded - previous.up)
        metrics[job.id] = TransferMetrics(down: Int64(Double(down)/elapsed),up: Int64(Double(up)/elapsed),peers: status.Peers)
        lastTick[job.id] = (now,status.Downloaded,status.Uploaded)
        jobs[i].completed = status.Completed; jobs[i].downloaded += down; jobs[i].uploaded += up
        if jobs[i].phase == .seeding { jobs[i].seedSeconds += elapsed }
        if status.result == "ready", let metadata {
            if !jobs[i].published {
                guard let bookmark = job.bookmark else { throw TransferError("保存先を選択してください。") }
                var stale = false
                let dest = try URL(resolvingBookmarkData: bookmark,options: [.withSecurityScope,.withoutUI],relativeTo:nil,bookmarkDataIsStale:&stale)
                let access = dest.startAccessingSecurityScopedResource()
                defer { if access { dest.stopAccessingSecurityScopedResource() } }
                if stale { jobs[i].bookmark = try dest.bookmarkData(options: .withSecurityScope, includingResourceValuesForKeys: nil, relativeTo: nil) }
                jobs[i].phase = .verifying; save()
                let root = self.root
                try await Self.export(metadata, job: job, staging: staging, root: root, dest: dest) { percent in
                    Task { @MainActor in self.metrics[job.id,default: TransferMetrics()].verification = percent }
                }
                guard let current = index(job.id) else { return false }
                jobs[current].published = true
                if Task.isCancelled { return false }
            }
            guard let current = index(job.id) else { return false }
            jobs[current].phase = .seeding
            if jobs[current].uploaded >= jobs[current].total || jobs[current].seedSeconds >= 24 * 3600 {
                jobs[current].phase = .complete; return false
            }
        }
        save()
        return true
    }
    nonisolated private static func export(_ metadata: TorrentMetadata, job: TransferJob, staging: URL, root: URL,
                                            dest: URL, progress: @Sendable (Double) -> Void) async throws {
        try VerifiedExport.run(metadata: metadata, selected: job.selected, staging: staging, privateRoot: root, destination: dest, progress: progress)
    }
}
