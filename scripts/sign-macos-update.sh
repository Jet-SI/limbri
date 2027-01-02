#!/bin/bash
# Sign exactly the release DMG, separately from building and uploading artifacts.
# Never put the private Sparkle key in the project or CI.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
DMG="${1:?Pass the verified release DMG}"
DIR="$(cd "$(dirname "$DMG")" && pwd)"
NAME="$(basename "$DMG")"
if [[ ! "$NAME" =~ ^Limbri-([0-9]+\.[0-9]+\.[0-9]+)-macOS-arm64\.dmg$ ]]; then
    echo "Expected Limbri-VERSION-macOS-arm64.dmg" >&2
    exit 1
fi
version="${BASH_REMATCH[1]}"
url="https://github.com/Jet-SI/limbri/releases/download/v$version/"
sdk="$("$ROOT/scripts/sparkle.sh")"
account=app.limbri.blood.updates
if [[ "$("$sdk/bin/generate_keys" --account "$account" -p)" != "$(cat "$ROOT/scripts/sparkle-ed25519.pub")" ]]; then
    echo "The release signing identity is missing or does not match Limbri's public key." >&2
    exit 1
fi
work="$(mktemp -d "$DIR/sign.XXXXXX")"
trap 'rm -rf "$work"' EXIT
cp "$DIR/$NAME" "$work/$NAME"
"$ROOT/scripts/verify-macos-dmg.sh" "$work/$NAME"
"$sdk/bin/generate_appcast" --account "$account" --download-url-prefix "$url" "$work"
feed="$work/appcast.xml"
python3 "$ROOT/scripts/embed-update-notes.py" "$feed"
"$sdk/bin/sign_update" --account "$account" "$feed"
"$sdk/bin/sign_update" --account "$account" --verify "$feed"
python3 - "$feed" "$url$NAME" "$version" "$work/$NAME" <<'PY'
from pathlib import Path
import sys
import xml.etree.ElementTree as ET

path, url, version, dmg = sys.argv[1:]
xml = Path(path).read_bytes()
ns = "{http://www.andymatuschak.org/xml-namespaces/sparkle}"
channel = ET.fromstring(xml).find("channel")
item, = channel.findall("item")
file = item.find("enclosure")
if (channel.findtext(ns+"bundleIdentifier") != "app.limbri.blood"
        or item.findtext(ns+"shortVersionString") != version
        or file.get("url") != url or int(file.get("length")) != Path(dmg).stat().st_size
        or not file.get(ns+"edSignature") or b"<!-- sparkle-signatures:" not in xml):
    sys.exit("Invalid signed appcast. No update feed was published.")
PY
cmp "$DIR/$NAME" "$work/$NAME"
mv -f "$feed" "$DIR/appcast.xml"
echo "Signed $DIR/appcast.xml for $url$NAME"
