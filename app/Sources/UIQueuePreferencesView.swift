import SwiftUI

private func parsePrefBandwidth(_ text: String) -> Int? {
  let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
  guard let n = Int(trimmed), (0...1_000_000).contains(n) else { return nil }
  return n
}

extension PeerEncryption {
  var title: String {
    switch self {
    case .enabled: "有効"
    case .required: "必須"
    case .disabled: "無効"
    }
  }

  var explanation: String {
    switch self {
    case .enabled: "MSE/PEを優先し、相手に応じて平文通信も許可します。"
    case .required: "ピアとの接続とデータ転送にMSE/PEを必須とします。接続できる相手が減る場合があります。"
    case .disabled: "ピアとの通信には平文だけを使います。"
    }
  }
}

struct QueuePreferencesView: View {
  let queue: TransferQueue

  @AppStorage("suimyaku.showMenuBar") private var showMenuBar = true
  @AppStorage(AppAppearance.storageKey) private var appearance = AppAppearance.system
  @AppStorage(UIFontScale.storageKey) private var fontScale = 1.0
  @AppStorage(AppCommandsState.suggestClipboardKey) private var suggestClipboardMagnet = false
  @State private var concurrency = 3
  @State private var down = "0"
  @State private var up = "0"
  @State private var useSchedule = false
  @State private var start = "09:00"
  @State private var end = "18:00"
  @State private var daytimeDown = "5120"
  @State private var daytimeUp = "1024"
  @State private var fixedPort = false
  @State private var port = "51413"
  @State private var discovery = true
  @State private var connectionLoad = ConnectionLoad.standard
  @State private var proxyEnabled = false
  @State private var proxyPort = "1080"
  @State private var proxyCheckState: ProxyCheckState = .idle
  @State private var proxyCheckTask: Task<Void, Never>?
  @State private var saveError: String?
  @State private var peerEncryption: PeerEncryption = .enabled

  private enum ProxyCheckState: Equatable {
    case idle
    case checking
    case ok(UInt16)
    case failed(String)
  }

