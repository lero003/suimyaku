import Foundation

struct PendingRemoval: Codable, Sendable {
  let id: UUID
  let staging: Bool
}
struct Journal: Codable, Sendable {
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

  init(root: URL) { url = root.appendingPathComponent("queue.json") }

  private func write(_ snapshot: Journal) throws {
    try DurableFile.replace(JSONEncoder().encode(snapshot), at: url)
  }

  @MainActor func commit(_ snapshot: Journal) throws {
    try writes.sync { try write(snapshot) }
  }

  @MainActor func progress(_ snapshot: Journal) async throws {
    try await withCheckedThrowingContinuation { (result: CheckedContinuation<Void, Error>) in
      writes.async { [self] in
        result.resume(with: Result { try write(snapshot) })
      }
    }
  }
}
