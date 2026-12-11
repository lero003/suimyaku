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

  static func acceptWorker(path: String, pid: pid_t) async throws -> ProbeSocket {
    try await BlockingIO.run { check in
      var address = sockaddr_un()
      let bytes = Array(path.utf8CString)
      guard bytes.count <= MemoryLayout.size(ofValue: address.sun_path) else {
        throw ProbeError.pathLength
      }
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
      defer { unlink(path) }
      guard chmod(path, 0o600) == 0 else { throw OperationFailure("ipc.chmod") }
      guard listen(listener, 8) == 0 else { throw OperationFailure("ipc.listen") }
      guard fcntl(listener, F_SETFL, O_NONBLOCK) == 0 else {
        throw OperationFailure("ipc.configure-listener")
      }
      let end = ContinuousClock.now + .seconds(10)
      while true {
        try wait(listener, events: Int16(POLLIN), until: end, check: check)
        let fd = accept(listener, nil, nil)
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
          setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout.size(ofValue: one)))
            == 0,
          fcntl(fd, F_SETFL, O_NONBLOCK) == 0
        else { throw OperationFailure("ipc.configure") }
        return channel
      }
    }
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
    let frame = try JSONEncoder().encode(request) + Data([10])
    guard frame.count <= 4096 else { throw ProbeError.request }
    return try await BlockingIO.run { [self] check in
      let end = ContinuousClock.now + .seconds(35)
      var offset = 0
      while offset < frame.count {
        try Self.wait(connection, events: Int16(POLLOUT), until: end, check: check)
        let n = frame.withUnsafeBytes {
          send(connection, $0.baseAddress!.advanced(by: offset), frame.count - offset, 0)
        }
        if n < 0 && (errno == EINTR || errno == EAGAIN) { continue }
        guard n > 0 else { throw OperationFailure("ipc.send", n == 0 ? EPIPE : errno) }
        offset += n
      }
      var reply = Data()
      var buf = [UInt8](repeating: 0, count: 1024)
      while reply.count < 4096 {
        try Self.wait(connection, events: Int16(POLLIN), until: end, check: check)
        let n = read(connection, &buf, min(buf.count, 4096 - reply.count))
        if n < 0 && (errno == EINTR || errno == EAGAIN) { continue }
        guard n > 0 else { throw OperationFailure("ipc.read", n == 0 ? ECONNRESET : errno) }
        reply.append(contentsOf: buf.prefix(n))
        if let end = reply.firstIndex(of: 10) {
          guard end == reply.count - 1 else { throw ProbeError.reply }
          return try JSONDecoder().decode(R.self, from: reply[..<end])
        }
      }
      throw ProbeError.reply
    }
  }
}
