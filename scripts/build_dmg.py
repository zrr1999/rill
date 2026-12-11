#!/usr/bin/env -S uv run --script
# /// script
# requires-python = ">=3.11"
# dependencies = ["dmgbuild==2.0.0"]
# ///
"""Build Rill's drag-to-install Finder window around the signed app."""

from pathlib import Path
import subprocess
import sys
from tempfile import TemporaryDirectory

import dmgbuild


def build(app: Path, destination: Path) -> None:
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
    build(Path(sys.argv[1]).resolve(strict=True), Path(sys.argv[2]).resolve())
