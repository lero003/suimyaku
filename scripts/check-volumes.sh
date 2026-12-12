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
copy_pid=""
cleanup() {
    if [ -n "$copy_pid" ]; then
        kill -TERM "$copy_pid" 2>/dev/null || true
        wait "$copy_pid" || true
    fi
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
"$binary" --prepare-redirect "$state/redirect" "$dest"
"$binary" --recover-redirect "$state/redirect" "$dest"
"$binary" --prepare-redirect "$state/swapped" "$dest"
"$binary" --recover-redirect "$state/swapped" "$dest"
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
"$binary" --crash-copy "$state/crash" "$dest"
"$binary" --retry-copy "$state/crash" "$dest"
"$binary" --disconnect-copy "$state/loss" "$dest" &
copy_pid=$!
attempts=0
while [ ! -f "$state/loss/writing" ]; do
    kill -0 "$copy_pid" && [ "$attempts" -lt 200 ] || exit 1
    sleep 0.1
    attempts=$((attempts + 1))
done
# Restrict forced detachment to the disposable image we just attached.
hdiutil info -plist | python3 -c '
import plistlib, sys, os
owned_image = any(os.path.realpath(image["image-path"]) == os.path.realpath(sys.argv[1])
    and any(volume.get("mount-point") == sys.argv[2] for volume in image["system-entities"])
    for image in plistlib.loads(sys.stdin.buffer.read())["images"])
sys.exit(0 if owned_image else 1)' "$images/copy.sparseimage" "$dest"
hdiutil detach -force -quiet "$dest"
dest_mounted=0
touch "$state/loss/detached"
wait "$copy_pid"
copy_pid=""
mkdir -p "$dest"
hdiutil attach -quiet -nobrowse -mountpoint "$dest" "$images/copy.sparseimage"
dest_mounted=1
"$binary" --retry-copy "$state/loss" "$dest"
hdiutil detach -quiet "$dest"
dest_mounted=0
mkdir -p "$dest"
hdiutil create -quiet -size 512m -type SPARSE -fs ExFAT -volname SMExclusive "$images/exfat.sparseimage"
hdiutil attach -quiet -nobrowse -mountpoint "$dest" "$images/exfat.sparseimage"
dest_mounted=1
"$binary" --check-exclusive-rename "$dest"
