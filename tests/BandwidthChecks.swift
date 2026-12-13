import Foundation

extension TransferChecks {
  @MainActor static func checkPollCancellation() async throws {
    let finishing = WorkerPoll()
    func next(remaining: Int64?, speed: Int64 = 1000, progressed: Bool = true) -> Duration {
      finishing.updateIdleWait(hidden: true, metrics: TransferMetrics(down: speed, peers: 1),
        progressed: progressed, limits: nil, scheduled: false, networkJobs: 1, remaining: remaining)
      return finishing.nextInterval()
    }
    let normal = Duration.milliseconds(800)
    try require(next(remaining: 501) == normal && next(remaining: nil) == normal
      && next(remaining: 0, speed: 0) == normal && next(remaining: 10, progressed: false) == normal,
      "early poll without a recent near-complete download")
    let first = next(remaining: 0)
    try require(first == .milliseconds(250) && first + next(remaining: 0) == normal,
      "a missed estimate postponed the normal poll")
    let second = next(remaining: 400)
    try require(second > .milliseconds(449) && second < .milliseconds(451)
      && second + next(remaining: nil) == normal && next(remaining: 0) == normal,
      "unbounded early polling or wrong finish estimate")
    let poll = WorkerPoll()
    for seconds in [29, 30] {
      for peers in [0, 1] {
        for hidden in [false, true] {
          for capped in [false, true] {
            for progress in [false, true] {
              let metrics = TransferMetrics(peers: peers, waitingSeconds: Int64(seconds))
              poll.updateIdleWait(hidden: hidden, metrics: metrics, progressed: progress,
                limits: WorkerLimits(down: capped ? 1024 : 0, up: 0), scheduled: false, networkJobs: 1)
              try require(poll.relaxed == (seconds == 30 && peers == 0 && hidden && !progress && !capped),
                "wrong status polling interval")
            }
          }
        }
      }
    }
    for count in [1, 2] {
      for daily in [true, false] {
        poll.updateIdleWait(hidden: true, metrics: TransferMetrics(waitingSeconds: 30), progressed: false,
          limits: WorkerLimits(down: 0, up: 1024), scheduled: daily, networkJobs: count)
        try require(poll.relaxed == (count == 1 && !daily), "shared or scheduled upload limit")
      }
    }
    poll.updateIdleWait(hidden: true, metrics: TransferMetrics(waitingSeconds: 30), progressed: false,
      limits: WorkerLimits(down: 0, up: 0), scheduled: false, networkJobs: 1)
    poll.resumePolling()
    try require(!poll.relaxed, "foreground did not reset polling")
    try await poll.wait()
    poll.request()
    poll.request()
    try await poll.wait()
    let task = Task { try await poll.wait() }
    task.cancel()
    do {
      try await task.value
      throw TransferError("cancelled session sent another status poll")
    } catch is CancellationError {}
    for cancel in [false, true] {
      for request in [false, true] where cancel || request {
        poll.updateIdleWait(hidden: true, metrics: TransferMetrics(waitingSeconds: 30), progressed: false,
          limits: WorkerLimits(down: 0, up: 0), scheduled: false, networkJobs: 1)
        let waiting = Task { try await poll.wait() }
        let deadline = ContinuousClock.now + .milliseconds(600)
        while !poll.isWaiting && ContinuousClock.now < deadline { await Task.yield() }
        try require(poll.isWaiting, "timer never started")
        if request { poll.request() }
        if cancel { waiting.cancel() }
        do {
          try await waiting.value
          try require(!cancel && ContinuousClock.now < deadline, "missed wake or cancellation")
        } catch is CancellationError {
          try require(cancel, "waking cancelled the session")
        }
        try require(!poll.isWaiting, "leaked timer")
      }
    }
    print("OK: bandwidth poll cancellation")
  }

