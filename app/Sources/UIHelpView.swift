import SwiftUI

struct SuimyakuHelpView: View {
  @Environment(\.openWindow) private var openWindow

  var body: some View {
    Form {
      Section("最初の転送") {
        topic("Torrentを開く（⌘O）", icon: "doc.badge.plus",
          "共有できる配布物を選んでください。受信中もほかのピアに送信することがあります。ファイルと保存先を選び、「転送を開始」を押します。")
        topic("Magnetを追加する（⌘U）", icon: "link",
          "一部だけ受信するには、追加時に「メタデータ取得後に全ファイルを自動受信」をオフにします。取得後にファイルを選べます。")
        topic("保存結果を確認する（⌘I）", icon: "checkmark.seal",
          "受信が100%になると、検証と保存が始まります。「保存完了」の行を選び、「詳細」→「概要」→「検証と保存の詳細」で保存時のSHA-256を配布元の値と照合できます。")
      }

      Section("一覧の操作") {
        topic("複数の転送をまとめて操作する", icon: "checklist",
          "Shiftクリックで範囲を、⌘クリックで個別の転送を選びます。ツールバーと「転送」メニューから選択分を再開・一時停止できます。Spaceを押すと、選択中の進行中・待機中の転送だけが一時停止します。停止できる転送がなければ、再開可能なものだけが動き出します。")
      }

      Section("困ったとき") {
        topic("Magnetの取得が進まない", icon: "clock",
          "「再検索待ち」は自動で再試行します。同じ配布の完全な.torrentファイルがあれば、転送を選び「Torrentで続行…」から指定すると、保存先を引き継げます。")
        topic("上限より大きな速度が表示される", icon: "speedometer", UIFormat.bandwidthUnits)
        topic("保存できない", icon: "externaldrive.badge.exclamationmark",
          "一覧から削除せず、「詳細」→「診断」で原因を確認します。元のドライブを接続し、空き容量や同名の項目を確認してください。必要に応じて保存先や保存名を変え、「再検証して保存」を押します。")
        topic("途中で止めて、後から再開したい", icon: "pause.circle",
          "「一時停止」で一覧に残します。一覧から削除すると、受信データを残しても再開できません。一時保管場所（Staging）のファイルは検証前なので、直接開いたり変更したりしないでください。")
      }

      Section("問い合わせるとき") {
        Text("「Suimyakuについて」でバージョン情報をコピーできます。転送名、保存先、Magnetリンク、接続先は共有しないでください。")
          .fixedSize(horizontal: false, vertical: true)
        Button("Suimyakuについて") { openWindow(id: "about") }
      }
    }
    .formStyle(.grouped)
    .uiFont(.body)
    .frame(minWidth: 400, minHeight: 340)
  }

  private func topic(_ title: String, icon: String, _ detail: String) -> some View {
    HStack(alignment: .firstTextBaseline, spacing: 10) {
      Image(systemName: icon)
        .foregroundStyle(SuimyakuTheme.streamText)
        .frame(width: 24)
        .accessibilityHidden(true)
      VStack(alignment: .leading, spacing: 4) {
        Text(title).uiFont(.headline).accessibilityAddTraits(.isHeader)
        Text(detail).foregroundStyle(SuimyakuTheme.supportingText)
      }
      .fixedSize(horizontal: false, vertical: true)
    }
    .padding(.vertical, 4)
  }
}
