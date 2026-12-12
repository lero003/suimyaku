import AppKit
import Network

/// Observe only while a network worker exists. An initial path is not a change.
@MainActor final class ConnectionMonitor {
  private let monitor = NWPathMonitor()
  private var path: NWPath?
  var offline: Bool { path.map { $0.status != .satisfied } ?? false }

  init(changed: @escaping @MainActor @Sendable (Bool) -> Void) {
    monitor.pathUpdateHandler = { [weak self] next in
      MainActor.assumeIsolated {
        guard let self else { return }
        defer { path = next }
        guard let previous = self.path else { return }
        let interfaces: [NWInterface.InterfaceType] = [.wifi, .wiredEthernet, .cellular, .other]
        if next.status != .satisfied {
          changed(false)
        } else if previous.status != .satisfied || interfaces.contains(where: {
          previous.usesInterfaceType($0) != next.usesInterfaceType($0)
        }) {
          changed(true)
        }
      }
    }
    monitor.start(queue: .main)
  }

  isolated deinit {
    monitor.cancel()
  }
}

// Use the existing status samples. A path change alone must never cause a
// large download to be rehashed, and a peer-less torrent must not loop.
struct ConnectionRecovery {
  private var candidates = Set<UUID>()
  private var changedAt: SuspendingClock.Instant?
  private var lastRetry: SuspendingClock.Instant?

  mutating func changed(eligible: Set<UUID>, now: SuspendingClock.Instant) {
    candidates = lastRetry.map { $0.duration(to: now) < .seconds(300) } == true ? [] : eligible
    changedAt = now
  }

  mutating func forget(_ id: UUID) { candidates.remove(id) }

  mutating func shouldReconnect(_ id: UUID, stalled: Bool, now: SuspendingClock.Instant) -> Bool {
    guard candidates.contains(id), let changedAt else { return false }
    guard stalled else { forget(id); return false }
    guard changedAt.duration(to: now) >= .seconds(20) else { return false }
    forget(id)
    lastRetry = now
    return true
  }
}
