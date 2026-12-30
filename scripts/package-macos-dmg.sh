#!/bin/bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
DEST="${1:-$ROOT/target/blood}"
mkdir -p "$DEST"
DEST="$(cd "$DEST" && pwd)"
STAGE="$(mktemp -d "$DEST/dmg.XXXXXX")"
trap 'rm -rf "$STAGE"' EXIT

# Cache only the pinned, pure-Python packaging tools. They never ship in the app.
DMG="$ROOT/scripts/dmg"
LOCK="$DMG/requirements.txt"
TOOLS="$ROOT/target/dmg-tools/$(shasum -a 256 < "$LOCK" | cut -d' ' -f1)"
if [[ ! -d "$TOOLS" ]]; then
    python3 -m pip install --disable-pip-version-check --no-input --no-compile \
        --require-hashes --only-binary=:all: --target "$STAGE/tools" -r "$LOCK"
    mkdir -p "$ROOT/target/dmg-tools"
    mv "$STAGE/tools" "$TOOLS"
fi

"$ROOT/scripts/package-macos-app.sh" "$STAGE"
APP="$STAGE/Limbri.app"
VERSION="$(plutil -extract CFBundleShortVersionString raw "$APP/Contents/Info.plist")"
NAME="Limbri-${VERSION}-macOS-arm64.dmg"

swift "$DMG/background.swift" "$ROOT/assets/brand/limbri.png" "$STAGE/installer.tiff"
PYTHONPATH="$TOOLS" python3 -BS "$DMG/layout.py" "$APP" "$STAGE/installer.tiff" "$STAGE/$NAME"
hdiutil verify "$STAGE/$NAME" >/dev/null
if [[ -d "$DEST/$NAME" || -L "$DEST/$NAME" ]]; then
    echo "Expected a regular file at $DEST/$NAME. Choose another output directory." >&2
    exit 1
fi
mv -f "$STAGE/$NAME" "$DEST/$NAME"
shasum -a 256 "$DEST/$NAME"
