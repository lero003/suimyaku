import AppKit
import SwiftUI
import UniformTypeIdentifiers

extension TransferJob {
  var finderAction: String { published ? "保存した項目をFinderで表示" : "保存先フォルダをFinderで表示" }
}

enum RemovalConfirmation {
  static func message(for jobs: [TransferJob], offersStagingDeletion: Bool = false) -> String {
    let unfinished = jobs.count { !$0.published }
    var lines: [String] = []
    if unfinished > 0 {
      lines.append(jobs.count == 1 ? "一覧から外すと、この転送は再開できません。" : "未完了の\(unfinished)件は再開できません。")
    }
    if jobs.count > unfinished {
      lines.append("削除した転送からは再シードできません。")
    }
    if jobs.contains(where: { $0.stagingCleared != true }) {
      lines.append(offersStagingDeletion
        ? "受信データを残す場合は後でStagingから整理できます。"
        : "Stagingの受信データは残ります。")
    }
    lines.append("保存先のファイルとダウンロード履歴は残ります。対象のSHA-256記録と診断履歴は削除されます。")
    return lines.joined(separator: "\n")
  }
}

struct TransfersView: View {
  @Bindable var queue: TransferQueue
  @Bindable var commands: AppCommandsState

  @Environment(\.openWindow) private var openWindow
  @Environment(\.openSettings) private var openSettings
  @Environment(\.controlActiveState) private var windowState
  @Environment(\.uiFontScale) private var fontScale
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @AppStorage(AppCommandsState.suggestClipboardKey) private var suggestClipboardMagnet = false
  @State private var position = SearchPosition()
  @FocusState private var searchFocused: Bool
  @State private var setup: TransferJob?
  @State private var seedTarget: TransferJob?
  @State private var bandwidth: TransferJob?
  @State private var deletionTarget: TransferJob?
  @State private var batchRemoval: Set<UUID>?
  @State private var confirmingClearCompleted = false
  @State private var clearCandidates = Set<UUID>()
  @State private var comparingHash = ""
  @State private var comparingChecksum = ""
  @State private var stagingBytes: Int64 = 0
  @State private var detailMetadata: TorrentMetadata?
  @State private var detailFiles: [TorrentFile] = []
  @State private var detailReceipt: ExportReceipt?
  @State private var metadataError: String?
  @State private var dropTargeted = false
  @State private var mainViewVisible = false
  @State private var windowVisible = false
  @State private var screenWidth: CGFloat = .infinity
  private let listMinimum: CGFloat = 660

  private var requestedPeers: UUID? {
    commands.showInspector && commands.inspectorTab == .network ? commands.selectedJobID : nil
  }
  @State private var pendingMagnetSetup: UUID?
  @State private var clipboardMagnet: ClipboardMagnet?
  @State private var dismissedClipboardHash: String?

  private struct ClipboardMagnet: Equatable {
    let input: MagnetInput
    var hash: String { input.hash }
    var name: String { input.name }
    let raw: String
  }

  private struct InspectorLoadKey: Equatable {
    var revision = 0
    let id: UUID?
    let published: Bool
  }

  private var selectedJob: TransferJob? {
    queue.job(commands.selectedJobID)
  }

  private var filteredJobs: [TransferJob] { commands.visibleJobs(in: queue.jobs) }

  var body: some View {
    commandControls
      .onChange(of: readyMagnetSetup) { _, id in
        guard let id, let job = queue.job(id) else { return }
        pendingMagnetSetup = nil
        configure(job)
      }
      .onChange(of: commands.selectedJobID) { _, id in
        if let id, queue.job(id)?.magnet != nil {
          pendingMagnetSetup = id
        } else if pendingMagnetSetup != id {
          pendingMagnetSetup = nil
        }
      }
  }

  private var readyMagnetSetup: UUID? {
    guard !commands.showHistory, mainViewVisible, windowState == .key, !searchFocused, setup == nil, bandwidth == nil,
      seedTarget == nil, batchRemoval == nil, !confirmingClearCompleted,
      deletionTarget == nil, !commands.showMagnetSheet, !commands.showTorrentPicker, queue.notice == nil,
      let id = pendingMagnetSetup, commands.selectedJobID == id, queue.job(id)?.phase == .configure,
      !queue.isRunning(id) else { return nil }
    return id
  }

  private var commandControls: some View {
    transferDialogs
      .onChange(of: commands.notificationJobID, initial: true) {
        guard let id = commands.notificationJobID else { return }
        commands.notificationJobID = nil
        if queue.job(id) != nil {
          selectImported(id)
          commands.openInspector(tab: .overview)
        } else {
          queue.notice = "この転送はすでに一覧から削除されています。"
        }
      }
      .onChange(of: commands.requestFocusSearchCount) {
        if !queue.jobs.isEmpty { searchFocused = true }
      }
      .onChange(of: commands.requestDeleteCount) {
        requestRemoval(commands.selectedJobIDs)
      }
      .onChange(of: commands.requestConfigureSelectedCount) {
        if let job = selectedJob, !queue.isRunning(job.id), job.magnet == nil, !job.published {
          configure(job)
        }
      }
      .onChange(of: commands.requestBandwidthSelectedCount) {
        if let job = selectedJob {
          bandwidth = job
        }
      }
      .background(WindowVisibility(visible: $windowVisible, screenWidth: $screenWidth))
      .onChange(of: windowVisible) {
        queue.setPresentation(visible: mainViewVisible && windowVisible, peerDetail: requestedPeers)
      }
      .onChange(of: requestedPeers) {
        queue.setPresentation(visible: mainViewVisible && windowVisible, peerDetail: requestedPeers)
      }
      .task(id: windowVisible ? queue.usageRevision : nil) { await monitorStagingUsage() }
  }

