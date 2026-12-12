import Foundation

// Persist only what is shown in the history. No URLs, hashes or bookmarks.
struct DownloadRecord: Codable, Identifiable, Sendable {
  let id: UUID
  let name: String
  let finished: Date
  let bytes: Int64
  let elapsed: TimeInterval?

  init(job: TransferJob, finished: Date) {
    id = job.id
    name = job.outputName ?? job.title
    self.finished = finished
    bytes = job.total
    elapsed = job.startedAt.map { finished.timeIntervalSince($0) }.flatMap { $0 > 0 ? $0 : nil }
  }

  var average: Int64? {
    guard let elapsed, elapsed > 0 else { return nil }
    return Int64(exactly: (Double(bytes) / elapsed).rounded(.down))
  }
}

struct SpeedSeries: Equatable {
  struct Sample: Identifiable, Equatable {
    let id: Int
    let time: Date
    let down, up: Int64
    let elapsed: TimeInterval
  }

  private(set) var samples: [Sample] = []
  private var sequence = 0
  private var idleDuration = 0.0
  private var lastStall = 0

  // Display a shorter window without shortening the ETA sampling period.
  func visible(seconds: Int) -> Self {
    guard let last = samples.last, seconds < 60 else { return self }
    var window = self
    window.samples.removeAll { last.time.timeIntervalSince($0.time) > Double(seconds) }
    return window
  }

  var rateDomain: ClosedRange<Double> {
    let peak = samples.reduce(Int64(1024)) { max($0, $1.down, $1.up) }
    return 0...Double(peak)
  }

  // Keep the graph across brief stalls, but do not use an old burst to
  // predict the end of a new transfer after a stall or wake from sleep.
  var averageDown: Int64? {
    var duration = 0.0
    var bytes = 0.0
    for sample in samples.reversed() {
      guard sample.id > lastStall else { break }
      let interval = min(30 - duration, sample.elapsed)
      duration += interval
      bytes += Double(sample.down) * interval
      if duration >= 30 { break }
    }
    guard duration >= 3, bytes > 0 else { return nil }
    return Int64(exactly: (bytes / duration).rounded())
  }

  func receptionEnd(remaining: Int64) -> Date? {
    guard let last = samples.last, remaining > 0, let rate = averageDown, rate > 0 else { return nil }
    let seconds = Double(remaining) / Double(rate)
    guard seconds < 7 * 86400 else { return nil }
    return last.time.addingTimeInterval(seconds)
  }

  mutating func append(down: Int64, up: Int64, elapsed: TimeInterval = 1, now: Date = Date()) {
    let gap = samples.last.map { now.timeIntervalSince($0.time) } ?? 0
    if gap < 0 || gap > 6 || !(0...6).contains(elapsed) {
      samples.removeAll()
      idleDuration = 0
    }
    guard elapsed > 0, elapsed <= 6 else { return }
    samples.removeAll { now.timeIntervalSince($0.time) > 60 }
    if samples.count >= 80 { samples.removeFirst() }
    sequence += 1
    idleDuration = down == 0 ? idleDuration + elapsed : 0
    if idleDuration >= 6 { lastStall = sequence }
    samples.append(Sample(id: sequence, time: now, down: down, up: up, elapsed: elapsed))
  }
}

enum HistoryPeriod: String, CaseIterable {
  case today = "今日", week = "直近7日", all = "全履歴"

  func entries(_ history: [DownloadRecord], now: Date = .now, calendar: Calendar = .autoupdatingCurrent)
    -> [DownloadRecord] {
    if self == .all { return history }
    let today = calendar.startOfDay(for: now)
    let start = calendar.date(byAdding: .day, value: self == .week ? -6 : 0, to: today) ?? today
    return history.filter { $0.finished >= start && $0.finished <= now }
  }
}
