import Darwin
import Foundation

enum ProbeError: String, Error {
    case setup, launch, timeout, peer, request, reply, clone, content, shutdown
    case staging, writing, reading, pathLength, socketCreation, socketBind, socketMode, socketListen
}

final class ProbeSocket {
    let listener: Int32
    private(set) var connection: Int32 = -1

    init(path: String) throws {
        var address = sockaddr_un()
        let bytes = Array(path.utf8CString)
        guard bytes.count <= MemoryLayout.size(ofValue: address.sun_path) else { throw ProbeError.pathLength }
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: bytes.map { UInt8(bitPattern: $0) }) }
        address.sun_family = sa_family_t(AF_UNIX)
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw ProbeError.socketCreation }
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard bound == 0 else { close(fd); throw ProbeError.socketBind }
        guard chmod(path, 0o600) == 0 else { close(fd); throw ProbeError.socketMode }
        guard listen(fd, 1) == 0 else { close(fd); throw ProbeError.socketListen }
        listener = fd
    }

    deinit {
        close(listener)
        if connection >= 0 { close(connection) }
    }

    private func awaitRead(_ fd: Int32, until deadline: ContinuousClock.Instant) throws {
        var entry = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        while ContinuousClock.now < deadline {
            let t = ContinuousClock.now.duration(to: deadline).components
            let ms = Int32(max(1, t.seconds * 1000 + t.attoseconds / 1_000_000_000_000_000))
            let n = poll(&entry, 1, ms)
            if n > 0 { return }
            if n < 0 && errno != EINTR { throw ProbeError.reading }
        }
        throw ProbeError.timeout
    }

    func acceptWorker(pid: pid_t) throws {
        try awaitRead(listener, until: .now + .seconds(10))
        let fd = accept(listener, nil, nil)
        guard fd >= 0 else { throw ProbeError.peer }
        connection = fd
        var peer: pid_t = 0
        var size = socklen_t(MemoryLayout.size(ofValue: peer))
        var one: Int32 = 1
        guard getsockopt(fd, SOL_LOCAL, LOCAL_PEERPID, &peer, &size) == 0, peer == pid,
              setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout.size(ofValue: one))) == 0
        else { throw ProbeError.peer }
    }

    func request(_ op: String, id: String, expected: String) throws {
        struct Request: Encodable { let version = 1; let jobID, op: String }
        struct Reply: Decodable { let version, peerBytes: Int; let jobID, result: String }
        let response: Reply = try exchange(Request(jobID: id, op: op))
        guard response.version == 1, response.jobID == id, response.result == expected,
              response.peerBytes == 106496 else { throw ProbeError.reply }
    }

    func exchange<Q: Encodable, R: Decodable>(_ request: Q) throws -> R {
        var frame = try JSONEncoder().encode(request)
        frame.append(10)
        guard frame.withUnsafeBytes({ send(connection, $0.baseAddress, $0.count, 0) }) == frame.count else {
            throw ProbeError.writing
        }
        let deadline = ContinuousClock.now + .seconds(35)
        var reply = Data()
        while reply.count < 4096 {
            try awaitRead(connection, until: deadline)
            var byte: UInt8 = 0
            guard read(connection, &byte, 1) == 1 else { throw ProbeError.reading }
            if byte == 10 {
                return try JSONDecoder().decode(R.self, from: reply)
            }
            reply.append(byte)
        }
        throw ProbeError.reply
    }
}