  private var transferLayout: some View {
    let rows = filteredJobs
    let rowIDs = rows.map(\.id)
    return VStack(spacing: 0) {
      if queue.needsMigration { LegacyMigrationView(queue: queue) }
      if !queue.jobs.isEmpty {
        filterBar(rows)
        Divider()
      }
      if let candidate = clipboardMagnet, !commands.showMagnetSheet {
        clipboardMagnetBanner(candidate)
        Divider()
      }

      contentArea(rows, ids: rowIDs)

      if let row = selectedJob {
        if let limit = queue.plannedSeeds[row.id] {
          HStack {
            Label("保存後にシード · " + limit.rawValue, systemImage: "arrow.up.circle")
            Spacer()
            Button("予約を解除") { queue.planSeed(row.id, limit: nil) }.controlSize(.small)
          }
          .uiFont(.caption)
          .padding(.horizontal, 14).padding(.vertical, 6)
        }
        selectedBanner(for: row)
      }

      Divider()
      statusBar
    }
    .frame(minWidth: listMinimum, minHeight: 380)
    .overlay {
      if dropTargeted {
        dropOverlay
      }
    }
    .toolbar { toolbarContent }
    .onChange(of: rowIDs) { _, visibleIDs in
      if let id = pendingMagnetSetup, commands.selectedJobID == id,
        !visibleIDs.contains(id), queue.job(id)?.phase == .configure, !searchFocused {
        selectImported(id)
      } else {
        commands.selectedJobIDs.formIntersection(visibleIDs)
      }
    }
    .onAppear {
      mainViewVisible = true
      commands.dockBadge.viewingTransfers = windowState == .key
      queue.setPresentation(visible: windowVisible, peerDetail: requestedPeers)
      if windowState == .key { refreshClipboardMagnet() }
    }
    .onChange(of: windowState) { _, state in
      commands.dockBadge.viewingTransfers = mainViewVisible && state == .key
      if mainViewVisible && state == .key { refreshClipboardMagnet() }
    }
    .onChange(of: suggestClipboardMagnet) {
      if !suggestClipboardMagnet { clipboardMagnet = nil }
      else if mainViewVisible && windowState == .key { refreshClipboardMagnet() }
    }
    .onChange(of: clipboardMagnet.map { candidate in
      queue.jobs.contains { $0.overlaps(candidate.input) }
    }) { _, duplicate in
      if duplicate == true { clipboardMagnet = nil }
    }
    .onDisappear {
      mainViewVisible = false
      commands.dockBadge.viewingTransfers = false
      queue.setPresentation(visible: false, peerDetail: nil)
      clipboardMagnet = nil
      pendingMagnetSetup = nil
      commands.selectedJobID = nil
      deletionTarget = nil
      batchRemoval = nil
    }
  }

  private var inspectorLayout: some View {
    transferLayout
      .inspector(isPresented: $commands.showInspector) {
        TransferInspectorView(
          availableWidth: screenWidth - listMinimum - 1,
          queue: queue,
          job: selectedJob,
          metadata: detailMetadata,
          files: detailFiles,
          receipt: detailReceipt?.hash == selectedJob?.hash ? detailReceipt : nil,
          metadataError: metadataError,
          tab: $commands.inspectorTab,
          comparingHash: $comparingHash,
          comparingChecksum: $comparingChecksum,
          onConfigure: configure,
          onSeed: { seedTarget = $0 },
          onOpenBandwidth: { bandwidth = $0 }
        )
      }
      .task(id: inspectorLoadKey) { await loadInspectorMetadata() }
  }

  private var inspectorLoadKey: InspectorLoadKey {
    guard commands.showInspector, let job = selectedJob, job.magnet == nil else {
      return InspectorLoadKey(id: nil, published: false)
    }
    return InspectorLoadKey(revision: queue.metadataRevision, id: job.id, published: job.published)
  }

  private func loadInspectorMetadata() async {
    guard commands.showInspector, let id = commands.selectedJobID, let job = queue.job(id), job.magnet == nil else {
      detailMetadata = nil
      detailFiles = []
      detailReceipt = nil
      metadataError = nil
      comparingHash = ""
      comparingChecksum = ""
      return
    }
    let switchingJob = detailMetadata?.hash != job.hash
      || (detailMetadata?.v2Hash != nil && detailMetadata?.hasV2PieceHashes == false)
    if switchingJob {
      detailMetadata = nil
      detailFiles = []
      detailReceipt = nil
      metadataError = nil
      comparingHash = ""
      comparingChecksum = ""
      do {
        let parsed = try await queue.metadata(id)
        guard !Task.isCancelled else { return }
        if parsed.hash == selectedJob?.hash,
          selectedJob?.hybridV2Hash == nil || selectedJob?.hybridV2Hash == parsed.v2Hash {
          detailMetadata = parsed
          detailFiles = parsed.files.filter { !$0.padding }
        } else {
          metadataError = "保存されたメタデータのInfoHashが一致しません。"
        }
      } catch {
        if !Task.isCancelled { metadataError = error.localizedDescription }
      }
    }
    if job.published {
      let loaded = try? await queue.exportReceipt(id)
      if !Task.isCancelled, selectedJob?.id == id {
        detailReceipt = loaded
      }
    } else {
      detailReceipt = nil
    }
  }

  private var importControls: some View {
    inspectorLayout
      .fileImporter(
        isPresented: $commands.showTorrentPicker,
        allowedContentTypes: [UTType(filenameExtension: "torrent") ?? .data],
        allowsMultipleSelection: commands.torrentPickerTarget == nil
      ) { result in
        switch result {
        case .success(let urls): openURLs(urls, forMagnet: commands.torrentPickerTarget)
        case .failure(let error):
          if (error as NSError).code != NSUserCancelledError { queue.notice = error.localizedDescription }
        }
      }
      .onOpenURL { url in
        queue.load()
        openURLs([url])
      }
      .dropDestination(
        for: URL.self,
        action: { (urls: [URL], _: CGPoint) -> Bool in
          openURLs(urls)
          return !urls.isEmpty
        },
        isTargeted: { targeted in
          withAnimation(.easeOut(duration: 0.15)) { dropTargeted = targeted }
        }
      )
  }

  private var transferSheets: some View {
    importControls
      .sheet(isPresented: $commands.showHistory) { DownloadHistorySheet(queue: queue) }
      .sheet(item: $seedTarget) { job in
        SeedSheet(queue: queue, job: job)
      }
      .sheet(item: $bandwidth) { job in
        JobBandwidthSheet(queue: queue, job: job)
      }
      .sheet(item: $setup) { job in
        FileSetupLoader(queue: queue, job: job)
          .id(job.id)
      }
      .sheet(isPresented: $commands.showMagnetSheet) {
        MagnetSheet(queue: queue, magnet: $commands.magnetInput, publicDiscovery: $commands.publicMagnet,
          onSubmit: addMagnet)
      }
  }

