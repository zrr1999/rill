# /// script
# requires-python = ">=3.12"
# dependencies = []
# ///
import base64
import hashlib
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

SCRIPTS = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(SCRIPTS))
import publish_release as release


class ReleaseTagTests(unittest.TestCase):
    def test_pushes_and_manual_rehearsals_resolve_the_expected_commit(self):
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            env = {k: v for k, v in os.environ.items() if not k.startswith("GIT_")}
            env.update(GIT_CONFIG_GLOBAL=os.devnull, GIT_CONFIG_NOSYSTEM="1")

            def git(*args):
                return subprocess.check_output(["git", "-c", "user.name=Test", "-c", "user.email=t@example.org",
                                                *args], cwd=root, env=env, text=True).strip()

            def resolve(tag, pushed=""):
                return subprocess.run(["bash", SCRIPTS / "resolve_release_tag.sh", tag, pushed], cwd=root,
                                      env=env, text=True, capture_output=True)

            git("init", "-q", "-b", "main")
            git("remote", "add", "origin", ".")
            git("commit", "-q", "--allow-empty", "-m", "candidate")
            commit = git("rev-parse", "HEAD")
            git("tag", "v1.0.0")
            git("tag", "-a", "v1.0.1", "-m", "annotated")
            annotation = git("rev-parse", "refs/tags/v1.0.1")
            git("switch", "-qc", "side")
            git("commit", "-q", "--allow-empty", "-m", "side")
            side = git("rev-parse", "HEAD")
            git("tag", "v9.0.0")
            git("switch", "-q", "main")
            git("commit", "-q", "--allow-empty", "-m", "main")
            head = git("rev-parse", "HEAD")
            for tag, pushed, obj in (("v1.0.0", commit, commit), ("v1.0.1", annotation, annotation),
                                     ("v1.0.1", commit, annotation), ("v1.0.1", "", annotation)):
                with self.subTest(tag=tag, pushed=pushed):
                    self.assertEqual(resolve(tag, pushed).stdout, f"commit={commit}\nobject={obj}\n")
            self.assertEqual(resolve("v2.0.0").stdout, f"commit={head}\nobject=\n")
            self.assertNotIn("v2.0.0", git("tag", "--list").splitlines())
            for tag, pushed in (("v9.0.0", side), ("v1.0.1", side), ("v2.0.0", head), ("v2.00.0", "")):
                with self.subTest(tag=tag, pushed=pushed):
                    self.assertNotEqual(resolve(tag, pushed).returncode, 0)


