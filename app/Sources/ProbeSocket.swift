import Darwin
import Foundation

enum ProbeError: String, Error {
  case setup, launch, timeout, peer, request, reply, clone, content, shutdown
  case staging, writing, reading, pathLength
}

// Each socket has a single request/response owner. Only the descriptor travels
// between the I/O queue and the async session, and its lifetime spans both.
final class ProbeSocket: Sendable {
  let connection: Int32
  init(connection: Int32) { self.connection = connection }
  deinit { close(connection) }

  private static func wait(
    _ fd: Int32, events: Int16, until end: ContinuousClock.Instant,
    check: BlockingIO.Check
  ) throws {
    var p = pollfd(fd: fd, events: events, revents: 0)
    while ContinuousClock.now < end {
      try check()
      let n = poll(&p, 1, 100)
      if n > 0 { return }
      if n < 0 && errno != EINTR { throw OperationFailure("ipc.poll") }
    }
    throw OperationFailure("ipc.timeout", ETIMEDOUT)
  }

  struct Listener: Sendable {
    fileprivate let descriptor: Int32

    func acceptWorker(pid: pid_t) async throws -> ProbeSocket {
      try await BlockingIO.run { check in
        let end = ContinuousClock.now + .seconds(10)
        while true {
          try ProbeSocket.wait(descriptor, events: Int16(POLLIN), until: end, check: check)
          let fd = accept(descriptor, nil, nil)
          if fd < 0 && (errno == EINTR || errno == EAGAIN) { continue }
          guard fd >= 0 else { throw OperationFailure("ipc.accept") }
          let channel = ProbeSocket(connection: fd)
          var peer: pid_t = 0
          var size = socklen_t(MemoryLayout<pid_t>.size)
          guard getsockopt(fd, SOL_LOCAL, LOCAL_PEERPID, &peer, &size) == 0, peer == pid else {
            continue
          }
          var one: Int32 = 1
          guard
            setsockopt(
              fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout.size(ofValue: one))) == 0,
            fcntl(fd, F_SETFL, O_NONBLOCK) == 0
          else { throw OperationFailure("ipc.configure") }
          return channel
        }
      }
    }
  }

  private static func removeListener(in directory: Int32, name: String) throws {
    var st = stat()
    if fstatat(directory, name, &st, AT_SYMLINK_NOFOLLOW) != 0 {
      if errno == ENOENT { return }
      throw OperationFailure("ipc.stat-endpoint")
    }
    guard st.st_mode & S_IFMT == S_IFSOCK, st.st_uid == getuid() else { throw ProbeError.setup }
    guard unlinkat(directory, name, 0) == 0 else { throw OperationFailure("ipc.unlink") }
  }

  // Binding before launch lets the worker dial once. The scope always closes
  // the backlog before teardown, including when accept is cancelled.
  static func withListener<T: Sendable>(in shared: URL, operation: (Listener) async throws -> T)
    async throws -> T
  {
    try Task.checkCancellation()
    let endpoint = "ipc-0"
    let path = shared.appendingPathComponent(endpoint).path
    var address = sockaddr_un()
    let bytes = Array(path.utf8CString)
    guard bytes.count <= MemoryLayout.size(ofValue: address.sun_path) else {
      throw ProbeError.pathLength
    }
    let directory = open(shared.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
    guard directory >= 0 else { throw OperationFailure("ipc.open-shared-directory") }
    defer { close(directory) }
    let lockName = ".ipc-start.lock"
    let lock = openat(
      directory, lockName, O_CREAT | O_RDWR | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC, 0o600)
    guard lock >= 0 else { throw OperationFailure("ipc.open-start-lock") }
    defer { close(lock) }
    var owner = stat()
    guard fstat(lock, &owner) == 0 else { throw OperationFailure("ipc.stat-start-lock") }
    guard owner.st_mode & S_IFMT == S_IFREG, owner.st_uid == getuid(), owner.st_nlink == 1 else {
      throw ProbeError.setup
    }
    // Serialize only launch and PID authentication across controllers. The
    // returned connection keeps working after this lock and listener close.
    let end = ContinuousClock.now + .seconds(35)
    while flock(lock, LOCK_EX | LOCK_NB) != 0 {
      if errno != EWOULDBLOCK && errno != EINTR { throw OperationFailure("ipc.start-lock") }
      guard ContinuousClock.now < end else {
        throw OperationFailure("ipc.start-lock-timeout", ETIMEDOUT)
      }
      try await Task.sleep(for: .milliseconds(40))
    }
    try Task.checkCancellation()
    var current = stat()
    guard fstatat(directory, lockName, &current, AT_SYMLINK_NOFOLLOW) == 0,
      owner.st_dev == current.st_dev, owner.st_ino == current.st_ino
    else { throw ProbeError.setup }
    try removeListener(in: directory, name: endpoint)
    withUnsafeMutableBytes(of: &address.sun_path) {
      $0.copyBytes(from: bytes.map { UInt8(bitPattern: $0) })
    }
    address.sun_family = sa_family_t(AF_UNIX)
    address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
    let listener = socket(AF_UNIX, SOCK_STREAM, 0)
    guard listener >= 0 else { throw OperationFailure("ipc.socket") }
    defer { close(listener) }
    let bound = withUnsafePointer(to: &address) {
      $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
        bind(listener, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
      }
    }
    guard bound == 0 else { throw OperationFailure("ipc.bind") }
    defer { try? removeListener(in: directory, name: endpoint) }
    guard fchmodat(directory, endpoint, 0o600, AT_SYMLINK_NOFOLLOW) == 0 else {
      throw OperationFailure("ipc.chmod")
    }
    guard listen(listener, 8) == 0 else { throw OperationFailure("ipc.listen") }
    guard fcntl(listener, F_SETFL, O_NONBLOCK) == 0 else {
      throw OperationFailure("ipc.configure-listener")
    }
    return try await operation(Listener(descriptor: listener))
  }

  #if SUIMYAKU_PROBE
    func request(_ op: String, id: String, expected: String) async throws {
      struct Request: Encodable {
        let version = 1
        let jobID, op: String
      }
      struct Reply: Decodable {
        let version, peerBytes: Int
        let jobID, result: String
      }
      let r: Reply = try await exchange(Request(jobID: id, op: op))
      guard r.version == 1, r.jobID == id, r.result == expected, r.peerBytes == 106496 else {
        throw ProbeError.reply
      }
    }
  #endif

  func exchange<Q: Encodable, R: Decodable & Sendable>(_ request: Q) async throws -> R {
    let (reply, _): (R, Data) = try await exchange(request, sending: []) { _ in 0 }
    return reply
  }

  /// Control frames stay small. Optional binary bodies immediately follow the
  /// newline and share the same cancellation checks and absolute deadline.
  func exchange<Q: Encodable, R: Decodable & Sendable>(
    _ request: Q, sending payload: [Data],
    replyBytes: @escaping @Sendable (R) throws -> Int
  ) async throws -> (R, Data) {
    let frame = try JSONEncoder().encode(request) + Data([10])
    guard frame.count <= 4096 else { throw ProbeError.request }
    return try await BlockingIO.run { [self] check in
      let end = ContinuousClock.now + .seconds(35)
      for part in [frame] + payload {
        var offset = 0
        while offset < part.count {
          try Self.wait(connection, events: Int16(POLLOUT), until: end, check: check)
          let n = part.withUnsafeBytes {
            send(connection, $0.baseAddress!.advanced(by: offset), part.count - offset, 0)
          }
          if n < 0 && (errno == EINTR || errno == EAGAIN) { continue }
          guard n > 0 else { throw OperationFailure("ipc.send", n == 0 ? EPIPE : errno) }
          offset += n
        }
      }
      var header = Data()
      var buf = [UInt8](repeating: 0, count: 1024)
      while header.count < 4096 {
        try Self.wait(connection, events: Int16(POLLIN), until: end, check: check)
        let n = read(connection, &buf, min(buf.count, 4096 - header.count))
        if n < 0 && (errno == EINTR || errno == EAGAIN) { continue }
        guard n > 0 else { throw OperationFailure("ipc.read", n == 0 ? ECONNRESET : errno) }
        header.append(contentsOf: buf.prefix(n))
        guard let newline = header.firstIndex(of: 10) else { continue }
        let reply = try JSONDecoder().decode(R.self, from: header[..<newline])
        let count = try replyBytes(reply)
        let tail = header[(newline + 1)...]
        guard count >= tail.count, count <= TorrentMetadata.maxBytes else { throw ProbeError.reply }
        var body = Data(count: count)
        body.replaceSubrange(0..<tail.count, with: tail)
        var offset = tail.count
        while offset < count {
          try Self.wait(connection, events: Int16(POLLIN), until: end, check: check)
          let n = body.withUnsafeMutableBytes {
            read(connection, $0.baseAddress!.advanced(by: offset), count - offset)
          }
          if n < 0 && (errno == EINTR || errno == EAGAIN) { continue }
          guard n > 0 else { throw OperationFailure("ipc.read-body", n == 0 ? ECONNRESET : errno) }
          offset += n
        }
        return (reply, body)
      }
      throw ProbeError.reply
    }
  }
}
