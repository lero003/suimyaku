import Darwin
import Foundation

/// Keep the prior authority and identities across a destination change. The new
/// receipt will replace the old one even if the old drive is currently offline.
struct PreviousExport: Codable, Sendable, Equatable {
  static let pendingMessage = "保存済みです。以前の保存先の一時データを整理できませんでした。元のドライブを接続し、再ハッシュで再試行できます。"
  let token: UUID
  private let bookmark: Data
  private let destination, temporary, final: FileIdentity
  private let selected: Set<Int>

  init?(job: TransferJob, receipt: ExportReceipt) {
    guard let bookmark = job.bookmark, !job.published, receipt.hash == job.hash,
      receipt.destination.matches(job.destinationIdentity),
      let temporary = receipt.temporary, let final = receipt.final,
      !receipt.selected.isEmpty, receipt.selected == Set(receipt.digests.keys)
    else { return nil }
    self.bookmark = bookmark
    self.destination = receipt.destination
    self.temporary = temporary
    self.final = final
    self.token = receipt.token
    self.selected = receipt.selected
  }

  // Only retire files covered by a newly verified output. Never recursively
  // delete a tree on a former destination, even inside our own temporary folder.
  func retire(
    _ metadata: TorrentMetadata, saved: ExportReceipt, check: BlockingIO.Check, confirmOutput: () throws -> Void
  ) throws {
    let (folder, _) = try DestinationVolume.resolve(bookmark, expected: destination)
    guard folder.startAccessingSecurityScopedResource() else { throw DestinationUnavailable() }
    defer { folder.stopAccessingSecurityScopedResource() }
    let flags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
    let parent = open(folder.path, flags)
    guard parent >= 0 else { throw OperationFailure("cleanup.open") }
    defer { close(parent) }
    let name = ".suimyaku-" + token.uuidString
    guard try destination.matches(FileIdentity(fd: parent)) else { throw DestinationUnavailable() }
    let base = openat(parent, name, flags)
    if base < 0 && errno == ENOENT { return }
    guard base >= 0 else { throw OperationFailure("cleanup.open-temp") }
    defer { close(base) }
    guard try temporary.matches(FileIdentity(fd: base)),
      try final.matches(FileIdentity.at(base, metadata.name)),
      saved.hash == metadata.hash, saved.final != nil, selected.isSubset(of: saved.selected)
    else { throw DestinationUnavailable() }

    // The pre-rename tree still uses the torrent root name. Compare its bytes
    // against the new receipt, including for single-file torrents renamed on save.
    let reference = ExportReceipt(token: token, hash: saved.hash, selected: selected,
      destination: temporary, digests: saved.digests.filter { selected.contains($0.key) })
    typealias VerifiedFile = (identity: FileIdentity, changed: timespec)
    var identities: [Int: VerifiedFile] = [:]
    try reference.verifyOutput(metadata, parent: base, check: check, inspect: { id, fd, st in
      guard st.st_nlink == 1 else { throw DestinationUnavailable() }
      identities[id] = (try FileIdentity(fd: fd), st.st_ctimespec)
    })
    try check()
    try confirmOutput()
    guard try temporary.matches(FileIdentity.at(parent, name)),
      try final.matches(FileIdentity.at(base, metadata.name)) else { throw DestinationUnavailable() }

    func remove(_ path: ArraySlice<String>, in directory: Int32, file: VerifiedFile) throws {
      guard let component = path.first else { throw DestinationUnavailable() }
      if path.count == 1 {
        var st = stat()
        guard fstatat(directory, component, &st, AT_SYMLINK_NOFOLLOW) == 0,
          st.st_mode & S_IFMT == S_IFREG, st.st_nlink == 1,
          st.st_ctimespec.tv_sec == file.changed.tv_sec, st.st_ctimespec.tv_nsec == file.changed.tv_nsec,
          try file.identity.matches(FileIdentity.at(directory, component)) else { throw DestinationUnavailable() }
        guard unlinkat(directory, component, 0) == 0 else { throw OperationFailure("cleanup.unlink") }
      } else {
        let child = openat(directory, component, flags)
        guard child >= 0 else { throw OperationFailure("cleanup.open-directory") }
        defer { close(child) }
        try remove(path.dropFirst(), in: child, file: file)
        guard try FileIdentity(fd: child).matches(FileIdentity.at(directory, component)) else {
          throw DestinationUnavailable()
        }
        if unlinkat(directory, component, AT_REMOVEDIR) != 0 && errno != ENOTEMPTY {
          throw OperationFailure("cleanup.rmdir")
        }
      }
    }
    for file in metadata.files {
      if let expected = identities[file.id] {
        try remove(file.components[...], in: base, file: expected)
      }
    }
    guard try temporary.matches(FileIdentity.at(parent, name)) else { throw DestinationUnavailable() }
    if unlinkat(parent, name, AT_REMOVEDIR) != 0 && errno != ENOTEMPTY {
      throw OperationFailure("cleanup.rmdir")
    }
    try DurableFile.syncDirectory(parent)
  }
}
