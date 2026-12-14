import Foundation

// Persist only what is shown in the history. No URLs, hashes or bookmarks.
struct DownloadRecord: Codable, Identifiable, Sendable, Equatable {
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

struct SaveEstimate: Equatable {
  let sampled: Date
  let end: Date
  var expires: Date { min(end, sampled.addingTimeInterval(6)) }
}

// After piece verification, the fraction measures combined write/readback work.
// Only estimate once we have observed actual readback, including for APFS clones.
struct SaveEstimator {
  private var samples: [(time: Date, fraction: Double)] = []
  private var readbackStart: Date?

  mutating func record(_ progress: ExportProgress, now: Date = Date()) -> SaveEstimate? {
    guard [.writing, .readingBack, .cloning, .synchronizing].contains(progress.stage),
      (0...ExportProgress.ioEnd).contains(progress.fraction) else {
      self = Self()
      return nil
    }
    if let last = samples.last {
      let gap = now.timeIntervalSince(last.time)
      if gap < 0 || gap >= 6 || progress.fraction < last.fraction {
        self = Self()
      } else if progress.fraction == last.fraction {
        return nil
      }
    }
    if progress.stage == .readingBack, readbackStart == nil { readbackStart = now }
    samples.removeAll { now.timeIntervalSince($0.time) > 30 }
    samples.append((now, progress.fraction))
    guard let first = samples.first, samples.count >= 4, let readbackStart,
      now.timeIntervalSince(readbackStart) >= 3, progress.stage != .synchronizing else { return nil }
    let elapsed = now.timeIntervalSince(first.time)
    let remaining = (ExportProgress.ioEnd - progress.fraction) * elapsed / (progress.fraction - first.fraction)
    guard elapsed >= 3, (1..<7 * 86400).contains(remaining) else { return nil }
    return SaveEstimate(sampled: now, end: now.addingTimeInterval(remaining))
  }
}

// Stage changes are meaningful even between percentage samples. Keep the estimator
// bounded when thousands of small files alternate between copy, sync and readback.
struct VerificationDisplay {
  private var lastStage: ExportStage?
  private var lastSample: SuspendingClock.Instant?
  private var estimator = SaveEstimator()

  mutating func update(_ progress: ExportProgress, phase: JobPhase, now: SuspendingClock.Instant,
    date: @autoclosure () -> Date = Date()) -> TransferMetrics? {
    let sample = lastSample.map { $0.duration(to: now) >= .milliseconds(100) } ?? true
    guard sample || progress.stage != lastStage || progress.fraction >= 1 else { return nil }
    lastStage = progress.stage
    var metrics = TransferMetrics(verification: progress.fraction, exportStage: progress.stage)
    if sample {
      lastSample = now
      if phase == .verifying { metrics.saveEstimate = estimator.record(progress, now: date()) }
    }
    return metrics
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

  // Return whether the graph needs refreshing. Keep sampling even when a
  // full minute of silence has left both lines flat, so resuming is seamless.
  @discardableResult
  mutating func append(down: Int64, up: Int64, elapsed: TimeInterval = 1, now: Date = Date()) -> Bool {
    let gap = samples.last.map { now.timeIntervalSince($0.time) } ?? 0
    let hadSamples = !samples.isEmpty
    if gap < 0 || gap > 6 || !(0...6).contains(elapsed) {
      samples.removeAll()
      idleDuration = 0
    }
    guard elapsed > 0, elapsed <= 6 else { return hadSamples && samples.isEmpty }
    let silent = down == 0 && up == 0 && idleDuration >= 60
      && samples.allSatisfy { $0.down == 0 && $0.up == 0 }
    samples.removeAll { now.timeIntervalSince($0.time) > 60 }
    if samples.count >= 80 { samples.removeFirst() }
    sequence += 1
    idleDuration = down == 0 ? idleDuration + elapsed : 0
    if idleDuration >= 6 { lastStall = sequence }
    samples.append(Sample(id: sequence, time: now, down: down, up: up, elapsed: elapsed))
    return !silent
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
