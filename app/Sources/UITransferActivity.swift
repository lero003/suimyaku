import Charts
import SwiftUI

struct SpeedGraph: View {
  let series: SpeedSeries
  @Environment(\.uiFontScale) private var fontScale

  var body: some View {
    if let last = series.samples.last {
      VStack(spacing: 8) {
        HStack {
          Label(UIFormat.rate(last.down), systemImage: "arrow.down")
            .foregroundStyle(SuimyakuTheme.stream)
          Spacer()
          Label(UIFormat.rate(last.up), systemImage: "arrow.up")
            .foregroundStyle(.indigo)
        }
        .uiFont(.caption, monospacedDigit: true)
        if series.samples.count >= 2 {
          Chart(series.samples) { sample in
            LineMark(x: .value("時刻", sample.time), y: .value("下り", Double(sample.down)),
              series: .value("方向", "下り"))
              .foregroundStyle(SuimyakuTheme.stream)
              .accessibilityValue("下り \(UIFormat.rate(sample.down))")
            LineMark(x: .value("時刻", sample.time), y: .value("上り", Double(sample.up)),
              series: .value("方向", "上り"))
              .foregroundStyle(.indigo)
              .lineStyle(StrokeStyle(lineWidth: 2, dash: [4, 3]))
              .accessibilityValue("上り \(UIFormat.rate(sample.up))")
          }
          .chartYScale(domain: series.rateDomain)
          .chartXScale(domain: last.time.addingTimeInterval(-60)...last.time)
          .chartXAxis(.hidden)
          .chartYAxis {
            AxisMarks(position: .leading, values: .automatic(desiredCount: 3)) { tick in
              AxisGridLine()
              AxisValueLabel {
                if let value = tick.as(Double.self), value >= 0, let n = Int64(exactly: value.rounded()) {
                  Text(UIFormat.rate(n)).uiFont(.caption2, monospacedDigit: true)
                }
              }
            }
          }
          .frame(height: 94 * fontScale)
          .accessibilityLabel("直近60秒の転送速度")
        }
      }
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
