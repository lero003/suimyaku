import Darwin
import Foundation

// One awaited request per observation, so two renames cannot collapse into a sample.
@main struct JournalTrial {
  @MainActor static func main() async throws {
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try fm.createDirectory(at: root, withIntermediateDirectories: false)
    defer { try? fm.removeItem(at: root) }
    let file = root.appendingPathComponent("queue.json")
    func state() throws -> stat {
      var st = stat()
      guard lstat(file.path, &st) == 0 else { throw ProbeError.staging }
      return st
    }
    for count in [1, 100] {
      let writer = JournalWriter(root: root)
      var jobs = (0..<count).map { TransferJob(hash: String($0), title: "fixture", total: 100, phase: .paused) }
      jobs[0].phase = .downloading
      func snapshot() -> Journal {
        Journal(jobs: jobs, settings: QueueSettings(), pendingRemovals: nil,
          active: [ActiveTransfer(id: jobs[0].id, metrics: nil)], privateStaging: true, history: nil)
      }
      try writer.commit(snapshot())
      for changing in [false, true] {
        var prior = try state(), replacements = 0, bytes: Int64 = 0
        let cpu = clock()
        let start = ContinuousClock.now
        for _ in 0..<20 {
          if changing { jobs[0].completed += 1 }
          try await writer.progress(snapshot())
          let next = try state()
          if next.st_ino != prior.st_ino {
            replacements += 1
            bytes += next.st_size
          }
          prior = next
        }
        let wall = start.duration(to: .now)
        let cpuMS = Double(clock() - cpu) * 1000 / Double(CLOCKS_PER_SEC)
        let saved = try JSONDecoder().decode(Journal.self, from: Data(contentsOf: file))
        var recovered = saved.jobs[0]
        guard recovered.completed == jobs[0].completed,
          recovered.interruptIfActive(saved.active?.first), recovered.phase == .failed
        else { throw ProbeError.staging }
        print("jobs=\(count) changing=\(changing) writes=\(replacements)/20 bytes=\(bytes) cpu_ms=\(cpuMS) wall=\(wall) recovery=ok")
      }
    }
  }
}
