#!/bin/bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
DEST="${1:-$ROOT/target/blood}"
mkdir -p "$DEST"
DEST="$(cd "$DEST" && pwd)"
STAGE="$(mktemp -d "$DEST/dmg.XXXXXX")"
trap 'rm -rf "$STAGE"' EXIT

# Build in isolation so the image never includes logs, test maps or an old app.
CONTENTS="$STAGE/Limbri"
"$ROOT/scripts/package-macos-app.sh" "$CONTENTS"
VERSION="$(plutil -extract CFBundleShortVersionString raw "$CONTENTS/Limbri.app/Contents/Info.plist")"
NAME="Limbri-${VERSION}-macOS-arm64.dmg"
ln -s /Applications "$CONTENTS/Applications"

if diskutil image create from --help >/dev/null 2>&1; then
    diskutil image create from --format UDZO "$CONTENTS" "$STAGE/$NAME"
else
    hdiutil create -format UDZO -volname Limbri -fs HFS+ -srcfolder "$CONTENTS" "$STAGE/$NAME"
fi
hdiutil verify "$STAGE/$NAME" >/dev/null
if [[ -d "$DEST/$NAME" || -L "$DEST/$NAME" ]]; then
    echo "Expected a regular file at $DEST/$NAME. Choose another output directory." >&2
    exit 1
fi
mv -f "$STAGE/$NAME" "$DEST/$NAME"
shasum -a 256 "$DEST/$NAME"
