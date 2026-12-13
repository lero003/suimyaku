import CryptoKit
import Darwin
import Foundation

struct TransferError: LocalizedError {
  let message: String
  init(_ message: String) { self.message = message }
  var errorDescription: String? { message }
}

private let hexAlphabet = Array("0123456789abcdef".utf8)

func hex<D: Sequence>(_ bytes: D) -> String where D.Element == UInt8 {
  var result = [UInt8]()
  result.reserveCapacity(bytes.underestimatedCount * 2)
  for byte in bytes {
    result.append(hexAlphabet[Int(byte >> 4)])
    result.append(hexAlphabet[Int(byte & 15)])
  }
  return String(decoding: result, as: UTF8.self)
}

struct TorrentFile: Identifiable, Sendable {
  let id: Int
  let components: [String]
  let offset: Int64
  let length: Int64
  let padding: Bool
  var piecesRoot: Data?
  var path: String { components.joined(separator: "/") }
  var storageName: String { hex(SHA256.hash(data: Data(path.utf8))) }
}

// String payloads remain ranges into the bounded input, including the original
// info dictionary. Re-encoding that dictionary would change some infohashes.
private struct BValue {
  let range: Range<Int>
  var bytes: Range<Int>?
  var integer: Int64?
  var list: [BValue]?
  var fields: [Data: BValue]?
  subscript(_ key: String) -> BValue? { fields?[Data(key.utf8)] }
}

private struct BDecoder {
  let data: Data
  var offset = 0
  var nodes = 0
  var sortedNestedKeys = true
  let invalid = TransferError("Torrentの構造またはサイズが不正です。")

  mutating func value(depth: Int = 0, check: BlockingIO.Check) throws -> BValue {
    if nodes.isMultiple(of: 512) { try check() }
    nodes += 1
    guard nodes <= 1_000_000, depth <= 64, offset < data.count else { throw invalid }
    let start = offset
    let tag = data[offset]
    if tag >= 48 && tag <= 57 {
      let n = try number(ending: 58)
      guard n >= 0, n <= data.count - offset else { throw invalid }
      let bytes = offset..<(offset + Int(n))
      offset = bytes.upperBound
      return BValue(range: start..<offset, bytes: bytes)
    }
    offset += 1
    if tag == 105 {
      let n = try number(ending: 101)
      return BValue(range: start..<offset, integer: n)
    }
    guard tag == 100 || tag == 108 else { throw invalid }
    var list: [BValue] = []
    var fields: [Data: BValue] = [:]
    var previous: Data?
    while offset < data.count, data[offset] != 101 {
      let item = try value(depth: depth + 1, check: check)
      if tag == 108 {
        list.append(item)
        continue
      }
      guard let bytes = item.bytes, bytes.count <= 4096 else { throw invalid }
      let key = data.subdata(in: bytes)
      // Trackers can append outer fields. Keep info, piece layers and
      // nested dictionaries canonical, and reject duplicate keys everywhere.
      if depth > 0, let previous, !previous.lexicographicallyPrecedes(key) { sortedNestedKeys = false }
      previous = key
      guard fields[key] == nil else { throw invalid }
      fields[key] = try value(depth: depth + 1, check: check)
    }
    guard offset < data.count else { throw invalid }
    offset += 1
    return BValue(
      range: start..<offset, list: tag == 108 ? list : nil, fields: tag == 100 ? fields : nil)
  }

  mutating func number(ending: UInt8) throws -> Int64 {
    let start = offset
    while offset < data.count && data[offset] != ending {
      guard offset - start < 20 else { throw invalid }
      offset += 1
    }
    guard offset < data.count,
      let value = Int64(String(decoding: data[start..<offset], as: UTF8.self)),
      data[start..<offset].elementsEqual(String(value).utf8)
    else { throw invalid }
    offset += 1
    return value
  }
}