  private var transferDialogs: some View {
    transferSheets
      .confirmationDialog("「\(deletionTarget?.title ?? "")」を削除しますか？", isPresented: Binding(
        get: { deletionTarget != nil }, set: { if !$0 { deletionTarget = nil } }
      ), presenting: deletionTarget) { job in
        if job.stagingCleared == true {
          Button("一覧から削除", role: .destructive) { remove(job.id, staging: false) }
        } else {
          Button("受信データを残して一覧から削除", role: .destructive) { remove(job.id, staging: false) }
          Button("受信データも削除", role: .destructive) { remove(job.id, staging: true) }
        }
        Button("キャンセル", role: .cancel) {}
      } message: { job in
        Text(RemovalConfirmation.message(for: [job], offersStagingDeletion: job.stagingCleared != true))
      }
      .confirmationDialog("選択したジョブを一覧から削除", isPresented: Binding(
        get: { batchRemoval != nil }, set: { if !$0 { batchRemoval = nil } }
      ), presenting: batchRemoval) { ids in
        Button("\(ids.count)件を一覧から削除", role: .destructive) {
          Task {
            do {
              try await queue.removeFromList(ids)
              commands.selectedJobIDs.subtract(ids)
            } catch { queue.notice = error.localizedDescription }
          }
        }
        Button("キャンセル", role: .cancel) {}
      } message: { ids in
        Text(RemovalConfirmation.message(for: queue.jobs.filter { ids.contains($0.id) }))
      }
      .confirmationDialog("完了済みを整理", isPresented: $confirmingClearCompleted) {
        Button("一覧から\(clearCandidates.count)件を外す", role: .destructive) {
          clearCompletedJobs()
        }
        Button("キャンセル", role: .cancel) {}
      } message: {
        Text(RemovalConfirmation.message(for: queue.jobs.filter { clearCandidates.contains($0.id) }))
      }
      .alert(
        "Suimyaku",
        isPresented: Binding(get: { queue.notice != nil }, set: { if !$0 { queue.notice = nil } })
      ) {
        Button("閉じる") {}
      } message: {
        Text(queue.notice ?? "")
      }
  }

  private func monitorStagingUsage() async {
    commands.openMainWindow = {
      NSApp.activate(ignoringOtherApps: true)
      openWindow(id: "main")
    }
    queue.load()
    guard windowVisible else { return }
    do {
      repeat {
        stagingBytes = try await BlockingIO.run { check in try Self.usage(check: check) }
        guard queue.hasWorkers else { return }
        try await Task.sleep(for: .seconds(60))
      } while !Task.isCancelled
    } catch { return }
  }

  private func activeSummary(_ rows: [TransferJob]) -> String {
    var counts = [String: Int]()
    var order = [String]()
    for job in rows {
      let label: String
      switch job.phase {
      case .checking: label = "再ハッシュ中"
      case .verifying: label = "検証・保存中"
      default:
        label = SuimyakuTheme.badgeLabel(for: job, metrics: queue.metrics[job.id], isActive: queue.isRunning(job.id))
      }
      if counts[label] == nil { order.append(label) }
      counts[label, default: 0] += 1
    }
    return order.map { "\($0) \(counts[$0, default: 0])件" }.joined(separator: "  ·  ")
  }

  private var filters: some View {
    HStack(spacing: 4) {
      ForEach(TransferFilter.allCases) { item in
        let count = queue.jobs.count(where: item.matches)
        let active = commands.filter == item
        Button {
          if item != commands.filter { position.restore = nil }
          commands.filter = item
        } label: {
          HStack(spacing: 4) {
            Text(item.rawValue)
            if count > 0 || item == .all {
              Text("\(count)")
                .uiFont(.caption2, monospacedDigit: true)
                .foregroundStyle(active ? SuimyakuTheme.onStream : Color.secondary)
            }
          }
          .uiFont(.caption, weight: active ? .semibold : .regular)
          .foregroundStyle(active ? SuimyakuTheme.onStream : Color.primary)
          .padding(.horizontal, 9)
          .padding(.vertical, 4)
          .background(
            active ? SuimyakuTheme.streamText : Color.primary.opacity(0.06),
            in: Capsule()
          )
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(active ? .isSelected : [])
      }
    }
    .fixedSize(horizontal: true, vertical: false)
    .animation(reduceMotion ? nil : .snappy(duration: 0.18), value: commands.filter)
  }

  private var filterActions: some View {
    HStack(spacing: 8) {
      if commands.selectedJobIDs.count > 1 {
        Text("\(commands.selectedJobIDs.count)件を選択中")
          .uiFont(.caption, monospacedDigit: true)
          .help("Shiftクリックで範囲選択、⌘クリックで個別に選択・解除")
      } else if queue.completedRemovableIDs.count > 0 {
        Button {
          clearCandidates = queue.completedRemovableIDs
          confirmingClearCompleted = true
        } label: {
          Label("完了済みを整理", systemImage: "archivebox")
            .uiFont(.caption)
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
        .disabled(queue.cleaningStaging || queue.needsMigration)
        .help("完了・Staging整理済みの \(queue.completedRemovableIDs.count) 件を一覧から外します（保存済みファイルと履歴は残ります）")
      }

      HStack(spacing: 6) {
        Image(systemName: "magnifyingglass")
          .uiFont(.caption)
          .foregroundStyle(.secondary)
        TextField("検索 (⌘F)", text: Binding(
          get: { commands.searchText },
          set: { query in
            if commands.searchText.isEmpty, !query.isEmpty { position.capture(in: filteredJobs) }
            commands.searchText = query
          }
        ))
          .textFieldStyle(.plain)
          .uiFont(.callout)
          .focused($searchFocused)
          .help("転送名、保存先の名前、v1・v2のInfoHashで検索")
          .frame(minWidth: 72, maxWidth: (170 * (1 + (fontScale - 1) * 0.45)).rounded())
          .onExitCommand {
            commands.searchText = ""
            searchFocused = false
          }
        if !commands.searchText.isEmpty {
          Button {
            commands.searchText = ""
          } label: {
            Image(systemName: "xmark.circle.fill")
              .uiFont(.caption)
              .foregroundStyle(.secondary)
          }
          .buttonStyle(.borderless)
          .accessibilityLabel("検索をクリア")
        }
      }
      .padding(.horizontal, 8)
      .padding(.vertical, 4)
      .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 7))
    }
    .fixedSize(horizontal: true, vertical: false)
  }

