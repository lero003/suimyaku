import AppKit
import SwiftUI

// Exercise the real SwiftUI list with synthetic events confined to an invisible
// window. Report active/key to AppKit without activating over the user's app.
@main struct SelectionTest {
  @MainActor static func main() throws {
    _ = LocalApp.shared
    NSApp.setActivationPolicy(.prohibited)
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: root) }
    let rows = (0..<5).map { i -> TransferJob in
      var job = TransferJob(hash: String(repeating: "\(i)", count: 40), title: "Sample \(i)")
      job.phase = .complete
      job.total = 10240
      job.selected = [0]
      job.completed = job.total
      job.published = true
      job.stagingCleared = true
      job.bookmark = Data()
      return job
    }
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
    guard let table = tableIn(view) else {
      print("missing native table")
      exit(1)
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
    click(0, [])  // prime the synthetic window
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
    func searchField(_ v: NSView) -> NSTextField? {
      if let field = v as? NSTextField, field.placeholderString?.contains("検索") == true { return field }
      for child in v.subviews { if let match = searchField(child) { return match } }
      return nil
    }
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
  }
}
class LocalWindow: NSWindow {
  override var isKeyWindow: Bool { true }
  override var isMainWindow: Bool { true }
}
class LocalApp: NSApplication {
  override var isActive: Bool { true }
}
