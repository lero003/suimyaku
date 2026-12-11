import Darwin
import Foundation

struct WorkerPlan: Codable, Sendable {
    let hash: String
    let magnet: String
    let selected: [String]
    let downKiB, upKiB: Int
    let discovery: Bool
}

struct WorkerStatus: Decodable, Sendable {
    let version: Int
    let jobID, result: String
    let Completed, Uploaded, Downloaded: Int64
    let Peers: Int
}

enum TransferSession {
    static var shared: URL {
        get throws {
            guard let user = getpwuid(getuid()) else { throw ProbeError.setup }
            return URL(fileURLWithPath: String(cString: user.pointee.pw_dir)).appendingPathComponent("Library/SuimyakuStaging")
        }
    }
    static func receive(id: UUID, input: Data?, plan: WorkerPlan,
                        update: @Sendable (WorkerStatus) async throws -> Bool) async throws {
        struct Command: Encodable { let version = 1; let op, jobID: String }
        let shared = try shared
        let key = id.uuidString.lowercased()
        let job = shared.appendingPathComponent(key)
        try FileManager.default.createDirectory(at: shared, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        if mkdir(job.path, 0o700) != 0 && errno != EEXIST { throw ProbeError.staging }
        var st = stat()
        guard lstat(job.path, &st) == 0, st.st_mode & S_IFMT == S_IFDIR, st.st_uid == getuid() else { throw ProbeError.staging }
        if let input { try input.write(to: job.appendingPathComponent("input.torrent"), options: .atomic) }
        let resolved = job.appendingPathComponent("resolved.torrent")
        if !plan.magnet.isEmpty { if unlink(resolved.path) != 0 && errno != ENOENT { throw ProbeError.staging } }
        try JSONEncoder().encode(plan).write(to: job.appendingPathComponent("plan.json"), options: .atomic)
        try await WorkerProbe.withWorker(shared: shared) { socket, _ in
            var op = "download"
            while true {
                try Task.checkCancellation()
                let reply: WorkerStatus = try socket.exchange(Command(op: op, jobID: key))
                guard reply.version == 1, reply.jobID == key else { throw ProbeError.reply }
                switch reply.result {
                case "resolved","ready","receiving","metadata":
                    if try await !update(reply) { return }
                case "space": throw TransferError("Stagingの空き容量が2 GiB未満です。")
                case "noTracker": throw TransferError("使用できるトラッカーがありません。")
                case "invalid": throw TransferError("ワーカーがメタデータを受理できませんでした。")
                case "storage": throw TransferError("Stagingに書き込めません。")
                default: throw TransferError("ワーカーの接続に失敗しました。")
                }
                op = "status"
                try await Task.sleep(for: .milliseconds(800))
            }
        }
    }
}

struct MagnetInput {
    let hash, name: String
    init(_ input: String) throws {
        let error = TransferError("v1のInfoHashを含む有効なMagnetリンクを入力してください。")
        guard input.utf8.count <= 16 * 1024, let c = URLComponents(string: input),
              c.scheme?.lowercased() == "magnet" else { throw error }
        let hashes = (c.queryItems ?? []).filter { $0.name == "xt" }.compactMap(\.value).filter { $0.lowercased().hasPrefix("urn:btih:") }
        guard hashes.count == 1 else { throw error }
        let raw = String(hashes[0].dropFirst(9)).lowercased()
        if raw.utf8.count == 40, raw.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) {
            hash = raw
        } else if raw.utf8.count == 32 {
            var result = Data(), bits = 0, buffer = 0
            let alphabet = Array("abcdefghijklmnopqrstuvwxyz234567".utf8)
            for c in raw.utf8 {
                guard let i = alphabet.firstIndex(of: c) else { throw error }
                buffer = (buffer << 5) | i; bits += 5
                if bits >= 8 { bits -= 8; result.append(UInt8(buffer >> bits)); buffer &= (1 << bits) - 1 }
            }
            hash = hex(result)
        } else { throw error }
        name = (c.queryItems ?? []).first { $0.name == "dn" }?.value ?? hash
    }
}
