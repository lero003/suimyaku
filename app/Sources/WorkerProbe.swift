import AppKit
import CryptoKit
import Darwin
import Foundation

struct WorkerProbe {
    static func run(jobID: UUID = UUID(), checkCanaries: Bool = false,
                    afterTransfer: @Sendable (pid_t) throws -> Void = { _ in }) async throws {
        let files = FileManager.default
        let id = jobID.uuidString.lowercased()
        guard let account = getpwuid(getuid()) else { throw ProbeError.setup }
        let home = URL(fileURLWithPath: String(cString: account.pointee.pw_dir))
        let shared = home.appendingPathComponent("Library/SuimyakuStaging")
        let staging = shared.appendingPathComponent(id)
        let support = try files.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                    appropriateFor: nil, create: true).appendingPathComponent("Suimyaku")
        let privateDir = support.appendingPathComponent(id)
        let expectedSupport = home.appendingPathComponent("Library/Containers/dev.suimyaku.app/Data/Library/Application Support/Suimyaku")
        guard support.standardizedFileURL.path == expectedSupport.standardizedFileURL.path else { throw ProbeError.setup }
        for base in [shared, support] {
            try files.createDirectory(at: base, withIntermediateDirectories: true,
                                      attributes: [.posixPermissions: 0o700])
        }
        // Exclusive creation also rejects a pre-existing session or a symlink.
        guard mkdir(staging.path, 0o700) == 0 else { throw ProbeError.staging }
        defer { try? files.removeItem(at: staging) }
        guard mkdir(privateDir.path, 0o700) == 0 else { throw ProbeError.setup }
        defer { try? files.removeItem(at: privateDir) }
        try await withWorker(shared: shared) { socket, pid in
        try socket.request("transfer", id: id, expected: "staged")
            try afterTransfer(pid)
            try clone(staging: staging, privateDir: privateDir)
            try socket.request(checkCanaries ? "verifyCanaries" : "verifyIsolation", id: id, expected: "isolated")
            try verifyClone(privateDir: privateDir)
        }
    }

    static func withWorker(shared: URL, operation: (ProbeSocket, pid_t) async throws -> Void) async throws {
        let config = NSWorkspace.OpenConfiguration()
        config.activates = false
        config.createsNewApplicationInstance = true
        config.addsToRecentItems = false
        config.promptsUserIfNeeded = false
        let helper = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/SuimyakuWorker.app")
        let worker = try await NSWorkspace.shared.openApplication(at: helper, configuration: config)
        let pid = worker.processIdentifier
        guard pid > 1 else { throw ProbeError.launch }
        func hasExited() -> Bool { kill(pid, 0) == -1 && errno == ESRCH }
        defer {
            if !hasExited() {
                _ = worker.terminate()
                let grace = ContinuousClock.now + .seconds(1)
                while !hasExited(), ContinuousClock.now < grace { usleep(10_000) }
                if !hasExited() { _ = worker.forceTerminate() }
            }
        }
        let path = shared.appendingPathComponent("ipc-\(pid)").path
        // A controller can die before accept. Only reclaim a socket for this
        // newly allocated worker PID, inside our private staging directory.
        var stale = stat()
        if lstat(path, &stale) == 0 {
            guard stale.st_mode & S_IFMT == S_IFSOCK, stale.st_uid == getuid(),
                  unlink(path) == 0 else { throw ProbeError.socketBind }
        }
        let socket = try ProbeSocket(path: path)
        var listeningPathExists = true
        defer { if listeningPathExists { unlink(path) } }
        try socket.acceptWorker(pid: pid)
        guard unlink(path) == 0 else { throw ProbeError.setup }
        listeningPathExists = false
        defer { _ = shutdown(socket.connection, SHUT_RDWR) }
        try await operation(socket, pid)
        _ = shutdown(socket.connection, SHUT_RDWR)
        let deadline = ContinuousClock.now + .seconds(5)
        while !hasExited(), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(25))
        }
        guard hasExited() else { throw ProbeError.shutdown }
    }

    private static func clone(staging: URL, privateDir: URL) throws {
        let directory = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
        let root = open(staging.path, directory)
        guard root >= 0 else { throw ProbeError.clone }
        defer { close(root) }
        let received = openat(root, "received", directory)
        guard received >= 0 else { throw ProbeError.clone }
        defer { close(received) }
        let source = openat(received, "suimyaku.txt", O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard source >= 0 else { throw ProbeError.clone }
        defer { close(source) }
        var st = stat()
        guard fstat(source, &st) == 0, st.st_mode & S_IFMT == S_IFREG,
              st.st_nlink == 1, st.st_size == 106496 else { throw ProbeError.content }
        let dest = open(privateDir.path, directory)
        guard dest >= 0 else { throw ProbeError.clone }
        defer { close(dest) }
        guard fclonefileat(source, dest, "verified.txt", 0) == 0,
              fchmodat(dest, "verified.txt", 0o600, 0) == 0 else { throw ProbeError.clone }
    }

    private static func verifyClone(privateDir: URL) throws {
        let file = try FileHandle(forReadingFrom: privateDir.appendingPathComponent("verified.txt"))
        defer { try? file.close() }
        let bytes = try file.read(upToCount: 106497) ?? Data()
        let hash = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        guard hash == "0950de5de0d636aa5e7f02c9d26b492107e3d6d429c3a486ed99814f1a3ef151" else {
            throw ProbeError.content
        }
    }
}
