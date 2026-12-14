#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p .build
root=$(mktemp -d "$PWD/.build/upgrade.XXXXXXXX")
trap 'rm -rf "$root"' EXIT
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
compile_trial "$PWD" "$root/current"
for version in v0.9.8 v0.9.9 v0.10.0; do
    trial="$root/$version"
    mkdir "$trial"
    git archive "refs/tags/$version" app | tar -x -C "$trial"
    compile_trial "$trial" "$trial/old" -D WRITE_LEGACY
    echo "Checking upgrade from $version"
    "$trial/old" "$trial/queue"
    "$root/current" "$trial/queue"
    "$root/current" "$trial/queue"
done
