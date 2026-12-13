import Foundation

// Average payload over several polls. A constrained sender must have room to
// demonstrate renewed demand even when its previous window was entirely idle.
struct BandwidthDemand {
  private var bytes = 0.0, seconds = 0.0
  private(set) var average: Int?
  private var recovering = 0.0
  private var saturated = false

  mutating func observe(bytes delta: Int64, seconds elapsed: Double, limit: Int) {
    guard limit > 0, elapsed >= 0.25, elapsed <= 5 else { self = Self(); return }
    bytes += Double(delta)
    seconds += elapsed
    recovering = Double(delta) >= Double(limit) * elapsed * 0.9 ? recovering + elapsed : 0
    if recovering >= 1.5, average != nil, !saturated {
      // Stop lending immediately. Keep the average: an existing receiver
      // reaching its higher rate is still a receiver, not a new idle job.
      saturated = true
      seconds = 0
      bytes = 0
    }
    if seconds >= 5 {
      saturated = recovering >= 1.5
      average = Int(min(1_024_000_000, bytes / seconds))
      seconds = 0
      bytes = 0
    }
  }

  // Work in bytes throughout. A zero worker rate would remove its limiter.
  static func shares(globalKiB: Int, capsKiB: [Int], demand: [Self]) -> [Int] {
    let fair = QueueSettings.bandwidthShares(globalKiB: globalKiB, capsKiB: capsKiB)
    guard globalKiB > 0, fair.count > 1, fair.count == demand.count else { return fair }
    let caps = capsKiB.map { $0 <= 0 ? Int.max : min(1_000_000, $0) * 1024 }
    var receivers = fair.indices.filter {
      fair[$0] < caps[$0] && (demand[$0].average ?? 0) * 10 >= fair[$0] * 8
    }
    guard !receivers.isEmpty else { return fair }
    var shares = fair
    var spare = 0
    for i in fair.indices {
      guard !demand[i].saturated, let used = demand[i].average, used * 10 < fair[i] * 7 else { continue }
      // Keep one block/s (or the entire share for very low limits), a
      // minimum of 1/32 share and 25% headroom on observed throughput.
      shares[i] = min(fair[i], max(16 * 1024, fair[i] / 32, used * 5 / 4))
      spare += fair[i] - shares[i]
    }
    // Never reduce a donor by more than other jobs can accept.
    let available = receivers.reduce(0) { partial, i in
      min(spare, partial + min(spare, caps[i] - shares[i]))
    }
    guard available > 0 else { return fair }
    if available < spare {
      for i in shares.indices {
        shares[i] = fair[i] - (fair[i] - shares[i]) * available / spare
      }
      spare = fair.reduce(0, +) - shares.reduce(0, +)
    }
    while !receivers.isEmpty && spare >= receivers.count {
      let extra = spare / receivers.count
      for i in receivers {
        let grant = min(caps[i] - shares[i], extra)
        shares[i] += grant
        spare -= grant
      }
      receivers.removeAll { shares[$0] == caps[$0] }
    }
    return shares
  }
}

// A decrease frees capacity only after the worker's reply. An increase
// reserves it before IPC. This also covers a new worker joining mid-window.
struct BandwidthReservations {
  private var applied: [UUID: WorkerLimits] = [:]
  private var pending: [UUID: WorkerLimits] = [:]
  private var seeds = Set<UUID>()
  private var waitingDown = Set<UUID>(), waitingUp = Set<UUID>()

  mutating func remove(_ id: UUID) {
    applied[id] = nil
    pending[id] = nil
    seeds.remove(id)
    waitingDown.remove(id)
    waitingUp.remove(id)
  }

