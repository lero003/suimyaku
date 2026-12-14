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
  @Environment(\.uiFontScale) private var fontScale
  @Environment(\.dismiss) private var dismiss
  @State private var entries: [StagingDirectory.Usage]?
  @State private var selection: StagingDirectory.Usage?
  @State private var error: String?
  @State private var removing = false
  @State private var revision = 0
  @State private var migrationSummary: String?
  @State private var choosing = false
  private var busy: Bool { removing || queue.cleaningStaging || choosing }

  var body: some View {
    VStack(alignment: .leading, spacing: 14) {
      HStack {
        Text("Stagingの使用量").uiFont(.headline)
        Spacer()
        Text(UIFormat.bytes(bytes)).monospacedDigit()
      }
      Text("一覧から削除したジョブの受信データだけを整理できます。保存先のファイルは残ります。\nStagingは検証・検疫確認前です。直接開いたり、移動・変更・削除したりしないでください。")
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
      if let migrationSummary { Text(migrationSummary).uiFont(.caption) }
      if let error { Text(error).foregroundStyle(.red).uiFont(.caption) }
      HStack {
        if !queue.needsMigration { LegacyMigrationView(queue: queue, compact: true, panelOpen: $choosing) { migrationSummary = $0 } }
        Button("更新") { revision += 1 }.disabled(busy)
        if queue.hasWorkers { Text("処理中は整理できません。").uiFont(.caption) }
        Spacer()
        Button("閉じる") { dismiss() }.keyboardShortcut(.cancelAction).disabled(busy)
      }
    }
    .padding(20)
    .frame(width: 540 + 360 * (fontScale - 1), height: 390 * fontScale)
    .uiFont(.callout)
    .interactiveDismissDisabled(busy)
    .onChange(of: queue.usageRevision) { revision += 1 }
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
          .disabled(!queue.canCleanStaging || busy)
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
        // A metadata race can leave a partially removed job. Require fresh confirmation.
        await refresh()
        if self.error == nil { self.error = "整理を完了できませんでした。残っている項目を確認して再試行してください。" }
      }
    }
  }
}

private struct MigrationSource: Identifiable {
  let id = UUID()
  let url: URL?
}

struct LegacyMigrationView: View {
  let queue: TransferQueue
  var compact = false
  var panelOpen: Binding<Bool>? = nil
  var onResult: ((String) -> Void)? = nil
  @State private var choosing = false
  @State private var source: MigrationSource?
  @State private var confirming = false
  @State private var failure: String?

  var body: some View {
    HStack {
      if !compact {
        VStack(alignment: .leading) {
          Text("旧版の受信データを引き継ぎますか？").uiFont(.headline)
          Text("転送は一時停止中です。ホームの Library/SuimyakuStaging を選択すると移行できます。")
            .uiFont(.caption)
        }
        Spacer()
        Button("引き継がない") { confirming = true }
      }
      Button(queue.cleaningStaging ? "移行中…" : "旧版から移行…") {
        guard !choosing, source == nil else { return }
        choosing = true
        panelOpen?.wrappedValue = true
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = false
        panel.directoryURL = try? TransferSession.legacy
        panel.prompt = "このフォルダから移行"
        panel.message = "旧版の SuimyakuStaging フォルダを選択してください。受信データをアプリ内に移動します。"
        panel.begin { response in
          choosing = false
          if response == .OK, let url = panel.url { source = MigrationSource(url: url) }
          else { panelOpen?.wrappedValue = false }
        }
      }
    }
    .padding(compact ? 0 : 12)
    .disabled(!queue.canCleanStaging || choosing || source != nil)
    .confirmationDialog("旧版の受信データを引き継がずに進みますか？", isPresented: $confirming) {
      Button("引き継がない") { source = MigrationSource(url: nil) }
    } message: {
      Text("旧版のデータは残ります。再受信を始めると同じジョブには移行できません。")
    }
    .task(id: source?.id) {
      guard let request = source else { return }
      defer { source = nil; panelOpen?.wrappedValue = false }
      do {
        if let message = try await queue.migrateStaging(request.url) {
          if let onResult { onResult(message) } else { queue.notice = message }
        }
      }
      catch { failure = (error as? TransferError)?.message ?? "既存のデータやアクセス権を確認してください。移行済みのデータは上書きしません。" }
    }
    .alert("移行できません", isPresented: Binding(
      get: { failure != nil }, set: { if !$0 { failure = nil } }
    )) { Button("閉じる") {} } message: { Text(failure ?? "") }
  }
}
