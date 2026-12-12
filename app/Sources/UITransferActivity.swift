import Charts
import SwiftUI

struct SpeedGraph: View {
  let series: SpeedSeries
  @Environment(\.uiFontScale) private var fontScale
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  var body: some View {
    if let last = series.samples.last {
      let peakDown = series.samples.reduce(Int64(0)) { max($0, $1.down) }
      VStack(spacing: 8) {
        HStack(spacing: 8) {
          Label(UIFormat.rate(last.down), systemImage: "arrow.down")
            .foregroundStyle(SuimyakuTheme.stream)
            .contentTransition(.numericText())
          if peakDown > 0 {
            Text("最大 \(UIFormat.rate(peakDown))")
              .uiFont(.caption2, monospacedDigit: true)
              .foregroundStyle(.tertiary)
          }
          Spacer()
          Label(UIFormat.rate(last.up), systemImage: "arrow.up")
            .foregroundStyle(.indigo)
            .contentTransition(.numericText())
        }
        .uiFont(.caption, monospacedDigit: true)
        .animation(reduceMotion ? nil : .snappy(duration: 0.25), value: last.id)

        if series.samples.count >= 2 {
          Chart {
            ForEach(series.samples) { sample in
              AreaMark(
                x: .value("時刻", sample.time),
                yStart: .value("基準", 0.0),
                yEnd: .value("下り", Double(sample.down)),
                series: .value("方向", "下り面")
              )
              .interpolationMethod(.catmullRom)
              .foregroundStyle(
                LinearGradient(
                  colors: [SuimyakuTheme.stream.opacity(0.28), SuimyakuTheme.stream.opacity(0.02)],
                  startPoint: .top, endPoint: .bottom
                )
              )

              LineMark(
                x: .value("時刻", sample.time),
                y: .value("下り", Double(sample.down)),
                series: .value("方向", "下り")
              )
              .interpolationMethod(.catmullRom)
              .foregroundStyle(
                LinearGradient(
                  colors: [SuimyakuTheme.stream, SuimyakuTheme.streamHighlight],
                  startPoint: .leading, endPoint: .trailing
                )
              )
              .lineStyle(StrokeStyle(lineWidth: 2, lineCap: .round))
              .accessibilityValue("下り \(UIFormat.rate(sample.down))")

              LineMark(
                x: .value("時刻", sample.time),
                y: .value("上り", Double(sample.up)),
                series: .value("方向", "上り")
              )
              .interpolationMethod(.catmullRom)
              .foregroundStyle(.indigo.opacity(0.85))
              .lineStyle(StrokeStyle(lineWidth: 1.75, lineCap: .round, dash: [4, 3]))
              .accessibilityValue("上り \(UIFormat.rate(sample.up))")
            }

            PointMark(
              x: .value("時刻", last.time),
              y: .value("下り", Double(last.down))
            )
            .symbolSize(84)
            .foregroundStyle(SuimyakuTheme.stream.opacity(0.24))

            PointMark(
              x: .value("時刻", last.time),
              y: .value("下り", Double(last.down))
            )
            .symbolSize(26)
            .foregroundStyle(SuimyakuTheme.streamHighlight)
          }
          .chartYScale(domain: series.rateDomain)
          .chartXScale(domain: last.time.addingTimeInterval(-60)...last.time)
          .chartXAxis(.hidden)
          .chartYAxis {
            AxisMarks(position: .leading, values: .automatic(desiredCount: 3)) { tick in
              AxisGridLine(stroke: StrokeStyle(lineWidth: 0.5, dash: [2, 3]))
              AxisValueLabel {
                if let value = tick.as(Double.self), value >= 0, let n = Int64(exactly: value.rounded()) {
                  Text(UIFormat.rate(n)).uiFont(.caption2, monospacedDigit: true)
                }
              }
            }
          }
          .frame(height: 98 * fontScale)
          .accessibilityLabel("直近60秒の転送速度")
        }
      }
    }
  }
}

/// Lightweight inline waveform for active rows without Swift Charts per-row layout overhead.
struct MiniSparkline: View {
  let samples: [SpeedSeries.Sample]

  var body: some View {
    let recent = Array(samples.suffix(28))
    if recent.count >= 2 {
      Canvas { context, size in
        let peak = max(Double(recent.reduce(Int64(1024)) { max($0, $1.down) }), 1)
        let step = size.width / CGFloat(recent.count - 1)
        var line = Path()
        var area = Path()
        for (idx, sample) in recent.enumerated() {
          let x = CGFloat(idx) * step
          let ratio = min(max(Double(sample.down) / peak, 0), 1)
          let y = size.height - max(1.5, CGFloat(ratio) * (size.height - 2))
          if idx == 0 {
            line.move(to: CGPoint(x: x, y: y))
            area.move(to: CGPoint(x: x, y: size.height))
            area.addLine(to: CGPoint(x: x, y: y))
          } else {
            line.addLine(to: CGPoint(x: x, y: y))
            area.addLine(to: CGPoint(x: x, y: y))
          }
        }
        area.addLine(to: CGPoint(x: size.width, y: size.height))
        area.closeSubpath()

        context.fill(
          area,
          with: .linearGradient(
            Gradient(colors: [SuimyakuTheme.stream.opacity(0.28), SuimyakuTheme.stream.opacity(0.02)]),
            startPoint: .zero,
            endPoint: CGPoint(x: 0, y: size.height)
          )
        )
        context.stroke(
          line,
          with: .color(SuimyakuTheme.stream),
          style: StrokeStyle(lineWidth: 1.5, lineCap: .round, lineJoin: .round)
        )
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
  @State private var confirming = false
  @State private var clearFailed = false

  var body: some View {
    VStack(alignment: .leading, spacing: 12) {
      HStack {
        Text("ダウンロード履歴").uiFont(.title2, weight: .bold)
        Spacer()
        Button("閉じる") { dismiss() }.keyboardShortcut(.cancelAction)
      }
      Text("このMacに直近100件を記録します。所要時間は転送開始の指定から保存までで、待機・一時停止を含みます。")
        .uiFont(.callout).foregroundStyle(.secondary)
        .fixedSize(horizontal: false, vertical: true)
      List(queue.history) { entry in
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
        if queue.history.isEmpty {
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
      Button("履歴を消去…", role: .destructive) { confirming = true }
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
          Text("転送一覧と保存済みファイルは残ります。")
        }
    }
    .padding(20)
    .uiFont(.body)
    .frame(width: 580 + 300 * (fontScale - 1), height: 420 + 200 * (fontScale - 1))
  }
}