  mutating func confirm(_ id: UUID, wake: (UUID) -> Void = { _ in }) -> WorkerLimits? {
    guard let next = pending.removeValue(forKey: id) else { return applied[id] }
    let old = applied.updateValue(next, forKey: id)
    // Zero is unlimited. Only a confirmed reduction frees a finite share.
    // Wake blocked sessions once, including one still awaiting its own reply.
    if let old {
      var ready = Set<UUID>()
      if next.down > 0 && (old.down == 0 || next.down < old.down) {
        ready.formUnion(waitingDown)
        waitingDown.removeAll()
      }
      if next.up > 0 && (old.up == 0 || next.up < old.up) {
        ready.formUnion(waitingUp)
        waitingUp.removeAll()
      }
      for other in ready where other != id { wake(other) }
    }
    return next
  }

  mutating func reserve(_ id: UUID, target: WorkerLimits, downKiB: Int, upKiB: Int, seed: Bool)
    -> WorkerLimits? {
    func grant(_ key: KeyPath<WorkerLimits, Int>, global: Int) -> Int? {
      let desired = target[keyPath: key]
      guard global > 0, desired > 0 else { return desired }
      let current = applied[id]?[keyPath: key]
      if let current, current == 0 || desired <= current { return desired }
      var available = min(global, 1_000_000) * 1024
      for (job, old) in applied where job != id && !(key == \.down && seeds.contains(job)) {
        let a = old[keyPath: key], b = pending[job]?[keyPath: key] ?? a
        if a == 0 || b == 0 { return current }
        available -= max(a, b)
      }
      return available > 0 ? min(desired, max(current ?? 0, available)) : current
    }
    guard let down = grant(\.down, global: downKiB), let up = grant(\.up, global: upKiB)
    else { return nil }
    let rates = WorkerLimits(down: down, up: up)
    if down < target.down { waitingDown.insert(id) } else { waitingDown.remove(id) }
    if up < target.up { waitingUp.insert(id) } else { waitingUp.remove(id) }
    if seed { seeds.insert(id) }
    if applied[id] == nil { applied[id] = rates }
    else { pending[id] = rates }
    return rates
  }
}

enum ConnectionLoad: String, CaseIterable, Codable, Sendable {
  case low, standard, high
  var title: String {
    switch self {
    case .low: "低"
    case .standard: "標準"
    case .high: "高"
    }
  }
}

// A session has a single status loop. A change during an exchange is
// remembered for its next wait, never sent concurrently on the socket.
@MainActor final class WorkerPoll {
  private var requested = false
  private var sleeper: Task<Void, Error>?
  private(set) var relaxed = false
  private var finishChecks = 2
  private var finishEstimate: Duration?
  private var remainder: Duration?

  // Only the controller sleeps longer. Peer discovery and network I/O
  // continue independently. A control request always interrupts the wait.
  func updateIdleWait(hidden: Bool, metrics: TransferMetrics, progressed: Bool,
    limits: WorkerLimits?, scheduled: Bool, networkJobs: Int, remaining: Int64? = nil) {
    // A lone upload cap has no other job waiting for its budget.
    // Joining a shared pool wakes existing workers via refreshSharedLimits().
    let stable = !scheduled && limits?.down == 0 && (limits?.up == 0 || networkJobs == 1)
    relaxed = hidden && stable && !progressed && metrics.peers == 0
      && (metrics.waitingSeconds ?? 0) >= 30 && metrics.trackerState != "retrying"
    finishEstimate = nil
    if finishChecks > 0, let remaining, remaining >= 0, metrics.down > 0, progressed {
      let seconds = Double(remaining) / Double(metrics.down)
      if seconds <= 0.5 {
        finishEstimate = .seconds(max(0.25, seconds + 0.05))
      }
    }
  }

  // Split a normal interval near completion. If the estimate was optimistic,
  // keep the second check near its original time. Only "ready" permits export.
  func nextInterval() -> Duration {
    let normal = Duration.milliseconds(800)
    if let remainder {
      self.remainder = nil
      return remainder
    }
    if relaxed { return .milliseconds(2400) }
    if let finishEstimate, finishChecks > 0 {
      finishChecks -= 1
      remainder = normal - finishEstimate
      self.finishEstimate = nil
      return finishEstimate
    }
    return normal
  }

