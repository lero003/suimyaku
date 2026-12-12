#!/bin/sh
# Keep a second image mounted to occupy the original device ID during reattachment.
set -eu
binary=$1
container="$HOME/Library/Containers/dev.suimyaku.checks.local/Data/Library"
workspace=$(mktemp -d "$container/suimyaku-volumes.XXXXXX")
dest="$workspace/dest"
spare="$workspace/spare"
state="$workspace/state"
images=$(mktemp -d)
dest_mounted=0
spare_mounted=0
cleanup() {
    if [ "$dest_mounted" = 1 ]; then hdiutil detach "$dest" || return 1; fi
    if [ "$spare_mounted" = 1 ]; then hdiutil detach "$spare" || return 1; fi
    rm -rf "$workspace" "$images"
}
trap cleanup EXIT
mkdir "$dest" "$spare" "$state"
hdiutil create -quiet -size 4g -type SPARSE -fs APFS -volname SuimyakuFixture "$images/export.sparseimage"
hdiutil create -quiet -size 512m -type SPARSE -fs APFS -volname SuimyakuFixture "$images/spare.sparseimage"
hdiutil attach -quiet -nobrowse -mountpoint "$dest" "$images/export.sparseimage"
dest_mounted=1
SUIMYAKU_TEST_VOLUME="$dest" "$binary"
"$binary" --prepare-remount "$state" "$dest"
hdiutil detach -quiet "$dest"
dest_mounted=0
# A different volume can occupy exactly the same path during a disconnect.
mkdir -p "$dest"
hdiutil attach -quiet -nobrowse -mountpoint "$dest" "$images/spare.sparseimage"
dest_mounted=1
"$binary" --reject-substitute "$state" "$dest"
hdiutil detach -quiet "$dest"
dest_mounted=0
hdiutil attach -quiet -nobrowse -mountpoint "$spare" "$images/spare.sparseimage"
spare_mounted=1
SUIMYAKU_TEST_VOLUME="$spare" SUIMYAKU_EXPECT_LOW_SPACE=1 "$binary"
mkdir -p "$dest"
hdiutil attach -quiet -nobrowse -mountpoint "$dest" "$images/export.sparseimage"
dest_mounted=1
"$binary" --recover-remount "$state" "$dest"

hdiutil detach -quiet "$dest"
dest_mounted=0
mkdir -p "$dest"
hdiutil create -quiet -size 2560m -type SPARSE -fs APFS -volname SuimyakuTight "$images/tight.sparseimage"
hdiutil attach -quiet -nobrowse -mountpoint "$dest" "$images/tight.sparseimage"
dest_mounted=1
"$binary" --tight-volume "$dest"
hdiutil detach -quiet "$dest"
dest_mounted=0
mkdir -p "$dest"
hdiutil create -quiet -size 4g -type SPARSE -fs HFS+ -volname SuimyakuCopy "$images/copy.sparseimage"
hdiutil attach -quiet -nobrowse -mountpoint "$dest" "$images/copy.sparseimage"
dest_mounted=1
SUIMYAKU_TEST_VOLUME="$dest" "$binary"
hdiutil detach -quiet "$dest"
dest_mounted=0
mkdir -p "$dest"
hdiutil create -quiet -size 512m -type SPARSE -fs ExFAT -volname SMExclusive "$images/exfat.sparseimage"
hdiutil attach -quiet -nobrowse -mountpoint "$dest" "$images/exfat.sparseimage"
dest_mounted=1
"$binary" --check-exclusive-rename "$dest"