  private func filterBar(_ rows: [TransferJob]) -> some View {
    VStack(alignment: .leading, spacing: 8) {
      ViewThatFits(in: .horizontal) {
        HStack(spacing: 12) {
          filters
          Spacer(minLength: 0)
          filterActions
        }
        VStack(alignment: .leading, spacing: 8) {
          filters
          HStack { Spacer(); filterActions }
        }
      }
      if commands.filter == .active, !rows.isEmpty {
        Text(activeSummary(rows))
          .uiFont(.caption, monospacedDigit: true)
          .foregroundStyle(.secondary)
          .fixedSize(horizontal: false, vertical: true)
      }
    }
    .padding(.horizontal, 14)
    .padding(.vertical, 8)
    .background(.bar)
  }

  private func clipboardMagnetBanner(_ candidate: ClipboardMagnet) -> some View {
    HStack(spacing: 10) {
      Image(systemName: "link.badge.plus")
        .foregroundStyle(SuimyakuTheme.stream)
      VStack(alignment: .leading, spacing: 1) {
        Text("クリップボードのMagnetリンクを検出")
          .uiFont(.caption, weight: .semibold)
        Text(candidate.name)
          .uiFont(.caption)
          .foregroundStyle(.secondary)
          .lineLimit(1)
          .truncationMode(.middle)
      }
      Spacer(minLength: 8)
      Button("追加…") {
        dismissedClipboardHash = candidate.hash
        clipboardMagnet = nil
        commands.openMagnetSheet(prefill: candidate.raw)
      }
      .buttonStyle(.borderedProminent)
      .tint(SuimyakuTheme.stream)
      .controlSize(.small)
      Button {
        dismissedClipboardHash = candidate.hash
        clipboardMagnet = nil
      } label: {
        Image(systemName: "xmark")
          .uiFont(.caption)
          .foregroundStyle(.secondary)
      }
      .buttonStyle(.borderless)
      .accessibilityLabel("提案を閉じる")
    }
    .padding(.horizontal, 14)
    .padding(.vertical, 8)
    .background(SuimyakuTheme.stream.opacity(0.08))
  }

  @ViewBuilder
  private func contentArea(_ rows: [TransferJob], ids: [UUID]) -> some View {
    if queue.jobs.isEmpty {
      ViewThatFits(in: .vertical) {
        emptyStateView.fixedSize(horizontal: false, vertical: true)
        ScrollView { emptyStateView }
      }
      .frame(maxWidth: .infinity, maxHeight: .infinity)
    } else if rows.isEmpty {
      ContentUnavailableView {
        Label("一致する転送はありません", systemImage: "line.3.horizontal.decrease.circle")
      } description: {
        Text("フィルタや検索キーワードを変更してください。")
      } actions: {
        Button("すべて表示") {
          commands.filter = .all
          commands.searchText = ""
        }
      }
      .frame(maxWidth: .infinity, maxHeight: .infinity)
    } else {
      let restoreIndex = commands.searchText.isEmpty ? position.restoreIndex(in: rows) : nil
      List(selection: $commands.selectedJobIDs) {
        ForEach(rows) { row in
          TransferRowView(
            job: row,
            metrics: queue.metrics[row.id],
            speedSeries: queue.speeds[row.id],
            isRunning: queue.isRunning(row.id),
            isSelected: commands.selectedJobIDs.contains(row.id),
            onPrimaryAction: { toggleRunState(row) },
            onConfigure: { configure(row) },
            onReveal: { queue.revealInFinder(row.id) }
          )
          .equatable()
          .background {
            if commands.searchText.isEmpty && (position.table == nil || position.restore != nil) {
              ListProbe(position: position, restoreIndex: restoreIndex)
            }
          }
          .tag(row.id)
          .simultaneousGesture(
            TapGesture(count: 2).onEnded {
              handleDoubleClick(row)
            }
          )
          .contextMenu { contextMenuItems(for: row) }
        }
        .onMove(perform: canReorder ? { queue.move(fromOffsets: $0, toOffset: $1) } : nil)
      }
      .listStyle(.inset)
      // Separate search results to prevent AppKit delegate reentry. Keep the
      // same table while typing if membership and ordering are unchanged.
      .id(commands.searchText.isEmpty ? nil : ids)
      .onKeyPress(.space) {
        guard !searchFocused, !commands.selectedJobIDs.isEmpty else { return .ignored }
        commands.runSelection(.toggle, in: queue)
        return .handled
      }
    }
  }

  private var emptyStateView: some View {
    VStack(spacing: 12) {
      if let icon = appIconImage() {
        Image(nsImage: icon)
          .resizable()
          .interpolation(.high)
          .frame(width: 72, height: 72)
          .accessibilityHidden(true)
          .shadow(color: SuimyakuTheme.stream.opacity(0.22), radius: 12, y: 4)
      }

      VStack(spacing: 6) {
        Text("Suimyaku")
          .uiFont(.title2)
        Text("受信データは一時保管場所（Staging）に置きます。\n検証が終わると、選んだフォルダに保存されます。")
          .uiFont(.callout)
          .foregroundStyle(.secondary)
          .multilineTextAlignment(.center)
      }

      HStack(spacing: 10) {
        Button {
          commands.openTorrentPicker()
        } label: {
          Label("Torrentを開く", systemImage: "plus")
            .uiFont(.callout, weight: .medium)
        }
        .buttonStyle(.borderedProminent)
        .tint(SuimyakuTheme.stream)

        Button {
          commands.openMagnetSheet()
        } label: {
          Label("Magnetを追加", systemImage: "link")
            .uiFont(.callout)
        }
        .buttonStyle(.bordered)
      }

      Button {
        commands.openMagnetSheet(prefill: commands.clipboardMagnet())
      } label: {
        Label("クリップボードのMagnetリンクを追加", systemImage: "doc.on.clipboard")
          .uiFont(.caption)
      }
      .buttonStyle(.link)

      Text(".torrentファイルをここにドロップ · ⌘O で開く · ⌘U でMagnet追加")
        .uiFont(.caption)
        .foregroundStyle(.secondary)
      Button("使い方とトラブル対処") { openWindow(id: "help") }
        .buttonStyle(.link)
        .uiFont(.callout)
    }
    .padding(20)
    .frame(maxWidth: .infinity)
  }

