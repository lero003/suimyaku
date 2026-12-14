import AppKit
import SwiftUI

private struct InspectorActionStyle: ButtonStyle {
  @Environment(\.isEnabled) private var enabled

  func makeBody(configuration: Configuration) -> some View {
    configuration.label
      .uiFont(.caption, weight: .medium)
      .foregroundStyle(SuimyakuTheme.streamText)
      .padding(.horizontal, 9)
      .padding(.vertical, 5)
      .background(SuimyakuTheme.stream.opacity(configuration.isPressed ? 0.24 : 0.10),
        in: RoundedRectangle(cornerRadius: 7))
      .overlay {
        RoundedRectangle(cornerRadius: 7).strokeBorder(SuimyakuTheme.streamText.opacity(0.60))
      }
      .contentShape(.rect(cornerRadius: 7))
      .opacity(enabled ? 1 : 0.48)
  }
}

struct TransferInspectorView: View {
  let availableWidth: CGFloat
  let queue: TransferQueue
  let job: TransferJob?
  let metadata: TorrentMetadata?
  let files: [TorrentFile]
  let receipt: ExportReceipt?
  let metadataError: String?
  @Binding var tab: InspectorTab
  @Binding var comparingHash: String
  @Binding var comparingChecksum: String
  private struct ChecksumRequest: Equatable {
    let token: UUID
    let input: String
  }
  @AppStorage("suimyaku.graphSeconds") private var graphSeconds = 60
  @State private var verifiedRequest: ChecksumRequest?
  @State private var verification: ChecksumVerification = .invalid
  let onConfigure: (TransferJob) -> Void
  let onSeed: (TransferJob) -> Void
  let onOpenBandwidth: (TransferJob) -> Void

  @Environment(\.uiFontScale) private var fontScale

  private var minCol: CGFloat { (270 * (1 + (fontScale - 1) * 0.45)).rounded() }
  @AppStorage("suimyaku.inspectorWidth") private var savedWidth = 0.0
  // Restore once per presentation. Feeding every divider drag back into
  // ideal width can cause AppKit to enter a constraint update loop.
  @State private var restoredWidth: CGFloat?
  private var idealCol: CGFloat {
    let standard = (315 * (1 + (fontScale - 1) * 0.5)).rounded()
    let preferred = restoredWidth ?? savedWidth
    return min(max(preferred > 0 ? preferred : standard, minCol), maxCol)
  }
  private var maxCol: CGFloat {
    max(minCol, min(availableWidth, (440 * (1 + (fontScale - 1) * 0.5)).rounded()))
  }

  var body: some View {
    content
      .foregroundStyle(Color(nsColor: .labelColor))
      .onGeometryChange(for: CGFloat.self) { $0.size.width.rounded() } action: { width in
        guard (minCol...maxCol).contains(width) else { return }
        if restoredWidth == nil { restoredWidth = savedWidth }
        guard width != savedWidth, width != maxCol || savedWidth <= maxCol else { return }
        savedWidth = width
      }
      .inspectorColumnWidth(min: minCol, ideal: idealCol, max: maxCol)
  }

  @ViewBuilder
  private var content: some View {
    if let job {
      VStack(spacing: 0) {
        header(for: job)
        Divider()
        tabBar(for: job)
        Divider()
        ScrollView {
          VStack(alignment: .leading, spacing: 14) {
            switch tab {
            case .overview: overviewTab(for: job)
            case .files: filesTab(for: job)
            case .network: networkTab(for: job)
            case .diagnostics: diagnosticsTab(for: job)
            }
          }
          .padding(14)
        }
      }
    } else {
      ContentUnavailableView {
        Label("転送を選択", systemImage: "sidebar.right")
      } description: {
        Text("一覧からジョブを選ぶと、検証フェーズ・InfoHash・ファイル・通信状況を確認できます。")
      }
    }
  }

