import SwiftUI

struct SeedSheet: View {
  let queue: TransferQueue
  let job: TransferJob
  @Environment(\.dismiss) private var dismiss
  @State private var limit = TransferQueue.SeedLimit.hour
  @State private var validation: String?
  @State private var ready = false

  private var planning: Bool { !job.published }
  enum Block: String {
    case staging = "Stagingの整理・移行を完了してください。"
    case partial = "部分選択のジョブはシードできません。シードには全ファイルの保存が必要です。"
    case changed = "転送の状態が変わりました。一覧で再度選択してください。"
  }

  var block: Block? {
    if queue.needsMigration || queue.cleaningStaging { return .staging }
    guard let current = queue.job(job.id), current.bookmark == job.bookmark,
      current.selected == job.selected, current.outputName == job.outputName,
      current.published == job.published else { return .changed }
    // Opening this sheet can populate the missing file count of a legacy job.
    if current.partialSelection { return .partial }
    let eligible = planning ? current.canPlanSeed : (current.canSeed && !queue.isRunning(job.id))
    return eligible ? nil : .changed
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 16) {
      Label(planning ? "保存後にシードを開始" : "保存済みファイルをシード", systemImage: "arrow.up.circle.fill")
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
      Text("上りはほかのジョブと共有します。時間と送信量は目安です。受信待ちがあり全枠がシード中なら、1件を停止します。一覧からいつでも停止でき、アプリ再起動後は停止したままです。")
        .uiFont(.caption).foregroundStyle(.secondary)
        .fixedSize(horizontal: false, vertical: true)
      if planning {
        Text("今回の保存が成功すると自動でシードを開始します。一時停止、接続設定の変更、アプリ終了で予約は解除されます。")
          .uiFont(.caption).fixedSize(horizontal: false, vertical: true)
      }
      if let block {
        Text(block.rawValue)
          .foregroundStyle(block == .partial ? Color.red : Color.secondary)
          .fixedSize(horizontal: false, vertical: true)
      } else if let validation {
        Text(validation).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
      }
      HStack {
        Spacer()
        Button("キャンセル") { dismiss() }.keyboardShortcut(.cancelAction)
        Button(planning ? "保存後のシードを予約" : "照合してシードを開始") {
          guard ready, block == nil else { return }
          if planning { queue.planSeed(job.id, limit: limit) }
          else { queue.startSeed(job.id, limit: limit) }
          dismiss()
        }
        .buttonStyle(.borderedProminent)
        .disabled(!ready || block != nil)
      }
    }
    .padding(24)
    .frame(width: 476)
    .task {
      do {
        let metadata = try await queue.metadata(job.id)
        let validReceipt = planning ? true : try await queue.exportReceipt(job.id) != nil
        guard job.selected == Set(metadata.selectableFiles.map(\.id)), validReceipt else {
          validation = "全ファイルの保存とSHA-256記録が必要です。部分選択のジョブはシードできません。"
          return
        }
        ready = true
      } catch { validation = error.localizedDescription }
    }
  }
}
