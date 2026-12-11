import Foundation

enum MetadataChecks {
  private static func check(_ condition: Bool, _ message: String) throws {
    if !condition { throw TransferError(message) }
  }

  private static func field(_ value: String) -> String {
    "\(value.utf8.count):\(value)"
  }

  // One piece covers even the 50,000-file fixture. File contents are never materialized.
  private static func torrent(_ paths: [[String]], attributes: String = "") -> Data {
    var data = Data("d4:infod5:filesl".utf8)
    for path in paths {
      data.append(contentsOf: "d\(attributes)6:lengthi1e4:pathl\(path.map(field).joined())ee".utf8)
    }
    data.append(contentsOf: "e4:name4:root12:piece lengthi65536e6:pieces20:01234567890123456789ee".utf8)
    return data
  }

  private static func mustReject(_ data: Data, _ message: String) throws {
    try check((try? TorrentMetadata(data)) == nil, message)
  }

  static func run() throws {
    try pathsAndLimits()
    try magnetLimits()
    try mutations()
    print("OK metadata boundaries, Unicode paths and deterministic mutations")
  }

  private static func pathsAndLimits() throws {
    let valid = torrent([["folder", "a"], ["folder", "b"]])
    try check(try TorrentMetadata(valid).files.count == 2, "shared folder rejected")
    for paths in [
      [["é"], ["e\u{301}"]], [["É", "a"], ["e\u{301}", "b"]],
      [["folder"], ["folder", "file"]], [["folder", "file"], ["folder"]],
      [["a/\u{301}b"]], [["a\\\u{301}b"]], [["a:\u{301}b"]],
      [[String(repeating: "é", count: 128)]], [Array(repeating: "a", count: 64)],
    ] {
      try mustReject(torrent(paths), "accepted invalid or colliding components")
    }
    _ = try TorrentMetadata(torrent([[String(repeating: "あ", count: 85)]]))
    _ = try TorrentMetadata(torrent([Array(repeating: "a", count: 63)]))
    for attributes in ["4:attr1:l", "4:attr1:x", "4:attr3:l\u{301}", "12:symlink pathle"] {
      try mustReject(torrent([["a"]], attributes: attributes), "accepted unsafe attributes")
    }

    // Put nested data next to a valid info dictionary, so the negative case
    // cannot accidentally pass just because the input lacks torrent fields.
    func extra(_ value: String) -> Data {
      Data("d1:x\(value)".utf8) + valid.dropFirst()
    }
    _ = try TorrentMetadata(extra(String(repeating: "l", count: 64) + String(repeating: "e", count: 64)))
    try mustReject(extra(String(repeating: "l", count: 65) + String(repeating: "e", count: 65)), "depth 65")
    for bad in ["i-0e", "i01e", "i9223372036854775808e", "9223372036854775808:", "d1:xi1e1:xi2ee"] {
      try mustReject(extra(bad), "noncanonical or overflowing bencode")
    }
    let members = (0..<50_000).map { [String($0)] }
    try check(try TorrentMetadata(torrent(members)).files.count == 50_000, "file count limit")
    try mustReject(torrent(members + [["last"]]), "file count overflow")

    // Keep both sides of the byte limit structurally valid.
    for size in (TorrentMetadata.maxBytes - 1)...(TorrentMetadata.maxBytes + 1) {
      let n = size - valid.count - "1:x00000000:".utf8.count
      var data = Data("d1:x\(n):".utf8)
      data.append(Data(repeating: 0, count: n))
      data.append(valid.dropFirst())
      try check(data.count == size, "incorrect size fixture")
      if size > TorrentMetadata.maxBytes {
        try mustReject(data, "torrent byte limit overflow")
      } else {
        _ = try TorrentMetadata(data)
      }
    }
  }

  private static let prefix = "magnet:?xt=urn:btih:"

  private static func magnetLimits() throws {
    let hexHash = String(repeating: "f", count: 40)
    let base32 = String(repeating: "7", count: 32)
    try check(try MagnetInput(prefix + base32).hash == hexHash, "base32 hash conversion")
    let tracker = prefix + hexHash + "&tr="
    _ = try MagnetInput(tracker + String(repeating: "a", count: 8192))
    _ = try MagnetInput(prefix + hexHash + String(repeating: "&tr=x", count: 256))
    let base = prefix + hexHash + "&x="
    let atLimit = base + String(repeating: "a", count: 16 * 1024 - base.utf8.count)
    _ = try MagnetInput(atLimit)
    _ = try MagnetInput(prefix + hexHash + "&dn=" + String(repeating: "あ", count: 85))
    for invalid in [
      tracker + String(repeating: "a", count: 8193),
      prefix + hexHash + String(repeating: "&tr=x", count: 257),
      atLimit + "a", prefix + hexHash + "&xt=urn:btih:" + hexHash,
      prefix + base32.dropLast() + "0", prefix + hexHash.dropLast() + "g",
      prefix + hexHash + "&dn=" + String(repeating: "é", count: 128),
    ] {
      try check((try? MagnetInput(invalid)) == nil, "accepted invalid magnet")
    }
  }

  // Small enough for every make check. Mutate every byte of known-good
  // inputs, including binary data and percent-encoded query parameters.
  private static func mutate(_ seed: Data, check: (Data) throws -> Void) rethrows {
    for index in seed.indices {
      try check(seed.prefix(index))
      for mask: UInt8 in [1, 0x80, 0xff] {
        var data = seed
        data[index] ^= mask
        try check(data)
      }
    }
  }

  private static func mutations() throws {
    try mutate(torrent([["dir", "É"], ["dir", "x"]])) { data in
      guard let parsed = try? TorrentMetadata(data) else { return }
      var offset: Int64 = 0
      for file in parsed.files {
        try check(file.length >= 0 && file.offset == offset, "inconsistent layout")
        try check(file.components.allSatisfy {
          $0 != ".." && !$0.isEmpty && $0.utf8.count <= 255 && !$0.utf8.contains(0x2f)
        }, "unsafe decoded component")
        offset += file.length
      }
      try check(offset == parsed.size && offset > 0, "inconsistent size")
    }
    for hash in [String(repeating: "A", count: 32), String(repeating: "e", count: 40)] {
      try mutate(Data((prefix + hash + "&dn=%E6%B0%B4&tr=https%3A%2F%2Ftracker.invalid").utf8)) { data in
        guard let parsed = try? MagnetInput(String(decoding: data, as: UTF8.self)) else { return }
        try check(parsed.hash.utf8.count == 40 && parsed.hash.allSatisfy(\.isHexDigit), "decoded magnet hash")
        try check(!parsed.name.isEmpty && parsed.name.utf8.count <= 255, "decoded magnet name")
      }
    }
  }
}
