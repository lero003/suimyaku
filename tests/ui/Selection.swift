import AppKit
import SwiftUI

// Exercise the real SwiftUI list with synthetic events confined to an invisible
// window. Report active/key to AppKit without activating over the user's app.
@main struct SelectionTest {
  static func checkSupportInfo() {
    let os = ProcessInfo.processInfo.operatingSystemVersion
    guard AppBuildInfo.versionLabel(version: "1.2.3", build: "45") == "v1.2.3（ビルド45）",
      AppBuildInfo.versionLabel(version: nil, build: nil) == "開発版",
      AppBuildInfo.supportInfo ==
        "Suimyaku \(AppBuildInfo.version)\nmacOS \(os.majorVersion).\(os.minorVersion).\(os.patchVersion)"
    else { exit(85) }
    print("OK: support text contains only app version, build and numeric macOS version")
  }

  @MainActor static func checkAppearanceAndBadge() {
    let suite = "dev.suimyaku.ui-tests.\(UUID())"
    let defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }
    guard AppAppearance.saved(in: defaults) == .system else { exit(63) }
    defaults.set("unknown", forKey: AppAppearance.storageKey)
    guard AppAppearance.saved(in: defaults) == .system else { exit(64) }
    for mode in [AppAppearance.dark, .light, .system] {
      defaults.set(mode.rawValue, forKey: AppAppearance.storageKey)
      AppAppearance.saved(in: defaults).apply()
      let expected: NSAppearance.Name? = switch mode {
      case .dark: .darkAqua
      case .light: .aqua
      case .system: nil
      }
      guard NSApp.appearance?.name == expected else { exit(65) }
    }

