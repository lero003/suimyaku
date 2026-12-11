import SwiftUI

struct StagingButton: View {
  let queue: TransferQueue
  @Binding var bytes: Int64
  @State private var showingUsage = false

  var body: some View {
    Button { showingUsage = true } label: {
      HStack(spacing: 4) {
        Image(systemName: bytes == 0 ? "checkmark.circle" : "tray.full")
          .foregroundStyle(bytes == 0 ? Color.green : Color.secondary)
        Text(bytes == 0 ? "Staging 整理済" : "Staging \(UIFormat.bytes(bytes))")
          .monospacedDigit()
        Image(systemName: "chevron.up").imageScale(.small)
      }
      .foregroundStyle(.secondary)
    }
    .buttonStyle(.plain)
    .help("ジョブ別の容量を確認し、一覧から削除したジョブの受信データを整理します")
    .sheet(isPresented: $showingUsage) { StagingView(queue: queue, bytes: $bytes) }
  }
}

private struct StagingView: View {
  let queue: TransferQueue
  @Binding var bytes: Int64
  @Environment(\.dismiss) private var dismiss
  @State private var entries: [StagingDirectory.Usage]?
  @State private var selection: StagingDirectory.Usage?
  @State private var error: String?
  @State private var removing = false
  @State private var revision = 0

  var body: some View {
    VStack(alignment: .leading, spacing: 14) {
      HStack {
        Text("Stagingの使用量").uiFont(.headline)
        Spacer()
        Text(UIFormat.bytes(bytes)).monospacedDigit()
      }
      Text("一覧から削除したジョブの受信データだけを整理できます。保存先のファイルは残ります。")
        .uiFont(.caption).foregroundStyle(.secondary)
      Group {
        if let entries {
          if entries.isEmpty {
            ContentUnavailableView("受信データはありません", systemImage: "tray")
          } else {
            List(entries) { item in
              row(item, job: queue.job(item.id)).padding(.vertical, 5)
            }
          }
        } else {
          ProgressView("使用量を確認中…")
        }
      }.frame(maxWidth: .infinity, maxHeight: .infinity)
      if let error { Text(error).foregroundStyle(.red).uiFont(.caption) }
      HStack {
        Button("更新") { revision += 1 }.disabled(removing)
        if queue.hasWorkers { Text("処理中は整理できません。").uiFont(.caption) }
        Spacer()
        Button("閉じる") { dismiss() }.keyboardShortcut(.cancelAction).disabled(removing)
      }
    }
    .padding(20)
    .frame(width: 540, height: 390)
    .interactiveDismissDisabled(removing)
    .task(id: revision) { await refresh() }
    .alert("一覧から削除したジョブの受信データを削除しますか？", isPresented: Binding(
      get: { selection != nil }, set: { if !$0 { selection = nil } }
    ), presenting: selection) { item in
      Button("削除", role: .destructive) { discard(item) }
      Button("キャンセル", role: .cancel) {}
    } message: { item in
      Text("ジョブ \(item.id.uuidString)（\(UIFormat.bytes(item.bytes))）を削除します。この操作は取り消せません。")
    }
  }

  private func row(_ item: StagingDirectory.Usage, job: TransferJob?) -> some View {
    HStack {
      VStack(alignment: .leading, spacing: 3) {
        Text(job?.title ?? "一覧から削除済み").lineLimit(1).truncationMode(.middle)
        Text(job?.phase.rawValue ?? item.id.uuidString)
          .uiFont(.caption2).foregroundStyle(.secondary).textSelection(.enabled)
      }
      Spacer()
      Text(UIFormat.bytes(item.bytes)).monospacedDigit()
      if !item.recognized {
        Text("要確認").help("形式を確認できない項目は削除できません")
      } else if job == nil {
        Button("削除…", role: .destructive) { selection = item }
          .disabled(!queue.canCleanStaging || removing)
      }
    }
  }

  private func refresh() async {
    error = nil
    do {
      let result = try await BlockingIO.run { check in
        try StagingDirectory.usage(in: TransferSession.shared, check: check)
      }
      try Task.checkCancellation()
      entries = result
      bytes = result.reduce(0) { $0 + $1.bytes }
    } catch is CancellationError {
    } catch {
      self.error = "使用量を確認できませんでした。更新して再試行してください。"
      entries = []
    }
  }

  private func discard(_ item: StagingDirectory.Usage) {
    guard !removing else { return }
    removing = true
    Task {
      defer { removing = false }
      do {
        try await queue.discardStaging(item)
        await refresh()
      } catch {
        self.error = "削除できませんでした。使用量を更新して対象を確認してください。"
      }
    }
  }
}
