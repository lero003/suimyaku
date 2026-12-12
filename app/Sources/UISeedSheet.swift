import SwiftUI

struct SeedSheet: View {
  let queue: TransferQueue
  let job: TransferJob
  @Environment(\.dismiss) private var dismiss
  @State private var limit = TransferQueue.SeedLimit.hour
  @State private var validation: String?
  @State private var ready = false

  var body: some View {
    VStack(alignment: .leading, spacing: 16) {
      Label("保存済みファイルをシード", systemImage: "arrow.up.circle.fill")
        .uiFont(.title2, weight: .semibold)
      Text(job.title).uiFont(.headline).lineLimit(2)
      Text("保存した全ファイル（\(UIFormat.bytes(job.total))）を照合し、他のピアへ送信します。共有が許可されているデータだけを選んでください。接続先にIPアドレスが伝わります。")
        .fixedSize(horizontal: false, vertical: true)
      Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 10) {
        GridRow {
          Text("接続経路")
          Text(queue.settings.socks5Enabled ? "SOCKS5" : "直接接続")
        }
        GridRow {
          Text("上りの割り当て")
          Text(UIFormat.bandwidth(queue.limits(for: job.id)?.up ?? 0))
        }
        GridRow {
          Text("停止条件")
          Picker("停止条件", selection: $limit) {
            ForEach(TransferQueue.SeedLimit.allCases, id: \.self) { item in
              Text(item.rawValue).tag(item)
            }
          }.labelsHidden()
        }
      }
      Text("上りは受信中のジョブと共有します。時間と送信量は目安です。一覧からいつでも停止できます。アプリ再起動後は停止したままです。")
        .uiFont(.caption).foregroundStyle(.secondary)
        .fixedSize(horizontal: false, vertical: true)
      if let validation {
        Text(validation).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
      }
      HStack {
        Spacer()
        Button("キャンセル") { dismiss() }.keyboardShortcut(.cancelAction)
        Button("照合してシードを開始") {
          queue.startSeed(job.id, limit: limit)
          dismiss()
        }
        .buttonStyle(.borderedProminent)
        .disabled(!ready || queue.job(job.id)?.canSeed != true || queue.isRunning(job.id))
      }
    }
    .padding(24)
    .frame(width: 476)
    .task {
      do {
        let metadata = try await queue.metadata(job.id)
        guard job.selected == Set(metadata.selectableFiles.map(\.id)),
          try await queue.exportReceipt(job.id) != nil else {
          validation = "全ファイルの保存とSHA-256記録が必要です。部分選択のジョブはシードできません。"
          return
        }
        ready = true
      } catch { validation = error.localizedDescription }
    }
  }
}