    let badge = DockCompletionBadge()
    let first = UUID()
    badge.record(first, .metadataReady)
    badge.record(first, .failed)
    guard NSApp.dockTile.badgeLabel == nil else { exit(66) }
    badge.record(first, .saved)
    badge.record(first, .saved)
    guard NSApp.dockTile.badgeLabel == "1" else { exit(67) }
    badge.record(UUID(), .saved)
    guard NSApp.dockTile.badgeLabel == "2" else { exit(68) }
    badge.viewingTransfers = true
    badge.record(UUID(), .saved)
    guard NSApp.dockTile.badgeLabel == nil else { exit(69) }
    badge.viewingTransfers = false
    badge.record(UUID(), .saved)
    guard NSApp.dockTile.badgeLabel == "1" else { exit(70) }
    badge.viewingTransfers = true
    print("OK: appearance preferences, system fallback, background saves and Dock badge reset")
  }

  @MainActor static func checkRowHeight() {
    for scale: CGFloat in [1, 1.5] {
      let heights = [JobPhase.downloading, .verifying, .cleanup, .complete].map { phase in
        var job = TransferJob(hash: "fixture", title: "Example.iso", bookmark: Data(), total: 1024, phase: phase)
        job.completed = job.total
        job.published = phase == .complete || phase == .cleanup
        let row = TransferRowView(job: job, metrics: TransferMetrics(down: 4096, peers: 18),
          isRunning: phase != .complete, isSelected: true, onPrimaryAction: {}, onConfigure: {}, onReveal: {})
        return NSHostingView(rootView: row.frame(width: 660).environment(\.uiFontScale, scale)).fittingSize.height
      }
      print("Transfer row heights", scale, heights)
      guard Set(heights).count == 1 else { exit(78) }
    }
  }

  @MainActor static func checkWaiting() throws {
    var job = TransferJob(hash: String(repeating: "a", count: 40), title: "Fixture")
    job.phase = .queued
    job.magnet = "magnet:?xt=urn:btih:" + job.hash
    var m = TransferMetrics()
    func badge(_ active: Bool = false) -> String {
      SuimyakuTheme.badgeLabel(for: job, metrics: m, isActive: active)
    }
    guard badge() == "転送枠待ち", badge(true) == "事前確認",
      UIFormat.byteProgress(job) == "メタデータ取得後に確定" else { exit(30) }
    job.magnetRetryAt = Date().addingTimeInterval(600)
    guard badge() == "再検索待ち", job.canPause, !job.canResume,
      TransferFilter.active.matches(job) else { exit(41) }
    job.phase = .metadata
    m.pendingLayers = 2
    guard UIFormat.waitingReason(job, m)?.contains("残り2件") == true else { exit(57) }
    m.pendingLayers = nil
    m.peers = 1
    guard UIFormat.waitingReason(job, m)?.contains("Torrentファイル") == true else { exit(58) }
    m.peers = 0
    job.phase = .paused
    guard job.magnetRetryAt == nil else { exit(42) }
    guard TransferFilter.paused.matches(job), !TransferFilter.attention.matches(job) else { exit(31) }
    job.waitingForVolume = true
    guard !TransferFilter.paused.matches(job), TransferFilter.attention.matches(job) else { exit(32) }
    job.waitingForVolume = nil
    job.magnet = nil
    job.phase = .downloading
    job.completed = 12
    job.total = 30
    let start = SuspendingClock.now
    m.updateWait(previous: nil, received: 0, now: start)
    m.updateWait(previous: m, received: 0, now: start.advanced(by: .seconds(5)))
    guard badge() == "受信中", UIFormat.waitSummary(job, m) == nil else { exit(33) }
    m.updateWait(previous: m, received: 0, now: start.advanced(by: .seconds(6)))
    guard badge() == "ピア待ち", UIFormat.waitSummary(job, m) == "待機 6秒" else { exit(34) }
    func menu() -> MenuTransferStatus.Detail {
      MenuTransferStatus(job: job, metrics: m, isRunning: true).detail
    }
    guard menu() == .waiting("待機 6秒", upload: nil) else { exit(38) }
    m.peers = 1
    m.up = 2048
    m.updateWait(previous: m, received: 0, now: start.advanced(by: .seconds(78)))
    guard menu() == .waiting("待機 1分", upload: 2048) else { exit(39) }
    let now = Date()
    job.lastReceivedAt = now.addingTimeInterval(-192)
    guard badge() == "データ待ち", UIFormat.waitSummary(job, m, now: now) == "最終受信 3分前",
      UIFormat.waitSummary(job, m, now: now.addingTimeInterval(-200)) == "待機 1分" else { exit(35) }
    m.updateWait(previous: m, received: 1, now: start.advanced(by: .seconds(79)))
    guard m.down == 0, m.waitingSeconds == nil, UIFormat.waitingReason(job, m) == nil else { exit(36) }
    m.down = 4096
    guard menu() == .rates(down: 4096, up: 2048) else { exit(40) }
    job.selectableCount = 5
    job.selected = [0, 2]
    job.published = true
    guard UIFormat.selectionSummary(job) == "全5件中2件を保存済み" else { exit(37) }
    print("OK: metadata, slot, pause, drive, peer and data waits, sub-byte rate, partial summary")
  }

  @MainActor static func checkRunSelection(_ root: URL) throws {
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    let jobs = (0..<4).map { index -> TransferJob in
      var job = TransferJob(hash: String(repeating: "\(index)", count: 40), title: "Transfer \(index)")
      if index < 3 {
        job.magnet = "magnet:?xt=urn:btih:" + job.hash
        job.phase = .paused
        if index != 1 { job.scheduleMagnetRetry(after: nil) }
      }
      return job
    }
    try JournalWriter(root: root).commit(Journal(jobs: jobs, settings: QueueSettings(),
      pendingRemovals: nil, active: nil, privateStaging: true, history: nil))
    let queue = TransferQueue(root: root)
    queue.load()
    let commands = AppCommandsState()
    commands.selectedJobIDs = [jobs[0].id, jobs[1].id, jobs[3].id]
    guard commands.canStartSelection(in: queue), commands.canPauseSelection(in: queue) else { exit(89) }
    commands.searchText = "Transfer 0"
    commands.runSelection(.pause, in: queue)
    commands.runSelection(.start, in: queue)
    guard queue.jobs.map(\.phase) == jobs.map(\.phase) else { exit(90) }
    commands.searchText = ""
    commands.runSelection(.toggle, in: queue)
    guard queue.jobs.map(\.phase) == [.paused, .paused, .queued, .configure],
      !commands.canPauseSelection(in: queue) else { exit(91) }
    // Cancel before the main actor yields. No worker or tracker is needed.
    commands.runSelection(.toggle, in: queue)
    guard queue.jobs.map(\.phase) == [.queued, .queued, .queued, .configure],
      queue.jobs[2].magnetRetryAt != nil, !commands.canStartSelection(in: queue) else { exit(92) }
    commands.runSelection(.pause, in: queue)
    guard queue.jobs.map(\.phase) == [.paused, .paused, .queued, .configure] else { exit(93) }
    commands.selectedJobID = jobs[3].id
    commands.runSelection(.start, in: queue)
    guard commands.requestConfigureSelectedCount == 1 else { exit(94) }
    queue.prepareToQuit()
    print("OK: mixed selection pauses first, resumes eligible rows only and rejects stale searches")
  }

  @MainActor static func main() throws {
    _ = LocalApp.shared
    NSApp.setActivationPolicy(.prohibited)
    checkSupportInfo()
    checkAppearanceAndBadge()
    checkRowHeight()
    try checkWaiting()
    try checkReviewFilter()
    try checkReceiveWindow()
    try checkRatePlots()
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: root) }
    try checkRunSelection(root.appendingPathComponent("commands"))
    let rows = (0..<5).map { i -> TransferJob in
      var job = TransferJob(hash: String(repeating: "\(i)", count: 40), title: "Sample \(i)")
      if i == 4 { job.hybridV2Hash = String(repeating: "abcd", count: 16) }
      if i == 2 { job.hash = String(repeating: "ef", count: 32) }
      job.phase = .complete
      job.total = 10240
      job.selected = [0]
      job.completed = job.total
      job.published = true
      job.stagingCleared = true
      job.bookmark = Data()
      return job
    }
    let v2 = rows[4].hybridV2Hash!
    let v2Link = try MagnetInput("magnet:?xt=urn:btmh:1220" + v2)
    guard MagnetSheet.existingJob(for: v2Link, in: rows)?.id == rows[4].id,
      MagnetSheet.existingJob(for: v2Link, in: Array(rows.dropLast())) == nil
    else { exit(86) }
    print("OK: v2-only Magnet finds a registered hybrid without a new destination")
    try JournalWriter(root: root).commit(
      Journal(
        jobs: rows, settings: QueueSettings(), pendingRemovals: nil, active: nil,
        privateStaging: true, history: nil))
    let queue = TransferQueue(root: root)
    queue.load()
    let commands = AppCommandsState()
    let view = NSHostingView(rootView: TransfersView(queue: queue, commands: commands))
    let window = LocalWindow(
      contentRect: NSRect(x: -5000, y: -5000, width: 920, height: 600),
      styleMask: [.titled, .resizable], backing: .buffered, defer: false)
    window.contentView = view
    window.alphaValue = 0
    window.orderBack(nil)
    window.makeKey()
    func tick() {
      let deadline = Date().addingTimeInterval(0.3)
      while Date() < deadline,
        let event = NSApp.nextEvent(
          matching: .any, until: deadline, inMode: .default, dequeue: true)
      { NSApp.sendEvent(event) }
    }
    tick()
    tick()
    func tableIn(_ v: NSView) -> NSTableView? {
      if let t = v as? NSTableView { return t }
      for sub in v.subviews { if let t = tableIn(sub) { return t } }
      return nil
    }
    var table: NSTableView {
      guard let current = tableIn(view) else {
        print("missing native table")
        exit(1)
      }
      return current
    }
    guard table.numberOfRows == 5, table.allowsMultipleSelection else { exit(1) }
    window.makeFirstResponder(table)
    func click(_ row: Int, _ flags: NSEvent.ModifierFlags) {
      let rect = table.rect(ofRow: row)
      let loc = table.convert(NSPoint(x: rect.midX, y: rect.midY), to: nil)
      func event(_ kind: NSEvent.EventType) -> NSEvent {
        NSEvent.mouseEvent(
          with: kind, location: loc, modifierFlags: flags,
          timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
          context: nil, eventNumber: row + 1, clickCount: 1, pressure: 1)!
      }
      NSApp.postEvent(event(.leftMouseDown), atStart: false)
      NSApp.postEvent(event(.leftMouseUp), atStart: false)
      tick()

    }
    func searchField(_ v: NSView) -> NSTextField? {
      if let field = v as? NSTextField, field.placeholderString?.contains("検索") == true { return field }
      for child in v.subviews { if let match = searchField(child) { return match } }
      return nil
    }
    click(0, [])  // prime the synthetic window
    for (index, value) in [(4, v2), (4, rows[4].hash), (2, rows[2].hash)] {
      commands.selectedJobIDs = Set(rows.map(\.id))
      tick()
      guard let field = searchField(view), window.makeFirstResponder(field),
        let editor = field.currentEditor() else { exit(80) }
      editor.selectAll(nil)
      editor.insertText(" " + value.uppercased() + " ")
      tick()
      guard tableIn(view)?.numberOfRows == 1 else { print("InfoHash search failed", index); exit(81) }
      guard commands.selectedJobIDs == [rows[index].id] else {
        print("Unexpected InfoHash result", index, commands.selectedJobIDs.count)
        exit(82)
      }
      guard window.makeFirstResponder(field), let input = field.currentEditor() else { exit(83) }
      input.selectAll(nil)
      input.deleteBackward(nil)
      tick()
      guard table.numberOfRows == rows.count else { exit(84) }
    }
    window.makeFirstResponder(table)
    print("OK: both hybrid InfoHashes and the full v2-only hash select the expected transfer")
    #if SUIMYAKU_SELECTION_STRESS
      // Do not display confirmation dialogs or mutate the queue. Capture
      // candidates at the last guard before a confirmation would be shown.
      func pump(_ interval: TimeInterval) {
        let end = Date().addingTimeInterval(interval)
        while Date() < end, let event = NSApp.nextEvent(
          matching: .any, until: end, inMode: .default, dequeue: true
        ) { NSApp.sendEvent(event) }
      }
      func search(_ text: String) {
        guard let field = searchField(view), window.makeFirstResponder(field),
          let editor = field.currentEditor() else { exit(51) }
        editor.selectAll(nil)
        if text.isEmpty { editor.deleteBackward(nil) } else { editor.insertText(text) }
      }
      // Keep the original field editor through every table rebuild. Never
      // restore focus between keystrokes, including the space in the query.
      guard let field = searchField(view), window.makeFirstResponder(field),
        let editor = field.currentEditor() else { exit(59) }
      editor.selectAll(nil)
      var prefix = ""
      for character in "Sample 3" {
        prefix.append(character)
        editor.insertText(String(character))
        pump(0.08)
        guard window.firstResponder === editor, field.currentEditor() === editor,
          editor.string == prefix else { exit(60) }
      }
      guard table.numberOfRows == 1 else { exit(61) }
      editor.moveLeft(nil)
      editor.moveRight(nil)
      editor.deleteBackward(nil)
      pump(0.1)
      guard editor.string == "Sample ", window.firstResponder === editor, table.numberOfRows == 5
      else { exit(62) }
      search("")
      pump(0.1)
      print("OK: incremental query retains the field editor through spaces, caret moves and deletion")

      var lost = 0, wrong = 0, unsafe = 0
      let selected = Set([rows[1].id, rows[3].id])
      for round in 0..<120 {
        commands.selectedJobIDs = selected
        pump(0.055)
        guard table.numberOfRows == 5, commands.selectedJobIDs == selected else { exit(52) }
        let target = [1, 3, 4][round % 3]
        let expected = selected.intersection([rows[target].id])
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(round % 25)) {
          queue.metrics[rows[0].id] = TransferMetrics(down: Int64(round + 1), peers: 1)
        }
        search("Sample \(target)")
        pump(0.065)
        window.makeFirstResponder(table)
        pump(0.06)
        guard table.numberOfRows == 1 else { exit(53) }
        let filtered = commands.selectedJobIDs
        if filtered != expected {
          print("round", round, "filtered", table.selectedRowIndexes, "expected", expected.count)
          if filtered.isEmpty { lost += 1 } else { wrong += 1 }
        }
        commands.removalCandidates = nil
        commands.requestDeleteSelected()
        pump(0.045)
        let candidates = commands.removalCandidates ?? []
        if candidates != filtered || !candidates.isSubset(of: expected) { unsafe += 1 }
        search("")
        pump(0.085)
        guard table.numberOfRows == 5 else { exit(54) }
        if commands.selectedJobIDs != filtered {
          print("round", round, "cleared", table.selectedRowIndexes)
          if commands.selectedJobIDs.isEmpty { lost += 1 } else { wrong += 1 }
        }
      }
      print("Selection rounds 120, lost \(lost), unexpected \(wrong), incorrect removal targets \(unsafe)")
      guard lost == 0, wrong == 0, unsafe == 0 else { exit(55) }
    #else
    click(0, [])
    click(1, [])
    click(3, .shift)
    let range =
      commands.selectedJobIDs == Set(rows[1...3].map(\.id)) && commands.selectedJobID == nil
    click(2, .command)
    let toggle = commands.selectedJobIDs == [rows[1].id, rows[3].id]
    click(4, [])
    print("Shift", range, "Cmd", toggle, "single", commands.selectedJobID == rows[4].id)
    if !(range && toggle && commands.selectedJobID == rows[4].id) { exit(1) }
    click(1, [])
    click(3, .shift)
    commands.requestDeleteSelected()
    tick()
    tick()
    func buttons(_ view: NSView) -> [NSButton] {
      if let button = view as? NSButton { return [button] }
      return view.subviews.flatMap { buttons($0) }
    }
    guard let sheet = window.attachedSheet, let content = sheet.contentView else {
      print("no confirmation sheet")
      exit(2)
    }
    let list = buttons(content)

    guard let confirm = list.first(where: { $0.title.contains("3件") }) else { exit(3) }
    confirm.performClick(nil)
    tick()
    tick()

    if queue.jobs.map(\.id) != [rows[0].id, rows[4].id] { exit(4) }
    print("OK: Shift range, Command toggle, confirmed deletion of three selected rows")
    click(0, [])
    click(1, .shift)
    guard commands.selectedJobIDs == [rows[0].id, rows[4].id] else { exit(5) }
    guard let field = searchField(view), window.makeFirstResponder(field),
      let editor = field.currentEditor() else { print("missing search field"); exit(6) }
    editor.insertText("Sample 4")
    tick()
    window.makeFirstResponder(table)
    tick()
    guard table.numberOfRows == 1, commands.selectedJobIDs == [rows[4].id] else {
      print("search left", table.numberOfRows, "visible,", commands.selectedJobIDs.count, "selected")
      exit(7)
    }
    commands.requestDeleteSelected()
    tick()
    tick()
    guard let filtered = window.attachedSheet?.contentView,
      let remove = buttons(filtered).first(where: { $0.title == "一覧から削除" }) else { exit(8) }
    remove.performClick(nil)
    tick()
    tick()
    guard queue.jobs.map(\.id) == [rows[0].id] else { exit(9) }
    print("OK: search excludes hidden selections from the delete command")
    let paused = TransferJob(hash: rows[0].hash, title: "Paused", phase: .paused)
    let single = RemovalConfirmation.message(for: [paused], offersStagingDeletion: true)
    let mixed = RemovalConfirmation.message(for: [paused, rows[0]])
    let cleared = RemovalConfirmation.message(for: [rows[0]])
    guard single.contains("再開できません"), single.contains("受信データ"), !single.contains("再シード"),
      mixed.contains("未完了の1件"), mixed.contains("再シード"), mixed.contains("受信データは残ります"),
      !cleared.contains("再開できません"), cleared.contains("再シード"),
      [single, mixed, cleared].allSatisfy({ $0.contains("SHA-256") && $0.contains("ダウンロード履歴は残ります") })
    else { throw TransferError("inconsistent deletion warning") }
    print("OK: removal warnings cover single, mixed and completed jobs without relying on history")
    try checkFileSelection()
    try checkLargeSelection()

    // Loading the sheet is the first metadata lookup for this legacy job.
    let legacyRoot = root.appendingPathComponent("legacy")
    try FileManager.default.createDirectory(at: legacyRoot, withIntermediateDirectories: false)
    let raw = Data(("d4:infod5:filesld6:lengthi2e4:pathl1:aeed6:lengthi2e4:pathl1:beee"
      + "4:name4:Pair12:piece lengthi4e6:pieces20:01234567890123456789ee").utf8)
    let metadata = try TorrentMetadata(raw)
    var legacy = TransferJob(hash: metadata.hash, title: metadata.name, bookmark: Data(), selected: [0], total: 2)
    legacy.phase = .complete
    legacy.completed = 2
    legacy.published = true
    legacy.stagingCleared = true
    try JournalWriter(root: legacyRoot).commit(Journal(jobs: [legacy], settings: QueueSettings(),
      pendingRemovals: nil, active: nil, privateStaging: true, history: nil))
    let restored = TransferQueue(root: legacyRoot)
    try raw.write(to: restored.inputURL(legacy.id))
    restored.load()
    guard let old = restored.job(legacy.id), old.selectableCount == nil, old.canSeed else { exit(41) }
    let seed = SeedSheet(queue: restored, job: old)
    guard seed.block == nil else { exit(42) }
    let seedView = NSHostingView(rootView: seed)
    window.contentView = seedView
    for _ in 0..<10 where restored.job(legacy.id)?.selectableCount == nil { tick() }
    tick()
    guard restored.job(legacy.id)?.selectableCount == 2, restored.job(legacy.id)?.canSeed == false,
      seed.block == .partial, !restored.isRunning(legacy.id)
    else { throw TransferError("legacy partial save lost its seed explanation") }
    var changed = old
    changed.selected = [1]
    guard SeedSheet(queue: restored, job: changed).block == .changed else { exit(43) }
    print("OK: legacy partial seed sheet, disabled start and selection change")

    let scrollRoot = root.appendingPathComponent("scroll")
    try FileManager.default.createDirectory(at: scrollRoot, withIntermediateDirectories: false)
    let many = (0..<100).map { index in
      var row = rows[0]
      row.id = UUID()
      row.hash = String(format: "%040x", index)
      row.title = "Archive \(index) 日本語"
      return row
    }
    try JournalWriter(root: scrollRoot).commit(Journal(jobs: many, settings: QueueSettings(),
      pendingRemovals: nil, active: nil, privateStaging: true, history: nil))
    let scrollQueue = TransferQueue(root: scrollRoot)
    scrollQueue.load()
    let state = AppCommandsState()
    let listView = NSHostingView(rootView: TransfersView(queue: scrollQueue, commands: state))
    window.contentView = listView
    tick()
    guard let source = tableIn(listView), source.numberOfRows == many.count,
      let search = searchField(listView) else { exit(71) }
    source.scrollRowToVisible(23)
    tick()
    let origin = source.rows(in: source.visibleRect).location
    guard origin > 0, window.makeFirstResponder(search), let input = search.currentEditor() else { exit(72) }
    var tables: [NSTableView] = []
    for character in "日本語" {
      input.insertText(String(character))
      tick()
      guard let current = tableIn(listView), current.numberOfRows == many.count,
        window.firstResponder === input else { exit(87) }
      tables.append(current)
    }
    let tableCount = Set(tables.map(ObjectIdentifier.init)).count
    print("100 completed transfers, distinct tables for three matching prefixes:", tableCount)
    guard tableCount == 1 else { exit(88) }
    input.selectAll(nil)
    input.insertText("Nothing matches")
    tick()
    guard tableIn(listView) == nil else { exit(73) }
    input.selectAll(nil)
    input.deleteBackward(nil)
    tick()
    tick()
    guard let result = tableIn(listView), result.numberOfRows == many.count else { exit(74) }
    let after = result.rows(in: result.visibleRect).location
    print("Search scroll top before", origin, "after", after)
    guard after == origin, state.selectedJobIDs.isEmpty else { exit(75) }
    input.insertText("Archive 32")
    tick()
    guard tableIn(listView)?.numberOfRows == 1 else { exit(76) }
    input.selectAll(nil)
    input.deleteBackward(nil)
    tick()
    tick()
    guard let back = tableIn(listView), back.rows(in: back.visibleRect).location == origin,
      state.selectedJobIDs.isEmpty else { exit(77) }
    print("OK: restored original job after empty and single-result searches without selecting it")
    input.insertText("Archive 32")
    tick()
    scrollQueue.move(fromOffsets: IndexSet(integer: 0), toOffset: many.count)
    tick()
    input.selectAll(nil)
    input.deleteBackward(nil)
    tick()
    tick()
    guard let reordered = tableIn(listView),
      reordered.rows(in: reordered.visibleRect).location == origin - 1,
      scrollQueue.jobs[origin - 1].id == many[origin].id, state.selectedJobIDs.isEmpty else { exit(79) }
    input.insertText("Archive 32")
    tick()
    Task { @MainActor in
      do { try await scrollQueue.remove(many[origin].id, staging: false) }
      catch { exit(83) }
    }
    tick()
    input.selectAll(nil)
    input.deleteBackward(nil)
    tick()
    tick()
    guard let reduced = tableIn(listView), reduced.numberOfRows == many.count - 1,
      reduced.rows(in: reduced.visibleRect).location == origin - 1,
      scrollQueue.jobs[origin - 1].id == many[origin + 1].id, state.selectedJobIDs.isEmpty else { exit(80) }
    print("OK: search tracks moved jobs and falls back to the next surviving job after deletion")
    #endif
  }

  @MainActor static func checkRatePlots() throws {
    let now = Date(timeIntervalSinceReferenceDate: 100)
    var warmup = SpeedSeries()
    for offset in [0.0, 0.001, 0.02, 0.1] {
      warmup.append(down: 100, up: 0, now: now.addingTimeInterval(offset))
      guard SpeedGraph(series: warmup).plotSeconds == nil else { exit(81) }
    }
    for second in 1...60 {
      warmup.append(down: 4096, up: 0, now: now.addingTimeInterval(Double(second)))
      for period in [15, 30, 60] {
        let graph = SpeedGraph(series: warmup.visible(seconds: period), seconds: period)
        guard graph.plotSeconds == min(period, max(5, second)) else { exit(82) }
      }
    }
    var series = SpeedSeries()
    series.append(down: 0, up: 0, now: now.addingTimeInterval(-6))
    series.append(down: 2048, up: 4096, now: now.addingTimeInterval(-1))
    series.append(down: 1024, up: 0, now: now)
    for seconds in [15, 30, 60] {
      let plot = SpeedPlot(samples: series.samples, seconds: seconds, latest: now, peak: 4096, upload: true)
      let size = CGSize(width: 150, height: 80)
      let down = plot.trace(\.down, size: size)
      let up = plot.trace(\.up, size: size)
      let expectedX = 150 - 900 / Double(seconds)
      guard down.end == CGPoint(x: 150, y: 60), up.end == CGPoint(x: 150, y: 80),
        down.area.boundingRect.minY == 40, up.line.boundingRect.minY == 0,
        abs(down.line.boundingRect.minX - expectedX) < 0.01,
        plot.makeChartDescriptor().series.map({ $0.dataPoints.count }) == [3, 3]
      else { throw TransferError("incorrect time scale, speed scale or accessible series") }
    }
    let sparkline = ImageRenderer(content: MiniSparkline(samples: series.samples))
    guard let image = sparkline.cgImage, image.width == 48, image.height == 14 else {
      throw TransferError("sparkline no longer fits the transfer row")
    }
    print("OK: vector speed paths, irregular sampling, accessible series and inline graph size")
  }

  @MainActor static func checkReceiveWindow() throws {
    let json = Data(#"{"Slots":4096,"Dirty":80,"Requested":16,"Ready":2,"Choked":1}"#.utf8)
    typealias Window = WorkerPerformance.ReceiveWindow
    let value = try JSONDecoder().decode(Window.self, from: json)
    guard value.used == 96, value.Ready == 2, value.Choked == 1,
      Window(Slots: 0, Dirty: 0, Requested: 0, Ready: 0, Choked: 0).used == nil,
      Window(Slots: .max, Dirty: .max, Requested: 1, Ready: 0, Choked: 0).used == nil,
      Window(Slots: 8, Dirty: 5, Requested: 3, Ready: 0, Choked: -1).used == nil
    else { throw TransferError("invalid receive window") }
    print("OK: receive window counts, capacity and overflow checks")
  }

  @MainActor static func checkReviewFilter() throws {
    let paths = [["Manual.app", "Info.plist"], ["Lecture.mp4.command"], ["Manual.txt"], ["Links.tar.gz"]]
    let files = paths.enumerated().map { i, parts in
      TorrentFile(id: i, components: ["Set"] + parts, offset: 0, length: Int64(i + 1), padding: false)
    }
    let tree = try FileTree(files)
    let model = FileTreeModel(tree: tree, selection: .init(tree: tree, selected: [0, 1, 2]), rows: try tree.rows(expanded: []))
    func show(_ text: String, _ warnings: Bool) throws {
      let filter = FileTree.Filter(text: text, warningsOnly: warnings)
      model.showMatches(try filter.matches(in: files, warnings: tree.launchablePathIDs))
    }
    try show(" MANUAL ", true)
    guard model.filtered?.map(\.id) == [0], model.hiddenSelected == 2 else { exit(51) }
    try show("", true)
    guard !model.canSetAllVisible(true), model.setAllVisible(false), !model.setAllVisible(false),
      !model.canSetAllVisible(false) else { exit(52) }
    guard model.selection.ids == [2], model.selection.bytes == 3, model.selection.selectedWarnings == 0,
      model.hiddenSelected == 1, model.canUndoReplacement else { exit(52) }
    try show("Manual", false)
    model.undoReplacement()
    guard model.selection.ids == [0, 1, 2], model.selection.selectedWarnings == 2,
      model.selection.bytes == 6, model.hiddenSelected == 1 else { exit(53) }
    try show("tar", true)
    guard !model.setAllVisible(true), model.filtered?.isEmpty == true, model.hiddenSelected == 3 else { exit(54) }
    try show(" ", false)
    guard model.setAllVisible(true), !model.setAllVisible(true),
      model.replacementSummary == "すべて選択しました。" else { exit(55) }
    model.undoReplacement()
    guard model.filtered == nil, model.selection.ids == [0, 1, 2], model.hiddenSelected == 0 else { exit(55) }
    let folder = model.rows.first { if case .folder = $0.id { true } else { false } }!
    model.toggleFolder(folder)
    guard model.selection.ids == [1, 2], model.selection.selectedWarnings == 1 else { exit(56) }
    try show("tar", false)
    model.undoReplacement()
    guard model.selection.ids == [0, 1, 2], model.hiddenSelected == 3,
      model.selection.count(in: folder) == 1, model.selection.selectedWarnings == 2 else { exit(57) }
    print("OK: name warning filter with text, hidden selections, undo and empty results")
  }

  @MainActor static func checkLargeSelection() throws {
    let files = (0..<50_000).map { i in
      TorrentFile(id: i, components: ["Set", "Folder", "\(i)." + (i.isMultiple(of: 2) ? "vtt" : "bin")],
        offset: 0, length: Int64(i + 1), padding: false)
    }
    let tree = try FileTree(files)
    let all = Set(files.map(\.id))
    let rows = try tree.rows(expanded: [])
    let model = FileTreeModel(tree: tree, selection: FileTree.Selection(tree: tree, selected: all), rows: rows)
    var usage = rusage()
    getrusage(RUSAGE_SELF, &usage)
    let before = usage.ru_maxrss
    let startClear = ContinuousClock.now
    guard model.setAllVisible(false), model.selection.ids.isEmpty else { exit(58) }
    let clear = startClear.duration(to: .now)
    let startAll = ContinuousClock.now
    guard model.setAllVisible(true) else { exit(59) }
    let select = startAll.duration(to: .now)
    let startUndo = ContinuousClock.now
    model.undoReplacement()
    let undoAll = startUndo.duration(to: .now)
    guard model.selection.ids.isEmpty, model.setAllVisible(true), model.selection.ids == all else { exit(60) }
    getrusage(RUSAGE_SELF, &usage)
    print("OK: MainActor 50k clear \(clear), select \(select), undo \(undoAll), peak RSS bytes \(before) -> \(usage.ru_maxrss)")
    let matches = files.filter { $0.path.localizedCaseInsensitiveContains(".VTT") }
    model.showMatches(matches)
    model.setVisible(matches[...], false)
    guard model.selection.ids.count == 25_000, model.hiddenSelected == 25_000 else { exit(19) }
    model.setVisible(matches[...], true)
    let start = ContinuousClock.now
    model.selectOnlyMatches()
    let elapsed = start.duration(to: .now)
    guard model.selection.ids == Set(matches.map(\.id)), model.selection.count(in: rows[0]) == 25_000,
      model.selection.bytes == 625_000_000, model.hiddenSelected == 0 else { exit(20) }
    let undo = ContinuousClock.now
    model.undoReplacement()
    let restored = undo.duration(to: .now)
    guard model.selection.ids == all, model.selection.bytes == 1_250_025_000, model.hiddenSelected == 25_000,
      model.selection.count(in: rows[0]) == 50_000 else { exit(21) }
    print("OK: 50k file selection, 25k matches, replace \(elapsed), undo \(restored)")
  }

  @MainActor static func checkFileSelection() throws {
    let files = [4_100_000_000, 980_000_000, 16_384, 8192, 1290].enumerated().map { i, size in
      TorrentFile(id: i, components: ["Coast", "Files", "\(i)" + ([2, 3].contains(i) ? ".vtt" : ".bin")],
        offset: 0, length: Int64(size), padding: false)
    }
    let tree = try FileTree(files)
    let all = Set(files.map(\.id))
    let rows = try tree.rows(expanded: [])
    let model = FileTreeModel(tree: tree, selection: FileTree.Selection(tree: tree, selected: all), rows: rows)
    let matches = files.filter { $0.path.hasSuffix(".vtt") }
    model.showMatches(matches)
    guard model.hiddenSelected == 3, model.selection.ids == all else { exit(10) }
    model.setVisible(matches[...], false)
    guard model.hiddenSelected == 3, model.selection.ids == [0, 1, 4] else { exit(11) }
    model.setVisible(matches[...], true)
    model.selectOnlyMatches()
    guard model.selection.ids == [2, 3], model.selection.bytes == 24_576,
      model.hiddenSelected == 0, model.selection.count(in: rows[0]) == 2 else { exit(12) }
    model.showMatches(nil)
    guard model.selection.ids == [2, 3], model.canUndoReplacement else { exit(13) }
    model.undoReplacement()
    guard model.selection.ids == all, model.selection.bytes == 5_080_025_866,
      model.selection.count(in: rows[0]) == 5, !model.canUndoReplacement else { exit(14) }
    model.showMatches([])
    model.selectOnlyMatches()
    guard model.selection.ids == all, model.hiddenSelected == 5 else { exit(15) }
    model.showMatches(matches)
    model.selectOnlyMatches()
    model.showMatches([files[2]])
    guard model.hiddenSelected == 1 else { exit(16) }
    model.undoReplacement()
    guard model.hiddenSelected == 4, model.selection.ids == all else { exit(17) }
    model.selectOnlyMatches()
    model.setVisible(files[2...2], false)
    guard !model.canUndoReplacement, model.selection.ids.isEmpty else { exit(18) }
    print("OK: visible-only edits, replace, clear, undo, changed search, empty results, bytes and folder counts")
  }
}
class LocalWindow: NSWindow {
  override var isKeyWindow: Bool { true }
  override var isMainWindow: Bool { true }
}
class LocalApp: NSApplication {
  override var isActive: Bool { true }
}
