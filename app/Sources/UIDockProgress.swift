import AppKit
import Observation

@MainActor
final class DockProgressController {
  private struct State: Equatable {
    let bucket: Int
    let fraction: Double
    let verifying: Bool
  }

  private weak var queue: TransferQueue?
  private var active = false
  private var lastState: State?
  private var tileView: DockTileProgressView?

  func start(observing queue: TransferQueue) {
    self.queue = queue
    guard !active else { return }
    active = true
    observeNext()
  }

  func stop() {
    active = false
    clearTile()
  }

  private func observeNext() {
    guard active, let queue else { return }
    let next = withObservationTracking {
      Self.computeState(for: queue)
    } onChange: { [weak self] in
      Task { @MainActor [weak self] in
        self?.observeNext()
      }
    }
    apply(next)
  }

  private static func computeState(for queue: TransferQueue) -> State? {
    var weightedDone = 0.0
    var totalWeight = 0.0
    var hasDownloading = false
    var activeCount = 0

    for job in queue.jobs {
      let fraction: Double
      switch job.phase {
      case .downloading:
        hasDownloading = true
        fraction = job.total > 0 ? Double(min(job.completed, job.total)) / Double(job.total) : 0
      case .verifying:
        fraction = UIFormat.exportFraction(job, queue.metrics[job.id])
      case .checking:
        if job.stagingCleared == true {
          fraction = queue.metrics[job.id]?.verification ?? 0
        } else {
          fraction = job.total > 0 ? Double(min(job.completed, job.total)) / Double(job.total) : 0
        }
      case .cleanup:
        fraction = 1.0
      default:
        continue
      }
      activeCount += 1
      let weight = max(Double(job.total), 1.0)
      weightedDone += min(max(fraction, 0), 1) * weight
      totalWeight += weight
    }

    guard activeCount > 0, totalWeight > 0 else { return nil }
    let overall = min(max(weightedDone / totalWeight, 0), 1)
    let bucket = Int((overall * 100).rounded())
    return State(bucket: bucket, fraction: overall, verifying: !hasDownloading)
  }

  private func apply(_ state: State?) {
    guard let state else {
      clearTile()
      return
    }
    if let last = lastState, last.bucket == state.bucket, last.verifying == state.verifying {
      return
    }
    lastState = state
    guard let app = NSApp else { return }
    let dockTile = app.dockTile
    let size = dockTile.size
    let view: DockTileProgressView
    if let existing = tileView {
      view = existing
      if view.frame.size != size { view.frame = NSRect(origin: .zero, size: size) }
    } else {
      view = DockTileProgressView(frame: NSRect(origin: .zero, size: size))
      tileView = view
    }
    view.progress = state.fraction
    view.verifying = state.verifying
    if dockTile.contentView !== view {
      dockTile.contentView = view
    }
    dockTile.display()
  }

  private func clearTile() {
    guard lastState != nil || tileView != nil else { return }
    lastState = nil
    tileView = nil
    guard let app = NSApp else { return }
    app.dockTile.contentView = nil
    app.dockTile.display()
  }
}

private final class DockTileProgressView: NSView {
  var progress: Double = 0
  var verifying: Bool = false

  override func draw(_ dirtyRect: NSRect) {
    super.draw(dirtyRect)
    if let icon = appIconImage() {
      icon.draw(in: bounds, from: .zero, operation: .sourceOver, fraction: 1.0)
    }

    let w = bounds.width
    let h = bounds.height
    guard w > 0, h > 0 else { return }

    let barHeight = max(10, (h * 0.115).rounded())
    let marginX = (w * 0.085).rounded()
    let barRect = NSRect(
      x: marginX,
      y: (h * 0.075).rounded(),
      width: max(barHeight, w - marginX * 2),
      height: barHeight
    )
    let radius = barHeight / 2

    NSGraphicsContext.saveGraphicsState()
    let trackPath = NSBezierPath(roundedRect: barRect, xRadius: radius, yRadius: radius)
    NSColor.black.withAlphaComponent(0.66).setFill()
    trackPath.fill()

    NSColor.white.withAlphaComponent(0.28).setStroke()
    trackPath.lineWidth = max(1.0, (h * 0.012).rounded(.up))
    trackPath.stroke()

    let inset = max(1.5, (barHeight * 0.16).rounded())
    let innerTrack = barRect.insetBy(dx: inset, dy: inset)
    let clamped = min(max(progress, 0), 1)
    if clamped > 0.002, innerTrack.width > 0, innerTrack.height > 0 {
      let fillWidth = max(innerTrack.height, innerTrack.width * CGFloat(clamped))
      let fillRect = NSRect(
        x: innerTrack.minX,
        y: innerTrack.minY,
        width: min(fillWidth, innerTrack.width),
        height: innerTrack.height
      )
      let fillRadius = innerTrack.height / 2
      let fillPath = NSBezierPath(roundedRect: fillRect, xRadius: fillRadius, yRadius: fillRadius)
      let startColor = verifying
        ? NSColor(srgbRed: 0.23, green: 0.51, blue: 0.96, alpha: 1)
        : NSColor(srgbRed: 0.08, green: 0.65, blue: 0.85, alpha: 1)
      let endColor = verifying
        ? NSColor(srgbRed: 0.45, green: 0.69, blue: 1.0, alpha: 1)
        : NSColor(srgbRed: 0.42, green: 0.88, blue: 1.0, alpha: 1)
      if let gradient = NSGradient(starting: startColor, ending: endColor) {
        gradient.draw(in: fillPath, angle: 0)
      } else {
        startColor.setFill()
        fillPath.fill()
      }
    }
    NSGraphicsContext.restoreGraphicsState()
  }
}
