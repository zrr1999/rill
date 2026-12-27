#!/usr/bin/env -S uv run --script
# /// script
# requires-python = ">=3.11"
# dependencies = []
# ///
"""Exercise one locally built preflight archive with a disposable profile."""

import argparse
import os
from pathlib import Path
import plistlib
import subprocess
import tempfile
import time

from file_io import read_regular_file, sha256

LSREGISTER = "/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"


def verify_app(app: Path) -> Path:
    info = plistlib.loads((app / "Contents/Info.plist").read_bytes())
    # Older preflight apps ignore unknown flags and would start with the user's data.
    if (info.get("CFBundleIdentifier") != "dev.zrr.Rill" or info.get("CFBundleExecutable") != "Rill"
            or info.get("RillBuildKind") != "preflight" or info.get("RillLaunchSmokeVersion") != 1):
        raise SystemExit("This archive does not support isolated launch testing.")
    subprocess.run(["codesign", "--verify", "--deep", "--strict", app], check=True)
    return app / "Contents/MacOS/Rill"


def launch(executable: Path, profile: Path, key: bytes, phase: str, timeout: float = 45) -> None:
    ready = f"smoke: {phase} ready".encode()
    started = time.monotonic()
    print(f"Starting {phase}", flush=True)
    try:
        result = subprocess.run(
            [executable, "--smoke-launch", phase],
            cwd=profile,
            env={"HOME": str(profile), "CFFIXED_USER_HOME": str(profile), "TMPDIR": f"{profile}/", "PATH": os.defpath},
            input=key, stdout=subprocess.PIPE, timeout=timeout,
        )
    except subprocess.TimeoutExpired as error:
        waiting_for = "shutdown" if ready in (error.stdout or b"").splitlines() else "readiness"
        raise SystemExit(f"{phase} timed out waiting for {waiting_for} after {timeout}s") from None
    if result.returncode:
        raise SystemExit(f"{phase} exited with status {result.returncode}")
    markers = [line for line in result.stdout.splitlines() if line.startswith(b"smoke: ")]
    if markers != [ready, b"smoke: shutdown complete"]:
        raise SystemExit(f"{phase} exited without confirming readiness and shutdown")
    print(f"PASS {phase} ({time.monotonic() - started:.2f}s)", flush=True)


def smoke(archive: Path) -> None:
    digest = sha256(archive)
    checksum = read_regular_file(Path(f"{archive}.sha256"), max_bytes=4096)
    if checksum.decode("utf-8").strip() != f"{digest}  {archive.name}":
        raise SystemExit("Preflight archive checksum mismatch.")
    with tempfile.TemporaryDirectory(prefix="rill-launch-") as temporary:
        root = Path(temporary).resolve()
        subprocess.run(["ditto", "-x", "-k", archive, root], check=True)
        app = root / "Rill.app"
        executable = verify_app(app)
        profile = root / "profile"
        profile.mkdir(mode=0o700)
        key = os.urandom(32)
        reports = Path.home() / "Library/Logs/DiagnosticReports"
        previous = set(reports.glob("Rill*.ips"))
        try:
            for phase in ("fresh", "change", "restore"):
                launch(executable, profile, key, phase)
            for report in set(reports.glob("Rill*.ips")) - previous:
                if os.fsencode(app) in report.read_bytes():
                    raise SystemExit("A crash report was generated for the temporary app.")
        finally:
            subprocess.run([LSREGISTER, "-u", app], check=False, stdout=subprocess.DEVNULL)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("archive", type=Path)
    smoke(parser.parse_args().archive)
