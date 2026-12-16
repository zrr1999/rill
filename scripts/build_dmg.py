#!/usr/bin/env -S uv run --script
# /// script
# requires-python = ">=3.11"
# dependencies = ["dmgbuild==2.0.0"]
# ///
"""Build Rill's drag-to-install Finder window around the signed app."""

import argparse
from pathlib import Path
import subprocess
from tempfile import TemporaryDirectory


def build(app: Path, destination: Path) -> None:
    import dmgbuild

    artwork = Path(__file__).resolve().parents[1] / "Resources/AppIcon/InstallBackground.svg"

    def verify_copy(mount_point, _settings):
        subprocess.run(["/usr/bin/codesign", "--verify", "--deep", "--strict", Path(mount_point) / app.name], check=True)

    with TemporaryDirectory() as temporary:
        background = Path(temporary) / "background.png"
        for width, name in [(640, background), (1280, background.with_stem("background@2x"))]:
            subprocess.run(
                ["/usr/bin/sips", "-s", "format", "png", "--resampleWidth", str(width), artwork, "--out", name],
                check=True,
                stdout=subprocess.DEVNULL,
            )
        dmgbuild.build_dmg(
            str(destination),
            app.stem,
            settings={
                "format": "UDZO",
                "files": [str(app)],
                "symlinks": {"Applications": "/Applications"},
                "background": str(background),
                "window_rect": ((160, 140), (640, 380)),
                "icon_locations": {app.name: (147, 138), "Applications": (493, 138)},
                "icon_size": 112,
                "create_hook": verify_copy,
            },
        )


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("app", type=Path)
    parser.add_argument("destination", type=Path)
    args = parser.parse_args()
    app, destination = args.app.resolve(), args.destination.resolve()
    if not app.is_dir() or app.suffix != ".app":
        parser.error("expected an existing .app bundle")
    if destination.suffix != ".dmg" or destination.is_dir() or destination.is_relative_to(app):
        parser.error("expected a .dmg file outside the app bundle")
    build(app, destination)