  private var validPort: Int? {
    if proxyEnabled { return queue.settings.basePort ?? 0 }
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

  private var validProxyPort: UInt16? {
    guard proxyEnabled else { return queue.settings.socks5Port }
    guard let port = UInt16(proxyPort.trimmingCharacters(in: .whitespacesAndNewlines)), port > 0 else { return nil }
    return port
  }

  private var changingRoute: Bool {
    queue.settings.socks5Enabled != proxyEnabled || proxyEnabled && validProxyPort != queue.settings.socks5Port
  }

  private var dailyDraft: DailyBandwidth? {
    guard useSchedule, let a = DailyBandwidth.parse(start), let b = DailyBandwidth.parse(end),
      let d = parsePrefBandwidth(daytimeDown), let u = parsePrefBandwidth(daytimeUp) else { return nil }
    let daily = DailyBandwidth(start: a, end: b, downKiB: d, upKiB: u)
    return daily.valid ? daily : nil
  }

  private var networkDraft: QueueSettings? {
    guard let d = parsePrefBandwidth(down), let u = parsePrefBandwidth(up), let p = validPort,
      let socksPort = validProxyPort, !useSchedule || dailyDraft != nil else { return nil }
    var draft = queue.settings
    draft.basePort = p == 0 ? nil : p
    draft.downKiB = d
    draft.upKiB = u
    draft.daily = dailyDraft
    if !proxyEnabled { draft.discovery = discovery }
    draft.peerEncryption = peerEncryption
    draft.connectionLoad = connectionLoad
    draft.socks5Enabled = proxyEnabled
    draft.socks5Port = socksPort
    return draft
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
    .onDisappear { cancelProxyCheck() }
    .onChange(of: proxyPort) { _, _ in cancelProxyCheck() }
    .onChange(of: proxyEnabled) { _, _ in cancelProxyCheck() }
    .onChange(of: queue.settings.downKiB) { _, value in down = String(value) }
    .onChange(of: queue.settings.upKiB) { _, value in up = String(value) }
    .alert("設定を変更できません", isPresented: Binding(
      get: { saveError != nil }, set: { if !$0 { saveError = nil } }
    )) {
      Button("閉じる") {}
    } message: {
      Text(saveError ?? "")
    }
  }

  private var generalTab: some View {
    let scalePercent = Int((UIFontScale.clamp(fontScale) * 100).rounded())
    return Form {
      Section("表示") {
        Picker("テーマ", selection: $appearance) {
          ForEach(AppAppearance.allCases, id: \.self) { value in
            Text(value.title).tag(value)
          }
        }
        .onChange(of: appearance) { _, value in value.apply() }

        VStack(alignment: .leading, spacing: 8) {
          HStack {
            Text("文字サイズ")
            Spacer()
            Text("\(scalePercent)%")
              .uiFont(.callout, weight: .semibold, monospacedDigit: true)
              .foregroundStyle(SuimyakuTheme.streamText)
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
        Toggle("省電力表示", isOn: Binding(
          get: { queue.settings.reduceUpdates },
          set: { value in
            var draft = queue.settings
            draft.reduceUpdates = value
            applySettings(draft)
          }
        ))
        Text("表示中の速度・進捗の更新を約2秒ごとに抑えます。通信、検証、保存は通常どおり続きます。")
          .uiFont(.caption).foregroundStyle(.secondary)
        Toggle("クリップボードのMagnetリンクを提案", isOn: $suggestClipboardMagnet)
        Text("メインウィンドウがアクティブになるとクリップボードのテキストを確認します。提案だけでは通信しません。")
          .uiFont(.caption)
          .foregroundStyle(.secondary)
          .fixedSize(horizontal: false, vertical: true)
        Toggle("メニューバーにアイコンを表示", isOn: $showMenuBar)
        Text("アイコンをクリックすると、転送速度を確認できます。")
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
              applySettings(updated)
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
          Text("同時転送数を変更するとシードは停止し、予約は解除されます。")
            .uiFont(.caption)
            .foregroundStyle(.secondary)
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
              applySettings(settings)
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
        Section("通信負荷") {
          Picker("接続とファイルの負荷", selection: $connectionLoad) {
            ForEach(ConnectionLoad.allCases, id: \.self) { Text($0.title).tag($0) }
          }.pickerStyle(.segmented)
          Text("次の転送から適用します。「低」は同時に開くファイルを減らします。「高」は検証用のメモリを増やし、下り無制限時に次のデータを早めに要求します。Publicの直接接続で同時に試す接続数は低8・標準16・高25です。Private・SOCKS5の接続枠と帯域上限は変わりません。")
            .uiFont(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }

        Section("全体の帯域上限（0は無制限）") {
          Text("通信中のジョブで分け合い、使われていない帯域をほかのジョブに一時的に割り当てます。")
            .uiFont(.caption)
            .foregroundStyle(.secondary)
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
          Text(UIFormat.bandwidthUnits)
            .uiFont(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }

        Section("時間帯別の帯域上限") {
          Toggle("毎日、指定した時間帯に帯域を絞る", isOn: $useSchedule)
          if useSchedule {
            TextField("開始（24時間制）", text: $start, prompt: Text("09:00"))
            TextField("終了（24時間制）", text: $end, prompt: Text("18:00"))
            TextField("時間帯の下り (KiB/s)", text: $daytimeDown)
            TextField("時間帯の上り (KiB/s)", text: $daytimeUp)
            Text("このMacの時刻で判定します。22:00〜07:00のように日をまたげます。0は追加制限なし。通常の上限と重なる場合は低いほうを使います。")
              .uiFont(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
          }
        }

        Section("SOCKS5（実験機能）") {
          Toggle("転送にローカルプロキシを使う", isOn: $proxyEnabled)
          if proxyEnabled {
            TextField("127.0.0.1 のポート", text: $proxyPort)
            HStack(spacing: 8) {
              Button {
                if let checkedPort = validProxyPort {
                  runProxyCheck(port: checkedPort)
                }
              } label: {
                if proxyCheckState == .checking {
                  HStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text("確認中…")
                  }
                } else {
                  Label("接続テスト", systemImage: "bolt.shield")
                }
              }
              .disabled(validProxyPort == nil || proxyCheckState == .checking)
              Spacer()
              if case .idle = proxyCheckState {
                Text("プロキシ経由でDoH（1.1.1.1 / 1.0.0.1）疎通を確認")
                  .uiFont(.caption)
                  .foregroundStyle(.secondary)
              }
            }
            if case .ok(let checkedPort) = proxyCheckState {
              Label("127.0.0.1:\(checkedPort) 経由でDoH応答を確認しました。", systemImage: "checkmark.circle.fill")
                .uiFont(.caption)
                .foregroundStyle(.green)
                .fixedSize(horizontal: false, vertical: true)
            } else if case .failed(let message) = proxyCheckState {
              Label(message, systemImage: "exclamationmark.triangle.fill")
                .uiFont(.caption)
                .foregroundStyle(.red)
                .fixedSize(horizontal: false, vertical: true)
            }
            Text("認証不要のSOCKS5サーバーが必要です。トラッカーの名前はプロキシ経由でCloudflareのDNS over HTTPS（1.1.1.1 / 1.0.0.1）に問い合わせます。")
              .uiFont(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Text("HTTP(S)トラッカーと発信TCPのみ。UDP・DHT・PEX・着信は停止します。失敗時は直接接続に戻りません。匿名性は保証されません。")
              .uiFont(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
          } else if queue.settings.socks5Enabled {
            Text("オフにすると次回の転送は直接接続になり、相手にIPアドレスが伝わります。")
              .uiFont(.caption).foregroundStyle(.orange)
          }
        }

        Section("ピア通信の暗号化（MSE/PE）") {
          Picker("暗号化", selection: $peerEncryption) {
            ForEach(PeerEncryption.allCases, id: \.self) { mode in
              Text(mode.title).tag(mode)
            }
          }
          .pickerStyle(.segmented)
          .labelsHidden()
          .accessibilityLabel("ピア通信の暗号化")
          Text(peerEncryption.explanation)
            .uiFont(.callout)
            .fixedSize(horizontal: false, vertical: true)
          Text("MSE/PEはIPアドレスを隠しません。トラッカーやDHTの通信は対象外です。")
            .uiFont(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
        }

        if !proxyEnabled {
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
      }
      .formStyle(.grouped)

      Divider()
      HStack {
        if validProxyPort == nil {
          Text("SOCKS5のポートは1〜65535の整数で指定してください。")
            .uiFont(.caption).foregroundStyle(.red)
        } else if changingRoute && queue.hasWorkers {
          Text("SOCKS5を変更するには全ジョブの停止を待ってください。")
            .uiFont(.caption).foregroundStyle(.orange)
        } else if validPort == nil {
          Text("開始ポートは1024〜\(maximumNetworkPort)の整数で指定してください。")
            .uiFont(.caption)
            .foregroundStyle(.red)
        } else if useSchedule && dailyDraft == nil {
          Text("異なる開始・終了時刻（例 09:00）と上下の整数値を入力し、片方以上を1〜1,000,000にしてください。")
            .uiFont(.caption).foregroundStyle(.red)
        } else if networkDraft == nil {
          Text("帯域上限は0〜1,000,000 KiB/sの整数で指定してください。")
            .uiFont(.caption)
            .foregroundStyle(.red)
        } else if hasNetworkChanges && queue.hasWorkers {
          Label(networkDraft?.requiresReconnect(from: queue.settings) == true
            ? "受信は再接続し、シードと予約は停止します"
            : "帯域上限は転送を止めずに反映されます", systemImage: "info.circle")
            .uiFont(.caption)
            .foregroundStyle(.secondary)
        } else {
          Text("暗号化・ピア探索・ポートの変更時は再接続します。")
            .uiFont(.caption)
            .foregroundStyle(.secondary)
        }
        Spacer()
        Button("適用") {
          if let networkDraft {
            applySettings(networkDraft)
            syncNetworkFromQueue()
          }
        }
          .buttonStyle(.borderedProminent)
          .tint(SuimyakuTheme.stream)
          .disabled(!hasNetworkChanges || (changingRoute && queue.hasWorkers))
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
    Form {
      Section("アプリの更新") {
        LabeledContent("起動中のバージョン", value: AppBuildInfo.version)
        Link("最新バージョンを確認", destination: AppBuildInfo.releases.appending(path: "latest"))
        Link("すべてのリリースを見る", destination: AppBuildInfo.releases)
        Text("ブラウザでGitHub Releasesを開きます。自動でダウンロードやインストールは行いません。")
          .uiFont(.caption)
          .foregroundStyle(.secondary)
          .fixedSize(horizontal: false, vertical: true)
      }

      Section("更新方法") {
        Text("新しいバージョンのDMGをダウンロードします。転送と保存が終わったらSuimyakuを終了し、DMGを開いて「アプリケーション」内のSuimyakuを置き換えてください。")
          .fixedSize(horizontal: false, vertical: true)
      }
    }
    .formStyle(.grouped)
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

  private func applySettings(_ settings: QueueSettings) {
    do {
      try queue.applySettings(settings)
    } catch {
      syncFromQueue()
      saveError = error.localizedDescription
    }
  }

  private func syncFromQueue() {
    queue.load()
    concurrency = queue.settings.slots
    syncNetworkFromQueue()
  }

  private func syncNetworkFromQueue() {
    let s = queue.settings
    useSchedule = s.daily != nil
    if let daily = s.daily {
      start = DailyBandwidth.clock(daily.start)
      end = DailyBandwidth.clock(daily.end)
      daytimeDown = String(daily.downKiB)
      daytimeUp = String(daily.upKiB)
    }
    down = String(s.downKiB)
    up = String(s.upKiB)
    if let p = s.basePort {
      fixedPort = true
      port = String(p)
    } else {
      fixedPort = false
      port = "51413"
    }
    proxyEnabled = s.socks5Enabled
    proxyPort = String(s.socks5Port)
    discovery = s.discovery
    peerEncryption = s.peerEncryption
    connectionLoad = s.connectionLoad
  }

  private func runProxyCheck(port: UInt16) {
    proxyCheckTask?.cancel()
    proxyCheckState = .checking
    proxyCheckTask = Task {
      do {
        try await TransferSession.checkProxy(port: port)
        guard !Task.isCancelled else { return }
        proxyCheckState = .ok(port)
      } catch is CancellationError {
        return
      } catch {
        guard !Task.isCancelled else { return }
        proxyCheckState = .failed(error.localizedDescription)
      }
    }
  }

  private func cancelProxyCheck() {
    proxyCheckTask?.cancel()
    proxyCheckTask = nil
    proxyCheckState = .idle
  }

}
