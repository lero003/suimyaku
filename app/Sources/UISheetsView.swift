import AppKit
import SwiftUI

struct FileSetupLoader: View {
  let queue: TransferQueue
  let job: TransferJob
  @Environment(\.dismiss) private var dismiss
  @State private var metadata: TorrentMetadata?
  @State private var error: String?

  var body: some View {
    Group {
      if let metadata {
        FileSelectionSheet(queue: queue, job: job, metadata: metadata)
      } else {
        VStack(spacing: 14) {
          if let error { Text(error) }
          else { ProgressView("ファイル一覧を読み込み中…") }
          Button("閉じる") { dismiss() }.keyboardShortcut(.cancelAction)
        }
        .padding(24)
      }
    }
    .task(id: job.id) {
      do {
        let value = try await queue.metadata(job.id)
        try Task.checkCancellation()
        guard value.hash == job.hash else { throw TransferError("メタデータの内容が一致しません。") }
        metadata = value
      } catch {
        if !Task.isCancelled { self.error = error.localizedDescription }
      }
    }
  }
}

private func parseBandwidth(_ text: String) -> Int? {
  let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
  guard let n = Int(trimmed), (0...1_000_000).contains(n) else { return nil }
  return n
}

struct FileSelectionSheet: View {
  let queue: TransferQueue
  let job: TransferJob
  let metadata: TorrentMetadata

  @Environment(\.dismiss) private var dismiss
  @Environment(\.uiFontScale) private var fontScale
  @State private var selection: Set<Int>
  @State private var folder: URL?
  @State private var folderIdentity: FileIdentity?
  @State private var outputName: String
  @State private var forecast: CapacityForecast?
  @State private var forecastFor: ForecastRequest?
  @State private var forecastError: String?
  @State private var refreshCount = 0
  @State private var saving = false
  @State private var up: String
  @State private var down: String
  @State private var filterText = ""
  @State private var showLimits: Bool
  @State private var error: String?

  private let realFiles: [TorrentFile]

  init(queue: TransferQueue, job: TransferJob, metadata: TorrentMetadata) {
    self.queue = queue
    self.job = job
    self.metadata = metadata
    self.realFiles = metadata.files.filter { !$0.padding }
    _selection = State(initialValue: job.selected)
    _outputName = State(initialValue: job.outputName ?? metadata.name)
    _up = State(initialValue: String(job.upLimit))
    _down = State(initialValue: String(job.downLimit))
    _showLimits = State(initialValue: job.downLimit > 0 || job.upLimit > 0)
  }

  private var visibleFiles: [TorrentFile] {
    let q = filterText.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !q.isEmpty else { return realFiles }
    return realFiles.filter { $0.path.localizedCaseInsensitiveContains(q) }
  }

  private var selectedBytes: Int64 {
    realFiles.reduce(0) { selection.contains($1.id) ? $0 + $1.length : $0 }
  }

  private struct ForecastRequest: Equatable {
    let folder: URL?
    let selection: Set<Int>
    let revision: Int
  }

  private var forecastRequest: ForecastRequest {
    ForecastRequest(folder: folder, selection: selection, revision: refreshCount)
  }

