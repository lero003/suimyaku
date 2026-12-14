#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."

fail() { echo "$*" >&2; exit 1; }
[[ $(uname -m) == arm64 ]] || fail "Build the Apple Silicon release on an arm64 Mac."

# A Developer ID Application certificate and notary credentials stay in the
# operator's keychain/environment. Routine make build uses an ad-hoc signature.
identity=${SIGNING_IDENTITY:-}
if [[ -z "$identity" ]]; then
    identity=$(security find-identity -v -p codesigning | awk '/"Developer ID Application:/ {n++; id=$2} END {if (n==1) print id}')
fi
[[ -n "$identity" ]] || fail "Set SIGNING_IDENTITY to your Developer ID Application identity."
if [[ -n "${NOTARY_PROFILE:-}" ]]; then
    auth=(--keychain-profile "$NOTARY_PROFILE")
else
    key=${APPLE_API_KEY_PATH:-}
    if [[ -z "$key" ]]; then
        shopt -s nullglob
        keys=("$HOME"/.private_keys/AuthKey_*.p8)
        [[ ${#keys[@]} == 1 ]] || fail "Set NOTARY_PROFILE or APPLE_API_KEY_PATH for notarization."
        key=${keys[0]}
    fi
    [[ -r "$key" ]] || fail "The configured App Store Connect key could not be read."
    key_id=${key##*/}
    key_id=${key_id#AuthKey_}
    auth=(--key "$key" --key-id "${APPLE_API_KEY:-${key_id%.p8}}")
    if [[ -n "${APPLE_API_ISSUER:-}" ]]; then auth+=(--issuer "$APPLE_API_ISSUER"); fi
fi

go=${GO:-go}
version=$(plutil -extract CFBundleShortVersionString raw app/Info.plist)
asset="Suimyaku-$version-macOS-arm64.dmg"
output=".build/releases/$version"
[[ ! -e "$output" ]] || fail "Release output already exists at $output."
xcrun notarytool history "${auth[@]}" --output-format json >/dev/null

mkdir -p .build/releases
work=$(mktemp -d .build/releases/work.XXXXXXXX)
trap 'rm -rf "$work"' EXIT
make PROFILE=release BUILD_DIR="$work/build" GO="$go" build
image="$work/image"
mkdir "$image"
app="$image/Suimyaku.app"
mv "$work/build/Suimyaku.app" "$app"
helper="$app/Contents/Helpers/SuimyakuWorker.app"
worker="$helper/Contents/Helpers/suimyaku-worker"

[[ $(plutil -extract CFBundleIdentifier raw "$app/Contents/Info.plist") == dev.suimyaku.app ]] || fail "Unexpected application identifier."
[[ $(plutil -extract CFBundleShortVersionString raw "$helper/Contents/Info.plist") == "$version" ]] || fail "Helper version differs from app version."
[[ $(plutil -extract CFBundleVersion raw "$helper/Contents/Info.plist") == $(plutil -extract CFBundleVersion raw "$app/Contents/Info.plist") ]] || fail "Helper build differs from app build."
for binary in "$app/Contents/MacOS/Suimyaku" "$helper/Contents/MacOS/WorkerLauncher" "$worker"; do
    [[ $(lipo -archs "$binary") == arm64 ]] || fail "Unexpected architecture in $binary."
done
cmp -s LICENSE "$app/Contents/Resources/Suimyaku-LICENSE.txt" || fail "Missing or incorrect Suimyaku license."
[[ -s "$app/Contents/Resources/ThirdPartyNotices.txt" ]] || fail "Missing third-party notices."
unzip -tq "$app/Contents/Resources/TorrentSource.zip" '*/LICENSE' '*/suimyaku_window.go' '*/suimyaku_hybrid.go' '*/suimyaku_upload.go' >/dev/null || fail "Missing or invalid modified engine source."
codesign --force --sign "$identity" --timestamp --options runtime --entitlements app/Config/Inherit.entitlements "$worker"
# Derive the macOS group from the actual Developer ID signature.
team=$(codesign -dv "$worker" 2>&1 | sed -n 's/^TeamIdentifier=//p')
[[ "$team" =~ ^[A-Z0-9]{10}$ ]] || fail "No Developer ID team."
for role in Main Worker; do
    sed "s/TEAM_ID/$team/g" "app/Config/$role.entitlements" > "$work/$role.entitlements"
done
for bundle in "$app" "$helper"; do
    plutil -insert SuimyakuGroup -string "$team.suimyaku" "$bundle/Contents/Info.plist"
done
codesign --force --sign "$identity" --timestamp --options runtime --entitlements "$work/Worker.entitlements" "$helper"
codesign --force --sign "$identity" --timestamp --options runtime --entitlements "$work/Main.entitlements" "$app"
codesign --verify --deep --strict -R='anchor apple generic and certificate leaf[field.1.2.840.113635.100.6.1.13] exists' "$app"

# Check the final entitlements, not the intermediate ad-hoc build.
for bundle in "$app" "$helper"; do
    [[ $(plutil -extract LSMinimumSystemVersion raw "$bundle/Contents/Info.plist") == 26.0 ]] || fail "Unexpected deployment target."
    codesign -d --entitlements - --xml "$bundle" 2>/dev/null | python3 -c '
import plistlib, sys
e = plistlib.loads(sys.stdin.buffer.read())
if (e.get("com.apple.security.app-sandbox") is not True
        or e.get("com.apple.security.application-groups") != [sys.argv[1]]
        or any("temporary-exception" in key for key in e)):
    sys.exit("Unexpected distribution sandbox entitlements")
' "$team.suimyaku"
done

notarize() {
    local result="$work/$2-submission.json"
    xcrun notarytool submit "$1" "${auth[@]}" --wait --output-format json > "$result"
    local status
    status=$(plutil -extract status raw "$result")
    if [[ "$status" != Accepted ]]; then
        fail "Apple returned $status for $2 (submission $(plutil -extract id raw "$result"))."
    fi
}
ditto -c -k --keepParent "$app" "$work/Suimyaku.zip"
notarize "$work/Suimyaku.zip" app
xcrun stapler staple "$app"
xcrun stapler validate "$app"
spctl --assess --type execute "$app"

ln -s /Applications "$image/Applications"
mkdir "$work/artifacts"
dmg="$work/artifacts/$asset"
hdiutil create -ov -format UDZO -fs HFS+ -volname "Suimyaku $version" -srcfolder "$image" "$dmg" >/dev/null
codesign --force --sign "$identity" --timestamp --identifier dev.suimyaku.dmg "$dmg"
notarize "$dmg" dmg
xcrun stapler staple "$dmg"
xcrun stapler validate "$dmg"
spctl --assess --type open --context context:primary-signature "$dmg"
hdiutil verify "$dmg" >/dev/null
(cd "$work/artifacts" && shasum -a 256 "$asset" > SHA256SUMS && shasum -a 256 -c SHA256SUMS)
python3 -c 'import os, sys; os.rename(sys.argv[1], sys.argv[2])' "$work/artifacts" "$output"
echo "$output/$asset"