  private func header(for job: TransferJob) -> some View {
    VStack(alignment: .leading, spacing: 8) {
      Text(job.title)
        .uiFont(.headline)
        .lineLimit(2)
        .textSelection(.enabled)
      HStack(spacing: 6) {
        PhaseBadge(job: job, metrics: queue.metrics[job.id], isActive: queue.isRunning(job.id))
        if let m = metadata, m.hash == job.hash {
          Text(m.isPrivate ? "Private" : "Public")
            .uiFont(.caption2, weight: .medium)
            .foregroundStyle(m.isPrivate ? Color.purple : Color(nsColor: .secondaryLabelColor))
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(
              (m.isPrivate ? Color.purple : Color(nsColor: .secondaryLabelColor)).opacity(0.12), in: Capsule())
        }
        Spacer()
        if job.bookmark != nil {
          Button {
            queue.revealInFinder(job.id)
          } label: {
            Label(job.published ? "Finder" : "保存先", systemImage: "folder")
          }
          .buttonStyle(InspectorActionStyle())
          .help(job.finderAction)
        }
      }
    }
    .padding(14)
  }

  private func tabBar(for job: TransferJob) -> some View {
    let diagCount = job.diagnostics?.count ?? 0
    return Picker("詳細タブ", selection: $tab) {
      ForEach(InspectorTab.allCases) { item in
        if item == .diagnostics && diagCount > 0 {
          Text("\(item.rawValue) (\(diagCount))").tag(item)
        } else {
          Text(item.rawValue).tag(item)
        }
      }
    }
    .labelsHidden()
    .pickerStyle(.segmented)
    .padding(.horizontal, 12)
    .padding(.vertical, 8)
  }

  @ViewBuilder
  private func overviewTab(for job: TransferJob) -> some View {
    if job.phase == .complete && job.published {
      savedOverview(job)
        .id(job.id)
    } else {
      protectionCard(job)
      activityCards(job)
      transferSummary(job)
      hashCard(job)
      if job.published { checksumCard(for: job) }
    }
  }

  private func savedOverview(_ job: TransferJob) -> some View {
    let summary = job.exportSummary ?? receipt?.summary
    return VStack(alignment: .leading, spacing: 14) {
      InspectorCard(title: "保存結果") {
        infoRow("保存容量", UIFormat.bytes(job.total))
        infoRow("保存先", job.destinationName ?? "未選択")
        if let name = job.outputName { infoRow("保存名", name) }
        if let saved = UIFormat.selectionSummary(job) {
          Text(saved + "。シードには全ファイルの保存が必要です。")
            .uiFont(.caption)
            .fixedSize(horizontal: false, vertical: true)
        }
        Divider()
        Label("保存時にTorrentのハッシュと一致", systemImage: "checkmark.shield")
          .uiFont(.callout, weight: .medium)
        if let flags = summary?.quarantineFlags, !flags.isEmpty {
          Label("保存時に検疫属性を確認", systemImage: "checkmark")
            .uiFont(.caption)
        }
        Text("配布元の署名・無害性は未確認です。")
          .uiFont(.caption).foregroundStyle(SuimyakuTheme.supportingText)
        if let message = job.message, !message.isEmpty {
          Text(message).uiFont(.caption).fixedSize(horizontal: false, vertical: true)
        }
        if job.canSeed {
          Divider()
          Button("シードを開始…", systemImage: "arrow.up.circle") { onSeed(job) }
            .buttonStyle(InspectorActionStyle())
            .disabled(queue.isRunning(job.id))
        }
      }
      DisclosureGroup("検証と保存の詳細") {
        VStack(alignment: .leading, spacing: 12) {
          SecurityPipelineView(job: job, exportStage: nil)
          provenanceBadges(summary: summary)
          hashCard(job)
          checksumCard(for: job)
        }
        .padding(.top, 8)
      }
      Divider()
      DisclosureGroup("転送統計と帯域上限") {
        transferSummary(job).padding(.top, 8)
      }
    }
    .uiFont(.callout)
  }