  private var readyToStart: Bool {
    guard !saving, TorrentMetadata.isValidComponent(outputName), !selection.isEmpty, folder != nil,
      parseBandwidth(down) != nil, parseBandwidth(up) != nil,
      forecastFor == forecastRequest, let forecast else { return false }
    return forecast.volumes.allSatisfy { $0.shortfall == 0 }
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 14) {
      HStack(alignment: .firstTextBaseline, spacing: 8) {
        Image(systemName: "doc.badge.arrow.up")
          .foregroundStyle(SuimyakuTheme.stream)
          .uiFont(.title3)
        VStack(alignment: .leading, spacing: 2) {
          Text(metadata.name)
            .uiFont(.headline)
            .lineLimit(1)
            .truncationMode(.middle)
          Text(
            "\(metadata.isPrivate ? "Private Torrent" : "Public Torrent") · 全\(realFiles.count)件 · \(UIFormat.bytes(realFiles.reduce(0) { $0 + $1.length }))"
          )
          .uiFont(.caption)
          .foregroundStyle(.secondary)
        }
        Spacer()
      }

      if realFiles.count > 1 {
        HStack(spacing: 8) {
          HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
              .foregroundStyle(.secondary)
              .uiFont(.caption)
            TextField("ファイル名で絞り込み", text: $filterText)
              .textFieldStyle(.plain)
              .uiFont(.callout)
            if !filterText.isEmpty {
              Button {
                filterText = ""
              } label: {
                Image(systemName: "xmark.circle.fill")
                  .foregroundStyle(.secondary)
              }
              .buttonStyle(.borderless)
              .accessibilityLabel("ファイル名の絞り込みをクリア")
            }
          }
          .padding(.horizontal, 8)
          .padding(.vertical, 5)
          .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 6))

