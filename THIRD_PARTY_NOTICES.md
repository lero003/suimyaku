# 同梱ライブラリとライセンス

## 本体との区分

このソースツリーのSuimyaku本体の独自コードは[MITライセンス](LICENSE)です。個別のライセンス表示があるファイルと第三者のコードにはそれぞれの条件が適用されます。再配布する際は本体の著作権表示と許諾文、同梱の第三者表示、改変したエンジンのソースを一緒に提供してください。

## 転送エンジン

Suimyaku は [anacrolix/torrent](https://github.com/anacrolix/torrent) をビルド時に改変しています。未検証データの量や、ピアにデータを要求するタイミングを調整するためです。このライブラリには Suimyaku による変更を含めて [Mozilla Public License 2.0](LICENSES/MPL-2.0.txt) が適用されます。[MPL-2.0 第3節](https://www.mozilla.org/en-US/MPL/2.0/)と[MozillaのFAQ](https://www.mozilla.org/en-US/MPL/2.0/FAQ/)を参照してください。

このリポジトリでは、上流コードの変更を含む [worker-go.py](scripts/worker-go.py)、エンジンに追加する [torrent-window.go](scripts/torrent-window.go)、[torrent-hybrid.go](scripts/torrent-hybrid.go)、[torrent-upload.go](scripts/torrent-upload.go)、試験専用の [torrent-probe.go](scripts/torrent-probe.go) にも MPL-2.0 を明記しています。試験用の追加コードは配布版のエンジンには入りません。

### 配布版に対応するソースの確認方法

- Finder で Suimyaku.app の「パッケージの内容を表示」を選びます。`Contents/Resources/TorrentSource.zip` がある場合は、そこに改変後のソースとライセンス本文が入っています。
- GitHub では、[リリース一覧](https://github.com/lero003/suimyaku/releases)から使っている版のタグを選びます。そのタグの [go.mod](worker/go.mod) と [go.sum](worker/go.sum) で上流の版とチェックサムを、[ビルドスクリプト](scripts/worker-go.py) と上記の追加コードで変更内容を確認できます。

## ライセンス一覧

各ライブラリにはそれぞれのライセンスが適用されます。「Suimyakuについて」→「サードパーティのライセンスを表示」で、使用した版、上流ソースの入手先、著作権表示、ライセンス本文をオフラインで確認できます。この一覧は[ビルド時に生成](scripts/release-notices.py)します。未改変の依存モジュールは各項目の `Source` から該当版のソースを入手できます。改変したエンジンのソースは上記の同梱ZIPを使ってください。
