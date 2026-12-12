import SwiftUI

private func parsePrefBandwidth(_ text: String) -> Int? {
  let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
  guard let n = Int(trimmed), (0...1_000_000).contains(n) else { return nil }
  return n
}

struct QueuePreferencesView: View {
  let queue: TransferQueue

  @AppStorage("suimyaku.showMenuBar") private var showMenuBar = true
  @AppStorage(UIFontScale.storageKey) private var fontScale = 1.0
  @State private var concurrency = 3
  @State private var down = "0"
  @State private var up = "0"
  @State private var fixedPort = false
  @State private var port = "51413"
  @State private var discovery = true

  private var validPort: Int? {
    if !fixedPort { return 0 }
    let trimmed = port.trimmingCharacters(in: .whitespacesAndNewlines)
    guard let n = Int(trimmed), (1024...maximumNetworkPort).contains(n) else {
      return nil
    }
    return n
  }

  private var maximumNetworkPort: Int {
    QueueSettings.maxFixedBasePort(for: queue.settings.slots)
  }

  private var concurrencyFitsPort: Bool {
    (queue.settings.basePort ?? 0) <= QueueSettings.maxFixedBasePort(for: concurrency)
  }

  private var networkDraft: QueueSettings? {
    guard let d = parsePrefBandwidth(down), let u = parsePrefBandwidth(up), let p = validPort
    else { return nil }
    return QueueSettings(
      concurrency: queue.settings.slots,
      basePort: p == 0 ? nil : p,
      downKiB: d,
      upKiB: u,
      discovery: discovery,
      preventSleep: queue.settings.preventSleep
    )
  }

  private var hasNetworkChanges: Bool {
    guard let draft = networkDraft else { return false }
    return draft != queue.settings
  }

  private var clampedScale: CGFloat {
    CGFloat(UIFontScale.clamp(fontScale))
  }

  var body: some View {
    TabView {
      generalTab
        .tabItem { Label("一般", systemImage: "gearshape") }

      networkTab
        .tabItem { Label("ネットワーク", systemImage: "network") }

      protectionTab
        .tabItem { Label("保護", systemImage: "checkmark.shield") }

      updatesTab
        .tabItem { Label("更新", systemImage: "arrow.triangle.2.circlepath") }
    }
    .frame(
      width: (520 * (1 + (clampedScale - 1) * 0.35)).rounded(),
      height: (430 * (1 + (clampedScale - 1) * 0.35)).rounded()
    )
    .uiFont(.callout)
    .onAppear { syncFromQueue() }
  }

  private var generalTab: some View {
    let scalePercent = Int((UIFontScale.clamp(fontScale) * 100).rounded())
    return Form {
      Section("表示（文字サイズ）") {
        VStack(alignment: .leading, spacing: 8) {
          HStack {
            Text("文字サイズ")
            Spacer()
            Text("\(scalePercent)%")
              .uiFont(.callout, weight: .semibold, monospacedDigit: true)
              .foregroundStyle(SuimyakuTheme.stream)
          }
          Slider(
            value: Binding(
              get: { UIFontScale.clamp(fontScale) },
              set: { newValue in
                let snapped = UIFontScale.clamp(newValue)
                guard snapped != fontScale else { return }
                fontScale = snapped
              }
            ),
            in: UIFontScale.min...UIFontScale.max,
            step: UIFontScale.step
          )
          HStack(spacing: 6) {
            Text("⌘+ / ⌘- / ⌘0 でも変更できます")
              .uiFont(.caption)
              .foregroundStyle(.secondary)
            Spacer()
            scalePresetButton("標準 100%", value: 1.0)
            scalePresetButton("120%", value: 1.2)
            scalePresetButton("大 150%", value: 1.5)
          }
        }
      }

      Section("動作・常駐") {
        NotificationPreference()
        Toggle("メニューバーに常駐してライブ速度を表示", isOn: $showMenuBar)
        Text("ウィンドウを閉じてもメニューバーに残ります。アプリを終了（⌘Q）すると一緒に終了します。")
          .uiFont(.caption)
          .foregroundStyle(.secondary)
        Toggle(
          "転送中のアイドルスリープを抑止",
          isOn: Binding(
            get: { queue.settings.preventSleep },
            set: { newValue in
              guard newValue != queue.settings.preventSleep else { return }
              var updated = queue.settings
              updated.preventSleep = newValue
              queue.applySettings(updated)
            }
          )
        )
      }

      DestinationPreferences()

      Section("同時転送") {
        Stepper(
          "同時転送数: \(concurrency) ジョブ",
          value: $concurrency,
          in: 1...QueueSettings.maxConcurrency
        )
        Text("ジョブごとに独立したGoワーカーを起動します（最大\(QueueSettings.maxConcurrency)枠）。変更後は「適用」を押してください。")
          .uiFont(.caption)
          .foregroundStyle(.secondary)
        if concurrency != queue.settings.slots {
          HStack {
            if !concurrencyFitsPort {
              Text("先にネットワーク設定で開始ポートを\(QueueSettings.maxFixedBasePort(for: concurrency))以下にしてください。")
                .uiFont(.caption)
                .foregroundStyle(.red)
            }
            Spacer()
            Button("同時転送数を適用") {
              var settings = queue.settings
              settings.concurrency = concurrency
              queue.applySettings(settings)
            }
              .buttonStyle(.borderedProminent)
              .tint(SuimyakuTheme.stream)
              .disabled(!concurrencyFitsPort)
          }
        }
      }
    }
    .formStyle(.grouped)
  }

