import AppKit
import CryptoKit
import Darwin
import Foundation

// Keep the LaunchServices instance until shutdown. Numeric process IDs are
// used only to authenticate the peer, never to signal or terminate a process.
@MainActor
private final class WorkerInstance {
  private let application: NSRunningApplication
  nonisolated let pid: pid_t
  nonisolated let connection: Result<ProbeSocket, Error>

  init(helper: URL, listener: ProbeSocket.Listener) async throws {
    let config = NSWorkspace.OpenConfiguration()
    config.activates = false
    config.createsNewApplicationInstance = true
    config.addsToRecentItems = false
    config.promptsUserIfNeeded = false
    try Task.checkCancellation()
    let worker = try await NSWorkspace.shared.openApplication(at: helper, configuration: config)
    let id = worker.processIdentifier
    guard id > 1, id != getpid(), let bundleID = Bundle(url: helper)?.bundleIdentifier,
      bundleID != Bundle.main.bundleIdentifier, worker.bundleIdentifier == bundleID
    else { throw ProbeError.launch }
    application = worker
    pid = id
    do {
      connection = .success(try await listener.acceptWorker(pid: id))
    } catch {
      connection = .failure(error)
    }
  }

  func close() async throws {
    if let socket = try? connection.get() { _ = shutdown(socket.connection, SHUT_RDWR) }
    let exited = await Task { await Self.waitForExit(application) }.value
    #if SUIMYAKU_CHECKS
      // Always reap the real test worker before simulating a lost exit confirmation.
      if WorkerProbe.simulateShutdownTimeout && Task.isCancelled { throw ProbeError.shutdown }
    #endif
    guard exited else { throw ProbeError.shutdown }
  }

  private static func waitForExit(_ application: NSRunningApplication) async -> Bool {
    let deadline = ContinuousClock.now + .seconds(6)
    while !application.isTerminated && ContinuousClock.now < deadline {
      try? await Task.sleep(for: .milliseconds(30))
    }
    return application.isTerminated
  }
}

struct WorkerProbe {
  #if SUIMYAKU_CHECKS
    @TaskLocal static var simulateShutdownTimeout = false
  #endif

  #if SUIMYAKU_PROBE
    static func run(
      jobID: UUID = UUID(), checkCanaries: Bool = false,
      afterTransfer: @Sendable (pid_t) throws -> Void = { _ in }
    ) async throws {
      let files = FileManager.default
      let id = jobID.uuidString.lowercased()
      guard let account = getpwuid(getuid()) else { throw ProbeError.setup }
      let home = URL(fileURLWithPath: String(cString: account.pointee.pw_dir))
      let shared = home.appendingPathComponent("Library/SuimyakuStaging")
      let staging = shared.appendingPathComponent(id)
      let support = try files.url(
        for: .applicationSupportDirectory, in: .userDomainMask,
        appropriateFor: nil, create: true
      ).appendingPathComponent("Suimyaku")
      let privateDir = support.appendingPathComponent(id)
      let expectedSupport = home.appendingPathComponent(
        "Library/Containers/dev.suimyaku.probe/Data/Library/Application Support/Suimyaku")
      guard support.standardizedFileURL.path == expectedSupport.standardizedFileURL.path else {
        throw ProbeError.setup
      }
      for base in [shared, support] {
        try files.createDirectory(
          at: base, withIntermediateDirectories: true,
          attributes: [.posixPermissions: 0o700])
      }
      // Exclusive creation also rejects a pre-existing session or a symlink.
      guard mkdir(staging.path, 0o700) == 0 else { throw ProbeError.staging }
      defer { try? files.removeItem(at: staging) }
      guard mkdir(privateDir.path, 0o700) == 0 else { throw ProbeError.setup }
      defer { try? files.removeItem(at: privateDir) }
      try await withWorker(shared: shared) { socket, pid in
        try await socket.request("transfer", id: id, expected: "staged")
        try afterTransfer(pid)
        try clone(staging: staging, privateDir: privateDir)
        try await socket.request(
          checkCanaries ? "verifyCanaries" : "verifyIsolation", id: id, expected: "isolated")
        try verifyClone(privateDir: privateDir)
      }
    }

  #endif

  static func withWorker(shared: URL, operation: (ProbeSocket, pid_t) async throws -> Void)
    async throws
  {
    // Return a single owner across the async listener boundary. A tuple of
    // (pid, Result<socket, Error>) lost its first element in optimized builds.
    let worker = try await ProbeSocket.withListener(in: shared) { listener in
      let helper = Bundle.main.bundleURL.appendingPathComponent(
        "Contents/Helpers/SuimyakuWorker.app")
      return try await WorkerInstance(helper: helper, listener: listener)
    }
    let result: Result<Void, Error>
    do {
      try Task.checkCancellation()
      try await operation(worker.connection.get(), worker.pid)
      result = .success(())
    } catch { result = .failure(error) }
    // IPC EOF cancels the engine. The worker owns its shutdown deadline.
    // Wait even when this transfer has been cancelled, before reusing its slot.
    try await worker.close()
    try result.get()
  }

  #if SUIMYAKU_PROBE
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
        st.st_nlink == 1, st.st_size == 106496
      else { throw ProbeError.content }
      let dest = open(privateDir.path, directory)
      guard dest >= 0 else { throw ProbeError.clone }
      defer { close(dest) }
      guard fclonefileat(source, dest, "verified.txt", 0) == 0,
        fchmodat(dest, "verified.txt", 0o600, 0) == 0
      else { throw ProbeError.clone }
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
  #endif
}
