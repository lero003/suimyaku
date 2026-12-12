import Foundation

struct DailyBandwidth: Codable, Equatable, Sendable {
  let start, end: Int
  let downKiB, upKiB: Int

  var valid: Bool {
    (0..<1440).contains(start) && (0..<1440).contains(end) && start != end
      && (0...1_000_000).contains(downKiB) && (0...1_000_000).contains(upKiB)
      && (downKiB > 0 || upKiB > 0)
  }

  static func parse(_ text: String) -> Int? {
    let parts = text.trimmingCharacters(in: .whitespacesAndNewlines)
      .split(separator: ":", omittingEmptySubsequences: false)
    guard parts.count == 2, (1...2).contains(parts[0].count), parts[1].count == 2,
      parts.allSatisfy({ $0.utf8.allSatisfy { (48...57).contains($0) } }),
      let h = Int(parts[0]), h < 24, let m = Int(parts[1]), m < 60 else { return nil }
    return h * 60 + m
  }
  static func clock(_ minute: Int) -> String {
    String(format: "%02d:%02d", minute / 60, minute % 60)
  }

  func contains(_ minute: Int) -> Bool {
    start < end ? (start..<end).contains(minute) : minute >= start || minute < end
  }

  func active(at date: Date, calendar: Calendar = .autoupdatingCurrent) -> Bool {
    let local = calendar.dateComponents([.hour, .minute], from: date)
    return contains((local.hour ?? 0) * 60 + (local.minute ?? 0))
  }
}

extension QueueSettings {
  // Base limits stay in force even if a menu-bar preset is changed mid-window.
  func effectiveLimits(at date: Date = .now, calendar: Calendar = .autoupdatingCurrent)
    -> (down: Int, up: Int, scheduled: Bool) {
    guard let daily, daily.active(at: date, calendar: calendar) else { return (downKiB, upKiB, false) }
    func stricter(_ base: Int, _ period: Int) -> Int {
      if base == 0 { return period }
      return period == 0 ? base : min(base, period)
    }
    return (stricter(downKiB, daily.downKiB), stricter(upKiB, daily.upKiB), true)
  }
}

enum QueuePriority: Int, Codable, CaseIterable, Sendable {
  case high, normal, low
  var title: String {
    switch self {
    case .high: "高"
    case .normal: "標準"
    case .low: "低"
    }
  }
}

extension TransferJob {
  var queuePriority: QueuePriority { priority ?? .normal }
}

struct SessionTotals: Sendable {
  private(set) var down: Int64 = 0
  private(set) var up: Int64 = 0
  private(set) var seeded: Int64 = 0

  mutating func add(down: Int64, up: Int64, seed: Bool) {
    self.down = CapacityForecast.add(self.down, down)
    self.up = CapacityForecast.add(self.up, up)
    if seed { seeded = CapacityForecast.add(seeded, up) }
  }
}
