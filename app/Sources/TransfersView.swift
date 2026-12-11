import AppKit
import SwiftUI
import UniformTypeIdentifiers

private func size(_ bytes: Int64) -> String {
  bytes == 0 ? "0 B" : ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
}
private struct Setup: Identifiable {
  let id: UUID
  let metadata: TorrentMetadata
}

struct TransfersView: View {
  @Bindable var queue: TransferQueue
  @State private var selected: UUID?
  @State private var setup: Setup?
  @State private var bandwidth: TransferJob?
  @State private var magnet = ""
  @State private var showMagnet = false
  @State private var publicMagnet = false
  @State private var deleting = false
  @State private var inspector = false
  @State private var filePicker = false
  @State private var comparing = ""
  @State private var stagingBytes: Int64 = 0
  @State private var detailMetadata: TorrentMetadata?

  var body: some View {
    VStack(alignment: .leading, spacing: 0) {
      if queue.jobs.isEmpty {
        ContentUnavailableView {
          Label("転送はありません", systemImage: "arrow.down.circle")
        } description: {
          Text("Torrentファイルをここにドロップするか、Magnetリンクを追加してください。")
        }
      } else {
        List(selection: $selected) {
          ForEach(queue.jobs) { row in
            HStack {
              VStack(alignment: .leading, spacing: 4) {
                Text(row.title).lineLimit(1)
                Text(row.phase.rawValue + " · " + size(row.completed) + " / " + size(row.total))
                  .foregroundStyle(.secondary).font(.caption)
              }
              Spacer()
              VStack(alignment: .trailing) {
                ProgressView(
                  value: Double(min(row.completed, row.total)), total: Double(max(row.total, 1))
                ).frame(width: 96)
                let rate = queue.metrics[row.id] ?? TransferMetrics()
                Text("↓ " + size(rate.down) + "/s  ↑ " + size(rate.up) + "/s").font(
                  .caption.monospacedDigit())
              }
            }
            .padding(.vertical, 3).tag(row.id)
            .contextMenu {
              Button("ファイルと保存先…") { configure(row) }.disabled(
                queue.isRunning(row.id) || row.magnet != nil)
              Button("帯域上限…") { bandwidth = row }
              Button("優先する") { queue.prioritize(row.id) }
              Button("再ハッシュ") { queue.rehash(row.id) }.disabled(
                queue.isRunning(row.id) || row.bookmark == nil)
            }
          }
        }
        if let row = queue.job(selected) {
          if let reason = row.message { Text(reason).foregroundStyle(.red).padding(.horizontal) }
          if row.phase == .configure
            || (row.phase == .failed && row.magnet == nil && !row.published)
          {
            Button("ファイルと保存先を選ぶ…") { configure(row) }.padding(8)
          }
          if row.phase == .verifying {
            ProgressView("検証・保存中", value: queue.metrics[row.id]?.verification ?? 0).padding(8)
          }
        }
      }
      Divider()
      HStack {
        Text("通常接続 · 転送先にIPを公開").foregroundStyle(.secondary)
        Spacer()
        Text("Staging " + size(stagingBytes))
      }.font(.caption).padding(8)
    }
    .frame(minWidth: 580, minHeight: 300)
    .toolbar {
      Button {
        filePicker = true
      } label: {
        Label("Torrentを追加", systemImage: "plus")
      }.keyboardShortcut("o")
      Button {
        magnet = ""
        publicMagnet = false
        showMagnet = true
      } label: {
        Label("Magnetを追加", systemImage: "link")
      }
      Button {
        if let job = queue.job(selected) {
          if job.phase == .configure { configure(job) } else { queue.start(job.id) }
        }
      } label: {
        Label("開始・再開", systemImage: "play.fill")
      }
      .disabled(selected == nil || selected.map(queue.isRunning) == true)
      Button {
        if let selected { queue.pause(selected) }
      } label: {
        Label("一時停止", systemImage: "pause.fill")
      }
      .disabled(selected == nil)
      Button {
        deleting = true
      } label: {
        Label("削除", systemImage: "trash")
      }
      .disabled(selected == nil || selected.map(queue.isRunning) == true)
      Spacer()
      Button {
        inspector.toggle()
      } label: {
        Label("詳細", systemImage: "sidebar.right")
      }
    }
    .inspector(isPresented: $inspector) {
      if let row = queue.job(selected) {
        Form {
          Text(row.title)
          Text(row.hash).font(.caption.monospaced()).textSelection(.enabled)
          Button("InfoHashをコピー") {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(row.hash, forType: .string)
          }
          TextField("照合するInfoHash", text: $comparing)
          if !comparing.isEmpty {
            Text(
              [row.hash, detailMetadata?.v2Hash].compactMap { $0 }.contains(
                comparing.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
                ? "一致" : "不一致")
          }
          LabeledContent("接続ピア", value: String(queue.metrics[row.id]?.peers ?? 0))
          ForEach(queue.metrics[row.id]?.peerAddresses ?? [], id: \.self) {
            Text($0).font(.caption.monospaced())
          }
          if let host = queue.metrics[row.id]?.trackerHost, !host.isEmpty {
            LabeledContent("使用中のトラッカー", value: host)
          }
          LabeledContent("受信", value: size(row.downloaded))
          LabeledContent("送信", value: size(row.uploaded))
          LabeledContent("保存先", value: row.destinationName ?? "未選択")
          if row.published { Text("Torrentのハッシュと一致。配布元の署名・無害性は未確認です。") }
          if let m = detailMetadata, m.hash == row.hash {
            Text(m.isPrivate ? "Private Torrent" : "Public Torrent")
            if let hash = m.v2Hash {
              Text("v2 " + hash).font(.caption.monospaced()).textSelection(.enabled)
              Button("v2 InfoHashをコピー") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(hash, forType: .string)
              }
            }
            ForEach(
              Array(Set(m.trackers.flatMap { $0 }.compactMap { URL(string: $0)?.host })).sorted()
                .prefix(32), id: \.self
            ) { Text($0).font(.caption) }
          }
        }.formStyle(.grouped).inspectorColumnWidth(260)
      } else {
        Text("転送を選択してください。").padding()
      }
    }
    .task(id: inspector && queue.job(selected)?.magnet == nil ? selected : nil) {
      detailMetadata = nil
      comparing = ""
      guard inspector, let id = selected, queue.job(id)?.magnet == nil else { return }
      let url = queue.inputURL(id)
      let parsed = await Task.detached {
        try? TorrentMetadata(readBoundedFile(url, limit: TorrentMetadata.maxBytes))
      }.value
      if !Task.isCancelled { detailMetadata = parsed }
    }
    .fileImporter(
      isPresented: $filePicker, allowedContentTypes: [UTType(filenameExtension: "torrent") ?? .data]
    ) { result in
      if case .success(let url) = result { open(url) }
    }
    .onOpenURL { url in
      queue.load()
      open(url)
    }
    .dropDestination(for: URL.self) { urls, _ in
      for url in urls { open(url) }
      return !urls.isEmpty
    }
    .sheet(item: $bandwidth) { job in JobBandwidth(queue: queue, job: job) }
    .sheet(item: $setup) { item in
      if let job = queue.job(item.id) {
        FileSelection(queue: queue, job: job, metadata: item.metadata)
      }
    }
    .sheet(isPresented: $showMagnet) {
      VStack(alignment: .leading, spacing: 14) {
        Text("Magnetリンクを追加").font(.headline)
        TextField("magnet:?xt=urn:btih:…", text: $magnet).frame(minWidth: 400)
        Toggle("Public TorrentとしてDHT・PEXで検索する", isOn: $publicMagnet)
        Text("Private Torrentではオフのまま、指定トラッカーを使用してください。").font(.caption)
        HStack {
          Spacer()
          Button("キャンセル") { showMagnet = false }
          Button("取得") {
            showMagnet = false
            addMagnet(magnet)
          }.keyboardShortcut(.defaultAction)
        }
      }.padding(20)
    }
    .confirmationDialog("ジョブの削除", isPresented: $deleting) {
      Button("一覧から削除") { remove(false) }
      Button("一覧とStagingのデータを削除", role: .destructive) { remove(true) }
    } message: {
      Text("書き出したファイルは保存先に残ります。")
    }
    .alert(
      "Suimyaku",
      isPresented: Binding(get: { queue.notice != nil }, set: { if !$0 { queue.notice = nil } })
    ) {
      Button("閉じる") {}
    } message: {
      Text(queue.notice ?? "")
    }
    .task {
      queue.load()
      while !Task.isCancelled {
        stagingBytes = await Task.detached { Self.usage() }.value
        try? await Task.sleep(for: .seconds(5))
      }
    }
  }

