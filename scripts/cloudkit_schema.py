# /// script
# requires-python = ">=3.9"
# dependencies = []
# ///
"""Check Rill's private CloudKit records or add missing development fields."""

import argparse
import os
from pathlib import Path
import plistlib
import re
import subprocess
import tempfile

CONTAINER = "iCloud.dev.zrr.Rill"
# CD runs a trusted copy of this script from main against the checked-out tag.
CONTRACT = Path("docs/schemas/rill.ckdb")
RECORD = re.compile(r'(?i:\bRECORD\s+TYPE)\s+(?:"RillSyncItem"|RillSyncItem)\s*\(([^()]*)\)\s*;')


def profile_team() -> str:
    profile = os.getenv("RILL_ICLOUD_PROVISIONING_PROFILE")
    if not profile:
        raise ValueError("Provide --team-id or set RILL_ICLOUD_PROVISIONING_PROFILE")
    data = subprocess.check_output(["security", "cms", "-D", "-i", profile], env={}, timeout=30)
    return plistlib.loads(data)["TeamIdentifier"][0]


def cktool(team: str, environment: str, action: str, *args: str) -> None:
    # Keep credentials out of argv and avoid echoing server responses in CI.
    result = subprocess.run(
        ["xcrun", "cktool", action, "--team-id", team, "--container-id", CONTAINER,
         "--environment", environment, *args],
        capture_output=True, stdin=subprocess.DEVNULL, timeout=90,
    )
    if result.returncode:
        if b"No management token found" in result.stderr:
            raise ValueError("Missing CloudKit management token. Run xcrun cktool save-token --type management.")
        raise ValueError(
            f"cktool {action} failed for {CONTAINER} ({environment}, exit {result.returncode}). "
            "Check the team, management token and schema in CloudKit Console."
        )


def record(schema: str):
    # Preserve offsets into the original export when inserting new fields.
    clean = re.sub(r"//[^\n]*|--[^\n]*|/\*.*?\*/", lambda m: " " * len(m[0]), schema, flags=re.S)
    if not re.match(r"\s*DEFINE\s+SCHEMA\b", clean, re.I):
        raise ValueError("Expected a CloudKit schema export")
    matches = list(RECORD.finditer(clean))
    if len(matches) > 1:
        raise ValueError("Duplicate RillSyncItem record type")
    return matches[0] if matches else None


def fields(body: str) -> dict[str, str]:
    result = {}
    for declaration in body.split(","):
        parts = declaration.split()
        # A GRANT can span multiple pieces, e.g. GRANT WRITE, READ TO "_creator".
        if len(parts) < 2 or parts[0].upper() == "GRANT" or parts[1].upper() == "TO":
            continue
        name = parts[0].strip('"')
        if name in result:
            raise ValueError(f"Duplicate field {name}")
        result[name] = " ".join(parts[1:]).upper()
    return result


def changes(schema: str, required: dict[str, str], initialize: bool) -> str:
    existing = record(schema)
    actual = fields(existing[1]) if existing else {}
    additions = []
    for name, expected in required.items():
        if name not in actual:
            additions.append(f"{name} {expected}")
        elif actual[name] != expected:
            raise ValueError(f"RillSyncItem.{name} requires {expected}, found {actual[name]}")
    if not additions:
        return schema
    if not initialize:
        raise ValueError("Missing RillSyncItem fields: " + ", ".join(additions))

    # cktool imports an entire schema. Retain all unrelated types, indexes and grants.
    new_fields = ",\n        ".join(additions)
    if existing is None:
        return schema + f"\nRECORD TYPE RillSyncItem (\n        {new_fields}\n);\n"
    offset = existing.start(1)
    separator = "," if existing[1].strip() else ""
    return schema[:offset] + "\n        " + new_fields + separator + schema[offset:]


def run(command: str, team: str) -> str:
    contract = record(CONTRACT.read_text(encoding="utf-8"))
    required = fields(contract[1]) if contract else {}
    if not required:
        raise ValueError("Missing local RillSyncItem contract")
    environment = "production" if command == "check-production" else "development"
    with tempfile.TemporaryDirectory() as directory:
        root = Path(directory)

        def export(name: str) -> str:
            path = root / name
            cktool(team, environment, "export-schema", "--output-file", str(path))
            return path.read_text(encoding="utf-8")

        original = export("before.ckdb")
        updated = changes(original, required, command == "init-development")
        if updated != original:
            path = root / "updated.ckdb"
            path.write_text(updated, encoding="utf-8")
            cktool(team, "development", "import-schema", "--validate", "--file", str(path))
            changes(export("after.ckdb"), required, False)
    return f"Verified {CONTAINER} {environment} RillSyncItem fields: {', '.join(required)}"


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("command", choices=["check-production", "check-development", "init-development"])
    parser.add_argument("--team-id", help="Apple team ID (defaults to the release profile's team)")
    args = parser.parse_args()
    try:
        print(run(args.command, args.team_id or profile_team()))
    except (OSError, ValueError, KeyError, IndexError, plistlib.InvalidFileException, subprocess.SubprocessError) as exc:
        parser.exit(1, f"CloudKit schema check failed: {exc}\n")


if __name__ == "__main__":
    main()
