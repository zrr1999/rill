# /// script
# requires-python = ">=3.12"
# dependencies = []
# ///
import os
from pathlib import Path
import plistlib
import subprocess
import sys
import unittest
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "scripts"))
import cloudkit_schema as schema

OTHER = '''DEFINE SCHEMA
    RECORD TYPE Users ("___recordID" REFERENCE QUERYABLE, roles LIST<INT64>);
'''
COMPLETE = OTHER + '''
    RECORD TYPE "RillSyncItem" (
        "___recordID" REFERENCE,
        attachment ASSET,
        "mutation" ENCRYPTED STRING,
        extra STRING QUERYABLE,
        body ENCRYPTED BYTES,
        removed ENCRYPTED INT64,
        GRANT WRITE, READ TO "_creator",
        GRANT CREATE, READ TO "_icloud"
    );
'''


class CloudKitSchemaTests(unittest.TestCase):
    def setUp(self):
        self.remote = COMPLETE
        self.calls = []
        self.ignore_write = False
        self.contract = ROOT / "docs/schemas/rill.ckdb"
        for mock in (patch.object(schema, "CONTRACT", self.contract),
                     patch.object(subprocess, "run", side_effect=self.invoke)):
            mock.start()
            self.addCleanup(mock.stop)

    def invoke(self, argv, **kwargs):
        self.assertEqual(argv[:2], ["xcrun", "cktool"])
        self.assertEqual(argv[3:8], ["--team-id", "TEAM", "--container-id", "iCloud.dev.zrr.Rill", "--environment"])
        self.assertTrue(kwargs["capture_output"])
        action, environment = argv[2], argv[8]
        self.calls.append((action, environment))
        if action == "export-schema":
            self.assertEqual(argv[9:-1], ["--output-file"])
            Path(argv[-1]).write_text(self.remote)
        else:
            self.assertEqual((action, environment), ("import-schema", "development"))
            self.assertEqual(argv[9:-1], ["--validate", "--file"])
            if not self.ignore_write:
                self.remote = Path(argv[-1]).read_text()
        return subprocess.CompletedProcess(argv, 0)

    def test_check_accepts_additions_and_ignores_export_order_without_importing(self):
        for environment in ("production", "development"):
            schema.run("check-" + environment, "TEAM")
        self.assertEqual(self.calls, [("export-schema", "production"), ("export-schema", "development")])

    def test_checks_require_each_encrypted_field_and_asset_on_the_exact_type(self):
        for field in ("body ENCRYPTED BYTES", "removed ENCRYPTED INT64", '"mutation" ENCRYPTED STRING', "attachment ASSET"):
            with self.subTest(field=field):
                self.remote = COMPLETE.replace(field, "/* " + field + " */")
                with self.assertRaisesRegex(ValueError, "Missing RillSyncItem"):
                    schema.run("check-production", "TEAM")
        self.remote = COMPLETE.replace("RillSyncItem", "RillSyncItemLegacy")
        with self.assertRaisesRegex(ValueError, "Missing RillSyncItem"):
            schema.run("check-production", "TEAM")
        self.assertEqual(self.calls, [("export-schema", "production")] * 5)

    def test_init_preserves_other_types_and_is_idempotent(self):
        self.remote = OTHER
        schema.run("init-development", "TEAM")
        self.assertTrue(self.remote.startswith(OTHER))
        self.assertIn("RECORD TYPE RillSyncItem", self.remote)
        schema.run("init-development", "TEAM")
        self.assertEqual(self.calls, [(action, "development") for action in
                                     ("export-schema", "import-schema", "export-schema", "export-schema")])

    def test_init_adds_only_missing_fields_and_requires_confirmed_readback(self):
        self.remote = COMPLETE.replace("attachment ASSET,", "")
        self.ignore_write = True
        with self.assertRaisesRegex(ValueError, "attachment"):
            schema.run("init-development", "TEAM")
        self.ignore_write = False
        schema.run("init-development", "TEAM")
        self.assertEqual(self.remote.replace("attachment ASSET,", "").split(),
                         COMPLETE.replace("attachment ASSET,", "").split())

    def test_never_overwrite_incompatible_or_unreadable_schema(self):
        for invalid in ("", COMPLETE.replace("ENCRYPTED BYTES", "BYTES"),
                        COMPLETE.replace("ASSET", "STRING"), COMPLETE + COMPLETE):
            self.remote = invalid
            for command in ("check-production", "init-development"):
                with self.subTest(command=command, schema=invalid), self.assertRaises(ValueError):
                    schema.run(command, "TEAM")
        self.assertTrue(all(op == "export-schema" for op, _ in self.calls))

    def test_cktool_failure_keeps_token_and_output_out_of_diagnostics(self):
        failure = subprocess.CompletedProcess([], 64, b"", b"sensitive")
        with patch.dict(os.environ, CLOUDKIT_MANAGEMENT_TOKEN="sensitive"), \
                patch.object(subprocess, "run", return_value=failure) as call:
            with self.assertRaisesRegex(ValueError, "export-schema failed") as error:
                schema.run("check-production", "TEAM")
            self.assertNotIn("sensitive", str(error.exception))
            self.assertNotIn("sensitive", str(call.call_args))
            call.assert_called_once()

    def test_missing_token_explains_local_setup_without_importing(self):
        failure = subprocess.CompletedProcess([], 64, b"", b"Error: No management token found")
        with patch.object(subprocess, "run", return_value=failure) as call:
            with self.assertRaisesRegex(ValueError, "cktool save-token --type management"):
                schema.run("init-development", "TEAM")
            call.assert_called_once()
            self.assertEqual(call.call_args.args[0][2], "export-schema")

    def test_release_uses_the_signing_profile_team(self):
        with patch.dict(os.environ, {}, clear=True), self.assertRaisesRegex(ValueError, "PROVISIONING_PROFILE"):
            schema.profile_team()
        profile = plistlib.dumps({"TeamIdentifier": ["TEAM"]})
        with patch.dict(os.environ, RILL_ICLOUD_PROVISIONING_PROFILE="profile"), \
                patch.object(subprocess, "check_output", return_value=profile) as decode:
            self.assertEqual(schema.profile_team(), "TEAM")
            self.assertEqual(decode.call_args.args[0], ["security", "cms", "-D", "-i", "profile"])


if __name__ == "__main__":
    unittest.main()
