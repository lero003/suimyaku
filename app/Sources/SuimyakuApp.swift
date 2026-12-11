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
    var body: some Scene {
        Window("Suimyaku", id: "main") {
            ProbeView()
        }
        .windowResizability(.contentSize)
    }
}

private struct ProbeView: View {
    @State private var status = "未確認"
    @State private var running = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("単一ファイル転送PoC").font(.headline)
            Text(status)
            Button("確認する") {
                running = true
                status = "確認中…"
                Task {
                    do {
                        try await WorkerProbe.run()
                        status = "転送、クローン検証、ワーカーの隔離と終了を確認しました。"
                    } catch {
                        status = "転送PoCの確認に失敗しました。"
                    }
                    running = false
                }
            }
            .disabled(running)
        }
        .padding()
        .frame(minWidth: 360, alignment: .leading)
    }
}
