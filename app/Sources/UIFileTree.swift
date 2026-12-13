import SwiftUI

@Observable @MainActor
final class FileTreeModel {
  let tree: FileTree
  private(set) var selection: FileTree.Selection
  private(set) var filtered: [TorrentFile]?
  private(set) var hiddenSelected = 0
  private var beforeReplacement: (selection: FileTree.Selection, hidden: Int?, summary: String)?
  var replacementSummary: String? { beforeReplacement?.summary }
  var canUndoReplacement: Bool { beforeReplacement != nil }
  var rows: [FileTree.Row]
  private var displayed: Set<String> = []
  var expanded: Set<String> = []

  init(tree: FileTree, selection: FileTree.Selection, rows: [FileTree.Row]) {
    self.tree = tree
    self.selection = selection
    self.rows = rows
  }

  func showMatches(_ matches: [TorrentFile]?) {
    beforeReplacement?.hidden = nil
    filtered = matches
    recountHidden()
  }

  private func recountHidden() {
    guard let filtered else { hiddenSelected = 0; return }
    let selected = selection.ids
    hiddenSelected = selected.count - filtered.count { selected.contains($0.id) }
  }

  // A checkbox or bulk action changes only visible files, so the hidden count stays valid.
  func setVisible(_ files: ArraySlice<TorrentFile>, _ on: Bool) {
    beforeReplacement = nil
    selection.set(files, on)
  }

  func canSetAllVisible(_ on: Bool) -> Bool {
    let selected = selection.ids.count - hiddenSelected
    return on ? selected < (filtered ?? tree.files).count : selected > 0
  }

  func setAllVisible(_ on: Bool) -> Bool {
    guard canSetAllVisible(on) else { return false }
    let summary = filtered == nil
      ? (on ? "すべて選択しました。" : "すべて解除しました。")
      : (on ? "表示分を選択しました。" : "表示分を解除しました。")
    beforeReplacement = (selection, hiddenSelected, summary)
    if let filtered { selection.set(filtered[...], on) }
    else { selection = FileTree.Selection(tree: tree, matching: on ? tree.files : []) }
    return true
  }

  func toggleFolder(_ row: FileTree.Row) {
    guard filtered == nil, case .folder = row.id else { return }
    let on = selection.count(in: row) != row.files.count
    beforeReplacement = (selection, 0, on ? "フォルダ内を選択しました。" : "フォルダ内を解除しました。")
    selection.set(row.files, on)
  }

  func selectOnlyMatches() {
    guard let filtered, !filtered.isEmpty, hiddenSelected > 0 else { return }
    beforeReplacement = (selection, hiddenSelected, "表示分だけを選択しました。")
    selection = FileTree.Selection(tree: tree, matching: filtered)
    hiddenSelected = 0
  }

  func undoReplacement() {
    guard let beforeReplacement else { return }
    selection = beforeReplacement.selection
    self.beforeReplacement = nil
    if let hidden = beforeReplacement.hidden { hiddenSelected = hidden }
    else { recountHidden() }
  }

  func updateRows() async {
    guard displayed != expanded else { return }
    let folders = expanded
    do {
      let visible = try await BlockingIO.run { [tree] check in
        try tree.rows(expanded: folders, check: check)
      }
      try Task.checkCancellation()
      displayed = folders
      rows = visible
    } catch is CancellationError {
      return
    } catch {
      assertionFailure("Unexpected file listing error")
    }
  }
}

struct FileNameWarning: View {
  var body: some View {
    Image(systemName: "exclamationmark.triangle.fill")
      .foregroundStyle(.orange)
      .accessibilityLabel("アプリ、インストーラ、スクリプトの拡張子を含みます")
      .help("開く前に配布元を確認してください。")
  }
}

struct FileTreeList: View {
  let model: FileTreeModel
  let change: (ArraySlice<TorrentFile>, Bool) -> Void
  let toggleFolder: (FileTree.Row) -> Void

  var body: some View {
    List(model.rows) { row in
      HStack(spacing: 6) {
        switch row.id {
        case .folder(let path):
          let open = model.expanded.contains(path)
          Button {
            if open { model.expanded.remove(path) } else { model.expanded.insert(path) }
          } label: {
            Image(systemName: open ? "chevron.down" : "chevron.right")
              .uiFont(.caption, weight: .bold).frame(minWidth: 16, minHeight: 18)
          }
          .buttonStyle(.borderless)
          .accessibilityLabel("\(row.name)を\(open ? "閉じる" : "開く")")
          let count = model.selection.count(in: row)
          let all = count == row.files.count
          Button { toggleFolder(row) } label: {
            HStack(spacing: 6) {
              Image(systemName: all ? "checkmark.square.fill" : count == 0 ? "square" : "minus.square.fill")
                .foregroundStyle(count > 0 ? SuimyakuTheme.stream : .secondary)
              Image(systemName: open ? "folder.fill" : "folder").foregroundStyle(SuimyakuTheme.stream)
              Text(row.name).lineLimit(1).truncationMode(.middle)
              Text("\(count)/\(row.files.count)")
                .uiFont(.caption, monospacedDigit: true).foregroundStyle(.secondary).fixedSize()
            }
            .uiFont(.callout)
          }
          .buttonStyle(.plain)
          .help(Text(verbatim: path))
          .accessibilityLabel("\(row.name)を一括\(all ? "解除" : "選択")")
          .accessibilityValue("\(row.files.count)件中\(count)件選択")
        case .file(let id):
          Toggle(isOn: Binding(get: { model.selection.ids.contains(id) }, set: { change(row.files, $0) })) {
            Label(row.name, systemImage: UIFormat.fileSymbol(for: row.name))
              .uiFont(.callout).lineLimit(1).truncationMode(.middle)
          }
          .toggleStyle(.checkbox)
          .help(Text(verbatim: row.files.first?.path ?? row.name))
          .padding(.leading, 22)
        }
        if row.hasLaunchableName { FileNameWarning() }
        Spacer(minLength: 4)
        Text(UIFormat.bytes(row.bytes)).uiFont(.caption, monospacedDigit: true).foregroundStyle(.secondary)
      }
      .padding(.leading, CGFloat(min(row.depth, 10)) * 14)
    }
  }
}
