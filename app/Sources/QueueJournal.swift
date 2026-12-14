import Foundation
import Synchronization

struct PendingRemoval: Codable, Sendable, Equatable {
  let id: UUID
  let staging: Bool
}
struct Journal: Codable, Sendable, Equatable {
  let jobs: [TransferJob]
  let settings: QueueSettings
  let pendingRemovals: [PendingRemoval]?
  let active: [ActiveTransfer]?
  let privateStaging: Bool?
  let history: [DownloadRecord]?
}

// Both kinds of commit must enter the same FIFO before the main actor can
// advance the state. Only periodic snapshots may suspend the caller.
final class JournalWriter: Sendable {
  private let writes = DispatchQueue(label: "dev.suimyaku.journal", qos: .userInitiated)
  private let url: URL

  // Access only inside writes. Retain Swift values (copy-on-write), so Set
  // order and JSON key order cannot manufacture changes. Check the file too:
  // a deleted or replaced journal must be restored on the next checkpoint.
  private struct Stamp: Equatable {
    let device: dev_t
    let inode: ino_t
    let seconds, nanos: Int

    init?(_ url: URL) {
      var st = stat()
      guard lstat(url.path, &st) == 0, st.st_mode & S_IFMT == S_IFREG else { return nil }
      device = st.st_dev
      inode = st.st_ino
      seconds = st.st_ctimespec.tv_sec
      nanos = st.st_ctimespec.tv_nsec
    }
  }
  private let last = Mutex<(Journal, Stamp)?>(nil)

  init(root: URL) { url = root.appendingPathComponent("queue.json") }

  private func write(_ snapshot: Journal, periodic: Bool = false) throws {
    try last.withLock { saved in
      if periodic, let (prior, stamp) = saved, prior == snapshot, Stamp(url) == stamp { return }
      saved = nil
      try DurableFile.replace(JSONEncoder().encode(snapshot), at: url)
      if let stamp = Stamp(url) { saved = (snapshot, stamp) }
    }
  }

  @MainActor func commit(_ snapshot: Journal) throws {
    try writes.sync { try write(snapshot) }
  }

  @MainActor func progress(_ snapshot: Journal) async throws {
    try await withCheckedThrowingContinuation { (result: CheckedContinuation<Void, Error>) in
      writes.async { [self] in
        result.resume(with: Result { try write(snapshot, periodic: true) })
      }
    }
  }
}
