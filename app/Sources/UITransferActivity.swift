import Accessibility
import SwiftUI

struct SpeedGraph: View, Equatable {
  nonisolated static func == (lhs: Self, rhs: Self) -> Bool { lhs.seconds == rhs.seconds && lhs.series == rhs.series }

  let series: SpeedSeries
  var seconds = 60
  @Environment(\.uiFontScale) private var fontScale

  // The selected period is an upper bound. Start with five seconds and
  // expand the axis as history arrives, including after a wake or restart.
  var plotSeconds: Int? {
    guard let start = series.samples.first, let end = series.samples.last else { return nil }
    let span = end.time.timeIntervalSince(start.time)
    guard span >= 1 else { return nil }
    return min(seconds, max(5, Int(ceil(span))))
  }

  var body: some View {
    if let last = series.samples.last {
      let peakDown = series.samples.reduce(Int64(0)) { max($0, $1.down) }
      let peakUp = series.samples.reduce(Int64(0)) { max($0, $1.up) }
      VStack(spacing: 8) {
        let down = TransferRate(direction: .down, bytes: last.down)
          .foregroundStyle(SuimyakuTheme.stream)
        let up = TransferRate(direction: .up, bytes: last.up)
          .foregroundStyle(.indigo)
        let peak = MetricText(value: "最大" + (peakDown >= peakUp ? "↓ " : "↑ ") + UIFormat.rate(max(peakDown, peakUp)), sample: "最大↓ 888.8 MB/s")
          .uiFont(.caption2, monospacedDigit: true)
          .foregroundStyle(.secondary)
        ViewThatFits(in: .horizontal) {
          HStack(spacing: 8) {
            down
            peak
            Spacer(minLength: 0)
            up
          }
          VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
              down
              Spacer(minLength: 0)
              up
            }
            peak
          }
        }
        .uiFont(.caption, monospacedDigit: true)

        if let plotSeconds {
          SpeedPlot(samples: series.samples, seconds: plotSeconds, latest: last.time,
            peak: max(1024, peakDown, peakUp), upload: peakUp > peakDown)
            .frame(height: 98 * fontScale)
            .accessibilityLabel("直近\(plotSeconds)秒の転送速度")
            .accessibilityValue("下り \(UIFormat.rate(last.down))、上り \(UIFormat.rate(last.up))、最大下り \(UIFormat.rate(peakDown))、最大上り \(UIFormat.rate(peakUp))")
        }
      }
    }
  }
}

// Keep both graphs as vector paths. A continuously updating Canvas or Chart
// keeps large graphics allocations active even for a 48 × 14 pt sparkline.
struct RateTrace {
  let line: Path
  let area: Path
  let end: CGPoint

  init(_ points: [CGPoint], baseline: CGFloat, smooth: Bool) {
    let start = points.first ?? .zero
    end = points.last ?? start
    var line = Path()
    line.move(to: start)
    var previous = start
    for point in points.dropFirst() {
      if smooth {
        let mid = (point.x + previous.x) / 2
        line.addCurve(to: point, control1: CGPoint(x: mid, y: previous.y), control2: CGPoint(x: mid, y: point.y))
      } else {
        line.addLine(to: point)
      }
      previous = point
    }
    self.line = line
    var area = line
    area.addLine(to: CGPoint(x: end.x, y: baseline))
    area.addLine(to: CGPoint(x: start.x, y: baseline))
    area.closeSubpath()
    self.area = area
  }

  static var fill: LinearGradient {
    LinearGradient(colors: [SuimyakuTheme.stream.opacity(0.28), SuimyakuTheme.stream.opacity(0.02)],
      startPoint: .top, endPoint: .bottom)
  }
}

struct SpeedPlot: View, AXChartDescriptorRepresentable {
  let samples: [SpeedSeries.Sample]
  let seconds: Int
  let latest: Date
  let peak: Int64
  let upload: Bool
  nonisolated private var ticks: [Int64] { [peak, peak / 2, 0] }

  func trace(_ key: KeyPath<SpeedSeries.Sample, Int64>, size: CGSize) -> RateTrace {
    let width = Double(max(seconds, 1))
    let points = samples.map { sample in
      let x = max(0, 1 + sample.time.timeIntervalSince(latest) / width)
      let y = 1 - Double(sample[keyPath: key]) / Double(peak)
      return CGPoint(x: size.width * x, y: size.height * y)
    }
    return RateTrace(points, baseline: size.height, smooth: true)
  }

