import SwiftUI

@main
enum EntryPoint {
    static func main() {
        if CommandLine.arguments.dropFirst().first == "--check-worker" {
            do {
                try WorkerProbe.run()
                print("OK: worker IPC, staging marker, EOF and exit")
            } catch {
                FileHandle.standardError.write(Data("Worker probe failed.\n".utf8))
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
            Text("ワーカー疎通確認").font(.headline)
            Text(status)
            Button("確認する") {
                running = true
                status = "確認中…"
                Task {
                    let success = await Task.detached {
                        do {
                            try WorkerProbe.run()
                            return true
                        } catch {
                            return false
                        }
                    }.value
                    status = success ? "Stagingへの書き込みとワーカー終了を確認しました。" : "疎通確認に失敗しました。"
                    running = false
                }
            }
            .disabled(running)
        }
        .padding()
        .frame(minWidth: 360, alignment: .leading)
    }
}