  static func checkAdaptiveBandwidth() throws {
    try checkCounterTiming()
    let start = SuspendingClock.now
    var ticks = TransferTicks()
    let initial = ticks.record(at: start, down: 100, up: 40)
    try require(initial.down == 100 && initial.up == 40 && initial.sample == nil, "initial counters")
    var demandAtShortIntervals = BandwidthDemand()
    for n in 1...50 {
      let tick = ticks.record(at: start + .milliseconds(n * 100), down: 100 + Int64(n * 20), up: 40 + Int64(n * 8))
      try require(tick.down == 20 && tick.up == 8, "short reply counted twice")
      if n % 3 == 0 {
        guard let sample = tick.sample else { throw TransferError("no combined rate") }
        try require(sample.down == 60 && sample.up == 24 && sample.rate(sample.down) == 200
          && sample.rate(sample.up) == 80, "lost bytes between rate samples")
        demandAtShortIntervals.observe(bytes: sample.down, seconds: sample.seconds, limit: 200)
      } else {
        try require(tick.sample == nil, "short control reply updated graph")
      }
    }
    let final = ticks.record(at: start + .milliseconds(5050), down: 1110, up: 444)
    guard let sample = final.sample else { throw TransferError("skipped 250 ms boundary") }
    try require(sample.down == 50 && sample.up == 20 && final.down == 10 && final.up == 4, "boundary rate")
    demandAtShortIntervals.observe(bytes: sample.down, seconds: sample.seconds, limit: 200)
    try require(demandAtShortIntervals.average == 200, "short replies distorted bandwidth demand")
    var changes = TransferTicks()
    let low = WorkerLimits(down: 500, up: 100), high = WorkerLimits(down: 900, up: 100)
    _ = changes.record(at: start, down: 0, up: 0, limits: low)
    let change = changes.record(at: start + .seconds(1), down: 500, up: 100, limits: high)
    try require(change.sample?.downLimit == 500, "charged old payload against new rate")
    _ = changes.record(at: start + .milliseconds(1100), down: 590, up: 110, limits: low)
    let mixed = changes.record(at: start + .seconds(2), down: 1040, up: 200, limits: low)
    try require(mixed.sample?.down == 540 && mixed.sample?.downLimit == nil && mixed.sample?.upLimit == 100,
      "mixed rates distorted demand or dropped graph bytes")
    let stable = changes.record(at: start + .seconds(3), down: 1540, up: 300, limits: low)
    try require(stable.sample?.downLimit == 500, "stable demand did not recover")

    let mib = 1024 * 1024
    var demand = Array(repeating: BandwidthDemand(), count: 3)
    func shares(_ caps: [Int] = [0, 0, 0], _ total: Int = 30 * 1024) -> [Int] {
      BandwidthDemand.shares(globalKiB: total, capsKiB: caps, demand: demand)
    }
    let fair = [10 * mib, 10 * mib, 10 * mib]
    for second in 0..<5 {
      for (i, used) in [10, 2, 0].enumerated() {
        demand[i].observe(bytes: Int64(used * mib), seconds: 1, limit: fair[i])
      }
      if second < 4 { try require(shares() == fair, "brief drop lent bandwidth") }
    }
    let loan = shares()
    try require(loan[0] > 27 * mib && loan[1] == 5 * mib / 2 && loan[2] > 0
      && loan.reduce(0, +) == 30 * mib, "did not redistribute spare capacity")
    for _ in 0..<12 {
      demand[0].observe(bytes: Int64(loan[0] * 99 / 100), seconds: 1, limit: loan[0])
      try require(shares() == loan, "saturating a borrowed share caused oscillation")
    }
    let capped = shares([12 * 1024, 0, 0])
    try require(capped[0] <= 12 * mib && capped[0] >= 12 * mib - 2 && capped.reduce(0, +) == 30 * mib,
      "individual cap exceeded or unused loan withheld")
    try require(shares([0, 4, 0], 0) == [0, 4096, 0], "loan left an unlimited job capped")
    try require(shares([0, 0, 0], 1) == [341, 341, 341], "tiny rate became unlimited")
    for _ in 0..<2 {
      demand[2].observe(bytes: Int64(loan[2]), seconds: 1, limit: loan[2])
    }
    try require(shares()[2] >= fair[2], "returning peer could not reclaim share")
    for count in 1...8 {
      let history = (0..<count).map { demand[$0 % 3] }
      for budget in [1, 1024, 17_171, 30_720, 1_000_000] {
        let caps = (0..<count).map { [0, 1, 1024, 8000, 999_999][$0 % 5] }
        let split = BandwidthDemand.shares(globalKiB: budget, capsKiB: caps, demand: history)
        try require(split.reduce(0, +) <= budget * 1024 && zip(split, caps).allSatisfy {
          $0 > 0 && ($1 == 0 || $0 <= $1 * 1024)
        }, "budget, cap or starvation invariant")
      }
    }

    var pool = BandwidthReservations()
    let a = UUID(), b = UUID(), seed = UUID()
    func reserve(_ id: UUID, _ down: Int, _ up: Int) -> WorkerLimits? {
      pool.reserve(id, target: .init(down: down, up: up), downKiB: 1, upKiB: 1, seed: id == seed)
    }
    try require(reserve(a, 1024, 1024) != nil && reserve(b, 512, 512) == nil, "startup overbooked")
    _ = reserve(a, 512, 512)
    try require(reserve(b, 512, 512) == nil, "unconfirmed reduction released capacity")
    _ = pool.confirm(a)
    try require(reserve(b, 512, 512) != nil, "acknowledged budget not available")
    _ = reserve(b, 128, 256)
    try require(reserve(a, 896, 768) == .init(down: 512, up: 512), "loan sent before ack")
    var woken: [UUID] = []
    _ = pool.confirm(a) { woken.append($0) }
    try require(woken.isEmpty, "woke before reduction")
    _ = pool.confirm(b) { woken.append($0) }
    _ = pool.confirm(b) { woken.append($0) }
    try require(woken == [a], "did not wake blocked worker exactly once")
    try require(reserve(a, 896, 768) == .init(down: 896, up: 768)
      && reserve(b, 512, 512) == .init(down: 128, up: 256), "in-flight increase double spent")
    pool.remove(b)
    _ = pool.confirm(a)
    try require(reserve(seed, 0, 256) != nil && reserve(a, 1024, 768)?.down == 1024,
      "seed used a download allocation")
    print("OK: adaptive bandwidth, recovery, caps and in-flight worker changes")
  }

