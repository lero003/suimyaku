import Foundation
import Darwin

// One anonymous socket per authenticated worker. Requests contain a protocol
// version and a v1 file index, never a path or a selectable job identifier.
struct StorageBroker: Sendable {
  let seed: SavedSeedSource?
  let payload: FileHandle?
  let approved: [Int: String]
  let readOnly: Bool
  let hasPriorData: Bool

  init(seed: SavedSeedSource) {
    self.seed = seed
    payload = nil
    approved = [:]
    readOnly = true
    hasPriorData = false
  }

  init(root: URL, id: UUID, metadata: TorrentMetadata?, selection: Set<Int>, readOnly: Bool) throws {
    seed = nil
    self.readOnly = readOnly
    let job = try StagingDirectory(shared: root, id: id)
    try job.removeLegacyInputs()
    payload = metadata == nil ? nil : try job.openPayload()
    var pieces = IndexSet()
    var names = [Int: String]()
    if let m = metadata {
      func range(_ f: TorrentFile) -> ClosedRange<Int> {
        Int(f.offset / m.pieceLength)...Int((f.offset + f.length - 1) / m.pieceLength)
      }
      for f in m.files where selection.contains(f.id) && !f.padding && f.length > 0 {
        pieces.insert(integersIn: range(f))
      }
      for f in m.files where !f.padding && f.length > 0 && pieces.intersects(integersIn: range(f)) {
        names[f.id] = f.storageName
      }
    }
    approved = names
    if let payload {
      var st = stat()
      hasPriorData = names.values.contains { name in
        fstatat(payload.fileDescriptor, name, &st, AT_SYMLINK_NOFOLLOW) == 0 && st.st_size > 0
      }
    } else { hasPriorData = false }
  }

  func connect(_ control: ProbeSocket) throws -> ProbeSocket {
    try Self.connectPair(control)
  }

  /// Sends a zero-permission broker endpoint without touching Staging.
  static func connectEmpty(_ control: ProbeSocket) throws {
    let channel = try connectPair(control)
    shutdown(channel.connection, SHUT_RDWR)
  }

  private static func connectPair(_ control: ProbeSocket) throws -> ProbeSocket {
    var pair: [Int32] = [-1, -1]
    guard socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0 else { throw OperationFailure("broker.pair") }
    let server = ProbeSocket(connection: pair[0])
    defer { close(pair[1]) }
    var one: Int32 = 1
    guard fcntl(pair[0], F_SETFD, FD_CLOEXEC) == 0, fcntl(pair[1], F_SETFD, FD_CLOEXEC) == 0,
      setsockopt(pair[0], SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout.size(ofValue: one))) == 0
    else { throw OperationFailure("broker.connect") }
    try sendFile(pair[1], to: control.connection)
    return server
  }

  private static func sendFile(_ fd: Int32?, to socket: Int32) throws {
    var denied: UInt8 = 0
    let deadline = ContinuousClock.now + .seconds(3)
    while ContinuousClock.now < deadline {
      let n = fd.map { sendApprovedFD(socket, $0) } ?? send(socket, &denied, 1, 0)
      if n == 1 { return }
      if n < 0, errno == EINTR { continue }
      if n < 0, errno == EAGAIN {
        var p = pollfd(fd: socket, events: Int16(POLLOUT), revents: 0)
        if poll(&p, 1, 100) >= 0 || errno == EINTR { continue }
      }
      throw OperationFailure("broker.send")
    }
    throw OperationFailure("broker.timeout", ETIMEDOUT)
  }

  func serve(_ channel: ProbeSocket) async {
    _ = try? await BlockingIO.run { check in
      let socket = channel.connection
      defer { shutdown(socket, SHUT_RDWR) }
      if let seed { return try seed.serve(socket, check: check) }
      var request = [UInt32](repeating: 0, count: 2)
      while true {
        let count = recv(socket, &request, 8, MSG_WAITALL)
        if count < 0 && errno == EINTR { continue }
        guard count == 8, request[0].bigEndian == 1 else { return }
        let index = Int(request[1].bigEndian)
        if let payload, let name = approved[index], let file = try? StagingDirectory.openFile(in: payload, name: name, readOnly: readOnly) {
          defer { close(file) }
          try Self.sendFile(file, to: socket)
        } else {
          try Self.sendFile(nil, to: socket)
        }
      }
    }
  }
}