  private func protectionCard(_ job: TransferJob) -> some View {
    InspectorCard(title: "保護・保存フェーズ") {
      SecurityPipelineView(job: job, exportStage: queue.metrics[job.id]?.exportStage)
      if job.phase == .verifying, let stage = queue.metrics[job.id]?.exportStage {
        infoRow("現在の工程", stage.rawValue)
        if let estimate = queue.metrics[job.id]?.saveEstimate {
          TimelineView(.explicit([estimate.sampled, estimate.expires])) { context in
            if context.date < estimate.expires {
              let today = Calendar.current.isDate(estimate.end, inSameDayAs: estimate.sampled)
              let time = estimate.end.formatted(date: today ? .omitted : .numeric, time: .standard)
              infoRow("保存完了の目安", time + "頃")
                .help("直近の書き出しと読み戻しの進み方から推定します。ディスクの同期や保存確定により前後します。")
            }
          }
        }
      }
      if job.published {
        Divider()
        let summary = job.exportSummary ?? receipt?.summary
        VStack(alignment: .leading, spacing: 6) {
          provenanceBadges(summary: summary)
          HStack(alignment: .top, spacing: 6) {
            Image(systemName: "checkmark.seal.fill")
              .foregroundStyle(.green)
              .font(.caption)
              .padding(.top, 1)
            Text("保存時にTorrentのハッシュと一致。配布元の署名・無害性は未確認です。")
              .uiFont(.caption)
              .foregroundStyle(SuimyakuTheme.supportingText)
              .fixedSize(horizontal: false, vertical: true)
          }
        }
      }
    }
  }

  @ViewBuilder
  private func activityCards(_ job: TransferJob) -> some View {
    if let series = queue.speeds[job.id], job.phase == .downloading || job.phase == .seeding {
      InspectorCard(title: "転送速度") {
        Picker("グラフの最大表示期間", selection: $graphSeconds) {
          Text("15秒").tag(15)
          Text("30秒").tag(30)
          Text("60秒").tag(60)
        }.pickerStyle(.segmented).labelsHidden()
        .help("開始直後は記録した時間に合わせて表示範囲が広がります")
        SpeedGraph(series: series.visible(seconds: graphSeconds), seconds: graphSeconds).equatable()
        if job.phase == .downloading, let mean = series.averageDown {
          HStack {
            Text("平均下り（最大30秒）").foregroundStyle(SuimyakuTheme.supportingText)
            Spacer(minLength: 8)
            MetricText(value: UIFormat.rate(mean))
          }
          .uiFont(.caption)
        }
        if let wait = UIFormat.waitSummary(job, queue.metrics[job.id]) {
          Text(wait).uiFont(.caption, monospacedDigit: true)
        } else if let estimate = UIFormat.receptionEstimate(job, series: series) {
          Text("受信完了まで\(estimate)")
            .uiFont(.caption, monospacedDigit: true)
            .fixedSize(horizontal: false, vertical: true)
            .help("直近の平均速度から推定します。受信後の検証と保存は含みません。")
        }
        if let limits = queue.limits(for: job.id) {
          let down = UIFormat.bandwidth(limits.down)
          let up = UIFormat.bandwidth(limits.up)
          infoRow("現在の割り当て", job.phase == .seeding ? "↑ \(up)" : "↓ \(down) · ↑ \(up)")
        }
      }
    }
  }

  private func transferSummary(_ job: TransferJob) -> some View {
    InspectorCard(title: "転送サマリー") {
      if job.phase != .complete {
        infoRow("完了 / 選択容量", UIFormat.byteProgress(job))
        if let summary = UIFormat.selectionSummary(job) { infoRow("部分保存", summary) }
        infoRow("保存先", job.destinationName ?? "未選択")
        if let name = job.outputName { infoRow("保存名", name) }
      }
      if let last = job.lastReceivedAt {
        infoRow("最終受信", last.formatted(date: .numeric, time: .standard))
      }
      infoRow("受信合計", UIFormat.bytes(job.downloaded))
      infoRow("送信合計", UIFormat.bytes(job.uploaded))
      let down = job.downLimit == 0 ? "全体設定" : "\(job.downLimit) KiB/s"
      let up = job.upLimit == 0 ? "全体設定" : "\(job.upLimit) KiB/s"
      HStack {
        Text("帯域上限")
          .uiFont(.caption)
          .foregroundStyle(SuimyakuTheme.supportingText)
        Spacer()
        Text(job.published ? "↑ \(up)" : "↓ \(down) · ↑ \(up)")
          .uiFont(.caption, monospacedDigit: true)
        Button("変更") { onOpenBandwidth(job) }
          .buttonStyle(.borderless)
          .uiFont(.caption)
      }
      if job.phase == .configure || ((job.phase == .failed || job.waitingForVolume == true)
          && job.magnet == nil && !job.published) {
        Divider()
        Button {
          onConfigure(job)
        } label: {
          Label("ファイルと保存先を選ぶ…", systemImage: "folder.badge.gearshape")
            .frame(maxWidth: .infinity)
        }
        .buttonStyle(.borderedProminent)
        .tint(SuimyakuTheme.stream)
        .controlSize(.small)
      }
    }
  }