  var body: some View {
    HStack(spacing: 6) {
      VStack(alignment: .trailing, spacing: 0) {
        ForEach(ticks, id: \.self) { tick in
          if tick != peak { Spacer(minLength: 0) }
          Text(verbatim: UIFormat.rate(tick)).lineLimit(1)
        }
      }
      .uiFont(.caption2, monospacedDigit: true)
      .foregroundStyle(.secondary)
      .fixedSize(horizontal: true, vertical: false)
      GeometryReader { proxy in
        let size = proxy.size
        let down = trace(\.down, size: size)
        let up = trace(\.up, size: size)
        let marker = upload ? up.end : down.end
        ZStack(alignment: .topLeading) {
          Path { path in
            for y in [0, size.height / 2, size.height] {
              path.move(to: CGPoint(x: 0, y: y))
              path.addLine(to: CGPoint(x: size.width, y: y))
            }
          }
          .stroke(.tertiary, style: StrokeStyle(lineWidth: 0.5, dash: [2, 3]))
          down.area.fill(RateTrace.fill)
          down.line.stroke(SuimyakuTheme.gradient(for: .downloading), style: StrokeStyle(lineWidth: 2, lineCap: .round))
          up.line.stroke(.indigo.opacity(0.85), style: StrokeStyle(lineWidth: 1.75, lineCap: .round, dash: [4, 3]))
          Circle().fill((upload ? Color.indigo : SuimyakuTheme.stream).opacity(0.24))
            .frame(width: 10, height: 10).position(marker)
          Circle().fill(upload ? Color.indigo : SuimyakuTheme.streamHighlight)
            .frame(width: 6, height: 6).position(marker)
        }
      }
      .padding(.vertical, 6)
      .padding(.trailing, 5)
    }
    .accessibilityElement(children: .ignore)
    .accessibilityChartDescriptor(self)
  }

  nonisolated func makeChartDescriptor() -> AXChartDescriptor {
    let time = AXNumericDataAxisDescriptor(title: "時刻", range: -Double(max(seconds, 1))...0,
      gridlinePositions: []) { "\(Int(-$0.rounded()))秒前" }
    let rate = AXNumericDataAxisDescriptor(title: "速度", range: 0...Double(peak),
      gridlinePositions: ticks.reversed().map(Double.init)) { UIFormat.rate(Int64(exactly: $0.rounded()) ?? 0) }
    func series(_ name: String, _ key: KeyPath<SpeedSeries.Sample, Int64>) -> AXDataSeriesDescriptor {
      AXDataSeriesDescriptor(name: name, isContinuous: true, dataPoints: samples.map {
        AXDataPoint(x: $0.time.timeIntervalSince(latest), y: Double($0[keyPath: key]))
      })
    }
    return AXChartDescriptor(title: "転送速度", summary: nil, xAxis: time, yAxis: rate,
      additionalAxes: [], series: [series("下り", \.down), series("上り", \.up)])
  }
}

struct MiniSparkline: View, Equatable {
  let samples: [SpeedSeries.Sample]

  var body: some View {
    let recent = samples.suffix(28)
    if recent.count >= 2 {
      let peak = Double(recent.reduce(Int64(1024)) { max($0, $1.down) })
      let trace = RateTrace(recent.enumerated().map { index, sample in
        CGPoint(x: Double(index) * 48 / Double(recent.count - 1), y: 14 - max(1.5, Double(sample.down) / peak * 12))
      }, baseline: 14, smooth: false)
      ZStack {
        trace.area.fill(RateTrace.fill)
        trace.line.stroke(SuimyakuTheme.stream, style: StrokeStyle(lineWidth: 1.5, lineCap: .round, lineJoin: .round))
      }
      .frame(width: 48, height: 14)
      .accessibilityHidden(true)
    }
  }
}

struct DownloadHistorySheet: View {
  let queue: TransferQueue
  @Environment(\.dismiss) private var dismiss
  @Environment(\.uiFontScale) private var fontScale
  @State private var period = HistoryPeriod.all
  @State private var confirming = false
  @State private var clearFailed = false

