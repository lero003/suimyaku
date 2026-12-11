import Foundation
import Darwin

// One anonymous socket per authenticated worker. Requests contain a protocol
// version and a v1 file index, never a path or a selectable job identifier.
struct StorageBroker: Sendable {
  let payload: FileHandle?
  let approved: [Int: String]
  let readOnly: Bool

  init(root: URL, id: UUID, metadata: TorrentMetadata?, selection: Set<Int>, readOnly: Bool) throws {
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
  }

  func connect(_ control: ProbeSocket) throws -> ProbeSocket {
    var pair: [Int32] = [-1, -1]
    guard socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0 else { throw OperationFailure("broker.pair") }
    let server = ProbeSocket(connection: pair[0])
    defer { close(pair[1]) }
    var one: Int32 = 1
    guard setsockopt(pair[0], SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout.size(ofValue: one))) == 0,
      sendApprovedFD(control.connection, pair[1]) == 1
    else { throw OperationFailure("broker.connect") }
    return server
  }

  func serve(_ channel: ProbeSocket) async {
    _ = try? await BlockingIO.run { _ in
      let socket = channel.connection
      defer { shutdown(socket, SHUT_RDWR) }
      var request = [UInt32](repeating: 0, count: 2)
      while true {
        let count = recv(socket, &request, 8, MSG_WAITALL)
        if count < 0 && errno == EINTR { continue }
        guard count == 8, request[0].bigEndian == 1 else { return }
        let index = Int(request[1].bigEndian)
        if let payload, let name = approved[index], let file = try? StagingDirectory.openFile(in: payload, name: name, readOnly: readOnly) {
          defer { close(file) }
          guard sendApprovedFD(socket, file) == 1 else { return }
        } else {
          var denied: UInt8 = 0
          guard send(socket, &denied, 1, 0) == 1 else { return }
        }
      }
    }
  }
}
