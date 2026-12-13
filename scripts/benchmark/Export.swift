// Standalone filesystem comparison. Synthetic data only, no worker or network.
import CryptoKit
import Darwin
import Foundation

@main struct ExportTrial {
  static func main() throws {
    let fm = FileManager.default
    let format = CommandLine.arguments.count == 3 ? CommandLine.arguments[2] : "v1"
    guard (2...3).contains(CommandLine.arguments.count), ["v1", "hybrid", "v2"].contains(format)
    else { throw ProbeError.request }
    let volume = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
    let count = 192
    let length = Int64(count << 20)
    try VerifiedExport.requireSpace(VerifiedExport.available(volume), bytes: 2 * length)
    let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let output = volume.appendingPathComponent(UUID().uuidString)
    try fm.createDirectory(at: root, withIntermediateDirectories: false)
    defer { try? fm.removeItem(at: root) }
    try fm.createDirectory(at: output, withIntermediateDirectories: false)
    defer { try? fm.removeItem(at: output) }
    let payload = root.appendingPathComponent("payload")
    try fm.createDirectory(at: payload, withIntermediateDirectories: false)
    let block = Data((0..<(1 << 20)).map { UInt8(truncatingIfNeeded: $0) })
    let digest = Insecure.SHA1.hash(data: block)
    // Independent fixture: each piece consists of 64 identical blocks.
    func hash(_ bytes: Data) -> Data { Data(SHA256.hash(data: bytes)) }
    var piece = hash(block.prefix(16384))
    var pad = Data(count: 32)
    for _ in 0..<6 {
      piece = hash(piece + piece)
      pad = hash(pad + pad)
    }
    var tree = Array(repeating: piece, count: count) + Array(repeating: pad, count: 256 - count)
    while tree.count > 1 {
      tree = stride(from: 0, to: tree.count, by: 2).map { hash(tree[$0] + tree[$0 + 1]) }
    }
    func text(_ value: String) -> Data { Data(value.utf8) }
    var raw = text("d4:infod")
    if format != "v1" {
      raw += text("9:file treed4:testd0:d6:lengthi\(length)e11:pieces root32:") + tree[0] + text("eee")
    }
    if format != "v2" { raw += text("6:lengthi\(length)e") }
    if format != "v1" { raw += text("12:meta versioni2e") }
    raw += text("4:name4:test12:piece lengthi1048576e")
    if format != "v2" {
      raw += text("6:pieces\(count * 20):")
      for _ in 0..<count { raw.append(contentsOf: digest) }
    }
    raw += text("e")
    if format != "v1" {
      raw += text("12:piece layersd32:") + tree[0] + text("\(count * 32):")
      for _ in 0..<count { raw += piece }
      raw += text("e")
    }
    raw += text("e")
    let meta = try TorrentMetadata(raw)
    let original = payload.appendingPathComponent(meta.files[0].storageName)
    let fd = open(original.path, O_CREAT | O_EXCL | O_RDWR, 0o600)
    guard fd >= 0 else { throw OperationFailure("trial.create") }
    let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    for _ in 0..<count { try file.write(contentsOf: block) }
    try DurableFile.flush(fd)
    try file.close()
    let cpu = clock()
    let start = ContinuousClock.now
    try VerifiedExport.run(metadata: meta, selected: [0], staging: root, privateRoot: root,
      destination: output) { _ in }
    let elapsed = start.duration(to: .now)
    let seconds = Double(clock() - cpu) / Double(CLOCKS_PER_SEC)
    var usage = rusage()
    guard getrusage(RUSAGE_SELF, &usage) == 0 else { throw ProbeError.content }
    let saved = try FileHandle(forReadingFrom: output.appendingPathComponent("test"))
    defer { try? saved.close() }
    guard Quarantine.flags(fd: saved.fileDescriptor).map(Quarantine.protected) == true
    else { throw ProbeError.content }
    for _ in 0..<count {
      guard try saved.read(upToCount: block.count) == block else { throw ProbeError.content }
    }
    print("Verified export", format, "MiB", count, "elapsed", elapsed, "CPU", seconds, "peakRSS", usage.ru_maxrss)
  }
}