  var body: some View {
    VStack(alignment: .leading, spacing: 12) {
      HStack {
        Text("ダウンロード履歴").uiFont(.title2, weight: .bold)
        Spacer()
        Button("閉じる") { dismiss() }.keyboardShortcut(.cancelAction)
      }
      SessionSummary(queue: queue)
      let records = period.entries(queue.history)
      let bytes = records.reduce(Int64(0)) { CapacityForecast.add($0, max(0, $1.bytes)) }
      HStack {
        Picker("期間", selection: $period) {
          ForEach(HistoryPeriod.allCases, id: \.self) { item in Text(item.rawValue).tag(item) }
        }
        .labelsHidden().pickerStyle(.segmented).frame(maxWidth: 270 * fontScale)
        Spacer()
        Text("保存 \(records.count)件 · \(UIFormat.bytes(bytes))")
          .uiFont(.callout, weight: .medium, monospacedDigit: true)
      }
      Text("このMacの直近100件を集計します。所要時間は待機・一時停止を含みます。")
        .uiFont(.callout).foregroundStyle(.secondary)
        .fixedSize(horizontal: false, vertical: true)
      List(records) { entry in
        VStack(alignment: .leading, spacing: 4) {
          HStack {
            Text(entry.name).uiFont(.body).lineLimit(1).truncationMode(.middle)
            Spacer()
            Text(entry.finished, format: .dateTime.year().month().day().hour().minute())
              .uiFont(.caption).fixedSize()
              .foregroundStyle(.secondary)
          }
          HStack {
            Text(UIFormat.bytes(entry.bytes))
            if let seconds = entry.elapsed, let rate = entry.average {
              if seconds < 1 {
                Text("所要時間 1秒未満")
              } else {
                Text("所要時間 \(Duration.seconds(seconds).formatted(.time(pattern: .hourMinuteSecond)))")
              }
              Text("平均 \(UIFormat.rate(rate))")
            }
          }
          .uiFont(.caption, monospacedDigit: true).foregroundStyle(.secondary)
        }
        .padding(.vertical, 4)
      }
      .listStyle(.bordered)
      .overlay {
        if records.isEmpty {
          ContentUnavailableView {
            Label("履歴はありません", systemImage: "clock").uiFont(.headline)
          }
        }
      }
      if clearFailed {
        Text("履歴を消去できませんでした。空き容量とアクセス権を確認し、もう一度お試しください。")
          .uiFont(.callout).foregroundStyle(.red)
          .fixedSize(horizontal: false, vertical: true)
      }
      Button("全履歴を消去…", role: .destructive) { confirming = true }
        .disabled(queue.history.isEmpty)
        .confirmationDialog("履歴をすべて消去しますか？", isPresented: $confirming) {
          Button("履歴を消去", role: .destructive) {
            do {
              try queue.clearHistory()
              clearFailed = false
            } catch {
              clearFailed = true
            }
          }
        } message: {
          Text("表示期間外の履歴も消去します。転送一覧と保存済みファイルは残ります。")
        }
    }
    .padding(20)
    .uiFont(.body)
    .frame(width: 580 + 300 * (fontScale - 1), height: 510 + 220 * (fontScale - 1))
  }
}

private struct SessionSummary: View {
  let queue: TransferQueue

  var body: some View {
    let totals = queue.totals
    VStack(alignment: .leading, spacing: 6) {
      Text("今回の起動中の通信量").uiFont(.caption).foregroundStyle(.secondary)
      HStack(spacing: 12) {
        Label(UIFormat.bytes(totals.down), systemImage: "arrow.down")
          .foregroundStyle(SuimyakuTheme.stream)
        Label(UIFormat.bytes(totals.up), systemImage: "arrow.up")
        Text("うちシード \(UIFormat.bytes(totals.seeded))").foregroundStyle(.secondary)
      }
      .uiFont(.callout, weight: .medium, monospacedDigit: true)
    }
    .frame(maxWidth: .infinity, alignment: .leading)
    .padding(12)
    .background(SuimyakuTheme.stream.opacity(0.07), in: RoundedRectangle(cornerRadius: 10))
    .help("ワーカーから報告された有効な受信量と送信量の合計です。通信制御分は含みません。アプリを終了するとリセットされます。")
  }
}
