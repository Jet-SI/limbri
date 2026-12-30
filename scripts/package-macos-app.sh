#!/bin/bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
DEST="${1:-$ROOT/target/blood}"
mkdir -p "$DEST"
DEST="$(cd "$DEST" && pwd)"
cd "$ROOT"
VERSION="$(sed -nE 's/^[[:space:]]*version:[[:space:]]*"([0-9]+\.[0-9]+\.[0-9]+)"[[:space:]]*$/\1/p' src/package.blood)"
if [[ -z "$VERSION" || "$VERSION" == *$'\n'* ]]; then
    echo "Expected one application version in src/package.blood." >&2
    exit 1
fi
IFS=. read -r major minor patch <<< "$VERSION"
if ((10#$minor > 999 || 10#$patch > 999)); then
    echo "Version components must fit the update build numbering scheme." >&2
    exit 1
fi
BUILD=$((10#$major * 1000000 + 10#$minor * 1000 + 10#$patch))
SPARKLE="$(scripts/sparkle.sh)"
PUBLIC_KEY="$(cat scripts/sparkle-ed25519.pub)"
if [[ ! "$PUBLIC_KEY" =~ ^[a-zA-Z0-9+/]{43}=$ ]]; then
    echo "Invalid update public key" >&2
    exit 1
fi
APP="$DEST/Limbri.app"
if [[ -e "$APP" ]] && [[ "$(plutil -extract CFBundleIdentifier raw "$APP/Contents/Info.plist" 2>/dev/null || true)" != app.limbri.blood ]]; then
    echo "Unrecognized bundle at $APP. Choose another output directory." >&2
    exit 1
fi
STAGE="$(mktemp -d "$DEST/build.XXXXXX")"
trap 'rm -rf "$STAGE"' EXIT
DIR="$STAGE/Limbri.app/Contents"
mkdir -p "$DIR/MacOS" "$DIR/Frameworks" "$DIR/Resources/assets" "$DIR/Resources/licenses"
scripts/blood build -o "$DIR/MacOS/Limbri"
ditto "$SPARKLE/Sparkle.framework" "$DIR/Frameworks/Sparkle.framework"
cp "$SPARKLE/LICENSE" "$DIR/Resources/licenses/Sparkle-LICENSE"
cp -R assets/brand assets/icons assets/templates "$DIR/Resources/assets/"
# Rasterize each scale from the same artwork used by the unbundled app.
iconset="$STAGE/AppIcon.iconset"
mkdir "$iconset"
for size in 16 32 128 256 512; do
    name="$iconset/icon_${size}x${size}"
    retina=$((size * 2))
    sips -s format png -z "$size" "$size" assets/brand/AppIcon.svg --out "$name.png" >/dev/null
    sips -s format png -z "$retina" "$retina" assets/brand/AppIcon.svg --out "$name@2x.png" >/dev/null
done
iconutil -c icns "$iconset" -o "$DIR/Resources/AppIcon.icns"
cp LICENSE "$DIR/Resources/licenses/Limbri-LICENSE"
cp third_party/kubai-* "$DIR/Resources/licenses/"
cp target/blood-sdk/checked/{LICENSE,THIRD-PARTY-NOTICES.md,UNICODE-LICENSE.txt} "$DIR/Resources/licenses/"
cat > "$DIR/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleName</key><string>Limbri</string>
<key>CFBundleDisplayName</key><string>Limbri</string>
<key>CFBundleExecutable</key><string>Limbri</string>
<key>CFBundleIconFile</key><string>AppIcon.icns</string>
<key>CFBundleIdentifier</key><string>app.limbri.blood</string>
<key>CFBundleVersion</key><string>$BUILD</string>
<key>CFBundleShortVersionString</key><string>$VERSION</string>
<key>SUFeedURL</key><string>https://github.com/Jet-SI/limbri/releases/download/updates/appcast.xml</string>
<key>SUPublicEDKey</key><string>$PUBLIC_KEY</string>
<key>SURequireSignedFeed</key><true/>
<key>SUSignedFeedFailureExpirationInterval</key><integer>0</integer>
<key>SURequireFeedBundleIdentifier</key><true/>
<key>SUVerifyUpdateBeforeExtraction</key><true/>
<key>SUEnableAutomaticChecks</key><false/>
<key>SUScheduledCheckInterval</key><integer>86400</integer>
<key>SUAllowsAutomaticUpdates</key><false/>
<key>SUAutomaticallyUpdate</key><false/>
<key>SUShowReleaseNotes</key><false/>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleDevelopmentRegion</key><string>en</string>
<key>CFBundleLocalizations</key><array><string>zh-Hans</string><string>en</string></array>
<key>LSMinimumSystemVersion</key><string>15.0</string>
<key>NSHighResolutionCapable</key><true/>
<key>CFBundleDocumentTypes</key><array><dict>
<key>CFBundleTypeName</key><string>Limbri</string>
<key>CFBundleTypeRole</key><string>Editor</string>
<key>LSHandlerRank</key><string>Alternate</string>
<key>CFBundleTypeExtensions</key><array><string>limbri</string></array>
</dict></array>
</dict></plist>
PLIST
plutil -lint "$DIR/Info.plist"
codesign --force --sign - "$STAGE/Limbri.app"
codesign --verify --deep --strict "$STAGE/Limbri.app"
if [[ -d "$APP" ]]; then mv "$APP" "$STAGE/previous.app"; fi
if ! mv "$STAGE/Limbri.app" "$APP"; then
    if [[ -d "$STAGE/previous.app" ]]; then mv "$STAGE/previous.app" "$APP"; fi
    exit 1
fi
echo "$APP"
