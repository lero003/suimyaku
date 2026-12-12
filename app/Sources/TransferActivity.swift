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

struct SpeedSeries {
  struct Sample: Identifiable {
    let id: Int
    let time: Date
    let down, up: Int64
  }

  private(set) var samples: [Sample] = []

  var rateDomain: ClosedRange<Double> {
    let peak = samples.reduce(Int64(1024)) { max($0, $1.down, $1.up) }
    return 0...Double(peak)
  }

  mutating func append(down: Int64, up: Int64, now: Date = Date()) {
    let id = (samples.last?.id ?? 0) + 1
    samples.removeAll { now.timeIntervalSince($0.time) > 60 || $0.time > now }
    if samples.count >= 80 { samples.removeFirst() }
    samples.append(Sample(id: id, time: now, down: down, up: up))
  }
}
