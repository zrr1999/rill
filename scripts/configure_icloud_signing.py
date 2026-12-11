# /// script
# requires-python = ">=3.12"
# dependencies = []
# ///
"""Add only the Rill CloudKit entitlements authorized by the signed profile."""

import argparse
from datetime import UTC, datetime
from pathlib import Path
import plistlib


def configure(profile: dict, existing: dict, bundle: str, certificate: bytes, environment: str) -> dict:
    allowed = profile["Entitlements"]
    team = allowed["com.apple.developer.team-identifier"]
    app = allowed["com.apple.application-identifier"]
    container = f"iCloud.{bundle}"
    services = allowed.get("com.apple.developer.icloud-services", [])
    if isinstance(services, str):
        services = [services]
    environments = allowed.get("com.apple.developer.icloud-container-environment", [])
    if isinstance(environments, str):
        environments = [environments]
    if not (
        app == f"{team}.{bundle}"
        and team in profile["TeamIdentifier"]
        and "OSX" in profile["Platform"]
        and profile["ExpirationDate"].replace(tzinfo=UTC) > datetime.now(UTC)
        and certificate in profile["DeveloperCertificates"]
        and container in allowed.get("com.apple.developer.icloud-container-identifiers", [])
        and ("CloudKit" in services or "*" in services)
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
    parser.add_argument("--verify", action="store_true", help="check the signed entitlements without changing them")
    parser.add_argument("profile", type=Path)
    parser.add_argument("entitlements", type=Path)
    parser.add_argument("bundle")
    parser.add_argument("certificate", type=Path, help="DER leaf certificate of the selected signing identity")
    parser.add_argument("environment", choices=["Development", "Production"])
    args = parser.parse_args()
    entitlements = plistlib.loads(args.entitlements.read_bytes())
    values = configure(
        plistlib.loads(args.profile.read_bytes()),
        entitlements,
        args.bundle,
        args.certificate.read_bytes(),
        args.environment,
    )
    if args.verify:
        if values != entitlements:
            parser.exit(1, "Signed app is missing its authorized CloudKit entitlements\n")
    else:
        args.entitlements.write_bytes(plistlib.dumps(values))


if __name__ == "__main__":
    main()