  private static func checkCounterTiming() throws {
    let start = SuspendingClock.now
    var ticks = TransferTicks()
    var legacy = TransferTicks()
    // 10 MB/s throughout a slow status reply, then a real burst to 25 MB/s.
    for (read, reply, mb, oldRate, rate) in [
      (0, 0, 0, 0, 0), (800, 1200, 8, 6_666_666, 10_000_000),
      (2000, 2000, 20, 15_000_000, 10_000_000), (2800, 2800, 40, 25_000_000, 25_000_000)
    ] {
      let now = start + .milliseconds(reply)
      let bytes = Int64(mb) * 1_000_000
      let old = legacy.record(at: now, down: bytes, up: 0)
      let current = ticks.record(at: now + .milliseconds(75), down: bytes, up: bytes / 2,
        exchange: (start + .milliseconds(read))...now, workerNS: 7 + Int64(read) * 1_000_000)
      try require(old.down == current.down && (old.sample.map { $0.rate($0.down) } ?? 0) == Int64(oldRate)
        && (current.sample.map { $0.rate($0.down) } ?? 0) == Int64(rate)
        && (current.sample.map { $0.rate($0.up) } ?? 0) == Int64(rate / 2), "counter timing or burst lost")
    }

    for invalid: Int64? in [nil, .min, 0, 10, 400_000_000, .max] {
      var fallback = TransferTicks()
      _ = fallback.record(at: start, down: 0, up: 0, exchange: start...start, workerNS: 10)
      let end = start + .seconds(1)
      let result = fallback.record(at: end + .seconds(2), down: 100, up: 0,
        exchange: (end - .milliseconds(5))...end, workerNS: invalid)
      try require(result.sample?.seconds == 1 && result.down == 100, "invalid worker time escaped IPC bounds")
    }
    var combined = TransferTicks()
    _ = combined.record(at: start, down: 0, up: 0, workerNS: 0)
    let end = start + .milliseconds(300)
    let early = combined.record(at: end, down: 20, up: 0,
      exchange: (start + .milliseconds(200))...end, workerNS: 200_000_000)
    let next = end + .milliseconds(100)
    let merged = combined.record(at: next, down: 40, up: 0, workerNS: 400_000_000)
    try require(early.sample == nil && merged.sample?.down == 40 && merged.sample?.seconds == 0.4,
      "short worker samples were not combined")
  }
}
