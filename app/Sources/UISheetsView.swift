import AppKit
import SwiftUI

struct FileSetupLoader: View {
  let queue: TransferQueue
  let job: TransferJob
  @Environment(\.dismiss) private var dismiss
  @State private var loaded: (TorrentMetadata, FileTreeModel)?
  @State private var error: String?

  var body: some View {
    Group {
      if let (metadata, model) = loaded {
        FileSelectionSheet(queue: queue, job: job, metadata: metadata, model: model)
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
        let selected = job.selected
        let (tree, selection, rows) = try await BlockingIO.run { check in
          let tree = try FileTree(value.selectableFiles, check: check)
          let selection = FileTree.Selection(tree: tree, selected: selected)
          return (tree, selection, try tree.rows(expanded: [], check: check))
        }
        try Task.checkCancellation()
        loaded = (value, FileTreeModel(tree: tree, selection: selection, rows: rows))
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
  let model: FileTreeModel
  private var selection: Set<Int> { model.selection.ids }
  @State private var folder: URL?
  @State private var folderIdentity: FileIdentity?
  @State private var outputName: String
  @FocusState private var editingOutputName: Bool
  @State private var forecast: CapacityForecast?
  @State private var forecastFor: ForecastRequest?
  @State private var forecastError: String?
  @State private var refreshCount = 0
  @State private var saving = false
  @State private var up: String
  @State private var down: String
  @State private var fileFilter = FileTree.Filter()
  @State private var showLimits: Bool
  @State private var error: String?

  private var realFiles: [TorrentFile] { metadata.selectableFiles }
  @State private var appliedFilter = FileTree.Filter()
  private var filtered: [TorrentFile]? { model.filtered }

  init(queue: TransferQueue, job: TransferJob, metadata: TorrentMetadata, model: FileTreeModel) {
    self.queue = queue
    self.job = job
    self.metadata = metadata
    self.model = model
    _outputName = State(initialValue: job.outputName ?? metadata.name)
    _up = State(initialValue: String(job.upLimit))
    _down = State(initialValue: String(job.downLimit))
    _showLimits = State(initialValue: job.downLimit > 0 || job.upLimit > 0)
  }

  private var visibleFiles: [TorrentFile] { filtered ?? realFiles }
  private var retryingSave: Bool { job.canRenameAfterConflict && selection == job.selected }

  private func change(_ files: ArraySlice<TorrentFile>, _ on: Bool) {
    guard fileFilter == appliedFilter else { return }
    model.setVisible(files, on)
    refreshCount += 1
  }

  private func filterFiles(_ filter: FileTree.Filter) async {
    guard filter != appliedFilter else { return }
    let files = realFiles, warnings = model.tree.launchablePathIDs
    do {
      if filter.text != appliedFilter.text && !filter.text.isEmpty {
        try await Task.sleep(for: .milliseconds(150))
      }
      let matches = try await BlockingIO.run { check in
        try filter.matches(in: files, warnings: warnings, check: check)
      }
      guard !Task.isCancelled, filter == fileFilter else { return }
      appliedFilter = filter
      model.showMatches(matches)
    } catch {}
  }

  private struct ForecastRequest: Equatable {
    let folder: URL?
    let revision: Int
  }

  private var forecastRequest: ForecastRequest {
    ForecastRequest(folder: folder, revision: refreshCount)
  }

  private var readyToStart: Bool {
    guard !saving, fileFilter == appliedFilter, TorrentMetadata.isValidComponent(outputName), !selection.isEmpty, folder != nil,
      parseBandwidth(down) != nil, parseBandwidth(up) != nil,
      forecastError == nil, forecastFor == forecastRequest, let forecast else { return false }
    return forecast.volumes.allSatisfy { $0.shortfall == 0 }
  }

  var body: some View {
    let compact = fontScale > 1 && (forecast?.volumes.count ?? 0) > 1
    VStack(alignment: .leading, spacing: compact ? 8 : 14) {
      HStack(alignment: .firstTextBaseline, spacing: 8) {
        Image(systemName: "doc.badge.arrow.up")
          .foregroundStyle(SuimyakuTheme.stream)
          .uiFont(.title3)
        VStack(alignment: .leading, spacing: 2) {
          Text(metadata.name)
            .uiFont(.headline)
            .lineLimit(1)
            .truncationMode(.middle)
            .help(Text(verbatim: metadata.name))
          Text(
            "\(metadata.isPrivate ? "Private Torrent" : "Public Torrent") · 全\(realFiles.count)件 · \(UIFormat.bytes(metadata.selectableBytes))"
          )
          .uiFont(.caption)
          .foregroundStyle(.secondary)
          if !model.tree.launchablePathIDs.isEmpty {
            HStack(spacing: 4) {
              FileNameWarning().accessibilityHidden(true)
              Text("アプリなどの拡張子を含む項目 \(model.tree.launchablePathIDs.count)件（選択中 \(model.selection.selectedWarnings)件）")
                .fixedSize(horizontal: false, vertical: true)
              if model.tree.launchablePathIDs.count < realFiles.count {
                Toggle("注意項目のみ", isOn: $fileFilter.warningsOnly)
                  .toggleStyle(.button)
                  .controlSize(.small)
                  .help("注意マークがあるファイルだけを表示します。選択は変わりません。")
              }
            }
            .uiFont(.caption)
            Text("元のパスの拡張子だけを確認しています。マークがなくても安全とは限りません。")
              .uiFont(.caption).foregroundStyle(.secondary)
              .fixedSize(horizontal: false, vertical: true)
          }
        }
        Spacer()
      }

      if retryingSave && error == nil {
        Label("保存名または保存先を変更してください。受信済みのデータを再検証して保存します。", systemImage: "info.circle")
          .uiFont(.caption)
          .fixedSize(horizontal: false, vertical: true)
      } else if job.phase == .configure, let message = job.message, error == nil {
        Label(message, systemImage: "info.circle")
          .uiFont(.caption)
          .fixedSize(horizontal: false, vertical: true)
      }

      if realFiles.count > 1 {
        HStack(spacing: 8) {
          HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
              .foregroundStyle(.secondary)
              .uiFont(.caption)
            TextField("ファイル名・フォルダ名で絞り込み", text: $fileFilter.text)
              .textFieldStyle(.plain)
              .uiFont(.callout)
            if !fileFilter.text.isEmpty {
              Button {
                fileFilter.text = ""
              } label: {
                Image(systemName: "xmark.circle.fill")
                  .foregroundStyle(.secondary)
              }
              .buttonStyle(.borderless)
              .accessibilityLabel("ファイルの絞り込みをクリア")
            }
          }
          .padding(.horizontal, 8)
          .padding(.vertical, 5)
          .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 6))

          Button(filtered == nil ? "すべて選択" : "表示分を選択") {
            if model.setAllVisible(true) { refreshCount += 1 }
          }
          .disabled(fileFilter != appliedFilter || !model.canSetAllVisible(true))
          .controlSize(.small)
          Button(filtered == nil ? "解除" : "表示分を解除") {
            if model.setAllVisible(false) { refreshCount += 1 }
          }
          .disabled(fileFilter != appliedFilter || !model.canSetAllVisible(false))
          .controlSize(.small)
        }
        filterSummary
      }

      Group {
        if filtered == nil {
          FileTreeList(model: model, change: change) { row in
            guard fileFilter == appliedFilter else { return }
            model.toggleFolder(row)
            refreshCount += 1
          }
        } else if visibleFiles.isEmpty {
          if appliedFilter.warningsOnly {
            ContentUnavailableView("一致する注意項目がありません", systemImage: "line.3.horizontal.decrease",
              description: Text("「注意項目のみ」をオフにすると、すべての項目から検索できます。"))
          } else {
            ContentUnavailableView.search(text: appliedFilter.text)
          }
        } else {
          List(visibleFiles) { file in
            Toggle(
              isOn: Binding(
                get: { selection.contains(file.id) },
                set: { change([file][...], $0) }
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
                if model.tree.launchablePathIDs.contains(file.id) { FileNameWarning() }
                Spacer(minLength: 8)
                Text(UIFormat.bytes(file.length))
                  .uiFont(.caption, monospacedDigit: true)
                  .foregroundStyle(.secondary)
              }
            }
            .toggleStyle(.checkbox)
            .help(Text(verbatim: file.path))
          }
        }
      }
      .disabled(fileFilter != appliedFilter)
      .listStyle(.bordered)
      .frame(minHeight: compact ? 96 : 140, maxHeight: 240)

      VStack(alignment: .leading, spacing: 8) {
        TransferDestinationPicker(job: job, folder: $folder, identity: $folderIdentity, error: $error)

        HStack(spacing: 8) {
          Text("保存名")
          TextField("ファイルまたはフォルダ名", text: $outputName)
            .textFieldStyle(.roundedBorder)
            .accessibilityLabel("保存名")
            .focused($editingOutputName)
            .onAppear { if job.canRenameAfterConflict { editingOutputName = true } }
          if FileTree.isLaunchableName(outputName) {
            FileNameWarning().accessibilityHidden(true)
            Text("保存名の拡張子に注意").uiFont(.caption).fixedSize()
          }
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
        VStack(alignment: .leading, spacing: 2) {
          Text("Stagingは受信データの一時保管場所です。独立検証と保存が済むと原本を自動削除します。")
          if !selection.isEmpty && selection.count < realFiles.count {
            Text("一部だけを保存すると、シードはできません。").fontWeight(.medium)
          }
        }
        .uiFont(.caption2)
        .foregroundStyle(.secondary)
        .fixedSize(horizontal: false, vertical: true)
        Spacer()
        Button("閉じる") { dismiss() }
          .keyboardShortcut(.cancelAction)
        Button(saving ? "確認中…" : retryingSave ? "再検証して保存" : "転送を開始") {
          saving = true
        }
        .keyboardShortcut(.defaultAction)
        .buttonStyle(.borderedProminent)
        .tint(SuimyakuTheme.stream)
        .disabled(!readyToStart)
      }
    }
    .padding(.horizontal, 20)
    .padding(.vertical, compact ? 12 : 20)
    .frame(
      minWidth: (560 * (1 + (fontScale - 1) * 0.4)).rounded(),
      idealWidth: (620 * (1 + (fontScale - 1) * 0.4)).rounded()
    )
    .uiFont(.callout)
    .disabled(saving)
    .interactiveDismissDisabled(saving)
    .task(id: model.expanded) { await model.updateRows() }
    .task(id: fileFilter) { await filterFiles(fileFilter) }
    .task(id: forecastRequest) { await refreshForecast(forecastRequest) }
    .task(id: saving) { if saving { await startTransfer() } }
  }

  @ViewBuilder
  private var filterSummary: some View {
    if fileFilter != appliedFilter {
      Text("絞り込み中…").uiFont(.caption).foregroundStyle(.secondary)
    } else if filtered != nil || model.canUndoReplacement {
      HStack(spacing: 8) {
        if let filtered {
          Text("表示 \(filtered.count)件／全\(realFiles.count)件")
          Text("選択 \(selection.count)件（非表示 \(model.hiddenSelected)件）")
            .foregroundStyle(model.hiddenSelected > 0 ? Color.primary : Color.secondary)
        } else {
          Text(model.replacementSummary ?? "")
        }
        Spacer(minLength: 0)
        if model.canUndoReplacement {
          Button("選択を元に戻す") {
            model.undoReplacement()
            refreshCount += 1
          }
        }
        if model.hiddenSelected > 0 && !visibleFiles.isEmpty {
          Button("表示分だけを選択") {
            model.selectOnlyMatches()
            refreshCount += 1
          }
          .help("表示中の項目をすべて選択し、非表示の項目の選択を解除します。")
        }
      }
      .controlSize(.small)
      .uiFont(.caption, monospacedDigit: true)
    }
  }

  @ViewBuilder
  private var capacityDetails: some View {
    HStack {
      Text("選択中 \(selection.count)件 · \(UIFormat.bytes(model.selection.bytes))")
        .uiFont(.caption, monospacedDigit: true)
      Spacer()
      if folder != nil && !selection.isEmpty {
        Button("空き容量を再確認") { refreshCount += 1 }
          .buttonStyle(.borderless)
          .uiFont(.caption)
      }
    }
    if let forecast, forecastFor == forecastRequest, !selection.isEmpty, forecastError == nil {
      ForEach(forecast.volumes, id: \.label) { volume in
        VolumeBreakdown(volume: volume)
      }
      if forecast.volumes.count > 1 {
        Text("APFSでは別のボリュームでも空き領域を共有する場合があります。各行の空きは合算できません。")
          .uiFont(.caption2).foregroundStyle(.secondary)
      }
      if forecast.extraForCopy > 0 {
        Text("同一APFSの複製を見込んだ概算です。通常コピーに切り替わると最大で追加 \(UIFormat.bytes(forecast.extraForCopy)) が必要です。")
          .uiFont(.caption2).foregroundStyle(.secondary)
      }
      Text("必要容量には境界ピース、停止中を含む他の転送の予約、余裕分の2 GiBを含みます。")
        .uiFont(.caption2).foregroundStyle(.secondary)
    } else if let forecastError {
      Text(forecastError).uiFont(.caption).foregroundStyle(.red)
    } else if folder != nil && !selection.isEmpty {
      Text(forecast == nil ? "必要容量を計算中…" : "必要容量を再計算中…").uiFont(.caption).foregroundStyle(.secondary)
    }
  }

  private func refreshForecast(_ request: ForecastRequest) async {
    forecastError = nil
    guard let folder = request.folder, !selection.isEmpty else { forecast = nil; forecastFor = nil; return }
    do {
      try await Task.sleep(for: .milliseconds(200))
      let value = try await queue.capacityForecast(
        id: job.id, metadata: metadata, selection: selection, folder: folder)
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

struct VolumeBreakdown: View {
  let volume: VolumeSpaceEstimate

  var body: some View {
    VStack(alignment: .leading, spacing: 4) {
      Text("\(volume.label)　必要 \(UIFormat.bytes(volume.required)) ／ 空き \(UIFormat.bytes(volume.available))")
        .fontWeight(.medium)
      if let total = volume.total, total > 0, let used = volume.used {
        GeometryReader { proxy in
          let scale = proxy.size.width / CGFloat(total)
          HStack(spacing: 0) {
            Color.secondary.frame(width: CGFloat(used) * scale)
            Color.orange.frame(width: CGFloat(volume.reserved) * scale)
            SuimyakuTheme.stream.frame(width: CGFloat(volume.requested) * scale)
            Color.secondary.opacity(0.4).frame(width: CGFloat(VerifiedExport.reserve) * scale)
          }
        }
        .frame(height: 6)
        .background(Color.secondary.opacity(0.12))
        .clipShape(Capsule())
        .accessibilityHidden(true)
      }
      let used = volume.used.map { "使用中 " + UIFormat.bytes($0) + "　" } ?? ""
      let other = Text("●").foregroundStyle(.orange)
      let current = Text("●").foregroundStyle(SuimyakuTheme.stream)
      Text("\(used)\(other) 他の予約 \(UIFormat.bytes(volume.reserved))　\(current) 今回 \(UIFormat.bytes(volume.requested))　残り \(UIFormat.bytes(volume.remaining))")
        .foregroundStyle(.secondary)
      if volume.shortfall > 0 {
        Text("あと \(UIFormat.bytes(volume.shortfall)) 必要です。").foregroundStyle(.red)
      }
    }
    .uiFont(.caption, monospacedDigit: true)
  }
}

struct MagnetSheet: View {
  let queue: TransferQueue
  @Binding var magnet: String
  @Binding var publicDiscovery: Bool
  @State private var autoReceiveAll = true
  let onSubmit: (String, Bool, URL?, FileIdentity?, Bool) async throws -> Void
  @State private var submitting = false

  @Environment(\.dismiss) private var dismiss
  @Environment(\.uiFontScale) private var fontScale
  @State private var folder: URL?
  @State private var identity: FileIdentity?
  @State private var error: String?

  static func existingJob(for input: MagnetInput, in jobs: [TransferJob]) -> TransferJob? {
    // Match importMagnet's preference for already resolved metadata.
    jobs.first { $0.magnet == nil && $0.overlaps(input) }
      ?? jobs.first { $0.overlaps(input) }
  }

  private func needsTracker(_ link: String) -> Bool {
    guard !(publicDiscovery && queue.settings.allowDiscovery) else { return false }
    let items = URLComponents(string: link)?.queryItems ?? []
    return !items.contains { item in
      guard item.name == "tr", let value = item.value, let url = URL(string: value),
        let scheme = url.scheme?.lowercased(), (queue.settings.socks5Enabled ? ["https", "http"] : ["https", "http", "udp"]).contains(scheme),
        let host = url.host, !host.isEmpty, host.utf8.count <= 253 else { return false }
      return true
    }
  }

  var body: some View {
    let link = magnet.trimmingCharacters(in: .whitespacesAndNewlines)
    let result = Result { try MagnetInput(link) }
    let preview = try? result.get()
    let existingJob = preview.flatMap { Self.existingJob(for: $0, in: queue.jobs) }
    let hasMetadata = existingJob != nil && existingJob?.magnet == nil
    let missingTracker = !hasMetadata && preview != nil && needsTracker(link)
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
            if let v1 = parsed.v1Hash { hashRow("v1 InfoHash", value: v1) }
            if let v2 = parsed.v2Hash { hashRow("v2 InfoHash", value: v2) }
          }
        }
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.green.opacity(0.08), in: RoundedRectangle(cornerRadius: 6))
      } else if case .failure(let issue) = result, !link.isEmpty {
        Label(issue.localizedDescription, systemImage: "exclamationmark.circle")
          .uiFont(.caption)
          .foregroundStyle(.orange)
      }

      if hasMetadata {
        Text("同じInfoHashの転送があります。「転送を表示」で一覧から確認できます。")
          .uiFont(.caption).foregroundStyle(.secondary)
      } else {
        VStack(alignment: .leading, spacing: 6) {
          TransferDestinationPicker(job: existingJob, folder: $folder, identity: $identity, error: $error)
          Text("3分で取得できない場合は10分後に再検索します。以降の待ち時間は20分、40分、最大60分です。")
            .fixedSize(horizontal: false, vertical: true)
            .uiFont(.caption).foregroundStyle(.secondary)
          Toggle("メタデータ取得後に全ファイルを自動受信", isOn: $autoReceiveAll)
          Text(autoReceiveAll
            ? "保存先と空き容量を確認して受信します。アプリなどを含む場合は、開始前にファイルを選びます。"
            : "メタデータ取得後にファイルを選んで受信を開始します。")
            .fixedSize(horizontal: false, vertical: true)
            .uiFont(.caption).foregroundStyle(.secondary)
        }
        discoveryOptions(needsTracker: missingTracker)
          .fixedSize(horizontal: false, vertical: true)
      }
      if let error { Text(error).uiFont(.caption).foregroundStyle(.red) }

      HStack {
        Spacer()
        Button("キャンセル") { dismiss() }
          .keyboardShortcut(.cancelAction)
        Button(hasMetadata ? "転送を表示" : autoReceiveAll ? "全件受信でキューに追加" : "メタデータを取得") {
          submitting = true
        }
        .keyboardShortcut(.defaultAction)
        .buttonStyle(.borderedProminent)
        .tint(SuimyakuTheme.stream)
        .disabled(preview == nil || (!hasMetadata && folder == nil) || missingTracker)
      }
    }
    .padding(20)
    .disabled(submitting)
    .interactiveDismissDisabled(submitting)
    .onChange(of: existingJob?.id, initial: true) {
      autoReceiveAll = existingJob.map { $0.autoReceiveAll == true } ?? true
    }
    .task(id: submitting) {
      guard submitting else { return }
      defer { submitting = false }
      do {
        try await onSubmit(magnet.trimmingCharacters(in: .whitespacesAndNewlines),
          publicDiscovery && queue.settings.allowDiscovery, folder, identity, autoReceiveAll)
        dismiss()
      } catch { self.error = error.localizedDescription }
    }
    .frame(width: (480 * (1 + (fontScale - 1) * 0.4)).rounded())
    .uiFont(.callout)
  }

  private func hashRow(_ label: String, value: String) -> some View {
    HStack(alignment: .firstTextBaseline, spacing: 8) {
      Text(label).uiFont(.monoSmall).fixedSize()
      InfoHashText(hash: value, style: .monoSmall)
    }
    .foregroundStyle(SuimyakuTheme.supportingText)
  }

  private func discoveryOptions(needsTracker: Bool) -> some View {
    VStack(alignment: .leading, spacing: 4) {
      Toggle("Public TorrentとしてDHT・PEXで検索する", isOn: Binding(
        get: { publicDiscovery && queue.settings.allowDiscovery }, set: { publicDiscovery = $0 }
      ))
        .uiFont(.callout)
        .disabled(!queue.settings.allowDiscovery)
      Text(queue.settings.socks5Enabled
        ? "SOCKS5ではHTTP(S)トラッカーを使います。DHT・PEXとUDPは無効です。"
        : queue.settings.allowDiscovery
        ? "Private Torrentや出所が不明な場合は指定トラッカーのみを使ってください。"
        : "設定の「ネットワーク」で公開ピア探索がオフになっています。指定トラッカーのみを使います。")
        .uiFont(.caption).foregroundStyle(.secondary)
      if needsTracker {
        Text(queue.settings.socks5Enabled
          ? "HTTPまたはHTTPSトラッカー付きのリンクを選択してください。"
          : queue.settings.allowDiscovery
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

  private var uploadOnly: Bool { queue.job(job.id)?.published ?? job.published }
  private var parsedDown: Int? { uploadOnly ? job.downLimit : parseBandwidth(down) }

  var body: some View {
    VStack(alignment: .leading, spacing: 14) {
      VStack(alignment: .leading, spacing: 2) {
        Text(uploadOnly ? "シードの上り上限" : "ジョブの帯域上限")
          .uiFont(.headline)
        Text(job.title)
          .uiFont(.caption)
          .foregroundStyle(.secondary)
          .lineLimit(1)
      }

      Form {
        if !uploadOnly { TextField("下り上限 (KiB/s)", text: $down) }
        TextField("上り上限 (KiB/s)", text: $up)
      }
      .formStyle(.grouped)

      HStack(spacing: 6) {
        Text("プリセット:")
          .uiFont(.caption)
          .foregroundStyle(.secondary)
        preset("全体設定", down: 0, up: 0)
        preset(uploadOnly ? "1 MiB/s" : "5 MiB/s", down: 5120, up: 1024)
        preset(uploadOnly ? "5 MiB/s" : "20 MiB/s", down: 20480, up: 5120)
        Spacer()
      }
      Text(UIFormat.bandwidthUnits)
        .uiFont(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)

      HStack {
        Spacer()
        Button("閉じる") { dismiss() }
          .keyboardShortcut(.cancelAction)
        Button("適用") {
          guard let down = parsedDown, let up = parseBandwidth(up) else { return }
          queue.setLimits(job.id, down: down, up: up)
          dismiss()
        }
        .keyboardShortcut(.defaultAction)
        .buttonStyle(.borderedProminent)
        .tint(SuimyakuTheme.stream)
        .disabled(parsedDown == nil || parseBandwidth(up) == nil)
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