  private func continueMagnet(_ row: TransferJob) -> some View {
    Button("Torrentで続行…") { commands.openTorrentPicker(forMagnet: row.id) }
      .controlSize(.small)
      .help("同じ配布の.torrentファイルを選び、保存先を引き継いでファイルを選択します。")
  }

  @ViewBuilder
  private func selectedBanner(for row: TransferJob) -> some View {
    if row.waitingForVolume == true {
      HStack(spacing: 10) {
        Label("保存先のドライブを再接続してください。元のドライブを確認して再試行します。", systemImage: "externaldrive.badge.exclamationmark")
          .uiFont(.caption)
        Spacer()
        if !row.published && !queue.isRunning(row.id) {
          Button("保存先を選び直す…") { editTransfer(row) }.controlSize(.small)
        }
      }
      .padding(.horizontal, 14).padding(.vertical, 8)
      .background(Color.orange.opacity(0.08))
    } else if row.phase == .failed, let reason = row.message {
      let message = HStack(alignment: .firstTextBaseline, spacing: 8) {
        Image(systemName: "exclamationmark.triangle.fill")
          .foregroundStyle(.red)
        Text(reason)
          .uiFont(.caption)
          .foregroundStyle(.primary)
          .fixedSize(horizontal: false, vertical: true)
      }
      let actions = HStack(spacing: 10) {
        if row.canRenameAfterConflict && !queue.isRunning(row.id) {
          Button("保存名を変更…") { configure(row) }
            .buttonStyle(.borderedProminent).controlSize(.small)
        }
        if row.canStart && !queue.isRunning(row.id) {
          Button("再試行") { queue.start(row.id) }
            .controlSize(.small)
        } else if row.stagingCleared == true && !queue.isRunning(row.id) {
          Button("再ハッシュ") { queue.rehash(row.id) }
            .controlSize(.small)
        }
        if row.magnet != nil { continueMagnet(row) }
        if !row.published && !row.canRenameAfterConflict && !queue.isRunning(row.id) {
          Button(row.magnet == nil ? "保存先を選び直す…" : "Magnetの設定…") { editTransfer(row) }
            .controlSize(.small)
        }
        if !(row.diagnostics ?? []).isEmpty {
          Button("診断を見る") { commands.openInspector(tab: .diagnostics) }
            .controlSize(.small)
        }
      }
      .fixedSize(horizontal: true, vertical: false)
      ViewThatFits(in: .horizontal) {
        HStack(spacing: 10) { message; Spacer(); actions }
        VStack(alignment: .leading, spacing: 8) {
          message
          HStack { Spacer(); actions }
        }
      }
      .padding(.horizontal, 14)
      .padding(.vertical, 8)
      .background(Color.red.opacity(0.08))
    } else if row.magnet != nil {
      HStack(spacing: 10) {
        Image(systemName: "doc.text.magnifyingglass").foregroundStyle(SuimyakuTheme.stream)
        VStack(alignment: .leading, spacing: 2) {
          if let date = row.magnetRetryAt {
            Text(UIFormat.magnetRetrySummary(date)).uiFont(.caption, weight: .medium)
            Text("一時停止すると再検索を止められます。")
              .uiFont(.caption).foregroundStyle(.secondary)
          } else {
            Text(row.phase == .paused ? "メタデータ取得を一時停止中" :
              (row.phase == .queued ? "メタデータ取得の順番待ち" : "メタデータを取得中"))
              .uiFont(.caption, weight: .medium)
            let nextStep = row.autoReceiveAll == true
              ? "取得後に全ファイルを自動受信します。" : "取得後にファイルを選んで受信を開始します。"
            Text(UIFormat.waitingReason(row, queue.metrics[row.id]) ??
              (row.phase == .metadata ? "3分間で取得できなければ、10〜60分後に再検索します。" : nextStep))
              .uiFont(.caption).foregroundStyle(.secondary)
          }
        }
        Spacer()
        if row.magnetRetryAt != nil {
          Button("今すぐ再検索") { queue.retryMagnetNow(row.id) }.controlSize(.small)
        } else if row.phase == .paused && !queue.isRunning(row.id) {
          Button("再開") {
            pendingMagnetSetup = row.id
            queue.start(row.id)
          }.controlSize(.small)
        }
        continueMagnet(row)
        Button("Magnetの設定…") { editTransfer(row) }.controlSize(.small)
      }
      .padding(.horizontal, 14).padding(.vertical, 8)
      .background(SuimyakuTheme.stream.opacity(0.07))
    } else if row.phase == .configure {
      HStack(spacing: 10) {
        Image(systemName: "checklist")
          .foregroundStyle(SuimyakuTheme.stream)
        Text(row.message ?? "メタデータを取得しました。保存するファイルと保存先を選択して開始してください。")
          .uiFont(.caption)
          .foregroundStyle(.primary)
        Spacer()
        Button("ファイルと保存先を選ぶ…") { configure(row) }
          .buttonStyle(.borderedProminent)
          .tint(SuimyakuTheme.stream)
          .controlSize(.small)
      }
      .padding(.horizontal, 14)
      .padding(.vertical, 8)
      .background(SuimyakuTheme.stream.opacity(0.08))
    } else if row.phase == .seeding {
      HStack(spacing: 8) {
        Image(systemName: "arrow.up.circle").foregroundStyle(SuimyakuTheme.stream)
        if let session = queue.seedSessions[row.id] {
          let sent = max(0, row.uploaded - session.initial)
          let ratio = Double(sent) / Double(max(1, row.total))
          let minutes = queue.metrics[row.id]?.seedMinutes ?? 0
          Text("今回の送信 \(UIFormat.bytes(sent)) · 比率 \(ratio, specifier: "%.2f") · \(minutes)分")
            .monospacedDigit()
          Spacer()
          Text(session.limit.rawValue).foregroundStyle(.secondary)
          Button("シードを停止") { queue.pause(row.id) }
        } else {
          Text("シード前の照合中 \(UIFormat.percent(queue.metrics[row.id]?.verification ?? 0))")
          Spacer()
          Button("中止") { queue.pause(row.id) }
        }
      }
      .uiFont(.caption)
      .controlSize(.small)
      .padding(.horizontal, 14).padding(.vertical, 8)
      .background(SuimyakuTheme.stream.opacity(0.07))
    } else if row.phase == .verifying || (row.phase == .checking && row.stagingCleared == true) {
      let metrics = queue.metrics[row.id]
      let progress = row.phase == .verifying
        ? UIFormat.exportFraction(row, metrics) : (metrics?.verification ?? 0)
      HStack(spacing: 12) {
        Image(systemName: "checkmark.shield.fill")
          .foregroundStyle(SuimyakuTheme.verify)
        VStack(alignment: .leading, spacing: 3) {
          HStack {
            Text(row.phase == .verifying ? (metrics?.exportStage?.rawValue ?? "独立検証の準備中") : "保存済みファイルのSHA-256照合中")
              .uiFont(.caption, weight: .medium)
            Spacer()
            Text(UIFormat.percent(progress))
              .uiFont(.caption, monospacedDigit: true)
              .foregroundStyle(.secondary)
          }
          SlimProgressBar(
            progress: progress,
            color: SuimyakuTheme.verify,
            gradient: SuimyakuTheme.gradient(for: row.phase)
          )
        }
        if row.canPause {
          Button("中止") { queue.pause(row.id) }
            .controlSize(.small)
        }
      }
      .padding(.horizontal, 14)
      .padding(.vertical, 8)
      .background(SuimyakuTheme.verify.opacity(0.07))
    } else if let info = row.message ?? UIFormat.waitingReason(row, queue.metrics[row.id]), !info.isEmpty, row.phase != .complete {
      HStack(spacing: 8) {
        Image(systemName: "info.circle")
          .foregroundStyle(.secondary)
        Text(info)
          .uiFont(.caption)
          .foregroundStyle(.secondary)
        Spacer()
      }
      .padding(.horizontal, 14)
      .padding(.vertical, 6)
      .background(Color.primary.opacity(0.03))
    }
  }

