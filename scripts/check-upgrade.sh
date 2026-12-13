#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p .build
root=$(mktemp -d "$PWD/.build/upgrade.XXXXXXXX")
trap 'rm -rf "$root"' EXIT
git archive refs/tags/v0.9.8 app | tar -x -C "$root"
compile_trial() {
    local source=$1 target=$2 file
    shift 2
    local files=()
    for file in "$source"/app/Sources/*.swift; do
        case "${file##*/}" in SuimyakuApp.swift|TransfersView.swift|UI*.swift) continue ;; esac
        files+=("$file")
    done
    xcrun swiftc -swift-version 6 -parse-as-library -import-objc-header "$source/app/Config/Filesystem.h" \
        -target "$(uname -m)-apple-macos26.0" "$@" "${files[@]}" tests/upgrade/Journal.swift -o "$target"
}
compile_trial "$root" "$root/old" -D WRITE_LEGACY
compile_trial "$PWD" "$root/current"
"$root/old" "$root/queue"
"$root/current" "$root/queue"
"$root/current" "$root/queue"
