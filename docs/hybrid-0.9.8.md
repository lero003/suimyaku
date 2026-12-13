# v0.9.8 開発版のhybrid対応と試験記録

2026年12月13日、ビルド18。コード差分は `1049895..80672f1`。[公開前の計画](roadmap.md#bittorrent-v2対応計画)のうち、v1とv2を併記するhybridを対象とする。v2専用のTorrentやMagnetの追加は次の段階で扱う。

## 受信相手を増やせる条件

公開トラッカーがv2の問い合わせだけに返す相手を用意した。相手がv1も受け付ける場合はv0.9.7でも受信できた。今回の試験では、相手が最初のハンドシェイクで受け付ける識別子を限定した。v0.9.7は両方のトラッカー問い合わせを送るが、v2側の応答で見つけた相手にもv1の識別子を送っていた。

| ループバック試験 | v0.9.7 | v0.9.8 開発版 |
| --- | ---: | ---: |
| v1側でだけ見つかる相手から残りを受信 | 5/5 | 10/10 |
| v2側でだけ見つかり、v2での接続開始を要求する相手から残りを受信 | 0/5 | 10/10 |
| 同じ相手を両方で返す | 未測定 | 10/10 |
| v1から開始し、相手がv2に切り替える | 未測定 | 10/10 |
| 必要なピース層がない場合、v1だけで問い合わせ・受信 | 未測定 | 10/10 |
| v1に一致するデータと矛盾するv2ハッシュを検出し停止 | 未測定 | 10/10 |

[Go試験](../worker/cmd/suimyaku-worker/hybrid_test.go)は試験用HTTPトラッカーとTCPピアを使う。単一ファイル65,546バイト、ピース長32 KiB。先頭の2ピースを保持した状態から再開し、唯一の相手が最後の10バイトだけを送る。最初の識別子、切り替えビット、要求範囲、受信バイト数と保存前の作業ファイルを照合する。同一相手の場合はどちらの識別子でも受け付ける。重複接続数は測っていない。別の模擬DHT試験は応答をメモリ上で渡し、v1とv2それぞれのTCP接続開始を確認した。実回線での速度や利用できるシーダーの増加率は分からない。

## 実装の境界

- [トラッカーとDHT](../scripts/worker-go.py)から得たピアに探索元を示すフラグを持たせた。v2側の応答なら最初からSHA-256の先頭20バイトを使う。既存の暗号化設定、接続数、帯域、再試行方針を維持する。PrivateとSOCKS5の[専用トラッカー処理](../worker/cmd/suimyaku-worker/private.go)では従来どおりv1で問い合わせる。公開探索を追加しない。
- [Swiftの入力検証](../app/Sources/TorrentMetadata.swift)でv1とv2のパスのバイト列、順序、長さ、ピース境界、パディング、空ファイル、ルート、ピース層を確認する。v1のファイル番号と保存用の名前は維持する。新しいファイル入力で複数ピースにまたがるファイルの層が欠けていれば拒否する。1ピース以下のファイルはルートだけで検証できるため、空の層辞書を省略した既存形式も扱う。
- [ワーカー](../worker/cmd/suimyaku-worker/download.go)も両形式の配置を照合する。ピース層は固定版のエンジンがルートまで検証する。[受信中と再ハッシュ](../scripts/torrent-hybrid.go)は既存の読み出しを共有してSHA-1とSHA-256 Merkle木の両方を計算する。v1のパディングをv2に含めない。v1が合わない通常の破損は再取得可能。v1に合うデータがv2と矛盾した場合は完了とせず停止する。
- [Magnet](../app/Sources/TransferSession.swift)はbtihを必須とし、併記されたbtmhはSHA-256の32バイトすべてを取得したinfo辞書と照合する。[キュー](../app/Sources/TransferQueue.swift)で二重追加や手動解決も確認する。メタデータ取得はv1で開始する。Magnetや旧ジョブで必要なピース層が丸ごと欠ける場合は、転送中はv1側だけを使う。壊れた層を無視して切り替えることはしない。
- [保存前](../app/Sources/VerifiedExport.swift)にSwiftでも選択ファイルのv1ピースとv2ルートを独立して検証する。[Merkle木](../app/Sources/HybridMerkle.swift)は16 KiBのブロックを順に処理する。末尾は実データだけをハッシュし、不足する葉には32バイトのゼロを使う。各段に保持する部分木は最大1個。ファイル全体のSHA-256と保存先の読み戻しも維持する。[保存済みデータの照合](../app/Sources/ExportReceipt.swift)でもv2ルートを確認するため、旧版の保存記録から復旧・シード開始する経路も対象になる。

仕様の参照先は [BEP 52](https://www.bittorrent.org/beps/bep_0052.html)、[BEP 9](https://www.bittorrent.org/beps/bep_0009.html)、[BEP 27](https://www.bittorrent.org/beps/bep_0027.html)。

## アプリ側の確認

[Swiftの試験](../tests/HybridChecks.swift)では、3バイトのファイル、32,765バイトのパディング、65,546バイトのファイルと空ファイルを組み合わせた。ワーカーとIPCを通す再ハッシュでは正しいデータとピース層なしのデータが完了し、v1に合うデータと矛盾するv2ルートはエラーになった。Swift単独でも矛盾を検出し、保存先に何も作らず原本を維持した。部分保存、全件保存後のシード元からの読み出し、Magnetの照合と二重登録防止も確認した。Magnetでの取得結果には合成したメタデータを使った。

追加の単独検査では、1バイトから2 MiB超まで29通りの長さでPythonのhashlibを使い、全ブロックを配列に並べてゼロハッシュを補い二分木を計算した。Swiftで同じデータを997バイト、16 KiB、1 MiBずつ読み、全件でルートが一致した。最後の1バイトを変更したデータは29件すべて拒否した。

Goの通常試験と競合検査では上表の6条件と模擬DHTの各10回に合格した。初回に競合検査で見つかった試験用ファイルの終了処理は、FD仲介処理が終わってから閉じるように直した。Go vetも通過。単一ピア性能比較用のv1ビルドは上流版と改変版の両方が生成できた。速度比較は今回の対象外。レビュー用アプリのアドホック署名と同梱の改変ソースも照合した。

ローカルの `make -j 3 PROFILE=review check volume-checks fd-checks` は成功。APFSの差し替え、HFS+のコピー中断と復旧、exFATでの非対応判定、FDの隔離、SwiftUIの選択操作を確認した。ボリューム試験終了時に `hdiutil detach` の非推奨警告が出たが、試験イメージは取り外された。

## 再現方法

Apple Silicon、macOS 27.2.1、Swift 6.4.2、Go 1.27.5、anacrolix/torrent v1.66.0。Goモジュールのローカルキャッシュを使用する。リポジトリのルートで実行する。

```sh
export GOPROXY=off GOTOOLCHAIN=local
export GO="${GO:-$PWD/.build/dev-go/go/bin/go}"
make -j 3 PROFILE=review check volume-checks fd-checks
CGO_ENABLED=0 python3 scripts/worker-go.py "$GO" test -tags 'nowebtorrent suimyaku_probe' \
  -count=10 -run '^TestHybrid(Swarm|DHT)$' -v ./cmd/suimyaku-worker
CGO_ENABLED=1 python3 scripts/worker-go.py "$GO" test -race -tags 'nowebtorrent suimyaku_probe' \
  -count=10 -run '^TestHybrid(Swarm|DHT)$' ./cmd/suimyaku-worker
```

旧版の比較にはv0.9.7のタグ（1049895）を一時展開し、同じ試験ファイルを追加する。試験時だけ受信側の待受もループバックに制限する。v2側の5件は最初の識別子が合わず `wrong handshake` で失敗し、コマンドは非ゼロを返す。

```sh
base=$(mktemp -d "$PWD/.build/control098.XXXXXX")
git archive v0.9.7 scripts worker | tar -x -C "$base"
cp worker/cmd/suimyaku-worker/hybrid_test.go "$base/worker/cmd/suimyaku-worker/"
sed -i '' 's/if probeBuild && input.seed && !restricted {/if probeBuild \&\& !restricted {/' \
  "$base/worker/cmd/suimyaku-worker/download.go"
(cd "$base" && CGO_ENABLED=0 python3 scripts/worker-go.py "$GO" test \
  -tags 'nowebtorrent suimyaku_probe' -count=5 -run '^TestHybridSwarm$/^(v1|v2)$' \
  -v ./cmd/suimyaku-worker)
```

## 次の確認

1. 他実装で作ったhybridを使い、v2側の送受信、暗号化必須、複数ピア、Private・SOCKS5の制約を組み合わせて確かめる。大容量の保存時間とCPUへの影響を分けて測る。
2. v2専用対応では保存用の完全な識別子と接続用の短縮値を区別し、必要なピース層の取得と検証を追加する。部分選択、再開、シードまで通してから対応範囲を広げる。
3. 利用中のジョブを隔離した環境でのv0.9.7からの更新、macOS 26実機、物理ドライブ切断、長時間稼働、署名・公証を含む配布物の確認は未実施。
