import Foundation

/// Group only expanded levels. Each folder holds a slice of the sorted files,
/// so deep paths do not require a second full path tree in memory.
struct FileTree: Sendable {
  struct Filter: Equatable, Sendable {
    var text = ""
    var warningsOnly = false

    func matches(in files: [TorrentFile], warnings: Set<Int>, check: () throws -> Void = {}) throws -> [TorrentFile]? {
      let query = text.trimmingCharacters(in: .whitespacesAndNewlines)
      guard warningsOnly || !query.isEmpty else { return nil }
      var results: [TorrentFile] = []
      for (i, file) in files.enumerated() {
        if i.isMultiple(of: 128) { try check() }
        if warningsOnly && !warnings.contains(file.id) { continue }
        if query.isEmpty || file.path.localizedCaseInsensitiveContains(query) { results.append(file) }
      }
      return results
    }
  }

  struct Row: Identifiable, Sendable {
    enum ID: Hashable { case folder(String), file(Int) }
    let id: ID
    let depth: Int
    let files: ArraySlice<TorrentFile>
    let name: String
    let bytes: Int64
    let hasLaunchableName: Bool
  }

  // A folder is a contiguous range in the sorted files. A Fenwick tree
  // updates one checkbox and counts any folder in O(log n), even for
  // alternating selections across the whole Torrent.
  struct Selection: Sendable {
    private let positions: [Int: Int]
    private let launchablePathIDs: Set<Int>
    private(set) var selectedWarnings = 0
    private var counts: [Int]
    private(set) var ids: Set<Int> = []
    private(set) var bytes: Int64 = 0

    init(tree: FileTree, selected: Set<Int>) {
      positions = tree.positions
      launchablePathIDs = tree.launchablePathIDs
      counts = Array(repeating: 0, count: tree.files.count + 1)
      for file in tree.files where selected.contains(file.id) { set(file, true) }
    }

    // Matches are already a subset of the selectable files. Share the
    // immutable index and build all Fenwick counts in one bottom-up pass.
    init(tree: FileTree, matching files: [TorrentFile]) {
      positions = tree.positions
      launchablePathIDs = tree.launchablePathIDs
      counts = Array(repeating: 0, count: tree.files.count + 1)
      ids.reserveCapacity(files.count)
      for file in files {
        guard let i = positions[file.id], ids.insert(file.id).inserted else { continue }
        counts[i] = 1
        if launchablePathIDs.contains(file.id) { selectedWarnings += 1 }
        bytes += file.length
      }
      for i in 1..<counts.count {
        let parent = i + (i & -i)
        if parent < counts.count { counts[parent] += counts[i] }
      }
    }

    mutating func set(_ file: TorrentFile, _ on: Bool) {
      guard var i = positions[file.id] else { return }
      if on {
        guard ids.insert(file.id).inserted else { return }
      } else {
        guard ids.remove(file.id) != nil else { return }
      }
      bytes += on ? file.length : -file.length
      if launchablePathIDs.contains(file.id) { selectedWarnings += on ? 1 : -1 }
      while i < counts.count {
        counts[i] += on ? 1 : -1
        i += i & -i
      }
    }

    mutating func set(_ files: ArraySlice<TorrentFile>, _ on: Bool) {
      for file in files { set(file, on) }
    }

    func count(in row: Row) -> Int {
      func prefix(_ end: Int) -> Int {
        var i = end, sum = 0
        while i > 0 {
          sum += counts[i]
          i -= i & -i
        }
        return sum
      }
      return prefix(row.files.endIndex) - prefix(row.files.startIndex)
    }
  }

  let files: [TorrentFile]
  private let positions: [Int: Int]
  let launchablePathIDs: Set<Int>

  // Only a name hint. An app or installer can itself be a directory.
  static func isLaunchableName(_ name: String) -> Bool {
    guard let dot = name.lastIndex(of: "."), dot != name.startIndex else { return false }
    switch name[name.index(after: dot)...].lowercased() {
    case "app", "pkg", "mpkg", "command", "scpt", "scptd", "terminal", "workflow", "tool": return true
    default: return false
    }
  }

  static func needsNameReview(_ file: TorrentFile) -> Bool {
    !file.padding && file.components.contains(where: isLaunchableName)
  }

  init(_ files: [TorrentFile], check: () throws -> Void = {}) throws {
    var comparisons = 0
    self.files = try files.filter { !$0.padding }.sorted {
      comparisons += 1
      if comparisons.isMultiple(of: 2048) { try check() }
      return $0.components.lexicographicallyPrecedes($1.components)
    }
    var index: [Int: Int] = [:]
    index.reserveCapacity(self.files.count)
    var flagged: Set<Int> = []
    for (i, file) in self.files.enumerated() {
      if i.isMultiple(of: 128) { try check() }
      index[file.id] = i + 1
      if Self.needsNameReview(file) { flagged.insert(file.id) }
    }
    positions = index
    launchablePathIDs = flagged
  }

  func rows(expanded: Set<String>, check: () throws -> Void = {}) throws -> [Row] {
    var result: [Row] = []
    func visit(_ range: Range<Int>, _ level: Int) throws {
      var i = range.lowerBound
      while i < range.upperBound {
        if i.isMultiple(of: 128) { try check() }
        let file = files[i]
        guard level + 1 < file.components.count else {
          result.append(Row(id: .file(file.id), depth: level - 1, files: files[i...i],
            name: file.components.last ?? file.path, bytes: file.length,
            hasLaunchableName: launchablePathIDs.contains(file.id)))
          i += 1
          continue
        }
        let name = file.components[level]
        let path = file.components.prefix(level + 1).joined(separator: "/")
        var end = i
        var bytes: Int64 = 0
        var flagged = false
        while end < range.upperBound, files[end].components[level] == name {
          if end.isMultiple(of: 128) { try check() }
          bytes += files[end].length
          flagged = flagged || launchablePathIDs.contains(files[end].id)
          end += 1
        }
        result.append(Row(id: .folder(path), depth: level - 1, files: files[i..<end],
          name: name, bytes: bytes, hasLaunchableName: flagged))
        if expanded.contains(path) { try visit(i..<end, level + 1) }
        i = end
      }
    }
    try visit(files.indices, 1) // The common Torrent name is already in the header.
    return result
  }
}
