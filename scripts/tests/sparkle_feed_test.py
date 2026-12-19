# /// script
# requires-python = ">=3.12"
# dependencies = []
# ///
"""Publish locally to a bare remote, including a repeat run and a switch back to Stable."""
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
import xml.etree.ElementTree as ET

SCRIPT = Path(__file__).resolve().parents[1] / "sparkle_feed.py"
NS = "http://www.andymatuschak.org/xml-namespaces/sparkle"


class FeedTests(unittest.TestCase):
    def test_publish_and_retry(self):
        with tempfile.TemporaryDirectory() as tmp:
            repo = Path(tmp)
            env = {**{k: v for k, v in os.environ.items() if not k.startswith("GIT_")}, "GITHUB_RUN_ID": "42", "GIT_CONFIG_GLOBAL": os.devnull,
                   "GIT_AUTHOR_NAME": "Test", "GIT_AUTHOR_EMAIL": "example@example.org",
                   "GIT_COMMITTER_NAME": "Test", "GIT_COMMITTER_EMAIL": "example@example.org"}

            def run(*args, check=True):
                return subprocess.run(args, cwd=repo, env=env, text=True, capture_output=True, check=check)

            def git(*args):
                return run("git", *args).stdout.strip()

            def feed(*args, check=True):
                return run(sys.executable, "-I", SCRIPT, *args, check=check)

            def publish(version, build, channel="", check=True):
                label = f"<sparkle:channel>{channel}</sparkle:channel>" if channel else ""
                (repo / "appcast.xml").write_text(
                    f'<rss xmlns:sparkle="{NS}"><channel><item>{label}'
                    f'<sparkle:version>{build}</sparkle:version>'
                    f'<sparkle:shortVersionString>{version}</sparkle:shortVersionString>'
                    f'<enclosure sparkle:edSignature="{build}"/></item></channel></rss>')
                return feed("publish", "appcast.xml", check=check)

            git("init", "-q", "-b", "main")
            git("init", "-q", "--bare", "remote.git")
            git("remote", "add", "origin", str(repo / "remote.git"))
            git("commit", "--allow-empty", "-m", "stable")
            git("tag", "v0.1.0")
            publish("0.1.0", 10)
            self.assertEqual(feed("nightly").stdout, "")
            git("commit", "--allow-empty", "-m", "next")
            plan = dict(line.split("=") for line in feed("nightly").stdout.splitlines())
            self.assertRegex(plan["version"], r"^0\.1\.1-nightly\.\d{8}\.42$")
            self.assertEqual(plan["commit"], git("rev-parse", "HEAD"))
            tag = "v" + plan["version"]
            self.assertNotEqual(feed("tag", "v1.0.0", plan["commit"], check=False).returncode, 0)
            feed("tag", tag, plan["commit"])
            feed("tag", tag, plan["commit"])
            publish(plan["version"], 20, "nightly")
            git("fetch", "--tags", "origin")
            self.assertEqual(feed("nightly").stdout, "")
            publish("0.1.1", 30)
            head = git("rev-parse", "origin/updates")
            publish("0.1.1", 30)
            self.assertNotEqual(publish("0.1.0", 10, check=False).returncode, 0)
            self.assertEqual(git("rev-parse", "origin/updates"), head)
            xml = ET.fromstring(git("show", "origin/updates:appcast.xml"))
            self.assertEqual([(i.findtext(f"{{{NS}}}channel"), i.find("enclosure").get(f"{{{NS}}}edSignature"))
                              for i in xml.findall("channel/item")], [(None, "30"), ("nightly", "20")])


if __name__ == "__main__":
    unittest.main()
