"""Finder presentation for the Limbri drag-to-install disk image."""

import sys
from pathlib import Path

from dmgbuild import build_dmg


def package(app, background, destination):
    # Finder may keep the user's path and status bars visible (56 pt).
    # Leave room for both bars beneath the labels. Never change FinderInfo on
    # the signed app to hide its extension, as that breaks strict verification.
    settings = {
        "format": "UDZO",
        "files": [str(app)],
        "symlinks": {"Applications": "/Applications"},
        "icon": str(app / "Contents/Resources/AppIcon.icns"),
        "background": str(background),
        "window_rect": ((280, 224), (560, 360)),
        "icon_locations": {app.name: (132, 148), "Applications": (428, 148)},
        "icon_size": 128,
        "text_size": 12,
    }
    build_dmg(str(destination), "Limbri", settings=settings, lookForHiDPI=False)


if __name__ == "__main__":
    package(*map(Path, sys.argv[1:]))