  private var statusBar: some View {
    ViewThatFits(in: .horizontal) {
      statusItems(compact: false)
      statusItems(compact: true)
    }
    .uiFont(.caption)
    .padding(.horizontal, 14)
    .padding(.vertical, 7)
    .background(.bar)
  }

  private func statusItems(compact: Bool) -> some View {
    HStack(spacing: compact ? 8 : 12) {
      Button {
        openSettings()
      } label: {
        HStack(spacing: 4) {
          Image(systemName: queue.settings.socks5Enabled ? "lock.shield" : "network")
          Text(queue.settings.socks5Enabled ? "SOCKS5（実験）" : (compact ? "IP公開" : "通常接続（IP公開）"))
        }
        .foregroundStyle(queue.settings.socks5Enabled ? SuimyakuTheme.streamText : .secondary)
        .padding(.horizontal, 7)
        .padding(.vertical, 2)
        .background(
          queue.settings.socks5Enabled
            ? SuimyakuTheme.stream.opacity(0.11)
            : Color.primary.opacity(0.05),
          in: Capsule()
        )
      }
      .buttonStyle(.plain)
      .help(
        queue.settings.socks5Enabled
          ? "SOCKS5経由の発信TCPのみ。プロキシ障害時は直接接続しません。匿名性は保証されません。（クリックして設定を開く）"
          : "通常接続のため接続先には自分のIPアドレスが公開されます。（クリックして設定を開く）"
      )

      Spacer()

      let slots = "稼働 \(queue.activeWorkerCount) / \(queue.settings.slots) 枠"
      Label(compact ? "\(queue.activeWorkerCount)/\(queue.settings.slots)" : slots, systemImage: "bolt.horizontal.circle")
        .accessibilityLabel(slots)
        .foregroundStyle(queue.activeWorkerCount > 0 ? SuimyakuTheme.streamText : .secondary)
        .monospacedDigit()
      if !compact { Text("·").foregroundStyle(.tertiary) }

      if queue.hasWorkers {
        HStack(spacing: 10) {
          TransferRate(direction: .down, bytes: queue.totalDownRate)
            .foregroundStyle(queue.totalDownRate > 0 ? SuimyakuTheme.streamText : .secondary)
          TransferRate(direction: .up, bytes: queue.totalUpRate)
            .foregroundStyle(.secondary)
        }
        .monospacedDigit()
        if !compact { Text("·").foregroundStyle(.tertiary) }
      }

      StagingButton(queue: queue, bytes: $stagingBytes)
    }
  }

  private var canReorder: Bool {
    commands.filter == .all && commands.searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
  }

  private var dropOverlay: some View {
    ZStack {
      Rectangle()
        .fill(.ultraThinMaterial)
      RoundedRectangle(cornerRadius: 14, style: .continuous)
        .strokeBorder(
          SuimyakuTheme.stream,
          style: StrokeStyle(lineWidth: 2.5, dash: [8, 6])
        )
        .padding(16)
      dropOverlayCard
    }
    .allowsHitTesting(false)
  }

  @ViewBuilder
  private var dropOverlayCard: some View {
    let content = VStack(spacing: 10) {
      Image(systemName: "arrow.down.doc.fill")
        .font(.system(size: 38))
        .foregroundStyle(SuimyakuTheme.streamText)
        .symbolEffect(.bounce, value: reduceMotion ? false : dropTargeted)
      Text("ここにドロップしてTorrentを追加")
        .uiFont(.title3)
      Text("メタデータを検証してからファイル選択画面を開きます")
        .uiFont(.caption)
        .foregroundStyle(.secondary)
    }
    .padding(.horizontal, 28)
    .padding(.vertical, 22)

    if #available(macOS 26, *) {
      content.glassEffect(.regular, in: .rect(cornerRadius: 18))
    } else {
      content.background(.regularMaterial, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
    }
  }

