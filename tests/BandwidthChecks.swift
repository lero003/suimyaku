import Foundation

extension TransferChecks {
  static func checkAdaptiveBandwidth() throws {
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
    _ = pool.confirm(a)
    _ = pool.confirm(b)
    try require(reserve(a, 896, 768) == .init(down: 896, up: 768)
      && reserve(b, 512, 512) == .init(down: 128, up: 256), "in-flight increase double spent")
    pool.remove(b)
    _ = pool.confirm(a)
    try require(reserve(seed, 0, 256) != nil && reserve(a, 1024, 768)?.down == 1024,
      "seed used a download allocation")
    print("OK: adaptive bandwidth, recovery, caps and in-flight worker changes")
  }
}