  nonisolated private static func usage() -> Int64 {
    guard let root = try? TransferSession.shared,
      let e = FileManager.default.enumerator(
        at: root, includingPropertiesForKeys: [.fileAllocatedSizeKey, .isRegularFileKey],
        options: [.skipsHiddenFiles])
    else { return 0 }
    var total: Int64 = 0
    for case let url as URL in e {
      if let v = try? url.resourceValues(forKeys: [.fileAllocatedSizeKey, .isRegularFileKey]),
        v.isRegularFile == true
      {
        total += Int64(v.fileAllocatedSize ?? 0)
      }
    }
    return total
  }
  private func addMagnet(_ raw: String) {
    do { selected = try queue.importMagnet(raw, publicDiscovery: publicMagnet) } catch {
      queue.notice = error.localizedDescription
    }
  }
  private func open(_ url: URL) {
    if url.scheme?.lowercased() == "magnet" {
      magnet = url.absoluteString
      publicMagnet = false
      showMagnet = true
      return
    }
    guard url.isFileURL else { return }
    Task {
      do {
        let id = try await queue.importTorrent(url)
        selected = id
        if let j = queue.job(id), j.phase == .configure { configure(j) }
      } catch { queue.notice = error.localizedDescription }
    }
  }
  private func configure(_ job: TransferJob) {
    do { setup = Setup(id: job.id, metadata: try queue.metadata(job.id)) } catch {
      queue.notice = error.localizedDescription
    }
  }
  private func remove(_ data: Bool) {
    guard let id = selected else { return }
    do {
      try queue.remove(id, staging: data)
      selected = nil
    } catch { queue.notice = error.localizedDescription }
  }
}

