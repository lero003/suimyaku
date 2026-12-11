import SwiftUI

@main
enum EntryPoint {
    @MainActor static func main() async {
        if CommandLine.arguments.dropFirst().first == "--check-worker" {
            do {
                let id = CommandLine.arguments.count == 3 ? UUID(uuidString: CommandLine.arguments[2]) : nil
                try await WorkerProbe.run(canaryID: id)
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
                    let success = await Task.detached {
                        do {
                            try await WorkerProbe.run()
                            return true
                        } catch {
                            return false
                        }
                    }.value
                    status = success ? "転送、クローン検証、ワーカーの隔離と終了を確認しました。" : "疎通確認に失敗しました。"
                    running = false
                }
            }
            .disabled(running)
        }
        .padding()
        .frame(minWidth: 360, alignment: .leading)
    }
}