          Button("すべて選択") {
            selection.formUnion(visibleFiles.map(\.id))
          }
          .controlSize(.small)
          Button("解除") {
            selection.subtract(visibleFiles.map(\.id))
          }
          .controlSize(.small)
        }
      }

      List(visibleFiles) { file in
        Toggle(
          isOn: Binding(
            get: { selection.contains(file.id) },
            set: { if $0 { selection.insert(file.id) } else { selection.remove(file.id) } }
          )
        ) {
          HStack(spacing: 8) {
            Image(systemName: UIFormat.fileSymbol(for: file.path))
              .foregroundStyle(.secondary)
              .frame(width: 14)
            VStack(alignment: .leading, spacing: 1) {
              Text(file.components.last ?? file.path)
                .uiFont(.callout)
                .lineLimit(1)
                .truncationMode(.middle)
              if file.components.count > 1 {
                Text(file.components.dropLast().joined(separator: "/"))
                  .uiFont(.caption2)
                  .foregroundStyle(.secondary)
                  .lineLimit(1)
                  .truncationMode(.head)
              }
            }
            Spacer(minLength: 8)
            Text(UIFormat.bytes(file.length))
              .uiFont(.caption, monospacedDigit: true)
              .foregroundStyle(.secondary)
          }
        }
        .toggleStyle(.checkbox)
      }
      .listStyle(.bordered)
      .frame(minHeight: 140, maxHeight: 240)

      VStack(alignment: .leading, spacing: 8) {
        TransferDestinationPicker(job: job, folder: $folder, identity: $folderIdentity, error: $error)

        HStack(spacing: 8) {
          Text("保存名")
          TextField("ファイルまたはフォルダ名", text: $outputName)
            .textFieldStyle(.roundedBorder)
            .accessibilityLabel("保存名")
        }
        if !TorrentMetadata.isValidComponent(outputName) {
          Text("保存名にはフォルダのパスを含めず、255バイト以内の名前を入力してください。")
            .uiFont(.caption).foregroundStyle(.red)
        }
        capacityDetails
      }
      .padding(10)
      .background(
        Color(nsColor: .controlBackgroundColor),
        in: RoundedRectangle(cornerRadius: 8, style: .continuous)
      )

      DisclosureGroup("ジョブ固有の帯域上限", isExpanded: $showLimits) {
        HStack(spacing: 12) {
          HStack(spacing: 4) {
            Text("下り")
              .font(.caption)
              .foregroundStyle(.secondary)
            TextField("0", text: $down)
              .textFieldStyle(.roundedBorder)
              .frame(width: 80)
            Text("KiB/s")
              .font(.caption)
              .foregroundStyle(.secondary)
          }
          HStack(spacing: 4) {
            Text("上り")
              .font(.caption)
              .foregroundStyle(.secondary)
            TextField("0", text: $up)
              .textFieldStyle(.roundedBorder)
              .frame(width: 80)
            Text("KiB/s")
              .font(.caption)
              .foregroundStyle(.secondary)
          }
          Spacer()
          Text("0 = 全体設定")
            .font(.caption)
            .foregroundStyle(.tertiary)
        }
        .padding(.top, 6)
      }
      .uiFont(.caption)

      if let error {
        HStack(spacing: 6) {
          Image(systemName: "exclamationmark.triangle.fill")
          Text(error)
        }
        .uiFont(.caption)
        .foregroundStyle(.red)
      }

      HStack {
        Text("完了後は独立検証して保存し、Staging原本を自動削除します。")
          .uiFont(.caption2)
          .foregroundStyle(.secondary)
        Spacer()
        Button("閉じる") { dismiss() }
          .keyboardShortcut(.cancelAction)
        Button(saving ? "確認中…" : "転送を開始") { saving = true }
        .keyboardShortcut(.defaultAction)
        .buttonStyle(.borderedProminent)
        .tint(SuimyakuTheme.stream)
        .disabled(!readyToStart)
      }
    }
    .padding(20)
    .frame(
      minWidth: (560 * (1 + (fontScale - 1) * 0.4)).rounded(),
      idealWidth: (620 * (1 + (fontScale - 1) * 0.4)).rounded()
    )
    .uiFont(.callout)
    .disabled(saving)
    .interactiveDismissDisabled(saving)
    .task(id: forecastRequest) { await refreshForecast(forecastRequest) }
    .task(id: saving) { if saving { await startTransfer() } }
  }

  @ViewBuilder
  private var capacityDetails: some View {
    HStack {
      Text("選択中 \(selection.count)件 · \(UIFormat.bytes(selectedBytes))")
        .uiFont(.caption, monospacedDigit: true)
      Spacer()
      if folder != nil && !selection.isEmpty {
        Button("空き容量を再確認") { refreshCount += 1 }
          .buttonStyle(.borderless)
          .uiFont(.caption)
      }
    }
    if let forecast, forecastFor == forecastRequest {
      ForEach(forecast.volumes, id: \.label) { volume in
        VStack(alignment: .leading, spacing: 2) {
          Text("\(volume.label)　必要 \(UIFormat.bytes(volume.required)) ／ 空き \(UIFormat.bytes(volume.available))")
          if volume.shortfall > 0 { Text("あと \(UIFormat.bytes(volume.shortfall)) 必要です。") }
        }
        .uiFont(.caption, monospacedDigit: true)
        .foregroundStyle(volume.shortfall > 0 ? Color.red : Color.secondary)
      }
      Text("予測には他の設定済みジョブ、境界pieceと2 GiBの確保分を含みます。")
        .uiFont(.caption2).foregroundStyle(.secondary)
    } else if let forecastError {
      Text(forecastError).uiFont(.caption).foregroundStyle(.red)
    } else if folder != nil && !selection.isEmpty {
      Text("必要容量を計算中…").uiFont(.caption).foregroundStyle(.secondary)
    }
  }

  private func refreshForecast(_ request: ForecastRequest) async {
    forecast = nil
    forecastFor = nil
    forecastError = nil
    guard let folder = request.folder, !request.selection.isEmpty else { return }
    do {
      let value = try await queue.capacityForecast(
        id: job.id, metadata: metadata, selection: request.selection, folder: folder)
      guard !Task.isCancelled, request == forecastRequest else { return }
      forecast = value
      forecastFor = request
    } catch {
      if !Task.isCancelled, request == forecastRequest { forecastError = error.localizedDescription }
    }
  }

  private func startTransfer() async {
    defer { saving = false }
    guard let folder, let down = parseBandwidth(down), let up = parseBandwidth(up) else { return }
    do {
      try await queue.configure(job.id, metadata: metadata, selection: selection, folder: folder,
        up: up, down: down, outputName: outputName, expectedDestination: folderIdentity)
      RememberedFolder.rememberLast(queue.job(job.id))
      dismiss()
    } catch {
      self.error = error.localizedDescription
    }
  }


}

