# Suimyaku の開発・リリース

- GitHub Actions は手動・自動ともに使用しない。ワークフローの追加・復元・再実行も行わない。
- ビルドとテストはローカルの Mac で行う。リリース前には `make check volume-checks fd-checks` を実行し、実行した環境と未検証の範囲を明記する。
- 配布物はローカルで Developer ID 署名と Apple 公証を行う。GitHub Releases への公開後は、再取得した DMG の SHA-256、署名、公証チケット、Gatekeeper の結果を確認する。
