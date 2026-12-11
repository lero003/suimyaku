#!/bin/sh
set -eu

ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
cd "$ROOT"

MODE="update"
SCOPE="direct"
VERIFY="${VERIFY:-check}"

for arg in "$@"; do
  case "$arg" in
    --check) MODE="check" ;;
    --all) SCOPE="all" ;;
    --verify=*) VERIFY="${arg#--verify=}" ;;
    -h|--help)
      cat <<'EOF'
Usage: scripts/update-deps.sh [--check] [--all] [--verify=test|check|full]

  --check           更新可能なGo依存モジュールを表示するのみ（変更なし）
  --all             間接依存も含めて更新する（既定は直接依存のみ）
  --verify=MODE     更新後の自動検証レベル: test / check (既定) / full
                    検証に失敗した場合は worker/go.mod と worker/go.sum を自動復元します。
EOF
      exit 0
      ;;
    *)
      echo "不明なオプション: $arg" >&2
      exit 2
      ;;
  esac
done

GO_BIN="${GO:-}"
if [ -z "$GO_BIN" ] || ! command -v "$GO_BIN" >/dev/null 2>&1; then
  if command -v go >/dev/null 2>&1; then
    GO_BIN=$(command -v go)
  elif [ -x "$ROOT/.build/dev-go/go/bin/go" ]; then
    GO_BIN="$ROOT/.build/dev-go/go/bin/go"
  else
    echo "Go が見つかりません。GO=/path/to/go を指定してください。" >&2
    exit 1
  fi
fi

export GOTOOLCHAIN=local
export CGO_ENABLED=0

GO_VERSION=$("$GO_BIN" version)
echo "使用Go: $GO_VERSION"

if [ "$MODE" = "check" ]; then
  echo "=== Go依存の更新候補（scope: ${SCOPE}） ==="
  filter='not .Main'
  if [ "$SCOPE" = "direct" ]; then filter='and (not .Main) (not .Indirect)'; fi
  cd "$ROOT/worker"
  "$GO_BIN" list -mod=readonly -u -m -f "{{if $filter}}"'{{if .Update}}  [更新あり] {{.Path}}: {{.Version}} -> {{.Update.Version}}{{else}}  [最新]     {{.Path}}: {{.Version}}{{end}}{{end}}' all
  exit 0
fi

case "$VERIFY" in
  test|check|full) ;;
  *) echo "不明な VERIFY 値: ${VERIFY}（test / check / full のいずれかを指定してください）" >&2; exit 2 ;;
esac

BACKUP=$(mktemp -d)
COMMITTED=0
cp "$ROOT/worker/go.mod" "$BACKUP/go.mod"
cp "$ROOT/worker/go.sum" "$BACKUP/go.sum"

cleanup() {
  if [ "$COMMITTED" -ne 1 ]; then
    echo "" >&2
    echo "更新または検証に失敗したため、worker/go.mod と worker/go.sum を元の状態へ戻しました。" >&2
    cp "$BACKUP/go.mod" "$ROOT/worker/go.mod"
    cp "$BACKUP/go.sum" "$ROOT/worker/go.sum"
  fi
  rm -rf "$BACKUP"
}
trap cleanup EXIT
trap 'exit 1' HUP INT TERM

echo "=== Go依存を更新中（scope: ${SCOPE}） ==="
if [ "$SCOPE" = "all" ]; then
  (cd "$ROOT/worker" && "$GO_BIN" get -u ./... && "$GO_BIN" mod tidy)
else
  DIRECT=$(cd "$ROOT/worker" && "$GO_BIN" list -mod=readonly -m -f '{{if and (not .Main) (not .Indirect)}}{{.Path}}@latest{{end}}' all)
  if [ -z "$DIRECT" ]; then
    echo "直接依存モジュールが見つかりません。" >&2
    exit 1
  fi
  # shellcheck disable=SC2086
  (cd "$ROOT/worker" && "$GO_BIN" get $DIRECT && "$GO_BIN" mod tidy)
fi

if cmp -s "$BACKUP/go.mod" "$ROOT/worker/go.mod" && cmp -s "$BACKUP/go.sum" "$ROOT/worker/go.sum"; then
  echo "変更はありません（依存モジュールはすでに最新です）。"
  COMMITTED=1
  exit 0
fi

echo "=== worker/go.mod の変更内容 ==="
diff -u "$BACKUP/go.mod" "$ROOT/worker/go.mod" || true

echo "=== 自動検証を実行中（verify: ${VERIFY}） ==="
case "$VERIFY" in
  test)
    make GO="$GO_BIN" build test
    ;;
  check)
    make GO="$GO_BIN" build check
    ;;
  full)
    make GO="$GO_BIN" build check volume-checks
    ;;
esac

COMMITTED=1
echo ""
echo "OK: Go依存の更新と自動検証（${VERIFY}）が完了しました。make run で新しいビルドを起動できます。"