struct MagnetSheet: View {
  let queue: TransferQueue
  @Binding var magnet: String
  @Binding var publicDiscovery: Bool
  let onSubmit: (String, Bool, URL?, FileIdentity?) throws -> Void

  @Environment(\.dismiss) private var dismiss
  @Environment(\.uiFontScale) private var fontScale
  @State private var folder: URL?
  @State private var identity: FileIdentity?
  @State private var error: String?

  private var preview: MagnetInput? {
    try? MagnetInput(magnet.trimmingCharacters(in: .whitespacesAndNewlines))
  }

  private var existingJob: TransferJob? {
    guard let hash = preview?.hash else { return nil }
    return queue.jobs.first { $0.hash == hash }
  }

  private var hasMetadata: Bool {
    guard let existingJob else { return false }
    return existingJob.magnet == nil
  }

  private var needsTracker: Bool {
    guard !hasMetadata, preview != nil, !(publicDiscovery && queue.settings.discovery) else { return false }
    let link = magnet.trimmingCharacters(in: .whitespacesAndNewlines)
    let items = URLComponents(string: link)?.queryItems ?? []
    return !items.contains { item in
      guard item.name == "tr", let value = item.value, let url = URL(string: value),
        let scheme = url.scheme?.lowercased(), ["https", "http", "udp"].contains(scheme),
        let host = url.host, !host.isEmpty, host.utf8.count <= 253 else { return false }
      return true
    }
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 14) {
      HStack(spacing: 8) {
        Image(systemName: "link.badge.plus")
          .uiFont(.title3)
          .foregroundStyle(SuimyakuTheme.stream)
        Text("Magnetリンクを追加")
          .uiFont(.headline)
        Spacer()
        Button {
          if let text = NSPasteboard.general.string(forType: .string) {
            magnet = text.trimmingCharacters(in: .whitespacesAndNewlines)
          }
        } label: {
          Label("貼り付け", systemImage: "doc.on.clipboard")
        }
        .controlSize(.small)
      }

      TextField("magnet:?xt=urn:btih:…", text: $magnet)
        .textFieldStyle(.roundedBorder)
        .uiFont(.mono)

      if let parsed = preview {
        HStack(spacing: 8) {
          Image(systemName: "checkmark.circle.fill")
            .foregroundStyle(.green)
          VStack(alignment: .leading, spacing: 2) {
            Text(parsed.name)
              .uiFont(.caption, weight: .medium)
              .lineLimit(1)
            Text("v1 InfoHash: \(parsed.hash)")
              .uiFont(.monoSmall)
              .foregroundStyle(.secondary)
          }
        }
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.green.opacity(0.08), in: RoundedRectangle(cornerRadius: 6))
      } else if !magnet.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
        Label("v1 InfoHash を含む有効な Magnet リンクを入力してください。", systemImage: "exclamationmark.circle")
          .uiFont(.caption)
          .foregroundStyle(.orange)
      }

      if hasMetadata {
        Text("この転送は追加済みです。一覧から転送の状態を確認できます。")
          .uiFont(.caption).foregroundStyle(.secondary)
      } else {
        VStack(alignment: .leading, spacing: 6) {
          TransferDestinationPicker(job: existingJob, folder: $folder, identity: $identity, error: $error)
          Text("まずメタデータを取得します。取得後にファイルを選び、「転送を開始」を押すと受信が始まります。")
            .uiFont(.caption).foregroundStyle(.secondary)
        }
        discoveryOptions
      }
      if let error { Text(error).uiFont(.caption).foregroundStyle(.red) }

      HStack {
        Spacer()
        Button("キャンセル") { dismiss() }
          .keyboardShortcut(.cancelAction)
        Button(hasMetadata ? "転送を表示" : "メタデータを取得") {
          do {
            try onSubmit(magnet.trimmingCharacters(in: .whitespacesAndNewlines),
              publicDiscovery && queue.settings.discovery, folder, identity)
            dismiss()
          } catch { self.error = error.localizedDescription }
        }
        .keyboardShortcut(.defaultAction)
        .buttonStyle(.borderedProminent)
        .tint(SuimyakuTheme.stream)
        .disabled(preview == nil || (!hasMetadata && (folder == nil || needsTracker)))
      }
    }
    .padding(20)
    .frame(width: (480 * (1 + (fontScale - 1) * 0.4)).rounded())
    .uiFont(.callout)
  }

  private var discoveryOptions: some View {
    VStack(alignment: .leading, spacing: 4) {
      Toggle("Public TorrentとしてDHT・PEXで検索する", isOn: Binding(
        get: { publicDiscovery && queue.settings.discovery }, set: { publicDiscovery = $0 }
      ))
        .uiFont(.callout)
        .disabled(!queue.settings.discovery)
      Text(queue.settings.discovery
        ? "Private Torrentや出所が不明な場合は指定トラッカーのみを使ってください。"
        : "設定の「ネットワーク」で公開ピア探索がオフになっています。指定トラッカーのみを使います。")
        .uiFont(.caption).foregroundStyle(.secondary)
      if needsTracker {
        Text(queue.settings.discovery
          ? "使用できるトラッカーがありません。トラッカー付きのリンクを使うか、公開Torrentなら上の検索を有効にしてください。"
          : "使用できるトラッカーがありません。トラッカー付きのリンクを使うか、公開Torrentなら設定の公開ピア探索を有効にしてください。")
          .uiFont(.caption).foregroundStyle(.orange)
      }
    }
    .padding(10)
    .frame(maxWidth: .infinity, alignment: .leading)
    .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 8))
  }
}

