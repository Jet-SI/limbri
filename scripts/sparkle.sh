#!/bin/bash
# Print the directory containing the verified release framework and signing tools.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
VERSION=2.11.1
SHA256=d1ab0b72bb04127d1bc3c530a65521a69399149c772d18937e4b5a18a73ade98
CACHE="$ROOT/target/sparkle"
SDK="$CACHE/$SHA256"
NAME="Sparkle-$VERSION.tar.xz"
if [[ ! -x "$SDK/bin/sign_update" || ! -d "$SDK/Sparkle.framework" ]]; then
    mkdir -p "$CACHE"
    WORK="$(mktemp -d "$CACHE/install.XXXXXX")"
    trap 'rm -rf "$WORK"' EXIT
    archive="${LIMBRI_SPARKLE_ARCHIVE:-$CACHE/$NAME}"
    if [[ -z "${LIMBRI_SPARKLE_ARCHIVE:-}" && ! -f "$archive" ]]; then
        echo "Downloading Sparkle ${VERSION}…" >&2
        options=(-fsSL --proto '=https' --connect-timeout 15 --speed-limit 256 --speed-time 60 --retry 2 -C -)
        curl "${options[@]}" "https://github.com/sparkle-project/Sparkle/releases/download/$VERSION/$NAME" -o "$archive.part" ||
            curl "${options[@]}" -H 'Accept: application/octet-stream' \
                https://api.github.com/repos/sparkle-project/Sparkle/releases/assets/919603423 -o "$archive.part"
        archive="$archive.part"
    fi
    if [[ "$(shasum -a 256 < "$archive" | cut -d' ' -f1)" != "$SHA256" ]]; then
        echo "Sparkle archive checksum mismatch: $archive" >&2
        # Never discard an archive supplied by the caller.
        if [[ -z "${LIMBRI_SPARKLE_ARCHIVE:-}" ]]; then rm -f "$archive"; fi
        exit 1
    fi
    if [[ -z "${LIMBRI_SPARKLE_ARCHIVE:-}" && "$archive" == "$CACHE/$NAME.part" ]]; then
        mv "$archive" "$CACHE/$NAME"
        archive="$CACHE/$NAME"
    fi
    mkdir "$WORK/sdk"
    tar -xf "$archive" -C "$WORK/sdk"
    codesign --verify --deep --strict "$WORK/sdk/Sparkle.framework"
    mv "$WORK/sdk" "$SDK"
fi
echo "$SDK"