  @ToolbarContentBuilder
  private var toolbarContent: some ToolbarContent {
    ToolbarItemGroup(placement: .primaryAction) {
      Button {
        commands.openTorrentPicker()
      } label: {
        Label("Torrentを追加", systemImage: "plus")
      }
      .help("Torrentファイルを開く (⌘O)")

      Button {
        commands.openMagnetSheet()
      } label: {
        Label("Magnetを追加", systemImage: "link")
      }
      .help("Magnetリンクを追加 (⌘U)")

      Button { commands.showHistory = true } label: {
        Label("ダウンロード履歴", systemImage: "clock.arrow.circlepath")
      }
      .help("ダウンロード履歴 (⌘⇧H)")
    }

    ToolbarItemGroup(placement: .automatic) {
      Button {
        commands.runSelection(.start, in: queue)
      } label: {
        Label(commands.startTitle, systemImage: "play.fill")
      }
      .help(commands.startTitle + " (⌘R)")
      .disabled(!commands.canStartSelection(in: queue))

      Button {
        commands.runSelection(.pause, in: queue)
      } label: {
        Label(commands.pauseTitle, systemImage: "pause.fill")
      }
      .help(commands.pauseTitle + " (⌘.)")
      .disabled(!commands.canPauseSelection(in: queue))

      Button {
        if let id = selectedJob?.id { queue.revealInFinder(id) }
      } label: {
        Label(selectedJob?.finderAction ?? "Finderで表示", systemImage: "folder")
      }
      .help((selectedJob?.finderAction ?? "Finderで表示") + " (⇧⌘R)")
      .disabled(selectedJob?.bookmark == nil)

      Button {
        requestRemoval(commands.selectedJobIDs)
      } label: {
        Label("削除", systemImage: "trash")
      }
      .help(commands.selectedJobIDs.contains(where: queue.isRunning)
        ? "選択したジョブを停止してから削除できます" : "選択したジョブを削除 (⌘⌫)")
      .disabled(!queue.canRemove(commands.selectedJobIDs))
    }

    ToolbarItem(placement: .automatic) {
      Button {
        commands.toggleInspector()
      } label: {
        Label("詳細", systemImage: "sidebar.right")
      }
      .help("詳細インスペクタを切り替え (⌘I)")
    }
  }

  @ViewBuilder
  private func contextMenuItems(for row: TransferJob) -> some View {
    if row.canSeed {
      Button("シードを開始…") { seedTarget = row }.disabled(queue.isRunning(row.id))
    } else if row.phase == .seeding {
      Button("シードを停止") { queue.pause(row.id) }
    } else if row.phase == .configure {
      Button("ファイルと保存先を選ぶ…") { configure(row) }
    } else if row.canPause {
      Button("一時停止") { queue.pause(row.id) }
    } else if row.canStart && !queue.isRunning(row.id) {
      Button("開始・再開") { queue.start(row.id) }
    }

    if row.canPlanSeed {
      if queue.plannedSeeds[row.id] != nil {
        Button("シード予約を解除") { queue.planSeed(row.id, limit: nil) }
      } else {
        Button("保存後にシード…") { seedTarget = row }
      }
    }
    if row.bookmark != nil {
      Button(row.finderAction) { queue.revealInFinder(row.id) }
    }
    if row.canRevealStaging && !queue.needsMigration {
      Button("StagingをFinderで表示（未検証）") { queue.revealStagingInFinder(row.id) }
        .disabled(queue.cleaningStaging)
        .help("独立検証・検疫確認前の一時データです。直接開いたり、移動・変更・削除したりしないでください。")
    }

    Divider()

    Button("ファイルと保存先…") { configure(row) }
      .disabled(queue.isRunning(row.id) || row.magnet != nil || row.published)

    Button(row.published ? "上り上限…" : "帯域上限…") { bandwidth = row }

    let targets: Set<UUID> = commands.selectedJobIDs.contains(row.id) ? commands.selectedJobIDs : [row.id]
    if queue.jobs.contains(where: { targets.contains($0.id) && !$0.published }) {
      Menu(targets.count > 1 ? "未完了ジョブの優先度" : "開始の優先度") {
        ForEach(QueuePriority.allCases, id: \.self) { value in
          Button {
            queue.setPriority(value, for: targets)
          } label: {
            if targets.count == 1 && row.queuePriority == value {
              Label(value.title, systemImage: "checkmark")
            } else { Text(value.title) }
          }
        }
      }
    }
    Button("一覧の先頭に移動") { queue.prioritize(row.id) }

    Button("再ハッシュ") { queue.rehash(row.id) }
      .disabled(queue.isRunning(row.id) || row.bookmark == nil || row.magnet != nil || row.phase == .configure)

    Divider()

    if let v2 = row.hybridV2Hash {
      Button("v1 InfoHashをコピー") { copyInfoHash(row.hash) }
      Button("v2 InfoHashをコピー") { copyInfoHash(v2) }
    } else {
      Button("InfoHashをコピー") { copyInfoHash(row.hash) }
    }

    Button("詳細を表示") {
      commands.selectedJobID = row.id
      commands.openInspector(tab: .overview)
    }

    Divider()

    Button(targets.count > 1 ? "選択した\(targets.count)件を削除…" : "削除…", role: .destructive) {
      requestRemoval(targets)
    }
    .disabled(!queue.canRemove(targets))
  }

  nonisolated private static func usage(check: BlockingIO.Check) throws -> Int64 {
    try StagingDirectory.usage(in: TransferSession.shared, check: check).reduce(0) {
      CapacityForecast.add($0, $1.bytes)
    }
  }

  private func toggleRunState(_ job: TransferJob) {
    if job.phase == .configure || (job.canRenameAfterConflict && !queue.isRunning(job.id)) {
      configure(job)
    } else if job.canPause {
      queue.pause(job.id)
    } else if job.canStart && !queue.isRunning(job.id) {
      queue.start(job.id)
    }
  }

  private func handleDoubleClick(_ job: TransferJob) {
    commands.selectedJobID = job.id
    if job.phase == .configure {
      configure(job)
    } else if job.phase == .complete && job.bookmark != nil {
      queue.revealInFinder(job.id)
    } else {
      commands.openInspector(tab: .overview)
    }
  }

  private func copyInfoHash(_ hash: String) {
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(hash, forType: .string)
  }

  private func editTransfer(_ job: TransferJob) {
    if let raw = job.magnet {
      commands.openMagnetSheet(prefill: raw, publicDiscovery: job.publicMagnet == true)
    } else {
      configure(job)
    }
  }

  private func addMagnet(
    _ raw: String, _ publicDiscovery: Bool, _ folder: URL?, _ identity: FileIdentity?, _ autoReceiveAll: Bool
  ) async throws {
    let id = try await queue.importMagnet(raw, publicDiscovery: publicDiscovery,
      folder: folder, expectedDestination: identity, autoReceiveAll: autoReceiveAll)
    selectImported(id)
    if let job = queue.job(id), job.magnet != nil || job.phase == .configure {
      pendingMagnetSetup = id
      if job.magnet != nil && folder != nil { RememberedFolder.rememberLast(job) }
    }
  }

