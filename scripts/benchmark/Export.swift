// Standalone filesystem comparison. Synthetic data only, no worker or network.
import CryptoKit
import Darwin
import Foundation

@main struct ExportTrial {
  static func main() throws {
    let fm = FileManager.default
    guard CommandLine.arguments.count == 2 else { throw ProbeError.request }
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
    var raw = Data("d4:infod6:lengthi\(length)e4:name4:test12:piece lengthi1048576e6:pieces\(count * 20):".utf8)
    let block = Data((0..<(1 << 20)).map { UInt8(truncatingIfNeeded: $0) })
    let digest = Insecure.SHA1.hash(data: block)
    for _ in 0..<count { raw.append(contentsOf: digest) }
    raw += Data("ee".utf8)
    let meta = try TorrentMetadata(raw)
    let original = payload.appendingPathComponent(meta.files[0].storageName)
    let fd = open(original.path, O_CREAT | O_EXCL | O_RDWR, 0o600)
    guard fd >= 0 else { throw OperationFailure("trial.create") }
    let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    for _ in 0..<count { try file.write(contentsOf: block) }
    try DurableFile.flush(fd)
    try file.close()
    let start = ContinuousClock.now
    try VerifiedExport.run(metadata: meta, selected: [0], staging: root, privateRoot: root,
      destination: output) { _ in }
    let elapsed = start.duration(to: .now)
    let saved = try FileHandle(forReadingFrom: output.appendingPathComponent("test"))
    defer { try? saved.close() }
    guard Quarantine.flags(fd: saved.fileDescriptor).map(Quarantine.protected) == true
    else { throw ProbeError.content }
    for _ in 0..<count {
      guard try saved.read(upToCount: block.count) == block else { throw ProbeError.content }
    }
    print("Verified export MiB", count, "elapsed", elapsed)
  }
}
