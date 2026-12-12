import QuickLook
import SwiftUI

enum AppBuildInfo {
  static let releases = URL(string: "https://github.com/lero003/suimyaku/releases")!
  static let version = (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String)
    .map { "v" + $0 } ?? "開発版"
  static let goVersion = Bundle.main.infoDictionary?["SuimyakuGoVersion"] as? String ?? "不明"
  static let dependencies: [(name: String, version: String)] = {
    let entries = Bundle.main.infoDictionary?["SuimyakuGoDependencies"] as? [String] ?? []
    return entries.compactMap { entry in
      let fields = entry.split(separator: " ", maxSplits: 1)
      guard fields.count == 2 else { return nil }
      return (String(fields[0]), String(fields[1]))
    }
  }()
}

struct AboutView: View {
  @Environment(\.uiFontScale) private var scale
  @State private var preview: URL?

  var body: some View {
    VStack(spacing: 6) {
      if let icon = appIconImage() {
        Image(nsImage: icon)
          .resizable()
          .scaledToFit()
          .frame(width: 80, height: 80)
          .accessibilityHidden(true)
      }
      Text("Suimyaku").uiFont(.title2, weight: .semibold)
      Text(AppBuildInfo.version)
        .foregroundStyle(.secondary)
        .textSelection(.enabled)

      Form {
        Section("転送エンジン") {
          LabeledContent("Go", value: AppBuildInfo.goVersion)
          ForEach(AppBuildInfo.dependencies, id: \.name) { dependency in
            LabeledContent(dependency.name, value: dependency.version)
              .uiFont(.monoSmall)
              .accessibilityElement(children: .ignore)
              .accessibilityLabel(Text(verbatim: dependency.name))
              .accessibilityValue(Text(verbatim: dependency.version))
          }
        }

        Section {
          if let url = Bundle.main.url(forResource: "ThirdPartyNotices", withExtension: "txt") {
            Button("サードパーティのライセンスを表示") { preview = url }
          } else {
            Text("ライセンス情報が見つかりません。")
              .foregroundStyle(.secondary)
          }
        }
      }
      .formStyle(.grouped)
      .quickLookPreview($preview)
    }
    .uiFont(.callout)
    .frame(width: 450 + 300 * (scale - 1), height: 460 + 240 * (scale - 1))
  }
}