  private func hashValue(_ hash: String) -> some View {
    InfoHashText(hash: hash)
      .padding(6)
      .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 6))
  }

  private func hashCard(_ job: TransferJob) -> some View {
    let matching = metadata?.hash == job.hash ? metadata : nil
    let hybridV2 = job.hybridV2Hash ?? (matching?.isV2Only == false ? matching?.v2Hash : nil)
    return InspectorCard(title: "InfoHash 照合") {
      VStack(alignment: .leading, spacing: 6) {
        HStack {
          Text(job.hash.utf8.count == 64 ? "v2 InfoHash" : "v1 InfoHash")
            .uiFont(.caption2, weight: .semibold)
            .foregroundStyle(SuimyakuTheme.supportingText)
          Spacer()
          CopyFeedbackButton(title: "コピー", value: job.hash, compact: true)
        }
        hashValue(job.hash)

        if let v2 = hybridV2 {
          HStack {
            Text("v2 InfoHash")
              .uiFont(.caption2, weight: .semibold)
              .foregroundStyle(SuimyakuTheme.supportingText)
            Spacer()
            CopyFeedbackButton(title: "コピー", value: v2, compact: true)
          }
          .padding(.top, 4)
          if job.magnet != nil {
            Text("Magnetに指定された値です。メタデータの取得後に照合します。")
              .uiFont(.caption2).foregroundStyle(SuimyakuTheme.supportingText)
          } else if let m = matching, m.v2Hash == v2 {
            Text(m.hasV2PieceHashes
              ? "hybrid · 受信中にv1とv2を検証します。"
              : "hybrid · ピース層がないためv1で受信し、保存前にv2も検証します。")
              .uiFont(.caption2)
              .foregroundStyle(SuimyakuTheme.supportingText)
              .fixedSize(horizontal: false, vertical: true)
          }
          hashValue(v2)
        }

        Divider().padding(.vertical, 2)

        TextField("配布元のInfoHashを貼り付け", text: $comparingHash)
          .textFieldStyle(.roundedBorder)
          .uiFont(.mono)
        let trimmed = comparingHash.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if !trimmed.isEmpty {
          let v1Match = job.hash.utf8.count == 40 && trimmed == job.hash
          let v2Match = (job.v2Identity ?? hybridV2) == trimmed
          HStack(spacing: 5) {
            Image(systemName: (v1Match || v2Match) ? "checkmark.circle.fill" : "xmark.circle.fill")
            Text(v1Match ? "v1 InfoHash と一致" : (v2Match ? "v2 InfoHash と一致" : "一致しません"))
          }
          .uiFont(.caption, weight: .medium)
          .foregroundStyle((v1Match || v2Match) ? Color.green : Color.red)
        }
      }
    }
  }

  @ViewBuilder
  private func provenanceBadges(summary: ExportSummary?) -> some View {
    if let summary {
      VStack(alignment: .leading, spacing: 4) {
        provenanceChip(
          summary.method.label,
          symbol: summary.method == .cloned ? "doc.on.doc.fill" : "arrow.right.doc.on.clipboard",
          color: summary.method == .cloned ? SuimyakuTheme.stream : .secondary
        )
        if let flags = summary.quarantineFlags {
          provenanceChip("保存時の検疫 \(flags)", symbol: "checkmark.shield.fill", color: .green)
        }
      }
    }
    if let receipt, !receipt.digests.isEmpty {
      provenanceChip("保存時のSHA-256読み戻し一致", symbol: "checkmark.seal.fill", color: .green)
    }
  }

  private func provenanceChip(_ text: String, symbol: String, color: Color) -> some View {
    Label(text, systemImage: symbol)
      .uiFont(.caption2, weight: .medium, monospacedDigit: true)
      .foregroundStyle(.primary)
      .padding(.horizontal, 6)
      .padding(.vertical, 2.5)
      .background(color.opacity(0.11), in: Capsule())
  }

  @ViewBuilder
  private func checksumCard(for job: TransferJob) -> some View {
    InspectorCard(title: "出力ファイル SHA-256 照合") {
      if let receipt, !receipt.digests.isEmpty {
        VStack(alignment: .leading, spacing: 6) {
          if receipt.digests.count == 1, let entry = receipt.digests.first {
            HStack {
              Text("保存時 SHA-256")
                .uiFont(.caption2, weight: .semibold)
                .foregroundStyle(SuimyakuTheme.supportingText)
              Spacer()
              CopyFeedbackButton(title: "コピー", value: entry.value, compact: true)
            }
            Text(entry.value)
              .uiFont(.monoSmall)
              .textSelection(.enabled)
              .frame(maxWidth: .infinity, alignment: .leading)
              .padding(6)
              .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 6))
          } else {
            HStack {
              Text("\(receipt.digests.count)ファイルの SHA-256 を記録済")
                .uiFont(.caption)
                .foregroundStyle(SuimyakuTheme.supportingText)
              Spacer()
              Button("ファイル一覧で見る") { tab = .files }
                .buttonStyle(.borderless)
                .uiFont(.caption)
            }
          }

          Divider().padding(.vertical, 2)

          let request = ChecksumRequest(token: receipt.token, input: comparingChecksum)
          TextField("配布元のSHA-256またはSHA256SUMSを貼り付け", text: $comparingChecksum, axis: .vertical)
            .lineLimit(1...5)
            .textFieldStyle(.roundedBorder)
            .uiFont(.monoSmall)
            .task(id: request) {
              verifiedRequest = nil
              guard !request.input.isEmpty else { return }
              do {
                try await Task.sleep(for: .milliseconds(150))
                let result = try await BlockingIO.run { [files] _ in
                  ChecksumVerification.verify(input: request.input, receipt: receipt, files: files,
                    outputName: job.outputName)
                }
                try Task.checkCancellation()
                verification = result
                verifiedRequest = request
              } catch { return }
            }
          Text("保存時の記録と照合します。現在のファイルの確認には「再ハッシュ」を使ってください。")
            .uiFont(.caption2)
            .foregroundStyle(SuimyakuTheme.supportingText)
            .fixedSize(horizontal: false, vertical: true)
          if verifiedRequest == request {
            switch verification {
            case .matched(let hits):
              VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 5) {
                  Image(systemName: "checkmark.circle.fill")
                  Text("保存した\(receipt.digests.count)件のうち\(hits.count)件で一致")
                }
                .uiFont(.caption, weight: .medium)
                .foregroundStyle(.green)
                ForEach(hits.prefix(3)) { hit in
                  Text(hit.path)
                    .uiFont(.caption2)
                    .foregroundStyle(SuimyakuTheme.supportingText)
                    .lineLimit(1)
                    .truncationMode(.middle)
                }
              }
            case .mismatch(let path, _, _):
              HStack(alignment: .top, spacing: 5) {
                Image(systemName: "xmark.octagon.fill")
                Text("\(path) の SHA-256 が一致しません")
                  .fixedSize(horizontal: false, vertical: true)
              }
              .uiFont(.caption, weight: .medium)
              .foregroundStyle(.red)
            case .ambiguous(let name):
              Text("「\(name)」は複数あります。フォルダを含むパスで照合してください。")
                .uiFont(.caption)
                .foregroundStyle(.orange)
            case .noMatch:
              HStack(spacing: 5) {
                Image(systemName: "xmark.circle.fill")
                Text("該当する保存ファイルがありません。ファイル名やSHA-256を確認してください。")
              }
              .uiFont(.caption, weight: .medium)
              .foregroundStyle(.red)
            case .invalid:
              HStack(spacing: 5) {
                Image(systemName: "exclamationmark.circle")
                Text("64桁のSHA-256、または SHA256SUMS の行を貼り付けてください")
              }
              .uiFont(.caption)
              .foregroundStyle(.orange)
            }
          }
        }
      } else {
        Text("保存時の検証記録を読み込めないため照合できません。")
          .uiFont(.caption)
          .foregroundStyle(SuimyakuTheme.supportingText)
      }
    }
  }

  @ViewBuilder
  private func filesTab(for job: TransferJob) -> some View {
    if let m = metadata, m.hash == job.hash {
      InspectorCard(title: "選択ファイル (\(job.selected.count) / \(files.count))") {
        LazyVStack(alignment: .leading, spacing: 7) {
          ForEach(files) { file in
            let chosen = job.selected.contains(file.id)
            HStack(spacing: 8) {
              Image(systemName: chosen ? "checkmark.circle.fill" : "circle")
                .uiFont(.caption)
                .foregroundStyle(chosen ? SuimyakuTheme.stream : .secondary.opacity(0.45))
              Image(systemName: UIFormat.fileSymbol(for: file.path))
                .uiFont(.caption)
                .foregroundStyle(SuimyakuTheme.supportingText)
              VStack(alignment: .leading, spacing: 1) {
                Text(file.components.last ?? file.path)
                  .uiFont(.caption, weight: chosen ? .medium : .regular)
                  .lineLimit(1)
                  .truncationMode(.middle)
                if file.components.count > 1 {
                  Text(file.components.dropLast().joined(separator: "/"))
                    .uiFont(.caption2)
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
                    .truncationMode(.head)
                }
              }
              Spacer(minLength: 4)
              if let digest = receipt?.digests[file.id] {
                CopyFeedbackButton(title: "SHA-256", value: digest, compact: true)
              }
              Text(UIFormat.bytes(file.length))
                .uiFont(.caption2, monospacedDigit: true)
                .foregroundStyle(SuimyakuTheme.supportingText)
            }
            .opacity(chosen ? 1 : 0.5)
            .overlay(alignment: .bottom) {
              if file.id != files.last?.id { Divider().offset(y: 3) }
            }
          }
        }
      }
    } else if job.magnet != nil {
      InspectorCard(title: "ファイル一覧") {
        Text("Magnetからメタデータを取得すると、ここにファイル一覧が表示されます。")
          .uiFont(.caption)
          .foregroundStyle(SuimyakuTheme.supportingText)
      }
    } else if let metadataError {
      InspectorCard(title: "ファイル一覧を読み込めません") {
        Text(metadataError)
          .uiFont(.caption)
          .foregroundStyle(SuimyakuTheme.supportingText)
      }
    } else {
      ProgressView("メタデータを読み込み中…")
        .frame(maxWidth: .infinity)
        .padding(.top, 24)
    }
  }

  @ViewBuilder
  private func networkTab(for job: TransferJob) -> some View {
    let m = queue.metrics[job.id]
    InspectorCard(title: "通信保護ポリシー") {
      policyChip(queue.settings.socks5Enabled
        ? "SOCKS5（実験）127.0.0.1:\(queue.settings.socks5Port) · 発信TCPのみ"
        : "通常接続（外向きIP公開）", symbol: "network")
      policyChip("MSE/PE 設定　\(queue.settings.peerEncryption.title)", symbol: "slider.horizontal.3")
      policyChip("UPnP / NAT-PMP / LPD 無効", symbol: "shield.lefthalf.filled")
      policyChip("Webseed / WebTorrent 無効 · SSRF遮断", symbol: "lock.shield")
      if let meta = metadata, meta.hash == job.hash, meta.isPrivate {
        policyChip("Private厳格モード（指定トラッカーのみ）", symbol: "hand.raised.fill")
      }
    }

    if let data = m?.performance {
      NetworkPerformanceCard(data: data, seeding: job.published)
    }

    InspectorCard(title: "接続ピア (\(m?.peers ?? 0))") {
      let addresses = m?.peerAddresses ?? []
      if addresses.isEmpty {
        Text((m?.peers ?? 0) > 0 ? "ピアの情報を取得中です。" : (queue.isRunning(job.id) ? "接続中のピアはありません。" : "転送停止中"))
          .uiFont(.caption)
          .foregroundStyle(SuimyakuTheme.supportingText)
      } else {
        ForEach(addresses, id: \.self) { addr in
          Text(addr)
            .uiFont(.mono)
            .textSelection(.enabled)
        }
      }
    }

    InspectorCard(title: "トラッカー（ホスト名のみ表示）") {
      if let active = m?.trackerHost, !active.isEmpty {
        HStack {
          Image(systemName: "dot.radiowaves.left.and.right")
            .foregroundStyle(SuimyakuTheme.stream)
            .uiFont(.caption)
          Text(active)
            .uiFont(.caption, weight: .medium)
          Spacer()
          Text("使用中")
            .uiFont(.caption2)
            .foregroundStyle(SuimyakuTheme.stream)
        }
        Divider()
      }
      if let meta = metadata, meta.hash == job.hash {
        let hosts = Array(
          Set(meta.trackers.flatMap { $0 }.compactMap { URL(string: $0)?.host })
        ).sorted().prefix(32)
        if hosts.isEmpty {
          Text("指定トラッカーはありません。")
            .uiFont(.caption)
            .foregroundStyle(SuimyakuTheme.supportingText)
        } else {
          ForEach(Array(hosts), id: \.self) { host in
            Text(host)
              .uiFont(.mono)
              .foregroundStyle(SuimyakuTheme.supportingText)
              .lineLimit(1)
              .truncationMode(.middle)
          }
        }
      } else {
        Text("メタデータ読み込み後に表示されます。")
          .uiFont(.caption)
          .foregroundStyle(SuimyakuTheme.supportingText)
      }
    }
  }

  @ViewBuilder
  private func diagnosticsTab(for job: TransferJob) -> some View {
    let history = job.diagnostics ?? []
    InspectorCard(title: "診断履歴（マスク済 · 直近16件）") {
      if history.isEmpty {
        HStack(spacing: 6) {
          Image(systemName: "checkmark.circle")
            .foregroundStyle(.green)
          Text("記録されたエラー履歴はありません。")
            .uiFont(.caption)
            .foregroundStyle(SuimyakuTheme.supportingText)
        }
      } else {
        HStack {
          Text("\(history.count)件の記録")
            .uiFont(.caption)
            .foregroundStyle(SuimyakuTheme.supportingText)
          Spacer()
          CopyFeedbackButton(
            title: "すべてコピー",
            value: job.diagnosticText,
            compact: true
          )
        }
        Divider()
        ForEach(Array(history.reversed().enumerated()), id: \.offset) { _, entry in
          Text(entry)
            .uiFont(.monoSmall)
            .textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(6)
            .background(Color.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 6))
        }
      }
      Text("パス・トラッカーのクエリ・ピアIPは記録されません。")
        .uiFont(.caption2)
        .foregroundStyle(.tertiary)
        .padding(.top, 2)
    }
  }

  private func infoRow(_ label: String, _ value: String) -> some View {
    HStack(alignment: .firstTextBaseline) {
      Text(label)
        .uiFont(.caption)
        .foregroundStyle(SuimyakuTheme.supportingText)
      Spacer(minLength: 8)
      Text(value)
        .uiFont(.caption, monospacedDigit: true)
        .multilineTextAlignment(.trailing)
        .lineLimit(1)
        .truncationMode(.middle)
    }
  }

  private func policyChip(_ text: String, symbol: String) -> some View {
    HStack(spacing: 6) {
      Image(systemName: symbol)
        .uiFont(.caption)
        .foregroundStyle(SuimyakuTheme.stream)
        .frame(width: 14)
      Text(text)
        .uiFont(.caption)
        .foregroundStyle(SuimyakuTheme.supportingText)
    }
  }
}