struct TorrentMetadata: Sendable {
  static let maxBytes = 32 * 1024 * 1024
  // Filesystem separators remain separators even when a combining mark
  // joins one to the same Swift Character.
  static func isValidComponent(_ s: String) -> Bool {
    !s.isEmpty && s != "." && s != ".." && s.utf8.count <= 255 &&
      !s.unicodeScalars.contains {
        $0 == "/" || $0 == "\\" || $0 == ":" ||
          CharacterSet.controlCharacters.contains($0) || $0.properties.isBidiControl
      }
  }

  let name: String
  let hash: String
  let pieceLength: Int64
  let hashes: Data
  let files: [TorrentFile]
  let selectableFiles: [TorrentFile]
  let selectableBytes: Int64
  let size: Int64
  let isPrivate: Bool
  let v2Hash: String?
  let hasV2PieceHashes: Bool
  private let pieceLayerRange: Range<Int>
  let multi: Bool
  let trackers: [[String]]
  let rawInfo: Data

  // Validate the two layouts before either swarm may contribute data. Match raw
  // bytes, including spelling and normalization, with no synthetic padding in v2.
  private static func validateHybrid(
    info: BValue, layers: BValue?, data: Data, piece: Int64, multi: Bool,
    files: inout [TorrentFile], allowMissingLayers: Bool, check: BlockingIO.Check
  ) throws -> Bool {
    let invalid = TransferError("hybridのファイル構成またはv2のハッシュ情報が不正です。")
    guard piece >= HybridMerkle.block, piece.nonzeroBitCount == 1,
      let tree = info["file tree"], layers == nil || layers?.fields != nil
    else { throw invalid }
    let layerMap = layers?.fields ?? [:]
    var required = [Data: Int64]()
    var real = [Int]()
    for f in files {
      let remainder = f.offset % piece
      if f.padding {
        guard multi, remainder != 0, f.length == piece - remainder else { throw invalid }
      } else {
        guard f.length == 0 || remainder == 0 else { throw invalid }
        real.append(f.id)
      }
    }
    var next = 0
    var path = [Data]()
    func walk(_ node: BValue) throws {
      guard let fields = node.fields, !fields.isEmpty else { throw invalid }
      if let leaf = fields[Data()] {
        guard fields.count == 1, !path.isEmpty, next < real.count else { throw invalid }
        let index = real[next]
        let file = files[index]
        let parts = file.components.dropFirst(multi ? 1 : 0)
        guard parts.count == path.count,
          zip(parts, path).allSatisfy({ $0.0.utf8.elementsEqual($0.1) }),
          leaf["length"]?.integer == file.length, leaf["symlink path"] == nil
        else { throw invalid }
        if let attr = leaf["attr"] {
          guard let bytes = attr.bytes,
            data[bytes].allSatisfy({ $0 < 128 && !"lxp".utf8.contains($0) })
          else { throw invalid }
        }
        next += 1
        if next.isMultiple(of: 128) { try check() }
        if file.length == 0 {
          guard leaf["pieces root"] == nil else { throw invalid }
          return
        }
        guard let bytes = leaf["pieces root"]?.bytes, bytes.count == 32 else { throw invalid }
        let root = data.subdata(in: bytes)
        files[index].piecesRoot = root
        if file.length > piece {
          let count = (file.length - 1) / piece + 1
          if let old = required[root], old != count { throw invalid }
          required[root] = count
        }
        return
      }
      for key in fields.keys.sorted(by: { $0.lexicographicallyPrecedes($1) }) {
        path.append(key)
        try walk(fields[key]!)
        path.removeLast()
      }
    }
    try walk(tree)
    guard next == real.count else { throw invalid }
    // BEP 9 transfers only info. Old jobs can also lack the layer dictionary.
    if layerMap.isEmpty && !required.isEmpty {
      guard allowMissingLayers else {
        throw TransferError("v2のピース層がありません。完全なhybridのTorrentファイルを指定してください。")
      }
      return false
    }
    guard required.count == layerMap.count else { throw invalid }
    for (root, count) in required {
      guard let bytes = layerMap[root]?.bytes, bytes.count == count * 32,
        try HybridMerkle.layerRoot(data[bytes], piece: piece, check: check) == root
      else { throw invalid }
    }
    return true
  }

