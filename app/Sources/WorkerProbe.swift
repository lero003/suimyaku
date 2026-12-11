import Darwin
import Foundation

enum ProbeFailure: Error {
    case timeout, workerFailed, invalidReply, invalidMarker
}

struct WorkerProbe {
    private struct Request: Encodable {
        let version = 1
        let op = "probe"
        let jobID: String
    }

    private struct Reply: Decodable {
        let version: Int
        let result: String
        let jobID: String
    }

    static func run() throws {
        let files = FileManager.default
        let staging = files.temporaryDirectory.appendingPathComponent("suimyaku-\(UUID().uuidString)")
        try files.createDirectory(at: staging, withIntermediateDirectories: false,
                                  attributes: [.posixPermissions: 0o700])
        defer { try? files.removeItem(at: staging) }

        let jobID = UUID().uuidString.lowercased()
        let input = Pipe()
        let output = Pipe()
        let worker = Process()
        worker.executableURL = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/suimyaku-worker")
        worker.currentDirectoryURL = staging
        worker.environment = [:]
        worker.standardInput = input
        worker.standardOutput = output
        worker.standardError = FileHandle.nullDevice

        // One small request fits in the pipe before launch. Closing it also delivers EOF.
        var frame = try JSONEncoder().encode(Request(jobID: jobID))
        frame.append(0x0A)
        try input.fileHandleForWriting.write(contentsOf: frame)
        try input.fileHandleForWriting.close()

        let exited = DispatchSemaphore(value: 0)
        worker.terminationHandler = { _ in exited.signal() }
        try worker.run()
        if exited.wait(timeout: .now() + 5) == .timedOut {
            if worker.isRunning { worker.terminate() }
            if exited.wait(timeout: .now() + 1) == .timedOut, worker.isRunning {
                kill(worker.processIdentifier, SIGKILL)
            }
            worker.waitUntilExit()
            throw ProbeFailure.timeout
        }
        guard worker.terminationReason == .exit, worker.terminationStatus == 0 else {
            throw ProbeFailure.workerFailed
        }

        let data = try output.fileHandleForReading.read(upToCount: 4097) ?? Data()
        guard data.count <= 4096, data.last == 0x0A, !data.dropLast().contains(0x0A),
              let reply = try? JSONDecoder().decode(Reply.self, from: data),
              reply.version == 1, reply.result == "staged", reply.jobID == jobID else {
            throw ProbeFailure.invalidReply
        }

        // Only the built-in fixture is used in this development probe.
        let marker = staging.appendingPathComponent(jobID).appendingPathComponent("probe.txt")
        let handle = try FileHandle(forReadingFrom: marker)
        defer { try? handle.close() }
        let expected = Data("suimyaku staging probe\n".utf8)
        guard try handle.read(upToCount: expected.count + 1) == expected else {
            throw ProbeFailure.invalidMarker
        }
    }
}