  private func openURLs(_ urls: [URL], forMagnet target: UUID? = nil) {
    if let magnetURL = urls.first(where: { $0.scheme?.lowercased() == "magnet" }) {
      if !mainViewVisible { commands.openMainWindow?() }
      commands.openMagnetSheet(prefill: magnetURL.absoluteString)
    }
    let fileURLs = urls.filter(\.isFileURL)
    guard !fileURLs.isEmpty else { return }
    Task {
      for url in fileURLs {
        do {
          let id = try await queue.importTorrent(url, forMagnet: target)
          guard mainViewVisible else { continue }
          selectImported(id)
          if target != nil {
            searchFocused = false
            pendingMagnetSetup = id
          } else if setup == nil, let j = queue.job(id), j.phase == .configure {
            configure(j)
          }
        } catch {
          queue.notice = error.localizedDescription
        }
      }
    }
  }

  private func configure(_ job: TransferJob) {
    setup = job
  }

  private func selectImported(_ id: UUID) {
    if !filteredJobs.contains(where: { $0.id == id }) {
      position.restore = nil
      commands.filter = .all
      commands.searchText = ""
    }
    commands.selectedJobID = id
  }

  private func requestRemoval(_ ids: Set<UUID>) {
    // Refuse stale commands even before SwiftUI delivers the selection change.
    guard ids.isSubset(of: filteredJobs.map(\.id)), queue.canRemove(ids) else { return }
    #if SUIMYAKU_SELECTION_STRESS
      commands.removalCandidates = ids
    #else
      if ids.count > 1 { batchRemoval = ids }
      else { deletionTarget = queue.job(ids.first) }
    #endif
  }

  private func remove(_ id: UUID, staging: Bool) {
    Task {
      do {
        try await queue.remove(id, staging: staging)
        if commands.selectedJobID == id { commands.selectedJobID = nil }
      } catch {
        queue.notice = error.localizedDescription
      }
    }
  }

  private func clearCompletedJobs() {
    Task { [clearCandidates] in
      do {
        try await queue.clearCompleted(clearCandidates)
        if let id = commands.selectedJobID, queue.job(id) == nil {
          commands.selectedJobID = nil
        }
      } catch {
        queue.notice = error.localizedDescription
      }
    }
  }

  private func refreshClipboardMagnet() {
    guard suggestClipboardMagnet,
      NSPasteboard.general.availableType(from: [
        .init("org.nspasteboard.ConcealedType"), .init("org.nspasteboard.TransientType")
      ]) == nil,
      let raw = commands.clipboardMagnet(), let parsed = try? MagnetInput(raw)
    else {
      clipboardMagnet = nil
      return
    }
    guard parsed.hash != dismissedClipboardHash,
      !queue.jobs.contains(where: { $0.overlaps(parsed) })
    else {
      clipboardMagnet = nil
      return
    }
    clipboardMagnet = ClipboardMagnet(input: parsed, raw: raw)
  }
}

// Key status also changes when Settings opens. Observe the actual transfer
// window so another app gaining focus does not slow down a still visible list.
private struct WindowVisibility: NSViewRepresentable {
  @Binding var visible: Bool

  @Binding var screenWidth: CGFloat

  func makeNSView(context: Context) -> Probe { Probe(visible: $visible, screenWidth: $screenWidth) }
  func updateNSView(_ view: Probe, context: Context) {}

  final class Probe: NSView {
    private let visible: Binding<Bool>

    private let screenWidth: Binding<CGFloat>

    init(visible: Binding<Bool>, screenWidth: Binding<CGFloat>) {
      self.visible = visible
      self.screenWidth = screenWidth
      super.init(frame: .zero)
    }

    required init?(coder: NSCoder) { nil }

    override func viewDidMoveToWindow() {
      super.viewDidMoveToWindow()
      let center = NotificationCenter.default
      center.removeObserver(self)
      if let window {
        center.addObserver(self, selector: #selector(refresh),
          name: NSWindow.didChangeOcclusionStateNotification, object: window)
        center.addObserver(self, selector: #selector(refresh),
          name: NSWindow.didChangeScreenNotification, object: window)
        center.addObserver(self, selector: #selector(refresh),
          name: NSApplication.didChangeScreenParametersNotification, object: nil)
      }
      Task { @MainActor [weak self] in self?.refresh() }
    }

    @objc private func refresh() {
      visible.wrappedValue = window?.occlusionState.contains(.visible) == true
      if let screen = window?.screen { screenWidth.wrappedValue = screen.visibleFrame.width }
    }
  }
}

// A rebuilt List estimates offscreen row heights, so restoring a raw pixel
// offset can land several jobs away. Keep the original job and its inset.
@MainActor private final class SearchPosition {
  weak var table: NSTableView?
  var restore: (neighbors: [UUID], inset: CGFloat)?

  func restoreIndex(in rows: [TransferJob]) -> Int? {
    guard let restore else { return nil }
    // If the original job disappeared, prefer its next neighbor, then the previous one.
    for id in restore.neighbors {
      if let index = rows.firstIndex(where: { $0.id == id }) { return index }
    }
    return nil
  }

  func capture(in rows: [TransferJob]) {
    restore = nil
    guard let table else { return }
    self.table = nil
    let top = table.rows(in: table.visibleRect).location
    guard rows.indices.contains(top), top > 0 else { return }
    let neighbors = [top, top + 1, top - 1].filter { rows.indices.contains($0) }.map { rows[$0].id }
    restore = (neighbors, table.visibleRect.minY - table.rect(ofRow: top).minY)
  }

  func attach(_ table: NSTableView, index: Int?) {
    self.table = table
    guard let restore else { return }
    self.restore = nil
    guard let index, index < table.numberOfRows else { return }
    table.scrollRowToVisible(index)
    table.layoutSubtreeIfNeeded()
    table.scroll(NSPoint(x: 0, y: table.rect(ofRow: index).minY + restore.inset))
  }
}

private struct ListProbe: NSViewRepresentable {
  let position: SearchPosition
  let restoreIndex: Int?

  func makeNSView(context: Context) -> NSView {
    let view = NSView()
    DispatchQueue.main.async { [weak view] in
      guard let table = view?.enclosingScrollView?.documentView as? NSTableView,
        table !== position.table else { return }
      position.attach(table, index: restoreIndex)
    }
    return view
  }

  func updateNSView(_ view: NSView, context: Context) {}
}
