# Suimyaku

Suimyakuは、受信データを作業領域（Staging）に隔離するmacOS向けBitTorrentクライアントです。現在は[基本仕様書 v1.3](macos_bittorrent_v1_3.md)のStep 1を実装した開発用PoCです。

「確認する」を押すと、同じMac上の2つのBitTorrentピアが106,496バイトの試験ファイルを転送します。メインアプリは受信ファイルを専用コンテナにAPFSクローンし、ワーカーからのアクセス拒否と内容の一致を確認します。試験データは正常終了時に片付けます。公開スウォームや任意のTorrent・Magnetを扱う機能は今後の段階です。

## 起動と検証

Apple Silicon Mac、同一APFSボリューム上のホームとアプリコンテナ、Swift 6対応のXcodeまたはCommand Line Tools、Go 1.27.4以降、make、Python 3を使用します。アプリのdeployment targetはmacOS 14です。

```sh
make run      # 開発署名付きの .app を作成して起動
make check    # Goテスト、署名確認、転送・隔離・クローン・異常終了試験
```

ビルド成果物は `.build/Suimyaku.app` です。Goを個別に配置した場合は `make GO=/absolute/path/to/go check` を使えます。初回ビルド時にGoモジュールを取得します。試験転送はループバックだけで完結します。

`make smoke` は、ホーム直下・Downloads・Library/Preferencesにテスト専用ファイルを一時作成し、ワーカーによる読み書きがすべて拒否されることを確認します。異常終了試験では専用に起動したメインを強制終了します。

## 開発資料

| 場所 | 内容 |
| --- | --- |
| [app/](app/) | SwiftUI、ワーカー起動、ローカルIPC、クローンと独立検証、署名設定 |
| [worker/](worker/) | Goの転送・隔離試験とLaunchServices用の起動処理 |
| [scripts/](scripts/) | 署名済みアプリに対する正常・異常終了試験 |
| [アーキテクチャ](docs/architecture.md) | 権限、IPC契約、ファイルの流れ |
| [ロードマップ](docs/roadmap.md) | Step 1の証拠とStep 2の受け入れ条件 |
| [assets/](assets/) | 仮ロゴ |
| [CI](.github/workflows/check.yml) | pushとpull requestでのmacOS検証 |