private struct InspectorCard<Content: View>: View {
  let title: String
  @ViewBuilder let content: Content

  var body: some View {
    VStack(alignment: .leading, spacing: 8) {
      Text(title)
        .uiFont(.caption, weight: .semibold)
        .foregroundStyle(SuimyakuTheme.supportingText)
      VStack(alignment: .leading, spacing: 7) {
        content
      }
      .padding(10)
      .frame(maxWidth: .infinity, alignment: .leading)
      .background(
        Color(nsColor: .controlBackgroundColor),
        in: RoundedRectangle(cornerRadius: 8, style: .continuous)
      )
      .overlay(
        RoundedRectangle(cornerRadius: 8, style: .continuous)
          .strokeBorder(Color.primary.opacity(0.07), lineWidth: 1)
      )
    }
  }
}

struct NetworkPerformanceCard: View {
  let data: WorkerPerformance
  let seeding: Bool

  private func limit(_ n: Int64) -> String {
    UIFormat.bandwidth(Int(clamping: n))
  }

  var body: some View {
    InspectorCard(title: "通信の実測値") {
      VStack(alignment: .leading, spacing: 5) {
        if !seeding { Text("適用中の下り上限　\(limit(data.Down))") }
        Text("適用中の上り上限　\(limit(data.Up))")
        Text("試行中 \(data.Dialing)　候補 \(data.Pending)　受信元 \(data.Sending)")
          .help("前回の計測から新たに有用なデータを受信した接続数です。初回は0です。")
        Text("TCP \(data.TCP)　uTP \(data.UTP)")
        Text("トラッカー \(data.Tracker)　DHT \(data.DHT)　PEX \(data.PEX)")
        Text("着信 \(data.Incoming)　その他 \(data.Other)")
        Text("検証中 \(data.Hashing)　検証待ち \(data.HashQueue)")
        if !seeding, let window = data.Window, let used = window.used {
          Divider()
          Text("未検証枠　\(used) / \(window.Slots) ブロック")
          ProgressView(value: Double(used), total: Double(window.Slots))
            .tint(SuimyakuTheme.stream)
            .accessibilityLabel("未検証枠の使用率")
            .help("検証前の受信済みブロックと、要求を出して応答を待つブロックの合計です。")
          Text("検証前 \(window.Dirty)　要求中 \(window.Requested)")
          Text("必要なデータを持つピア").foregroundStyle(SuimyakuTheme.supportingText)
          Text("送信許可あり \(window.Ready)　許可待ち \(window.Choked)")
            .help("必要なデータを持つピアのうち、要求を許可している接続と許可待ちの接続です。許可されてもデータが届くとは限りません。")
          if window.Ready == 0 && window.Choked > 0 && window.Requested == 0 {
            Text("接続先からの送信許可を待っています。").foregroundStyle(SuimyakuTheme.supportingText)
          }
        }
        Divider()
        Text("表示中の累計").foregroundStyle(SuimyakuTheme.supportingText)
        Text("発信失敗 \(data.Failures)　宛先拒否 \(data.Denied)")
        Text("ポリシー経由の接続タイムアウト \(data.Timeouts)")
        if !seeding {
          Text("FD 再利用 \(data.Hits)　取得 \(data.Misses)")
          Text("FD取得 \(data.BrokerUS / 1000) ms　順番待ち \(data.QueueUS / 1000) ms")
          Text("キャッシュのロック待ち \(data.LockUS / 1000) ms")
          Text("読込 \(data.ReadBytes / 1024) KiB・\(data.ReadUS / 1000) ms")
          Text("書込 \(data.WriteBytes / 1024) KiB・\(data.WriteUS / 1000) ms")
        }
      }
      .uiFont(.caption)
      .monospacedDigit()
      .fixedSize(horizontal: false, vertical: true)
    }
  }
}
