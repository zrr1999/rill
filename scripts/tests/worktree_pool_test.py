#!/usr/bin/env -S uv run --script
# /// script
# requires-python = ">=3.11"
# dependencies = []
# ///
"""Behavioral checks for fixed-slot worktree pooling, stack affinity, and build cache GC."""

from __future__ import annotations

from contextlib import contextmanager, redirect_stderr, redirect_stdout
import io
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import time
import unittest

sys.dont_write_bytecode = True
sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import worktree_pool as pool


def run_git(cwd: Path, *args: str) -> str:
    env = {
        **{k: v for k, v in os.environ.items() if not k.startswith("GIT_")},
        "GIT_CONFIG_GLOBAL": os.devnull,
        "GIT_CONFIG_NOSYSTEM": "1",
        "GIT_AUTHOR_NAME": "Test User",
        "GIT_AUTHOR_EMAIL": "test@example.com",
        "GIT_COMMITTER_NAME": "Test User",
        "GIT_COMMITTER_EMAIL": "test@example.com",
    }
    return subprocess.check_output(
        ["git", *args], cwd=cwd, env=env, text=True, stderr=subprocess.DEVNULL
    ).strip()


@contextmanager
def hold_lock(lock_file: Path):
    lock_file.parent.mkdir(parents=True, exist_ok=True)
    lock_file.touch()
    holder = subprocess.Popen(
        [
            sys.executable,
            "-c",
            "import fcntl, sys, time; f=open(sys.argv[1], 'a+b'); "
            "fcntl.flock(f, fcntl.LOCK_EX); print('ready', flush=True); time.sleep(10)",
            str(lock_file),
        ],
        stdout=subprocess.PIPE,
        text=True,
    )
    try:
        assert holder.stdout is not None
        assert holder.stdout.readline().strip() == "ready"
        yield
    finally:
        holder.terminate()
        if holder.stdout is not None:
            holder.stdout.close()
        holder.wait(timeout=5)


class WorktreePoolTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name).resolve()
        self.origin = self.root / "origin.git"
        self.repo = self.root / "rill"
        self.pool_root = self.repo / ".agents/worktrees/github/zrr1999/rill"
        self.origin.mkdir()
        run_git(self.origin, "init", "--bare", "-b", "main")
        self.repo.mkdir()
        run_git(self.repo, "init", "-b", "main")
        (self.repo / ".gitignore").write_text(".build/\n.artifacts/\n/.agents/worktrees/\n")
        (self.repo / "README.md").write_text("hello\n")
        run_git(self.repo, "add", ".gitignore", "README.md")
        run_git(self.repo, "commit", "-m", "initial")
        run_git(self.repo, "remote", "add", "origin", str(self.origin))
        run_git(self.repo, "push", "-u", "origin", "main")
        run_git(self.repo, "remote", "set-head", "origin", "main")

    def invoke(self, *args: str) -> tuple[str, str]:
        stdout = io.StringIO()
        stderr = io.StringIO()
        argv = ["--repo", str(self.repo), "--pool-root", str(self.pool_root), *args]
        with redirect_stdout(stdout), redirect_stderr(stderr):
            pool.main(argv)
        return stdout.getvalue(), stderr.getvalue()

    def test_pool_enforces_four_slot_cap_and_reuses_released_warm_slot(self):
        paths = []
        for idx in range(1, 5):
            out, _ = self.invoke("acquire", f"feat/task-{idx}", "--create", "--task", f"t{idx}")
            path = Path(out.strip())
            self.assertEqual(path.name, f"slot-{idx}")
            self.assertEqual(run_git(path, "branch", "--show-current"), f"feat/task-{idx}")
            paths.append(path)

        with self.assertRaisesRegex(pool.PoolError, "All 4 worktree pool slots"):
            self.invoke("acquire", "feat/task-5", "--create")

        # Mark slot-2 as warm with a .build directory and release slot-1 (cold) + slot-2 (warm).
        (paths[1] / ".build").mkdir()
        (paths[1] / ".build/marker").write_bytes(b"warm")
        self.invoke("release", "slot-1", "--no-hint")
        self.invoke("release", "slot-2", "--no-hint")

        out, _ = self.invoke("acquire", "feat/task-5", "--create", "--json")
        result = json.loads(out)
        self.assertEqual(result["slot"], "slot-2")
        self.assertTrue(result["reused"])
        self.assertTrue((Path(result["path"]) / ".build/marker").is_file())

    def test_stack_affinity_reuses_active_slot_and_prefers_matching_idle_slot(self):
        out, _ = self.invoke("acquire", "stack/layer-1", "--create", "--stack", "auth-stack")
        slot_path = Path(out.strip())
        self.assertEqual(slot_path.name, "slot-1")
        (slot_path / ".build").mkdir()
        (slot_path / ".build/cache").write_bytes(b"hot")

        # --create on an already-checked-out branch must fail rather than silently reuse.
        with self.assertRaisesRegex(pool.PoolError, "already exists locally"):
            self.invoke("acquire", "stack/layer-1", "--create", "--stack", "auth-stack")

        # Flag injection in --base must be rejected.
        with self.assertRaisesRegex(pool.PoolError, "Invalid base ref"):
            self.invoke("acquire", "stack/layer-2", "--create", "--base=--force")

        # Dirty working tree in the active stack slot must block switching layers or taking a second slot.
        (slot_path / "README.md").write_text("dirty\n")
        with self.assertRaisesRegex(pool.PoolError, "uncommitted"):
            self.invoke("acquire", "stack/layer-2", "--create", "--base", "stack/layer-1", "--stack", "auth-stack")

        run_git(slot_path, "add", "README.md")
        run_git(slot_path, "commit", "-m", "layer 1")
        run_git(slot_path, "push", "-u", "origin", "stack/layer-1")

        # Clean active stack slot switches in place rather than allocating slot-2.
        out, _ = self.invoke(
            "acquire", "stack/layer-2", "--create", "--base", "stack/layer-1", "--stack", "auth-stack", "--json"
        )
        second = json.loads(out)
        self.assertEqual(second["slot"], "slot-1")
        self.assertTrue(second["reused"])
        self.assertEqual(run_git(slot_path, "branch", "--show-current"), "stack/layer-2")

        # Allocate slot-2 for an unrelated task, warm it, and release both (twice on slot-1 for idempotency).
        out2, _ = self.invoke("acquire", "feat/other", "--create")
        slot2 = Path(out2.strip())
        (slot2 / ".build").mkdir()
        (slot2 / ".build/cache").write_bytes(b"other")
        self.invoke("release", "slot-1", "--no-hint")
        idempotent = json.loads(self.invoke("release", "slot-1", "--no-hint", "--json")[0])
        self.assertEqual(idempotent["preservedLastStack"], "auth-stack")
        self.invoke("release", "slot-2", "--no-hint")

        # Unrelated task prefers unaffiliated slot-2 so slot-1 keeps its auth-stack cache.
        out3, _ = self.invoke("acquire", "feat/third", "--create", "--json")
        self.assertEqual(json.loads(out3)["slot"], "slot-2")

        # Returning to auth-stack picks slot-1 via lastStack affinity.
        out4, _ = self.invoke("acquire", "stack/layer-3", "--create", "--stack", "auth-stack", "--json")
        self.assertEqual(json.loads(out4)["slot"], "slot-1")

    def test_orphaned_lease_reclaims_capacity_without_deadlock(self):
        out, _ = self.invoke("acquire", "feat/orphan", "--create", "--stack", "s1", "--max-slots", "1")
        slot_path = Path(out.strip())
        self.assertEqual(slot_path.name, "slot-1")
        # Remove the worktree outside the pool, leaving an orphaned lease JSON behind.
        shutil.rmtree(slot_path)
        run_git(self.repo, "worktree", "prune")
        out2, _ = self.invoke("acquire", "feat/recovered", "--create", "--stack", "s1", "--max-slots", "1", "--json")
        recovered = json.loads(out2)
        self.assertEqual(recovered["slot"], "slot-1")
        self.assertFalse(recovered["reused"])

    def test_release_guardrails_cleanup_and_stale_managed_cache_hint(self):
        out, _ = self.invoke("acquire", "feat/release-check", "--create")
        slot_path = Path(out.strip())

        for rel in (".build/out", ".artifacts/build/release", ".artifacts/preflight/run.1", ".artifacts/ui-renders"):
            (slot_path / rel).mkdir(parents=True)
            (slot_path / rel / "data").write_bytes(b"payload")

        # Git worktree lock blocks release.
        run_git(self.repo, "worktree", "lock", str(slot_path))
        with self.assertRaisesRegex(pool.PoolError, "locked by Git"):
            self.invoke("release", "slot-1")
        run_git(self.repo, "worktree", "unlock", str(slot_path))

        # Dirty working tree blocks release.
        (slot_path / "untracked.txt").write_text("wip\n")
        with self.assertRaisesRegex(pool.PoolError, "uncommitted"):
            self.invoke("release", "slot-1")
        (slot_path / "untracked.txt").unlink()

        # Unpushed commit blocks release (both on branch and on detached HEAD).
        (slot_path / "README.md").write_text("committed locally\n")
        run_git(slot_path, "add", "README.md")
        run_git(slot_path, "commit", "-m", "local only")
        with self.assertRaisesRegex(pool.PoolError, "unpushed"):
            self.invoke("release", "slot-1")

        # Active build lock blocks release even with --allow-unpushed.
        with hold_lock(slot_path / ".artifacts/build/locks/active.lock"):
            with self.assertRaisesRegex(pool.PoolError, "active build lock"):
                self.invoke("release", "slot-1", "--allow-unpushed")

        # Create a legacy-manual stale worktree so release emits a read-only GC hint.
        legacy = self.repo / ".agents/worktrees/github/zrr1999/rill/old-task"
        run_git(self.repo, "worktree", "add", "--detach", str(legacy), "origin/main")
        stale_build = legacy / ".build"
        stale_build.mkdir()
        stale_file = stale_build / "old.o"
        stale_file.write_bytes(b"x" * 4096)
        old_time = time.time() - 10 * pool.SECONDS_PER_DAY
        os.utime(stale_file, (old_time, old_time))
        os.utime(stale_build, (old_time, old_time))

        out, err = self.invoke("release", "feat/release-check", "--allow-unpushed", "--json")
        payload = json.loads(out)
        self.assertEqual(payload["slot"], "slot-1")
        self.assertTrue((slot_path / ".build/out/data").is_file())
        self.assertTrue((slot_path / ".artifacts/build/release/data").is_file())
        self.assertFalse((slot_path / ".artifacts/preflight").exists())
        self.assertFalse((slot_path / ".artifacts/ui-renders").exists())
        self.assertTrue(pool.branch_exists(self.repo, "feat/release-check"))
        self.assertIn("mise run wt:gc", err)
        self.assertIsNotNone(payload["gcHint"])
        self.assertTrue(stale_file.is_file())

    def test_gc_preserves_locks_sources_evidence_git_locked_and_external_by_default(self):
        legacy_stale = self.repo / ".agents/worktrees/github/zrr1999/rill/stale-legacy"
        legacy_busy = self.repo / ".agents/worktrees/github/zrr1999/rill/busy-legacy"
        legacy_git_locked = self.repo / ".agents/worktrees/github/zrr1999/rill/locked-legacy"
        external_wt = self.root / "unrelated-external-wt"
        for wt in (legacy_stale, legacy_busy, legacy_git_locked, external_wt):
            run_git(self.repo, "worktree", "add", "--detach", str(wt), "origin/main")
        run_git(self.repo, "worktree", "lock", str(legacy_git_locked))

        old_time = time.time() - 12 * pool.SECONDS_PER_DAY
        for target in (
            legacy_stale / ".build",
            legacy_stale / ".artifacts/build/release",
            legacy_busy / ".build",
            legacy_git_locked / ".build",
            external_wt / ".build",
        ):
            target.mkdir(parents=True)
            blob = target / "artifact.bin"
            blob.write_bytes(b"z" * 2048)
            os.utime(blob, (old_time, old_time))
            os.utime(target, (old_time, old_time))

        # Preserve .artifacts/build/locks even when removing .artifacts/build/release.
        stale_lock = legacy_stale / ".artifacts/build/locks/arena.lock"
        stale_lock.parent.mkdir(parents=True)
        stale_lock.touch()
        (legacy_stale / "README.md").write_text("unsaved wip\n")
        evidence = legacy_stale / ".artifacts/preflight/summary.md"
        evidence.parent.mkdir(parents=True)
        evidence.write_text("evidence\n")

        with hold_lock(legacy_busy / ".artifacts/build/locks/busy.lock"):
            dry = json.loads(self.invoke("gc", "--idle-days", "7", "--json")[0])
            self.assertFalse(dry["applied"])
            self.assertEqual(len(dry["reclaimable"]), 2)
            self.assertEqual(set(dry["skippedBusy"]), {str(legacy_busy.resolve()), str(legacy_git_locked.resolve())})
            self.assertEqual(dry["skippedExternal"], [str(external_wt.resolve())])
            self.assertEqual(len(dry["manualReview"]), 1)

            applied = json.loads(self.invoke("gc", "--idle-days", "7", "--apply", "--json")[0])
            self.assertTrue(applied["applied"])
            self.assertEqual(len(applied["removed"]), 2)

        self.assertFalse((legacy_stale / ".build").exists())
        self.assertFalse((legacy_stale / ".artifacts/build/release").exists())
        self.assertTrue(stale_lock.is_file())
        self.assertEqual((legacy_stale / "README.md").read_text(), "unsaved wip\n")
        self.assertTrue(evidence.is_file())
        self.assertTrue((legacy_busy / ".build/artifact.bin").is_file())
        self.assertTrue((legacy_git_locked / ".build/artifact.bin").is_file())
        self.assertTrue((external_wt / ".build/artifact.bin").is_file())

    def test_prune_only_removes_stale_caches_in_idle_slots_preserving_locks(self):
        out, _ = self.invoke("acquire", "feat/prune-me", "--create")
        slot_path = Path(out.strip())
        cache = slot_path / ".build"
        release_cache = slot_path / ".artifacts/build/release"
        lock_file = slot_path / ".artifacts/build/locks/slot.lock"
        lock_file.parent.mkdir(parents=True)
        lock_file.touch()
        old_time = time.time() - 20 * pool.SECONDS_PER_DAY
        for target in (cache, release_cache):
            target.mkdir(parents=True)
            marker = target / "old.o"
            marker.write_bytes(b"cache")
            os.utime(marker, (old_time, old_time))
            os.utime(target, (old_time, old_time))

        # Active leased slot is not pruned.
        dry_leased = json.loads(self.invoke("prune", "--idle-days", "14", "--apply", "--json")[0])
        self.assertEqual(dry_leased["targets"], [])

        self.invoke("release", "slot-1", "--no-hint")
        for target in (cache, release_cache):
            os.utime(target / "old.o", (old_time, old_time))
            os.utime(target, (old_time, old_time))

        pruned = json.loads(self.invoke("prune", "--idle-days", "14", "--apply", "--json")[0])
        self.assertEqual(len(pruned["removed"]), 2)
        self.assertFalse(cache.exists())
        self.assertFalse(release_cache.exists())
        self.assertTrue(lock_file.is_file())
        self.assertTrue(slot_path.is_dir())


if __name__ == "__main__":
    unittest.main()