private struct FileSelection: View {
  let queue: TransferQueue
  let job: TransferJob
  let metadata: TorrentMetadata
  @Environment(\.dismiss) var dismiss
  @State private var selection: Set<Int>
  @State private var folder: URL?
  @State private var free: Int64?
  @State private var up: Int
  @State private var down: Int
  @State private var error: String?
  init(queue: TransferQueue, job: TransferJob, metadata: TorrentMetadata) {
    self.queue = queue
    self.job = job
    self.metadata = metadata
    _selection = State(initialValue: job.selected)
    _up = State(initialValue: job.upLimit)
    _down = State(initialValue: job.downLimit)
  }
  var body: some View {
    VStack(alignment: .leading, spacing: 12) {
      Text(metadata.name).font(.headline)
      List(metadata.files.filter { !$0.padding }) { f in
        Toggle(
          isOn: Binding(
            get: { selection.contains(f.id) },
            set: { if $0 { selection.insert(f.id) } else { selection.remove(f.id) } })
        ) {
          HStack {
            Text(f.path)
            Spacer()
            Text(size(f.length)).foregroundStyle(.secondary)
          }
        }.toggleStyle(.checkbox)
      }.frame(minHeight: 110)
      Text(
        "選択容量 "
          + size(metadata.files.filter { selection.contains($0.id) }.reduce(0) { $0 + $1.length })
          + (free.map { " · 保存先の空き " + size($0) } ?? ""))
      HStack {
        Button("保存先を選択…") { chooseFolder() }
        Text(folder?.path ?? "未選択").lineLimit(1).truncationMode(.middle)
      }
      HStack {
        Text("帯域上限 (KiB/s、0は無制限)")
        TextField("下り", value: $down, format: .number).frame(width: 70)
        TextField("上り", value: $up, format: .number).frame(width: 70)
      }
      if let error { Text(error).foregroundStyle(.red) }
      HStack {
        Spacer()
        Button("閉じる") { dismiss() }
        Button("転送を開始") {
          guard let folder else { return }
          do {
            try queue.configure(
              job.id, metadata: metadata, selection: selection, folder: folder, up: max(0, up),
              down: max(0, down))
            dismiss()
          } catch { self.error = error.localizedDescription }
        }.keyboardShortcut(.defaultAction).disabled(folder == nil || selection.isEmpty)
      }
    }.padding(20).frame(minWidth: 520, minHeight: 340)
  }
  func chooseFolder() {
    let panel = NSOpenPanel()
    panel.canChooseFiles = false
    panel.canChooseDirectories = true
    panel.canCreateDirectories = true
    if panel.runModal() == .OK, let url = panel.url {
      folder = url
      let scoped = url.startAccessingSecurityScopedResource()
      free = try? VerifiedExport.available(url)
      if scoped { url.stopAccessingSecurityScopedResource() }
    }
  }
}

private struct JobBandwidth: View {
  let queue: TransferQueue
  let job: TransferJob
  @Environment(\.dismiss) var dismiss
  @State private var down = 0
  @State private var up = 0
  var body: some View {
    Form {
      Text(job.title).lineLimit(1)
      TextField("下り上限 (KiB/s)", value: $down, format: .number)
      TextField("上り上限 (KiB/s)", value: $up, format: .number)
      Text("0で無制限です。").font(.caption)
      HStack {
        Button("閉じる") { dismiss() }
        Button("適用") {
          queue.setLimits(job.id, down: down, up: up)
          dismiss()
        }.keyboardShortcut(.defaultAction)
      }
    }.padding().frame(width: 360).onAppear {
      down = job.downLimit
      up = job.upLimit
    }
  }
}

struct QueuePreferences: View {
  let queue: TransferQueue
  @State private var value = QueueSettings()
  var body: some View {
    Form {
      Stepper("同時転送数  \(value.concurrency)", value: $value.concurrency, in: 1...3)
      TextField("全体の下り上限 (KiB/s)", value: $value.downKiB, format: .number)
      TextField("全体の上り上限 (KiB/s)", value: $value.upKiB, format: .number)
      Text("帯域は0で無制限です。").font(.caption)
      TextField(
        "待受開始ポート", value: Binding(get: { value.basePort ?? 0 }, set: { value.basePort = $0 }),
        format: .number)
      Text("0で自動。固定時は1024〜65533の開始番号から、同時転送ごとに1ポートを使います。").font(.caption)
      Toggle("PublicのDHT・PEX", isOn: $value.discovery)
      Toggle("転送中のアイドルスリープを抑止", isOn: $value.preventSleep)
      Button("適用") {
        value.downKiB = max(0, value.downKiB)
        value.upKiB = max(0, value.upKiB)
        queue.applySettings(value)
      }.disabled((value.basePort ?? 0) != 0 && !(1024...65533).contains(value.basePort ?? 0))
    }.padding(20).frame(width: 380).onAppear { value = queue.settings }
  }
}
