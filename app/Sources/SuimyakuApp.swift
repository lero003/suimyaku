import SwiftUI

@main
enum EntryPoint {
    @MainActor static func main() async {
        let args = Array(CommandLine.arguments.dropFirst())
        if let mode = args.first, ["--check-worker", "--check-disconnect"].contains(mode) {
            do {
                if args.count == 1 && mode == "--check-worker" {
                    try await WorkerProbe.run()
                } else if args.count == 2, let id = UUID(uuidString: args[1]) {
                    try await WorkerProbe.run(jobID: id, checkCanaries: mode == "--check-worker") { pid in
                        if mode == "--check-disconnect" {
                            try FileHandle.standardOutput.write(contentsOf: Data("worker \(pid)\n".utf8))
                            _ = try FileHandle.standardInput.read(upToCount: 1)
                        }
                    }
                } else {
                    throw ProbeError.request
                }
                print("OK: 106496 peer bytes, APFS clone hash, sandbox denial and worker exit")
            } catch {
                FileHandle.standardError.write(Data("Worker probe failed (\((error as? ProbeError)?.rawValue ?? String(describing: type(of: error)))).\n".utf8))
                exit(1)
            }
        } else {
            SuimyakuApp.main()
        }
    }
}

private struct SuimyakuApp: App {
    @State private var queue = TransferQueue()
    var body: some Scene {
        Window("Suimyaku", id: "main") {
            TransfersView(queue: queue)
        }
        .defaultSize(width: 820, height: 480)
        Settings { QueuePreferences(queue: queue) }
    }
}
