import AppKit
import SwiftUI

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
  @State private var freeSpace: Int64?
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
    realFiles.filter { selection.contains($0.id) }.reduce(0) { $0 + $1.length }
  }

  private var spaceShortage: Bool {
    guard let freeSpace else { return false }
    return freeSpace - VerifiedExport.reserve < selectedBytes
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
        HStack {
          Button {
            chooseFolder()
          } label: {
            Label("保存先を選択…", systemImage: "folder")
          }
          Text(folder?.path ?? "保存先フォルダを選んでください")
            .uiFont(.callout)
            .foregroundStyle(folder == nil ? .secondary : .primary)
            .lineLimit(1)
            .truncationMode(.middle)
          Spacer()
        }

        HStack {
          Text("選択中 \(selection.count)件 · \(UIFormat.bytes(selectedBytes))")
            .uiFont(.caption, monospacedDigit: true)
          Spacer()
          if let freeSpace {
            Text(
              "空き \(UIFormat.bytes(freeSpace))（別途 \(UIFormat.bytes(VerifiedExport.reserve)) 確保）"
            )
            .uiFont(.caption, monospacedDigit: true)
            .foregroundStyle(spaceShortage ? Color.red : Color.secondary)
          }
        }

        if let freeSpace, freeSpace > 0 {
          let required = Double(selectedBytes) + Double(VerifiedExport.reserve)
          let ratio = min(1, required / Double(freeSpace))
          SlimProgressBar(
            progress: ratio,
            color: spaceShortage ? .red : (ratio > 0.85 ? .orange : SuimyakuTheme.stream)
          )
        }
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
        Button("転送を開始") {
          guard let folder, let down = parseBandwidth(down), let up = parseBandwidth(up) else {
            return
          }
          do {
            try queue.configure(
              job.id, metadata: metadata, selection: selection, folder: folder, up: up, down: down)
            dismiss()
          } catch {
            self.error = error.localizedDescription
          }
        }
        .keyboardShortcut(.defaultAction)
        .buttonStyle(.borderedProminent)
        .tint(SuimyakuTheme.stream)
        .disabled(
          folder == nil || selection.isEmpty || spaceShortage
            || parseBandwidth(down) == nil || parseBandwidth(up) == nil
        )
      }
    }
    .padding(20)
    .frame(
      minWidth: (560 * (1 + (fontScale - 1) * 0.4)).rounded(),
      idealWidth: (620 * (1 + (fontScale - 1) * 0.4)).rounded()
    )
    .uiFont(.callout)
  }

  private func chooseFolder() {
    let panel = NSOpenPanel()
    panel.canChooseFiles = false
    panel.canChooseDirectories = true
    panel.canCreateDirectories = true
    panel.prompt = "保存先に指定"
    if panel.runModal() == .OK, let url = panel.url {
      folder = url
      error = nil
      let scoped = url.startAccessingSecurityScopedResource()
      freeSpace = try? VerifiedExport.available(url)
      if scoped { url.stopAccessingSecurityScopedResource() }
    }
  }
}

struct MagnetSheet: View {
  @Binding var magnet: String
  @Binding var publicDiscovery: Bool
  let onSubmit: (String, Bool) -> Void

  @Environment(\.dismiss) private var dismiss
  @Environment(\.uiFontScale) private var fontScale

  private var preview: MagnetInput? {
    try? MagnetInput(magnet.trimmingCharacters(in: .whitespacesAndNewlines))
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

      VStack(alignment: .leading, spacing: 4) {
        Toggle("Public TorrentとしてDHT・PEXで検索する", isOn: $publicDiscovery)
          .uiFont(.callout)
        Text("Private Torrentや出所が不明な場合はオフのまま、指定トラッカーのみを使用します。")
          .uiFont(.caption)
          .foregroundStyle(.secondary)
      }
      .padding(10)
      .frame(maxWidth: .infinity, alignment: .leading)
      .background(
        Color(nsColor: .controlBackgroundColor),
        in: RoundedRectangle(cornerRadius: 8)
      )

      HStack {
        Spacer()
        Button("キャンセル") { dismiss() }
          .keyboardShortcut(.cancelAction)
        Button("メタデータを取得") {
          let cleaned = magnet.trimmingCharacters(in: .whitespacesAndNewlines)
          dismiss()
          onSubmit(cleaned, publicDiscovery)
        }
        .keyboardShortcut(.defaultAction)
        .buttonStyle(.borderedProminent)
        .tint(SuimyakuTheme.stream)
        .disabled(preview == nil)
      }
    }
    .padding(20)
    .frame(width: (480 * (1 + (fontScale - 1) * 0.4)).rounded())
    .uiFont(.callout)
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
