# 同梱ライブラリとライセンス

## 転送エンジン

Suimyaku は [anacrolix/torrent](https://github.com/anacrolix/torrent) をビルド時に改変しています。未検証データの量や、ピアにデータを要求するタイミングを調整するためです。このライブラリには Suimyaku による変更を含めて [Mozilla Public License 2.0](LICENSES/MPL-2.0.txt) が適用されます。この案内の対象は転送エンジンで、Suimyaku 全体のライセンスを定めるものではありません。

### 配布版に対応するソースの確認方法

- Finder で Suimyaku.app の「パッケージの内容を表示」を選びます。`Contents/Resources/TorrentSource.zip` がある場合は、そこに改変後のソースとライセンス本文が入っています。
- GitHub では、[リリース一覧](https://github.com/lero003/suimyaku/releases)から使っている版のタグを選びます。そのタグの [go.mod](worker/go.mod) と [go.sum](worker/go.sum) で上流の版とチェックサムを、[ビルドスクリプト](scripts/worker-go.py) と [追加コード](scripts/torrent-window.go) で変更内容を確認できます。

## ライセンス一覧

各ライブラリにはそれぞれのライセンスが適用されます。「Suimyakuについて」→「サードパーティのライセンスを表示」で、使用した版、上流ソースの入手先、著作権表示、ライセンス本文をオフラインで確認できます。この一覧は[ビルド時に生成](scripts/release-notices.py)します。
