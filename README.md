# Suimyaku

Suimyakuは、受信データを専用の作業領域（Staging）に置き、検証できたファイルを利用者が選んだフォルダに保存するmacOS向けBitTorrentクライアントです。v0.1.0ではv1とhybridのv1互換転送、Magnet、ファイル選択、一時停止・再開、保存後の再ハッシュを使えます。[v0.1.0 リリース](https://github.com/lero003/suimyaku/releases/tag/v0.1.0) ・ [基本仕様書 v1.3](macos_bittorrent_v1_3.md)

## Macにインストールする

Apple Silicon搭載のMac、macOS 14以降に対応しています。ホームは `/Users/<ユーザー名>` に置き、アプリコンテナと同一のAPFSボリュームを使用します。

1. [v0.1.0 の配布ページ](https://github.com/lero003/suimyaku/releases/tag/v0.1.0)から `Suimyaku-0.1.0-macOS-arm64.dmg` をダウンロードします。
2. DMGを開き、`Suimyaku.app` を隣の `Applications` にドラッグします。
3. DMGを取り出し、「アプリケーション」からSuimyakuを開きます。

ダウンロードしたDMGのSHA-256を照合するには、同じ配布ページの `SHA256SUMS` をDMGと同じフォルダに置き、そのフォルダで `shasum -a 256 -c SHA256SUMS` を実行します。

## ソースから起動する

Swift 6対応のXcodeまたはCommand Line Tools、Go 1.27.4以降、Python 3.9以降、makeを使います。リリースの「Source code (zip)」を展開し、そのフォルダで次のコマンドを実行してください。初回ビルドはGoモジュールを取得します。

```sh
make run
```

ビルドした `.build/Suimyaku.app` は開発用のアドホック署名付きで、Finderからも開けます。makeはPATH上のGoと `.build/dev-go/go/bin/go` を順に探します。別の場所に置いた場合は `make GO=/absolute/path/to/go run` で指定できます。

## 最初の転送

1. 「＋」またはドラッグで `.torrent` を開きます。Magnetはリンクボタンから貼り付けます。macOSから渡されたMagnetも同じ確認画面で開きます。
2. 公開配布のMagnetでDHT・PEXを使う場合は「Public TorrentとしてDHT・PEXで検索する」を選びます。Privateまたは出所が不明な場合は指定トラッカーを使います。メタデータを取得すると「ファイル選択待ち」になります。
3. ファイルと保存先を選び、空き容量を確認して「転送を開始」を押します。受信、piece検証、書き出しが終わると、選んだフォルダにファイルが現れます。検証はTorrentが指定した内容との一致を示します。配布元が公表するチェックサムや署名は別途照合できます。
4. 一覧のスイッチで転送を開始・一時停止できます。ツールバーや「転送」メニューからも操作できます。右クリックで再ハッシュ、優先順位、ジョブの帯域を変更できます。「詳細」にはInfoHash、ピア、トラッカー、送受信量を表示します。
5. 保存に成功すると転送が終了し、そのジョブのStagingを自動で削除します。失敗や一時停止では受信済みデータを保持します。完了後の「再ハッシュ」は保存先のファイルを検査します。進捗は一覧の下に表示され、一時停止ボタンで検査を中止できます。失敗の履歴は「詳細」の「診断履歴」から確認・コピーできます。ジョブを一覧から削除しても保存したファイルは残ります。

設定画面（⌘,）では文字サイズ（100%〜150%）、同時転送数（1〜8）、メニューバーへの常駐、上下帯域、待受ポート、公開ピア探索、転送中のアイドルスリープ抑止を変更できます。「更新」タブにはアプリのリリースページ、同梱したGoと直接依存モジュールのバージョン、開発者向けの更新コマンドがあります。通常接続では接続先に自分のIPアドレスが伝わります。

## 作って、触って、直す

```sh
make test             # GoのIPC・ピア転送・Privateトラッカー・Magnet試験
make transfer-checks  # 署名済みのメインとワーカーで部分選択・保存・再開を検証
make check            # 上記と隔離・異常終了のスモーク試験
make volume-checks    # 別APFSへの保存、容量不足、再マウント後の復旧を検証
make check-deps       # Go依存モジュールの更新候補を確認（変更なし）
make update-deps      # Go依存を更新して自動検証（失敗時はgo.mod/go.sumを自動復元）
make run              # 変更をビルドして実機で操作
```

自動試験はローカルのfixtureを使い、公開スウォームの状態に依存しません。実機で更新版を触るときは起動中の開発版を⌘Qで終了してから `make run` を実行します。開発時の確認項目と実施結果は[ロードマップ](docs/roadmap.md)にまとめています。

配布用DMGを作るには、Developer ID Application証明書とApple公証用の認証情報を用意して `NOTARY_PROFILE=<キーチェーンのプロファイル名> make release` を実行します。署名、公証、Gatekeeperの検証が完了すると、バージョン別の `.build/releases/` 配下にApple Silicon用DMGと `SHA256SUMS` が生成されます。

| ディレクトリ | 内容 |
| --- | --- |
| [app/](app/) | SwiftUI、キュー、入力検証、保存処理、署名設定 |
| [worker/](worker/) | Go転送エンジン、通信制限、トラッカー、独立したヘルパーの起動処理 |
| [tests/](tests/)・[scripts/](scripts/) | 署名済みアプリでの転送・隔離・異常終了試験 |
| [docs/](docs/) | [アーキテクチャ](docs/architecture.md)と検証記録 |
| [assets/](assets/) | 仮ロゴ |
| [.github/workflows/](.github/workflows/) | 手動実行（workflow_dispatch）用のmacOS CI |
