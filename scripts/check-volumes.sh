#!/bin/sh
# Run the signed integration fixture against two disposable, separately mounted APFS volumes.
set -eu
binary=$1
container="$HOME/Library/Containers/dev.suimyaku.checks/Data/Library"
mountpoint=$(mktemp -d "$container/suimyaku-volume.XXXXXX")
images=$(mktemp -d)
mounted=0
cleanup() {
    if [ "$mounted" = 1 ]; then
        hdiutil detach "$mountpoint" || return 1
    fi
    rmdir "$mountpoint"
    rm -rf "$images"
}
trap cleanup EXIT
for capacity in 4g 512m; do
    image="$images/$capacity.sparseimage"
    hdiutil create -quiet -size "$capacity" -type SPARSE -fs APFS -volname SuimyakuFixture "$image"
    hdiutil attach -quiet -nobrowse -mountpoint "$mountpoint" "$image"
    mounted=1
    low_space=0
    if [ "$capacity" = 512m ]; then low_space=1; fi
    SUIMYAKU_TEST_VOLUME="$mountpoint" SUIMYAKU_EXPECT_LOW_SPACE="$low_space" "$binary"
    hdiutil detach -quiet "$mountpoint"
    mounted=0
    mkdir -p "$mountpoint"
done
