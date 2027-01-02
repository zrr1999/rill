"""Exercise scope selection on actual Git trees, including merge group bases."""

import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

DETECT = Path(__file__).with_name("detect.py").resolve()


DOCS = {"docs_only": "true", "app": "false", "performance_workloads": "false"}
FULL = {"docs_only": "false", "app": "true", "performance_workloads": "true"}


class ScopeTest(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        # Commit hooks can supply an index that belongs to the calling repo.
        self.env = {k: v for k, v in os.environ.items() if not k.startswith("GIT_")}
        self.git("init", "-q")
        self.base = self.commit("docs/guide.md")

    def git(self, *args):
        return subprocess.check_output(
            ["git", *args], cwd=self.root, env=self.env, text=True
        ).strip()

    def commit(self, *paths):
        for name in paths:
            path = self.root / name
            path.parent.mkdir(parents=True, exist_ok=True)
            with path.open("a") as file:
                file.write("change\n")
        self.git("add", "-A")
        self.git(
            "-c", "user.name=CI", "-c", "user.email=ci@example.org",
            "commit", "-qm", "fixture", "--allow-empty", "--no-gpg-sign",
        )
        return self.git("rev-parse", "HEAD")

    def scope(self, base, head, event="pull_request"):
        raw = subprocess.check_output(
            [sys.executable, "-I", str(DETECT), base, head, event],
            cwd=self.root, env=self.env, text=True,
        )
        return dict(line.split("=") for line in raw.splitlines())

    def test_verified_range(self):
        head = self.commit("docs/guide.md", "docs/参考.md")
        for event in ("pull_request", "merge_group"):
            self.assertEqual(self.scope(self.base, head, event), DOCS)
            self.assertEqual(self.scope(head, head, event), FULL)
            self.assertEqual(self.scope(self.base, self.base, event), FULL)
        self.assertEqual(self.scope(head, self.commit()), FULL)

    def test_deletion_rename_and_symlink(self):
        guide = self.root / "docs/guide.md"
        guide.rename(self.root / "docs/new.md")
        head = self.commit()
        self.assertEqual(self.scope(self.base, head), FULL)
        guide.symlink_to("new.md")
        self.assertEqual(self.scope(head, self.commit()), FULL)

    def test_non_doc_beyond_first_page(self):
        head = self.commit(*(f"docs/{i}.md" for i in range(301)), "src/code")
        self.assertEqual(self.scope(self.base, head, "merge_group"), FULL)

    def test_packaged_notices_and_site_configuration(self):
        base = self.base
        for name in ("README.md", "docs/input-method-dependencies.md", "docs/release-qa-checklist.md"):
            head = self.commit(name)
            self.assertEqual(self.scope(base, head), {**FULL, "performance_workloads": "false"})
            self.assertEqual(self.scope(base, head, "merge_group"), FULL)
            base = head
        site = self.commit("zensical.toml", "CONTRIBUTING.md")
        self.assertEqual(self.scope(base, site), {**DOCS, "docs_only": "false"})
        self.assertEqual(self.scope(base, site, "merge_group"), FULL)

    def test_workload_and_detector_changes(self):
        head = self.commit("Sources/RillRecords/Record.swift", "docs/guide.md")
        self.assertEqual(self.scope(self.base, head), FULL)
        self.assertEqual(self.scope(head, self.commit(".github/actions/detect-changes/action.yml")), FULL)

if __name__ == "__main__":
    unittest.main()
