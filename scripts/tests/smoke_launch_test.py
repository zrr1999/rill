#!/usr/bin/env -S uv run --script
# /// script
# requires-python = ">=3.11"
# dependencies = []
# ///
"""Failure boundaries for the packaged app launch driver."""

from pathlib import Path
import plistlib
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import smoke_launch


class LaunchSmokeTests(unittest.TestCase):
    def setUp(self):
        root = tempfile.TemporaryDirectory()
        self.addCleanup(root.cleanup)
        self.root = Path(root.name)

    def test_refuses_bad_checksum_before_extraction(self):
        archive = self.root / "preflight.zip"
        archive.write_bytes(b"unexpected")
        Path(f"{archive}.sha256").write_text("invalid")
        with self.assertRaisesRegex(SystemExit, "checksum"):
            smoke_launch.smoke(archive)

    def test_rejects_older_preflight_and_distribution_apps(self):
        contents = self.root / "Contents"
        contents.mkdir()
        info = {"CFBundleIdentifier": "dev.zrr.Rill", "CFBundleExecutable": "Rill"}
        for build in ({"RillBuildKind": "preflight"}, {"RillBuildKind": "release", "RillLaunchSmokeVersion": 1}):
            (contents / "Info.plist").write_bytes(plistlib.dumps(info | build))
            with self.assertRaisesRegex(SystemExit, "does not support"):
                smoke_launch.verify_app(self.root)

    def test_requires_readiness_and_cleanup_before_normal_exit(self):
        executable = self.root / "Rill"
        for command, error in [
            ("exit 0", "without confirming"),
            ("echo 'smoke: fresh ready'", "without confirming"),
            ("exit 9", "status 9"),
        ]:
            with self.subTest(command=command):
                executable.write_text(f"#!/bin/sh\n{command}\n")
                executable.chmod(0o700)
                with self.assertRaisesRegex(SystemExit, error):
                    smoke_launch.launch(executable, self.root, b"fixture", "fresh")

    def test_timeout_identifies_the_missing_transition(self):
        for output, transition in [(None, "readiness"), (b"smoke: fresh ready\n", "shutdown")]:
            expired = subprocess.TimeoutExpired("Rill", 45, output=output)
            with self.subTest(transition=transition), patch("subprocess.run", side_effect=expired):
                with self.assertRaisesRegex(SystemExit, f"waiting for {transition}"):
                    smoke_launch.launch(self.root / "Rill", self.root, b"fixture", "fresh")


if __name__ == "__main__":
    unittest.main()