  private var networkTab: some View {
    VStack(spacing: 0) {
      Form {
        Section("全体の帯域上限（0は無制限）") {
          TextField("下り上限 (KiB/s)", text: $down)
          TextField("上り上限 (KiB/s)", text: $up)
          HStack(spacing: 6) {
            Text("プリセット")
              .uiFont(.caption)
              .foregroundStyle(.secondary)
            Spacer()
            presetButton("無制限", d: 0, u: 0)
            presetButton("5 MiB/s", d: 5120, u: 1024)
            presetButton("20 MiB/s", d: 20480, u: 5120)
          }
        }

        Section("ピア接続と待受ポート") {
          Toggle("Public TorrentのDHT・PEXを有効にする", isOn: $discovery)
          Toggle("待受ポートを固定する", isOn: $fixedPort)
          if fixedPort {
            TextField("開始ポート (1024〜\(maximumNetworkPort))", text: $port)
            Text("現在の同時転送数では開始番号から連番で\(queue.settings.slots)ポートを使用します。")
              .uiFont(.caption)
              .foregroundStyle(.secondary)
          }
        }
      }
      .formStyle(.grouped)

      Divider()
      HStack {
        if validPort == nil {
          Text("開始ポートは1024〜\(maximumNetworkPort)の整数で指定してください。")
            .uiFont(.caption)
            .foregroundStyle(.red)
        } else if networkDraft == nil {
          Text("帯域上限は0〜1,000,000 KiB/sの整数で指定してください。")
            .uiFont(.caption)
            .foregroundStyle(.red)
        } else if hasNetworkChanges && queue.hasWorkers {
          Label(networkDraft?.requiresReconnect(from: queue.settings) == true
            ? "接続設定の変更により稼働中の転送が再接続します"
            : "帯域上限は転送を止めずに反映されます", systemImage: "info.circle")
            .uiFont(.caption)
            .foregroundStyle(.secondary)
        } else {
          Text("通常接続では接続先に自分のIPアドレスが公開されます。")
            .uiFont(.caption)
            .foregroundStyle(.secondary)
        }
        Spacer()
        Button("適用") {
          if let networkDraft { queue.applySettings(networkDraft) }
        }
          .buttonStyle(.borderedProminent)
          .tint(SuimyakuTheme.stream)
          .disabled(!hasNetworkChanges)
      }
      .padding(.horizontal, 16)
      .padding(.vertical, 10)
    }
  }

  private var protectionTab: some View {
    Form {
      Section("常に有効な保護機能（変更不可）") {
        guardRow("App Sandbox 2プロセス分離", detail: "担当ジョブで許可された受信ファイルのみアクセス可")
        guardRow("完了後の自動クリーンアップ", detail: "検証・保存成功後にStaging原本を自動削除")
        guardRow("macOS 検疫属性の保持", detail: "保存先ファイルに com.apple.quarantine を確認")
        guardRow("UPnP / NAT-PMP / LPD 無効", detail: "自動ポート開放・LAN探索を行いません")
        guardRow("SSRF・非公開IP遮断", detail: "localhost・LAN・リンクローカル宛先を拒否")
        guardRow("空き容量 2 GiB 確保", detail: "Stagingと保存先それぞれで常時監視")
      }
    }
    .formStyle(.grouped)
  }

