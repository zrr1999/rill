# /// script
# requires-python = ">=3.12"
# dependencies = []
# ///
from datetime import UTC, datetime, timedelta
from pathlib import Path
import plistlib
import subprocess
import sys
import tempfile
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from configure_icloud_signing import configure


class CloudKitSigningTests(unittest.TestCase):
    def setUp(self):
        self.certificate = b"test certificate"
        self.profile = {
            "DeveloperCertificates": [self.certificate], "TeamIdentifier": ["TEAM"],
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
                         bundle, self.certificate if certificate is None else certificate, environment)

    def test_only_authorized_cloud_entitlements_are_added(self):
        signed = self.configure()
        self.assertTrue(signed["com.apple.security.device.audio-input"])
        self.assertEqual(signed["com.apple.developer.icloud-container-environment"], "Production")
        self.assertNotIn("unrelated-entitlement", signed)

    def test_wildcard_services_authorize_only_the_app_cloudkit_container(self):
        allowed = self.profile["Entitlements"]
        for grant in ("*", ["*"]):
            with self.subTest(grant=grant):
                allowed["com.apple.developer.icloud-services"] = grant
                signed = self.configure()
                self.assertEqual(signed["com.apple.developer.icloud-services"], ["CloudKit"])
                self.assertEqual(signed["com.apple.developer.icloud-container-identifiers"], ["iCloud.dev.zrr.Rill"])
        allowed["com.apple.developer.icloud-container-identifiers"] = ["iCloud.dev.other"]
        with self.assertRaises(ValueError):
            self.configure()

    def test_verify_packaged_signature_requires_the_exact_production_grants(self):
        script = Path(__file__).resolve().parents[1] / "configure_icloud_signing.py"
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            profile, signed, certificate = (root / name for name in ("profile", "signed", "certificate"))
            profile.write_bytes(plistlib.dumps(self.profile))
            certificate.write_bytes(self.certificate)
            good = self.configure()
            for values, expected in ((good, True), ({}, False), (self.configure(environment="Development"), False),
                                     ({**good, "com.apple.developer.icloud-container-identifiers": ["iCloud.dev.other"]}, False)):
                with self.subTest(values=values):
                    original = plistlib.dumps(values)
                    signed.write_bytes(original)
                    result = subprocess.run([sys.executable, script, "--verify", profile, signed, "dev.zrr.Rill",
                                             certificate, "Production"], capture_output=True)
                    self.assertEqual(result.returncode == 0, expected, result.stderr)
                    self.assertEqual(signed.read_bytes(), original)

    def test_service_grant_must_match_the_whole_name(self):
        for grant in ("CloudDocuments", "NotCloudKit", ["CloudDocuments"]):
            with self.subTest(grant=grant):
                self.profile["Entitlements"]["com.apple.developer.icloud-services"] = grant
                with self.assertRaises(ValueError):
                    self.configure()

    def test_rejects_other_certificate_app_or_environment(self):
        with self.assertRaises(ValueError):
            self.configure(certificate=b"another certificate")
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
