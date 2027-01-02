#!/bin/bash
# Verify the same bytes users copy from the installer, in an isolated directory.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
DMG="${1:?Pass the path of the Limbri DMG}"
TEMP="${TMPDIR:-/tmp}"
WORK="$(mktemp -d "${TEMP%/}/limbri-check.XXXXXX")"
MOUNT="$WORK/volume"
mounted=false
cleanup() {
    if $mounted; then
        hdiutil detach "$MOUNT" -quiet || return 1
    fi
    rm -rf "$WORK"
}
trap cleanup EXIT
mkdir "$MOUNT"
hdiutil verify "$DMG" >/dev/null
hdiutil attach -readonly -nobrowse -mountpoint "$MOUNT" -quiet "$DMG"
mounted=true
test "$(readlink "$MOUNT/Applications")" = /Applications
test -s "$MOUNT/.DS_Store"
ditto "$MOUNT/Limbri.app" "$WORK/Limbri.app"
hdiutil detach "$MOUNT" -quiet
mounted=false
app="$WORK/Limbri.app"
version="$(plutil -extract CFBundleShortVersionString raw "$app/Contents/Info.plist")"
test "$(basename "$DMG")" = "Limbri-$version-macOS-arm64.dmg"
codesign --verify --deep --strict "$app"
plist="$app/Contents/Info.plist"
test "$(plutil -extract CFBundleIdentifier raw "$plist")" = app.limbri.blood
test -f "$app/Contents/Frameworks/Sparkle.framework/Sparkle"
test "$(plutil -extract SUPublicEDKey raw "$plist")" = "$(cat "$ROOT/scripts/sparkle-ed25519.pub")"
test "$(plutil -extract SUFeedURL raw "$plist")" = "https://github.com/Jet-SI/limbri/releases/download/updates/appcast.xml"
for flag in SURequireSignedFeed SURequireFeedBundleIdentifier SUVerifyUpdateBeforeExtraction SUShowReleaseNotes; do
    test "$(plutil -extract "$flag" raw "$plist")" = true
done
for flag in SUEnableAutomaticChecks SUAllowsAutomaticUpdates SUAutomaticallyUpdate; do
    test "$(plutil -extract "$flag" raw "$plist")" = false
done
test "$(plutil -extract SUSignedFeedFailureExpirationInterval raw "$plist")" = 0
test "$(plutil -extract SUScheduledCheckInterval raw "$plist")" = 86400
IFS=. read -r major minor patch <<< "$version"
test "$(plutil -extract CFBundleVersion raw "$plist")" = "$((10#$major * 1000000 + 10#$minor * 1000 + 10#$patch))"
export LIMBRI_DATA_DIR="$WORK/data"
exe="$app/Contents/MacOS/Limbri"
"$exe" --smoke -AppleLanguages '(en)'
"$exe" --smoke -AppleLanguages '(zh-Hans)'
python3 "$ROOT/scripts/verify-blood-compat.py" "$exe"
echo "Verified Limbri $version"
