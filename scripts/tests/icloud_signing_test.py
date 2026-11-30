# /// script
# requires-python = ">=3.12"
# dependencies = []
# ///
from datetime import UTC, datetime, timedelta
import hashlib
from pathlib import Path
import sys
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from configure_icloud_signing import configure


class CloudKitSigningTests(unittest.TestCase):
    def setUp(self):
        self.fingerprint = hashlib.sha1(b"test certificate", usedforsecurity=False).hexdigest()
        self.profile = {
            "DeveloperCertificates": [b"test certificate"], "TeamIdentifier": ["TEAM"],
            "Platform": ["OSX"], "ExpirationDate": datetime.now(UTC) + timedelta(days=1),
            "Entitlements": {
                "com.apple.developer.team-identifier": "TEAM",
                "com.apple.application-identifier": "TEAM.dev.zrr.Rill",
                "com.apple.developer.icloud-container-identifiers": ["iCloud.dev.zrr.Rill"],
                "com.apple.developer.icloud-services": ["CloudKit"],
                "com.apple.developer.icloud-container-environment": ["Development", "Production"],
                "unrelated-entitlement": True,
            },
        }

    def configure(self, bundle="dev.zrr.Rill", certificate=None, environment="Production"):
        return configure(self.profile, {"com.apple.security.device.audio-input": True},
                         bundle, certificate or self.fingerprint, environment)

    def test_only_authorized_cloud_entitlements_are_added(self):
        signed = self.configure()
        self.assertTrue(signed["com.apple.security.device.audio-input"])
        self.assertEqual(signed["com.apple.developer.icloud-container-environment"], "Production")
        self.assertNotIn("unrelated-entitlement", signed)

    def test_rejects_other_certificate_app_or_environment(self):
        with self.assertRaises(ValueError):
            self.configure(certificate="another certificate")
        with self.assertRaises(ValueError):
            self.configure(bundle="dev.other")
        self.profile["Entitlements"]["com.apple.developer.icloud-container-environment"] = "Development"
        with self.assertRaises(ValueError):
            self.configure()

    def test_rejects_ios_profile_and_expired_profile(self):
        self.profile["Platform"] = ["iOS"]
        with self.assertRaises(ValueError):
            self.configure()
        self.profile["Platform"] = ["OSX"]
        self.profile["ExpirationDate"] = datetime.now(UTC) - timedelta(days=1)
        with self.assertRaises(ValueError):
            self.configure()


if __name__ == "__main__":
    unittest.main()