class PublicationTests(unittest.TestCase):
    tag = "v1.2.3"
    obj = "a" * 40
    commit = "b" * 40

    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.dist = Path(tmp.name)
        image = b"verified fixture"
        (self.dist / release.DMG).write_bytes(image)
        (self.dist / release.SUM).write_text(f"{hashlib.sha256(image).hexdigest()}  Rill.dmg\n")
        self.write_item()
        self.release = None
        self.release_id = "12"
        self.remote_object = self.obj
        self.writes = []
        self.interrupt_after_first = False
        self.move_after_upload = False
        self.keep_draft = False
        mock = patch.object(release, "gh", side_effect=self.github)
        self.addCleanup(mock.stop)
        self.requests = mock.start()

    def write_item(self, channel=""):
        signature = base64.b64encode(bytes(64)).decode()
        length = (self.dist / release.DMG).stat().st_size
        (self.dist / release.FEED).write_text(
            f'<rss xmlns:sparkle="{release.NS[1:-1]}"><channel><item>{channel}'
            f'<sparkle:version>12</sparkle:version><sparkle:shortVersionString>{self.tag[1:]}</sparkle:shortVersionString>'
            f'<enclosure url="https://github.com/zrr1999/rill/releases/download/{self.tag}/Rill.dmg" '
            f'length="{length}" sparkle:edSignature="{signature}"/></item></channel></rss>'
        )

    def test_nightly_requires_its_channel_and_publishes_as_prerelease(self):
        self.tag = "v1.2.4-nightly.20261212.42"
        self.write_item()
        with self.assertRaisesRegex(ValueError, "Sparkle item"):
            self.stage()
        self.requests.assert_not_called()
        self.write_item("<sparkle:channel>nightly</sparkle:channel>")
        self.assertTrue(self.stage()["prerelease"])
        self.assertTrue(self.stage(publish=True)["prerelease"])
        self.assertEqual(len(self.release["assets"]), 3)

    def test_changed_feed_cannot_be_published(self):
        self.stage()
        path = self.dist / release.FEED
        path.write_bytes(path.read_bytes() + b"\n")
        with self.assertRaisesRegex(ValueError, "appcast.xml differs"):
            self.stage(publish=True)

    def github(self, *args):
        if args[0] == "api":
            if "/git/ref/" in args[1]:
                return self.remote_object
            if args[1] == "graphql":
                self.assertIn(f"query={release.RELEASE_BY_TAG_QUERY}", args)
                self.assertIn(f"owner={release.OWNER}", args)
                self.assertIn(f"name={release.NAME}", args)
                self.assertIn(f"tag={self.tag}", args)
                return self.release_id if self.release else ""
            if args[1].endswith(f"/releases/{self.release_id}"):
                return json.dumps(self.release)
            self.fail(args)
        self.assertEqual(args[0], "release")
        self.writes.append(args[1])
        if args[1] == "create":
            self.assertIn("--draft", args)
            self.assertIn("--verify-tag", args)
            self.release = {"draft": True, "prerelease": "--prerelease=true" in args, "assets": [], "html_url": "https://github.com/zrr1999/rill/releases/test"}
        elif args[1] == "upload":
            self.assertTrue(self.release["draft"])
            self.assertNotIn("--clobber", args)
            for name in args[args.index("--repo") + 2:]:
                path = Path(name)
                self.assertFalse(any(a["name"] == path.name for a in self.release["assets"]))
                self.release["assets"].append({"name": path.name, "digest": "sha256:" + hashlib.sha256(path.read_bytes()).hexdigest()})
                if self.interrupt_after_first:
                    raise RuntimeError("interrupted")
            if self.move_after_upload:
                self.remote_object = "f" * 40
        elif args[1] == "edit":
            self.assertIn("--draft=false", args)
            self.release["draft"] = self.keep_draft
            self.release["prerelease"] = "--prerelease=true" in args
        else:
            self.fail(args)
        return ""

    def stage(self, publish=False):
        return release.stage_release(self.tag, self.commit, self.obj, self.dist, publish)

    def test_only_verified_complete_draft_can_be_published(self):
        with self.assertRaisesRegex(ValueError, "No release draft"):
            self.stage(publish=True)
        self.assertTrue(self.stage()["draft"])
        self.assertFalse(self.stage(publish=True)["draft"])
        self.assertFalse(self.stage()["draft"])
        self.stage(publish=True)
        self.assertEqual(self.writes, ["create", "upload", "edit"])

    def test_actions_requests_review_only_for_a_draft_and_identifies_its_dmg(self):
        outputs, summary = self.dist / "outputs", self.dist / "summary"
        args = ["publish_release.py", "draft", self.tag, self.commit, self.obj, str(self.dist)]
        with patch.dict(os.environ, {"GITHUB_OUTPUT": str(outputs), "GITHUB_STEP_SUMMARY": str(summary)}), patch.object(sys, "argv", args):
            release.main()
            self.assertEqual(outputs.read_text().splitlines(), ["pending=true", f"url={self.release['html_url']}"])
            self.assertIn((self.dist / release.SUM).read_text().strip(), summary.read_text())
            self.assertIn(self.release["html_url"], summary.read_text())
            self.stage(publish=True)
            outputs.unlink()
            summary.unlink()
            release.main()
            self.assertIn("pending=false", outputs.read_text().splitlines())
            self.assertFalse(summary.exists())

    def test_github_must_confirm_publication_after_approval(self):
        self.stage()
        self.keep_draft = True
        with self.assertRaisesRegex(ValueError, "did not publish"):
            self.stage(publish=True)
        self.assertTrue(self.release["draft"])

    def test_interrupted_draft_upload_recovers_using_the_same_artifact(self):
        self.interrupt_after_first = True
        with self.assertRaisesRegex(RuntimeError, "interrupted"):
            self.stage()
        with self.assertRaisesRegex(ValueError, "Missing verified assets"):
            self.stage(publish=True)
        self.interrupt_after_first = False
        self.stage()
        self.stage(publish=True)
        self.assertEqual(self.writes, ["create", "upload", "upload", "edit"])

    def test_drift_or_changed_bytes_block_publication_and_replacement(self):
        self.move_after_upload = True
        with self.assertRaisesRegex(ValueError, "changed after the build"):
            self.stage()
        self.assertTrue(self.release["draft"])
        self.remote_object = self.obj
        self.writes.clear()
        self.release["assets"][0]["digest"] = "sha256:changed"
        for draft in (True, False):
            self.release["draft"] = draft
            for publish in (True, False):
                with self.assertRaisesRegex(ValueError, "differs from"):
                    self.stage(publish=publish)
        self.assertEqual(self.writes, [])

    def test_bad_sidecar_stops_before_any_request(self):
        (self.dist / release.SUM).write_text("0" * 64 + "  another.dmg\n")
        with self.assertRaisesRegex(ValueError, "does not match"):
            self.stage()
        self.requests.assert_not_called()

    def test_unexpected_release_identifier_is_rejected(self):
        self.release = {"draft": True, "prerelease": False, "assets": [], "html_url": "https://github.com/zrr1999/rill/releases/test"}
        self.release_id = "../releases"
        with self.assertRaisesRegex(ValueError, "Unexpected release identifier"):
            self.stage()


if __name__ == "__main__":
    unittest.main()
