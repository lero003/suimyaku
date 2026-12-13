import CryptoKit
import Foundation

/// BEP 52 binary tree. Keep at most one subtree per level, even for large files.
struct HybridMerkle {
  static let block = 16 * 1024
  static let zero = Data(count: 32)
  static let mismatch = TransferError("hybridのv1とv2の検証結果が一致しません。配布元を確認してください。")
  private var levels: [Data?] = []
  private var leaf = SHA256()
  private var used = 0

  private static func parent(_ left: Data, _ right: Data) -> Data {
    var hash = SHA256()
    hash.update(data: left)
    hash.update(data: right)
    return Data(hash.finalize())
  }

  private mutating func append(_ digest: Data) {
    var value = digest
    for level in levels.indices {
      guard let left = levels[level] else {
        levels[level] = value
        return
      }
      levels[level] = nil
      value = Self.parent(left, value)
    }
    levels.append(value)
  }

  // A short final block hashes only real bytes. Absent leaves are zero hashes.
  mutating func update(_ bytes: Data) {
    var start = bytes.startIndex
    while start < bytes.endIndex {
      let count = min(Self.block - used, bytes.endIndex - start)
      leaf.update(data: bytes[start..<(start + count)])
      start += count
      used += count
      if used == Self.block {
        append(Data(leaf.finalize()))
        leaf = SHA256()
        used = 0
      }
    }
  }

  mutating func verify(_ expected: Data) throws {
    guard matches(expected) else { throw Self.mismatch }
  }

  // A piece within a larger file extends to a full piece subtree. A whole
  // file smaller than a piece extends only to the next power of two.
  mutating func matches(_ expected: Data, minimumLength: Int64 = 0) -> Bool {
    if used > 0 { append(Data(leaf.finalize())) }
    guard !levels.isEmpty else { return false }
    while (Int64(Self.block) << (levels.count - 1)) < minimumLength { levels.append(nil) }
    return root(padding: Self.zero) == expected
  }

  private func root(padding: Data) -> Data? {
    var pad = padding
    var right: Data?
    for (level, left) in levels.enumerated() {
      if let left, let value = right {
        right = Self.parent(left, value)
      } else if let value = left ?? right {
        right = level == levels.count - 1 ? value : Self.parent(value, pad)
      }
      if level + 1 < levels.count { pad = Self.parent(pad, pad) }
    }
    return right
  }

  static func layerRoot(_ layer: Data, piece: Int64, check: BlockingIO.Check) throws -> Data? {
    var tree = Self()
    for i in stride(from: layer.startIndex, to: layer.endIndex, by: 32) {
      if (i - layer.startIndex).isMultiple(of: 32 * 512) { try check() }
      tree.append(layer.subdata(in: i..<(i + 32)))
    }
    var pad = zero
    var size = Int64(block)
    while size < piece {
      pad = parent(pad, pad)
      size *= 2
    }
    return tree.root(padding: pad)
  }
}
