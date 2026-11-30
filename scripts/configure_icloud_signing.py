# /// script
# requires-python = ">=3.12"
# dependencies = []
# ///
"""Add only the Rill CloudKit entitlements authorized by the signed profile."""

import argparse
from datetime import UTC, datetime
import hashlib
from pathlib import Path
import plistlib


def configure(profile: dict, existing: dict, bundle: str, identity: str, environment: str) -> dict:
    allowed = profile["Entitlements"]
    team = allowed["com.apple.developer.team-identifier"]
    app = allowed["com.apple.application-identifier"]
    container = f"iCloud.{bundle}"
    environments = allowed.get("com.apple.developer.icloud-container-environment", [])
    if isinstance(environments, str):
        environments = [environments]
    fingerprints = {hashlib.sha1(cert, usedforsecurity=False).hexdigest().upper() for cert in profile["DeveloperCertificates"]}
    if not (
        app == f"{team}.{bundle}"
        and team in profile["TeamIdentifier"]
        and "OSX" in profile["Platform"]
        and profile["ExpirationDate"].replace(tzinfo=UTC) > datetime.now(UTC)
        and identity.upper() in fingerprints
        and container in allowed.get("com.apple.developer.icloud-container-identifiers", [])
        and "CloudKit" in allowed.get("com.apple.developer.icloud-services", [])
        and environment in environments
    ):
        raise ValueError("Profile does not authorize this Mac app, signing certificate, CloudKit container and environment")
    return {
        **existing,
        "com.apple.application-identifier": app,
        "com.apple.developer.team-identifier": team,
        "com.apple.developer.icloud-container-identifiers": [container],
        "com.apple.developer.icloud-services": ["CloudKit"],
        "com.apple.developer.icloud-container-environment": environment,
    }


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("profile", type=Path)
    parser.add_argument("entitlements", type=Path)
    parser.add_argument("bundle")
    parser.add_argument("identity")
    parser.add_argument("environment", choices=["Development", "Production"])
    args = parser.parse_args()
    values = configure(
        plistlib.loads(args.profile.read_bytes()),
        plistlib.loads(args.entitlements.read_bytes()),
        args.bundle,
        args.identity,
        args.environment,
    )
    args.entitlements.write_bytes(plistlib.dumps(values))


if __name__ == "__main__":
    main()