  init(_ input: Data, allowMissingLayers: Bool = false, check: BlockingIO.Check = {}) throws {
    guard input.count <= Self.maxBytes else {throw TransferError("メタデータが32 MiBを超えています。")}
    let data = input.startIndex == 0 ? input : Data(input)
    let invalid = TransferError("対応するv1またはhybridのTorrentではありません。")
    var decoder = BDecoder(data: data)
    let root = try decoder.value(check: check)
    guard decoder.offset == data.count, let info = root["info"],
      let piece = info["piece length"]?.integer, piece > 0, piece <= 64 * 1024 * 1024,
      let pieces = info["pieces"]?.bytes
    else { throw invalid }
    func string(_ node: BValue?) -> String? {
      node?.bytes.flatMap { String(data: data[$0], encoding: .utf8) }
    }
    func component(_ node: BValue?) throws -> String {
      guard let s = string(node), Self.isValidComponent(s) else {
        throw TransferError("保存できない名前が含まれています。")
      }
      return s
    }
    let name = try component(info["name.utf-8"] ?? info["name"])
    let isMulti = info["files"] != nil
    guard !isMulti || info["length"] == nil else { throw invalid }
    guard !isMulti || info["files"]?.list != nil else { throw invalid }
    let entries = isMulti ? info["files"]!.list! : [info]
    guard (1...50_000).contains(entries.count) else { throw invalid }
    // Store each path component once. A table of all full prefixes can grow
    // quadratically for deeply nested torrents.
    struct PathNode {
      let spelling: String
      let leaf: Bool
      var children: [String: Int] = [:]
    }
    var tree = [PathNode(spelling: "", leaf: false)]
    var offset: Int64 = 0
    var files: [TorrentFile] = []
    for (i, entry) in entries.enumerated() {
      if i.isMultiple(of: 128) { try check() }
      guard let n = entry["length"]?.integer, n >= 0, n <= Int64.max - offset else { throw invalid }
      var padding = false
      if let attributes = entry["attr"] {
        // BEP 47 attributes are single ASCII bytes, including in Go.
        guard let attr = string(attributes), attr.unicodeScalars.allSatisfy(\.isASCII),
          !attr.contains("l"), !attr.contains("x") else { throw invalid }
        padding = attr.contains("p")
      }
      guard entry["symlink path"] == nil else { throw invalid }
      var parts = [name]
      if isMulti {
        guard let list = (entry["path.utf-8"] ?? entry["path"])?.list,
          (1..<64).contains(list.count)
        else { throw invalid }
        parts += try list.map(component)
      }
      if !padding {
        var index = 0
        for (position, part) in parts.enumerated() {
          let leaf = position == parts.count - 1
          let key = part.folding(
            options: .caseInsensitive, locale: Locale(identifier: "en_US_POSIX")
          ).precomposedStringWithCanonicalMapping
          if let child = tree[index].children[key] {
            guard !tree[child].leaf, !leaf, tree[child].spelling.utf8.elementsEqual(part.utf8)
            else { throw invalid }
            index = child
          } else {
            let child = tree.count
            tree[index].children[key] = child
            tree.append(PathNode(spelling: part, leaf: leaf))
            index = child
          }
        }
      }
      files.append(
        TorrentFile(
          id: i, components: parts, offset: offset, length: n, padding: padding))
      offset += n
    }
    guard offset > 0, (offset - 1) / piece + 1 == Int64(pieces.count / 20), pieces.count % 20 == 0,
      files.contains(where: { !$0.padding })
    else { throw invalid }
    if info["meta version"] != nil {
      guard info["meta version"]?.integer == 2, decoder.sortedNestedKeys else { throw invalid }
      hasV2PieceHashes = try Self.validateHybrid(
        info: info, layers: root["piece layers"], data: data, piece: piece, multi: isMulti,
        files: &files, allowMissingLayers: allowMissingLayers, check: check)
    } else {
      hasV2PieceHashes = false
    }
    if let layers = root["piece layers"] {
      pieceLayerRange = layers.range
    } else if info["meta version"] != nil && !hasV2PieceHashes {
      // Preserve canonical order for a canonical outer dictionary.
      let key = Data("piece layers".utf8)
      var position = 1
      for (name, field) in root.fields ?? [:] where name.lexicographicallyPrecedes(key) {
        position = max(position, field.range.upperBound)
      }
      pieceLayerRange = position..<position
    } else {
      pieceLayerRange = 0..<0
    }
    let privateValue = info["private"]?.integer ?? 0
    guard info["private"] == nil || info["private"]?.integer == 0 || info["private"]?.integer == 1
    else { throw invalid }
    var tiers = (root["announce-list"]?.list ?? []).compactMap { $0.list?.compactMap(string) }.filter { !$0.isEmpty }
    if tiers.isEmpty, let tracker = string(root["announce"]) { tiers = [[tracker]] }
    guard tiers.count <= 256,
      tiers.allSatisfy({ $0.count <= 256 && $0.allSatisfy { $0.utf8.count <= 8192 } })
    else { throw invalid }
    try check()
    self.name = name
    self.pieceLength = piece
    self.files = files
    selectableFiles = files.filter { !$0.padding }
    selectableBytes = selectableFiles.reduce(0) { $0 + $1.length }
    self.size = offset
    self.hashes = data.subdata(in: pieces)
    self.rawInfo = data.subdata(in: info.range)
    self.hash = hex(Insecure.SHA1.hash(data: rawInfo))
    self.v2Hash = info["meta version"]?.integer == 2 ? hex(SHA256.hash(data: rawInfo)) : nil
    self.multi = isMulti
    self.isPrivate = privateValue == 1
    self.trackers = tiers
  }