  func resumePolling() {
    guard relaxed else { return }
    request()
  }
  #if SUIMYAKU_CHECKS || FD_CHECKS
    var isWaiting: Bool { sleeper != nil }
  #endif

  func request() {
    relaxed = false
    remainder = nil
    if let sleeper { sleeper.cancel() }
    else { requested = true }
  }

  func wait() async throws {
    try Task.checkCancellation()
    if requested {
      requested = false
      return
    }
    let interval = nextInterval()
    let delay = Task { try await Task.sleep(for: interval) }
    sleeper = delay
    defer { sleeper = nil }
    await withTaskCancellationHandler {
      _ = await delay.result
    } onCancel: {
      delay.cancel()
    }
    // A cancelled timer can also mean a requested poll. Only termination
    // of the owning session should stop the control loop.
    try Task.checkCancellation()
  }
}

// Accounting uses every reply. Rate and demand samples use the same bytes
// but keep a separate baseline across closely spaced control replies.
struct TransferTicks {
  private var previousDown: Int64 = 0, previousUp: Int64 = 0
  private struct Snapshot {
    let exchange: ClosedRange<SuspendingClock.Instant>
    let workerNS: Int64?

    func duration(to next: Self) -> Duration {
      // Each counter read must fall within its own local IPC round trip.
      // Compare only deltas: the clocks have independent origins.
      let fallback = exchange.upperBound.duration(to: next.exchange.upperBound)
      guard let first = workerNS, first >= 0, let last = next.workerNS, last > first else { return fallback }
      let interval = Duration.nanoseconds(last - first)
      let shortest = exchange.upperBound.duration(to: next.exchange.lowerBound)
      let longest = exchange.lowerBound.duration(to: next.exchange.upperBound)
      return interval >= shortest && interval <= longest ? interval : fallback
    }
  }

  private var start: Snapshot?
  private var pendingDown: Int64 = 0, pendingUp: Int64 = 0
  private var previousLimits: WorkerLimits?
  private var sampleLimits: WorkerLimits?

  struct Sample {
    let seconds: Double
    let down, up: Int64
    // A reply confirms rates for the following interval. Don't infer demand
    // from a combined sample spanning different limits in that direction.
    let downLimit, upLimit: Int?
    func rate(_ bytes: Int64) -> Int64 {
      Int64(min(Double(Int64.max / 2), Double(bytes) / seconds))
    }
  }

  mutating func record(at now: SuspendingClock.Instant, down: Int64, up: Int64, limits: WorkerLimits? = nil,
    exchange: ClosedRange<SuspendingClock.Instant>? = nil, workerNS: Int64? = nil)
    -> (down: Int64, up: Int64, sample: Sample?) {
    let snapshot = Snapshot(exchange: exchange ?? now...now, workerNS: workerNS)
    let received = max(0, down - previousDown), sent = max(0, up - previousUp)
    defer { previousDown = down; previousUp = up; previousLimits = limits }
    guard let start else {
      self.start = snapshot
      sampleLimits = limits
      return (received, sent, nil)
    }
    if let base = sampleLimits {
      sampleLimits = WorkerLimits(down: previousLimits?.down == base.down ? base.down : 0,
        up: previousLimits?.up == base.up ? base.up : 0)
    }
    pendingDown = CapacityForecast.add(pendingDown, received)
    pendingUp = CapacityForecast.add(pendingUp, sent)
    let interval = start.duration(to: snapshot)
    guard interval >= .milliseconds(250) else { return (received, sent, nil) }
    let elapsed = interval.components
    let sample = Sample(seconds: Double(elapsed.seconds) + Double(elapsed.attoseconds) / 1e18,
      down: pendingDown, up: pendingUp,
      downLimit: sampleLimits.flatMap { $0.down > 0 ? $0.down : nil },
      upLimit: sampleLimits.flatMap { $0.up > 0 ? $0.up : nil })
    sampleLimits = limits
    self.start = snapshot
    pendingDown = 0
    pendingUp = 0
    return (received, sent, sample)
  }
}
