import AppKit
import CryptoKit
import Darwin
import Foundation

struct WorkerProbe {
    static func run(canaryID: UUID? = nil) async throws {
        let files = FileManager.default
        let id = (canaryID ?? UUID()).uuidString.lowercased()
        let home = URL(fileURLWithPath: String(cString: getpwuid(getuid()).pointee.pw_dir))
        let shared = home.appendingPathComponent("Library/SuimyakuStaging")
        let staging = shared.appendingPathComponent(id)
        let support = try files.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                    appropriateFor: nil, create: true).appendingPathComponent("Suimyaku")
        let privateDir = support.appendingPathComponent(id)
        for base in [shared, support] {
            try files.createDirectory(at: base, withIntermediateDirectories: true,
                                      attributes: [.posixPermissions: 0o700])
        }
        // Exclusive creation also rejects a pre-existing session or a symlink.
        guard mkdir(staging.path, 0o700) == 0 else { throw ProbeError.staging }
        defer { try? files.removeItem(at: staging) }
        guard mkdir(privateDir.path, 0o700) == 0 else { throw ProbeError.setup }
        defer { try? files.removeItem(at: privateDir) }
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
        defer { if !hasExited() { _ = worker.terminate() } }
        let path = shared.appendingPathComponent("ipc-\(worker.processIdentifier)").path
        let socket = try ProbeSocket(path: path)
        defer { unlink(path) }
        try socket.acceptWorker(pid: worker.processIdentifier)
        try socket.request("transfer", id: id, expected: "staged")
        try clone(staging: staging, privateDir: privateDir)
        try socket.request(canaryID == nil ? "verifyIsolation" : "verifyCanaries", id: id, expected: "isolated")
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
        let file = try FileHandle(forReadingFrom: privateDir.appendingPathComponent("verified.txt"))
        defer { try? file.close() }
        let bytes = try file.read(upToCount: 106497) ?? Data()
        let hash = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        guard hash == "0950de5de0d636aa5e7f02c9d26b492107e3d6d429c3a486ed99814f1a3ef151" else {
            throw ProbeError.content
        }
    }
}