struct JobBandwidthSheet: View {
  let queue: TransferQueue
  let job: TransferJob

  @Environment(\.dismiss) private var dismiss
  @Environment(\.uiFontScale) private var fontScale
  @State private var down = "0"
  @State private var up = "0"

  var body: some View {
    VStack(alignment: .leading, spacing: 14) {
      VStack(alignment: .leading, spacing: 2) {
        Text("ジョブの帯域上限")
          .uiFont(.headline)
        Text(job.title)
          .uiFont(.caption)
          .foregroundStyle(.secondary)
          .lineLimit(1)
      }

      Form {
        TextField("下り上限 (KiB/s)", text: $down)
        TextField("上り上限 (KiB/s)", text: $up)
      }
      .formStyle(.grouped)

      HStack(spacing: 6) {
        Text("プリセット:")
          .uiFont(.caption)
          .foregroundStyle(.secondary)
        preset("全体設定", down: 0, up: 0)
        preset("5 MiB/s", down: 5120, up: 1024)
        preset("20 MiB/s", down: 20480, up: 5120)
        Spacer()
      }

      HStack {
        Spacer()
        Button("閉じる") { dismiss() }
          .keyboardShortcut(.cancelAction)
        Button("適用") {
          guard let down = parseBandwidth(down), let up = parseBandwidth(up) else { return }
          queue.setLimits(job.id, down: down, up: up)
          dismiss()
        }
        .keyboardShortcut(.defaultAction)
        .buttonStyle(.borderedProminent)
        .tint(SuimyakuTheme.stream)
        .disabled(parseBandwidth(down) == nil || parseBandwidth(up) == nil)
      }
    }
    .padding(20)
    .frame(width: (400 * (1 + (fontScale - 1) * 0.4)).rounded())
    .uiFont(.callout)
    .onAppear {
      down = String(job.downLimit)
      up = String(job.upLimit)
    }
  }

  private func preset(_ title: String, down d: Int, up u: Int) -> some View {
    Button(title) {
      down = String(d)
      up = String(u)
    }
    .buttonStyle(.bordered)
    .controlSize(.mini)
  }
}
