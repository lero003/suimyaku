# Suimyaku

Apple Silicon Mac向けのBitTorrentクライアントを開発しています。SwiftUIアプリがユーザー操作と保存確定を担当し、独立したGoワーカーが受信データをStaging（作業用ディレクトリ）に置く構成です。

現在は仕様書v1.3の **Step 1のうち、プロセス間通信と終了処理を試せる開発版** です。アプリの「確認する」を押すと、一時Stagingに固定内容のファイルを1件作り、応答と内容を確認して片付けます。Torrent通信、OSによるワーカー隔離、ユーザー指定先への保存は今後実装します。

## 開発を始める

Apple Silicon Mac、Swift 6対応のXcodeまたはCommand Line Tools、Go 1.26系、makeを使います。Swiftアプリのdeployment targetは暫定でmacOS 14です。

```sh
make check    # Goユニットテスト、.appのビルド、同梱ワーカーとの疎通確認
make run      # .build/Suimyaku.app を起動
```

Goを個別に配置している場合は `make GO=/absolute/path/to/go check` でも実行できます。Goワーカーは標準ライブラリだけでビルドできます。ビルド成果物は `.build/` に生成されます。

## ファイルの案内

| 場所 | 内容 |
| --- | --- |
| [app/](app/) | SwiftUIの確認画面、子プロセスの起動・応答検証、アプリ設定 |
| [worker/](worker/) | Goワーカーと要求・書き込みのテスト |
| [docs/architecture.md](docs/architecture.md) | 現行のプロセス境界、IPCの形式、隔離の設計課題 |
| [docs/roadmap.md](docs/roadmap.md) | 次の実装単位と仕様書の受け入れ試験との対応 |
| [基本仕様書 v1.3](macos_bittorrent_v1_3.md) | 企画、製品仕様、公開前の合格条件 |
| [assets/](assets/) | 提供された仮ロゴ |
| [.github/workflows/check.yml](.github/workflows/check.yml) | pushとpull requestで実行するmacOS CI |