  private var updatesTab: some View {
    let info = Bundle.main.infoDictionary
    let appVersion = (info?["CFBundleShortVersionString"] as? String) ?? "開発版"
    let goVersion = (info?["SuimyakuGoVersion"] as? String) ?? "不明"
    let rawDeps = (info?["SuimyakuGoDependencies"] as? [String]) ?? []
    let deps: [(name: String, version: String)] = rawDeps.compactMap { entry in
      let parts = entry.split(separator: " ", maxSplits: 1)
      guard parts.count == 2 else { return nil }
      return (String(parts[0]), String(parts[1]))
    }

    return Form {
      Section("アプリの更新") {
        LabeledContent("起動中のバージョン", value: "v\(appVersion)")
        Link("GitHub Releases で新しいバージョンを確認", destination: URL(string: "https://github.com/lero003/suimyaku/releases")!)
      }

      Section("現在の構成（ビルド時埋め込み）") {
        LabeledContent("Go ツールチェイン", value: goVersion)
        if deps.isEmpty {
          let torrentVersion = (info?["SuimyakuTorrentVersion"] as? String) ?? "不明"
          LabeledContent("github.com/anacrolix/torrent", value: torrentVersion)
        } else {
          ForEach(deps, id: \.name) { dep in
            HStack {
              Text(dep.name)
                .uiFont(.monoSmall)
                .lineLimit(1)
                .truncationMode(.middle)
              Spacer(minLength: 8)
              Text(dep.version)
                .uiFont(.monoSmall)
                .foregroundStyle(.secondary)
            }
          }
        }
      }

      Section("開発者向け · Go 依存モジュールの更新") {
        Text("ソースコードのルートディレクトリで実行します。")
          .uiFont(.caption)
          .foregroundStyle(.secondary)
        commandRow(
          title: "更新候補を確認（変更なし）",
          command: "make check-deps"
        )
        commandRow(
          title: "依存を更新して自動検証",
          command: "make update-deps"
        )
        Text("依存に変更がある場合、既定では `make build check` を実行します。更新や検証に失敗すると go.mod と go.sum を元に戻します。")
          .uiFont(.caption)
          .foregroundStyle(.secondary)
      }
    }
    .formStyle(.grouped)
  }

  private func commandRow(title: String, command: String) -> some View {
    VStack(alignment: .leading, spacing: 5) {
      Text(title)
        .uiFont(.caption, weight: .medium)
      HStack(spacing: 8) {
        Text(command)
          .uiFont(.monoSmall)
          .padding(.horizontal, 8)
          .padding(.vertical, 4)
          .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 5))
        Spacer()
        CopyFeedbackButton(title: "コピー", value: command, compact: true)
      }
    }
    .padding(.vertical, 2)
  }

  private func guardRow(_ title: String, detail: String) -> some View {
    HStack {
      Image(systemName: "checkmark.shield.fill")
        .foregroundStyle(.green)
      VStack(alignment: .leading, spacing: 1) {
        Text(title).uiFont(.callout)
        Text(detail).uiFont(.caption).foregroundStyle(.secondary)
      }
    }
  }

  private func scalePresetButton(_ label: String, value: Double) -> some View {
    let active = abs(UIFontScale.clamp(fontScale) - value) < 0.01
    return Button(label) {
      fontScale = value
    }
    .buttonStyle(.bordered)
    .tint(active ? SuimyakuTheme.stream : nil)
    .controlSize(.mini)
  }

  private func presetButton(_ label: String, d: Int, u: Int) -> some View {
    Button(label) {
      down = String(d)
      up = String(u)
    }
    .buttonStyle(.bordered)
    .controlSize(.mini)
  }

  private func syncFromQueue() {
    queue.load()
    let s = queue.settings
    concurrency = s.slots
    down = String(s.downKiB)
    up = String(s.upKiB)
    if let p = s.basePort {
      fixedPort = true
      port = String(p)
    } else {
      fixedPort = false
      port = "51413"
    }
    discovery = s.discovery
  }

}