  // Import only the authenticated layer. Trackers (including private URLs),
  // extensions, and the original byte representation of info stay untouched.
  func supplement(_ existing: Data, from incoming: Data, check: BlockingIO.Check) throws -> Data? {
    let old = try TorrentMetadata(existing, allowMissingLayers: true, check: check)
    guard old.hash == hash, old.v2Hash == v2Hash, old.rawInfo == rawInfo else {
      throw TransferError("追加済みのTorrentとInfoHashが一致しません。")
    }
    guard hasV2PieceHashes, !old.hasV2PieceHashes, !pieceLayerRange.isEmpty else { return nil }
    let key = old.pieceLayerRange.isEmpty ? Data("12:piece layers".utf8) : Data()
    guard existing.count - old.pieceLayerRange.count + key.count + pieceLayerRange.count <= Self.maxBytes
    else { throw TransferError("ピース層の補完後にメタデータが32 MiBを超えます。") }
    var merged = Data(existing)
    guard incoming.startIndex == 0, pieceLayerRange.upperBound <= incoming.endIndex else {
      throw TransferError("ピース層を読み取れません。")
    }
    merged.replaceSubrange(old.pieceLayerRange, with: key + incoming[pieceLayerRange])
    // The combined outer fields and layer must still fit the decoder's
    // node budget and describe exactly the original torrent on next launch.
    let verified = try TorrentMetadata(merged, check: check)
    guard verified.hasV2PieceHashes, verified.rawInfo == old.rawInfo, verified.trackers == old.trackers
    else { throw TransferError("ピース層の補完結果を確認できません。") }
    return merged
  }
}

func readBoundedFile(_ url: URL, limit: Int) throws -> Data {
  let fd = open(url.path, O_RDONLY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW)
  guard fd >= 0 else { throw TransferError("ファイルを開けません。") }
  let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
  var st = stat()
  guard fstat(fd, &st) == 0, st.st_mode & S_IFMT == S_IFREG, st.st_size <= limit else {
    throw TransferError("ファイルの種類またはサイズが制限を超えています。")
  }
  let data = try handle.read(upToCount: limit + 1) ?? Data()
  guard data.count == st.st_size else { throw TransferError("読み込み中にファイルが変わりました。") }
  return data
}
