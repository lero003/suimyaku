import Darwin
import Foundation

extension TransferChecks {
  @MainActor static func checkFileDescriptors() async throws {
    #if FD_CHECKS
      guard Bundle.main.bundleIdentifier == "dev.suimyaku.fdchecks",
        let account = getpwuid(getuid()) else { throw ProbeError.setup }
      let root = URL(fileURLWithPath: String(cString: account.pointee.pw_dir))
        .appendingPathComponent("Library/SuimyakuFDChecks")
      let fm = FileManager.default
      try fm.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
      let a = UUID().uuidString.lowercased()
      let b = UUID().uuidString.lowercased()
      var created: [URL] = []
      defer { for url in created { try? fm.removeItem(at: url) } }
      for id in [a, b] {
        let folder = root.appendingPathComponent(id)
        guard mkdir(folder.path, 0o700) == 0 else { throw OperationFailure("fd.mkdir") }
        created.append(folder)
        for name in ["payload", "input.torrent"] {
          try Data(id.utf8).write(to: folder.appendingPathComponent(name), options: .withoutOverwriting)
        }
      }
      try await exerciseWorkers(root, a, b)
      for id in [a, b] {
        let file = root.appendingPathComponent(id).appendingPathComponent("payload")
        let input = root.appendingPathComponent(id).appendingPathComponent("input.torrent")
        try require(try Data(contentsOf: input) == Data(id.utf8), "input modified")
        try require(try Data(contentsOf: file) == Data((id + "-ok").utf8), "FD readback mismatch")
      }
      print("OK FD sandbox: two PID-checked workers, approved SCM_RIGHTS I/O, direct reads, writes and unlinks denied")
    #else
      throw TransferError("FD checks require the isolated make fd-checks target")
    #endif
  }

  #if FD_CHECKS
    private static func exerciseWorkers(_ root: URL, _ a: String, _ b: String) async throws {
      // The listener is released after authenticating each PID. Keep both
      // helpers alive to test two independent grants against the same root.
      try await WorkerProbe.withWorker(shared: root) { first, pid in
        try await WorkerProbe.withWorker(shared: root) { second, other in
          try require(pid != other, "helper was reused")
          try await sendFile(root: root, own: a, other: b, socket: first)
          try await sendFile(root: root, own: b, other: a, socket: second)
        }
      }
    }

    private static func sendFile(root: URL, own: String, other: String, socket: ProbeSocket) async throws {
      struct Request: Encodable { let own, other: String }
      struct Reply: Decodable, Sendable { let result: String }
      let file = root.appendingPathComponent(own).appendingPathComponent("payload")
      let fd = open(file.path, O_RDWR | O_CLOEXEC | O_NOFOLLOW)
      guard fd >= 0 else { throw OperationFailure("fd.open") }
      defer { close(fd) }
      guard sendApprovedFD(socket.connection, fd) == 1 else { throw OperationFailure("fd.sendmsg") }
      let reply: Reply = try await socket.exchange(Request(own: own, other: other))
      try require(reply.result == "ok", "FD probe failed at " + reply.result)
    }
  #endif
}
