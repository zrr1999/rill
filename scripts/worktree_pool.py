#!/usr/bin/env -S uv run --script
# /// script
# requires-python = ">=3.11"
# dependencies = []
# ///
"""Fixed-slot Git worktree pool with stacked-PR affinity and stale build cache GC."""

from __future__ import annotations

import argparse
from contextlib import contextmanager
from dataclasses import dataclass
from datetime import UTC, datetime
import fcntl
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import stat
import subprocess
import sys
import time
from urllib.parse import urlparse

from file_io import read_json, write_json

DEFAULT_SLOTS = 4
DEFAULT_GC_IDLE_DAYS = 7
DEFAULT_PRUNE_IDLE_DAYS = 14
PRESERVED_ARTIFACTS = frozenset({"build"})
PRESERVED_BUILD_ENTRIES = frozenset({"locks"})
GIT_OPERATION_MARKERS = (
    "MERGE_HEAD",
    "REBASE_HEAD",
    "rebase-merge",
    "rebase-apply",
    "CHERRY_PICK_HEAD",
    "BISECT_LOG",
    "REVERT_HEAD",
)
SLOT_PATTERN = re.compile(r"^slot-([1-9][0-9]*)$")
LABEL_PATTERN = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._:@/-]{0,127}$")
SECONDS_PER_DAY = 86400


class PoolError(Exception):
    pass


@dataclass(frozen=True)
class Worktree:
    path: Path
    branch: str | None
    detached: bool
    locked: bool
    prunable: bool


@dataclass(frozen=True)
class SlotInfo:
    slot: str
    path: Path
    exists: bool
    state: str
    lease_state: str | None
    branch: str | None
    detached: bool
    git_locked: bool
    in_progress_op: str | None
    task: str | None
    stack: str | None
    last_stack: str | None
    base: str | None
    dirty_count: int
    unpushed_count: int
    build_lock_active: bool
    warm_build: bool
    build_bytes: int
    artifacts_bytes: int
    acquired_at: str | None
    released_at: str | None
    last_used_at: str | None

    def to_json(self) -> dict[str, object]:
        return {
            "slot": self.slot,
            "path": str(self.path),
            "exists": self.exists,
            "state": self.state,
            "leaseState": self.lease_state,
            "branch": self.branch,
            "detached": self.detached,
            "gitLocked": self.git_locked,
            "inProgressOp": self.in_progress_op,
            "task": self.task,
            "stack": self.stack,
            "lastStack": self.last_stack,
            "base": self.base,
            "dirtyCount": self.dirty_count,
            "unpushedCount": self.unpushed_count,
            "buildLockActive": self.build_lock_active,
            "warmBuild": self.warm_build,
            "buildBytes": self.build_bytes,
            "artifactsBytes": self.artifacts_bytes,
            "acquiredAt": self.acquired_at,
            "releasedAt": self.released_at,
            "lastUsedAt": self.last_used_at,
        }


@dataclass(frozen=True)
class CacheTarget:
    worktree: Path
    owner: str
    kind: str
    target: Path
    relative: str
    bytes: int
    age_days: float

    def to_json(self) -> dict[str, object]:
        return {
            "worktree": str(self.worktree),
            "owner": self.owner,
            "kind": self.kind,
            "target": str(self.target),
            "relative": self.relative,
            "bytes": self.bytes,
            "ageDays": self.age_days,
        }


def info(message: str) -> None:
    print(f"▸ {message}", file=sys.stderr, flush=True)


def utc_now() -> str:
    return datetime.now(UTC).strftime("%Y-%m-%dT%H:%M:%SZ")


def parse_timestamp(value: str | None) -> float:
    if not value:
        return 0.0
    try:
        return datetime.fromisoformat(value).timestamp()
    except ValueError:
        return 0.0


def format_bytes(size: int) -> str:
    units = ("B", "KiB", "MiB", "GiB", "TiB")
    value = float(size)
    for unit in units[:-1]:
        if value < 1024.0:
            return f"{int(value)} {unit}" if unit == "B" else f"{value:.1f} {unit}"
        value /= 1024.0
    return f"{value:.1f} {units[-1]}"


def validate_label(name: str, value: str | None) -> str | None:
    if value is None:
        return None
    if not LABEL_PATTERN.fullmatch(value) or ".." in value:
        raise PoolError(f"Invalid {name}: {value!r}")
    return value


def git(
    args: list[str],
    *,
    cwd: Path,
    check: bool = True,
) -> subprocess.CompletedProcess[str]:
    result = subprocess.run(["git", *args], cwd=cwd, capture_output=True, text=True)
    if check and result.returncode != 0:
        detail = result.stderr.strip() or result.stdout.strip() or f"exit {result.returncode}"
        raise PoolError(f"git {' '.join(args)} failed: {detail}")
    return result


def list_worktrees(repo: Path) -> list[Worktree]:
    output = git(["worktree", "list", "--porcelain"], cwd=repo).stdout
    entries: list[Worktree] = []
    path: Path | None = None
    branch: str | None = None
    detached = False
    locked = False
    prunable = False

    def flush() -> None:
        nonlocal path, branch, detached, locked, prunable
        if path is not None:
            entries.append(Worktree(path=path, branch=branch, detached=detached, locked=locked, prunable=prunable))
        path, branch, detached, locked, prunable = None, None, False, False, False

    for line in output.splitlines():
        if not line:
            flush()
            continue
        key, _, value = line.partition(" ")
        if key == "worktree":
            flush()
            path = Path(value).resolve()
        elif key == "branch":
            branch = value.removeprefix("refs/heads/")
        elif key == "detached":
            detached = True
        elif key == "locked":
            locked = True
        elif key == "prunable":
            prunable = True
    flush()
    if not entries:
        raise PoolError(f"Unable to locate Git worktrees from {repo}")
    return entries


def main_worktree(repo: Path) -> Path:
    return list_worktrees(repo)[0].path


def remote_namespace(main_root: Path) -> Path:
    remote = git(["remote", "get-url", "origin"], cwd=main_root, check=False)
    url = remote.stdout.strip() if remote.returncode == 0 else ""
    if url:
        host = ""
        path = ""
        scp_match = re.match(r"^(?:[^@]+@)?([^:/]+):(.+)$", url)
        if "://" in url:
            parsed = urlparse(url)
            host = (parsed.hostname or "").lower()
            path = parsed.path.lstrip("/")
        elif scp_match:
            host = scp_match.group(1).lower()
            path = scp_match.group(2).lstrip("/")
        path = re.sub(r"\.git$", "", path).strip("/")
        parts = [part for part in path.split("/") if part and part not in (".", "..")]
        if host and len(parts) >= 2:
            forge = {"github.com": "github", "gitlab.com": "gitlab"}.get(host, host)
            return Path(forge, *parts[-2:])
    common_dir = Path(
        git(["rev-parse", "--path-format=absolute", "--git-common-dir"], cwd=main_root).stdout.strip()
    ).resolve()
    digest = hashlib.sha256(str(common_dir).encode("utf-8")).hexdigest()[:8]
    return Path("local", f"{main_root.name}-{digest}")


def resolve_pool_root(main_root: Path, override: Path | None) -> Path:
    if override is not None:
        return override.expanduser().resolve()
    configured = os.environ.get("RILL_WORKTREE_POOL_DIR")
    if configured:
        return Path(configured).expanduser().resolve()
    return main_root / ".agents/worktrees" / remote_namespace(main_root)


def default_branch_ref(main_root: Path) -> str:
    symbolic = git(["symbolic-ref", "--quiet", "refs/remotes/origin/HEAD"], cwd=main_root, check=False)
    if symbolic.returncode == 0:
        ref = symbolic.stdout.strip().removeprefix("refs/remotes/")
        if git(["rev-parse", "--verify", "--quiet", f"{ref}^{{commit}}"], cwd=main_root, check=False).returncode == 0:
            return ref
    for candidate in ("origin/main", "main", "origin/master", "master", "HEAD"):
        if git(["rev-parse", "--verify", "--quiet", f"{candidate}^{{commit}}"], cwd=main_root, check=False).returncode == 0:
            return candidate
    raise PoolError("Cannot determine default branch commit")


def branch_exists(repo: Path, branch: str) -> bool:
    return git(["show-ref", "--verify", "--quiet", f"refs/heads/{branch}"], cwd=repo, check=False).returncode == 0


def validate_branch_name(repo: Path, branch: str) -> str:
    if not branch or branch.startswith("-"):
        raise PoolError(f"Invalid branch name: {branch!r}")
    check = git(["check-ref-format", "--branch", branch], cwd=repo, check=False)
    if check.returncode != 0:
        raise PoolError(f"Invalid branch name: {branch!r}")
    return check.stdout.strip()


def validate_base_ref(repo: Path, base: str) -> str:
    if not base or base.startswith("-"):
        raise PoolError(f"Invalid base ref: {base!r}")
    check = git(["rev-parse", "--verify", "--quiet", f"{base}^{{commit}}"], cwd=repo, check=False)
    if check.returncode != 0:
        raise PoolError(f"Unknown base commit or ref: {base!r}")
    return base


@contextmanager
def pool_lock(pool_root: Path):
    lock_path = pool_root / ".pool/pool.lock"
    lock_path.parent.mkdir(parents=True, exist_ok=True)
    with lock_path.open("a+b") as handle:
        fcntl.flock(handle, fcntl.LOCK_EX)
        try:
            yield
        finally:
            fcntl.flock(handle, fcntl.LOCK_UN)


def probe_lock_busy(path: Path) -> bool:
    try:
        fd = os.open(path, os.O_RDONLY | os.O_CLOEXEC | os.O_NOFOLLOW | os.O_NONBLOCK)
    except OSError:
        return False
    try:
        if not stat.S_ISREG(os.fstat(fd).st_mode):
            return False
        try:
            fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            return True
        fcntl.flock(fd, fcntl.LOCK_UN)
        return False
    finally:
        os.close(fd)


def has_active_build_lock(worktree: Path) -> bool:
    candidates: list[Path] = []
    locks_dir = worktree / ".artifacts/build/locks"
    if locks_dir.is_dir() and not locks_dir.is_symlink():
        candidates.extend(sorted(locks_dir.glob("*.lock")))
    build_lock = worktree / ".build/.lock"
    if build_lock.exists() and not build_lock.is_symlink():
        candidates.append(build_lock)
    return any(probe_lock_busy(path) for path in candidates)


def in_progress_git_operation(worktree: Path) -> str | None:
    result = git(["rev-parse", "--path-format=absolute", "--git-dir"], cwd=worktree, check=False)
    if result.returncode != 0:
        return None
    git_dir = Path(result.stdout.strip())
    for marker in GIT_OPERATION_MARKERS:
        if (git_dir / marker).exists():
            return marker
    return None


def dirty_entries(worktree: Path) -> list[str]:
    output = git(["status", "--porcelain=v1", "-uall"], cwd=worktree).stdout
    return [line for line in output.splitlines() if line]


def unpushed_commit_count(worktree: Path, branch: str | None, default_ref: str) -> int:
    upstream = git(
        ["rev-parse", "--abbrev-ref", "--symbolic-full-name", "@{upstream}"],
        cwd=worktree,
        check=False,
    )
    if branch and upstream.returncode == 0:
        args = ["rev-list", "--count", f"{upstream.stdout.strip()}..HEAD"]
    elif (
        branch
        and git(
            ["rev-parse", "--verify", "--quiet", f"refs/remotes/origin/{branch}^{{commit}}"],
            cwd=worktree,
            check=False,
        ).returncode
        == 0
    ):
        args = ["rev-list", "--count", f"refs/remotes/origin/{branch}..HEAD"]
    elif git(["for-each-ref", "--count=1", "refs/remotes/origin"], cwd=worktree, check=False).stdout.strip():
        # For stacked or detached branches without an upstream, count commits absent from every origin ref.
        args = ["rev-list", "--count", "HEAD", "--not", "--remotes=origin"]
    else:
        args = ["rev-list", "--count", f"{default_ref}..HEAD"]
    result = git(args, cwd=worktree, check=False)
    if result.returncode != 0:
        detail = result.stderr.strip() or f"exit {result.returncode}"
        raise PoolError(f"Unable to verify unpushed commits in {worktree}: {detail}")
    return int(result.stdout.strip() or "0")


def directory_stats(root: Path) -> tuple[int, float]:
    if not root.exists() or root.is_symlink():
        return 0, 0.0
    total = 0
    newest = 0.0
    stack = [root]
    while stack:
        current = stack.pop()
        try:
            meta = current.lstat()
        except OSError:
            continue
        if meta.st_mtime > newest:
            newest = meta.st_mtime
        if stat.S_ISLNK(meta.st_mode):
            continue
        if stat.S_ISDIR(meta.st_mode):
            try:
                with os.scandir(current) as entries:
                    for entry in entries:
                        stack.append(Path(entry.path))
            except OSError:
                continue
        elif stat.S_ISREG(meta.st_mode):
            total += meta.st_size
    return total, newest


def build_cache_dirs(worktree: Path) -> list[tuple[Path, str]]:
    """Return regenerable build arenas while preserving .artifacts/build/locks."""
    dirs: list[tuple[Path, str]] = []
    dot_build = worktree / ".build"
    if dot_build.is_dir() and not dot_build.is_symlink():
        dirs.append((dot_build, ".build"))
    artifacts = worktree / ".artifacts"
    artifacts_build = artifacts / "build"
    if (
        not artifacts.is_symlink()
        and artifacts_build.is_dir()
        and not artifacts_build.is_symlink()
    ):
        for child in sorted(artifacts_build.iterdir()):
            if child.name in PRESERVED_BUILD_ENTRIES:
                continue
            if child.is_dir() and not child.is_symlink():
                dirs.append((child, f".artifacts/build/{child.name}"))
    return dirs


def lease_path(pool_root: Path, slot_name: str) -> Path:
    return pool_root / ".pool/leases" / f"{slot_name}.json"


def load_lease(pool_root: Path, slot_name: str) -> dict[str, object]:
    path = lease_path(pool_root, slot_name)
    if not path.exists():
        return {}
    try:
        data = read_json(path)
    except (OSError, ValueError):
        return {}
    return data if isinstance(data, dict) else {}


def make_lease(
    slot_name: str,
    *,
    state: str,
    branch: str | None,
    base: str | None,
    task: str | None,
    stack: str | None,
    last_stack: str | None,
    acquired_at: str | None,
    released_at: str | None,
    last_used_at: str,
) -> dict[str, object]:
    return {
        "schemaVersion": 1,
        "slot": slot_name,
        "state": state,
        "branch": branch,
        "base": base,
        "task": task,
        "stack": stack,
        "lastStack": last_stack,
        "acquiredAt": acquired_at,
        "releasedAt": released_at,
        "lastUsedAt": last_used_at,
    }


def save_lease(pool_root: Path, slot_name: str, data: dict[str, object]) -> None:
    write_json(lease_path(pool_root, slot_name), data)


def slot_number(name: str) -> int | None:
    match = SLOT_PATTERN.fullmatch(name)
    return int(match.group(1)) if match else None


def _opt_str(value: object) -> str | None:
    return value if isinstance(value, str) else None


def discover_slots(
    pool_root: Path,
    worktrees: list[Worktree],
    default_ref: str,
    *,
    include_sizes: bool = True,
) -> list[SlotInfo]:
    by_path = {item.path: item for item in worktrees}
    names: set[str] = set()
    if pool_root.is_dir():
        for child in pool_root.iterdir():
            if slot_number(child.name) is not None and child.is_dir():
                names.add(child.name)
    leases_dir = pool_root / ".pool/leases"
    if leases_dir.is_dir():
        for child in leases_dir.glob("slot-*.json"):
            if slot_number(child.stem) is not None:
                names.add(child.stem)
    for item in worktrees:
        if item.path.parent == pool_root and slot_number(item.path.name) is not None:
            names.add(item.path.name)

    slots: list[SlotInfo] = []
    for name in sorted(names, key=lambda item: slot_number(item) or 0):
        path = (pool_root / name).resolve()
        wt = by_path.get(path)
        lease = load_lease(pool_root, name)
        exists = path.is_dir() and wt is not None and not wt.prunable
        branch = wt.branch if (wt and exists) else None
        detached = wt.detached if (wt and exists) else False
        git_locked = wt.locked if (wt and exists) else False
        dirty = dirty_entries(path) if exists else []
        op = in_progress_git_operation(path) if exists else None
        locked = has_active_build_lock(path) if exists else False
        unpushed = unpushed_commit_count(path, branch, default_ref) if exists else 0
        warm_build = exists and bool(build_cache_dirs(path))
        build_bytes = 0
        artifacts_bytes = 0
        if include_sizes and exists:
            build_bytes = directory_stats(path / ".build")[0]
            artifacts_bytes = directory_stats(path / ".artifacts")[0]
        if not exists:
            state = "missing"
        elif git_locked:
            state = "locked"
        elif dirty or op or (detached and unpushed > 0):
            state = "dirty"
        elif locked:
            state = "busy"
        elif lease.get("state") == "leased" or branch is not None:
            state = "leased"
        else:
            state = "idle"
        slots.append(
            SlotInfo(
                slot=name,
                path=path,
                exists=exists,
                state=state,
                lease_state=_opt_str(lease.get("state")),
                branch=branch,
                detached=detached,
                git_locked=git_locked,
                in_progress_op=op,
                task=_opt_str(lease.get("task")),
                stack=_opt_str(lease.get("stack")),
                last_stack=_opt_str(lease.get("lastStack")),
                base=_opt_str(lease.get("base")),
                dirty_count=len(dirty),
                unpushed_count=unpushed,
                build_lock_active=locked,
                warm_build=warm_build,
                build_bytes=build_bytes,
                artifacts_bytes=artifacts_bytes,
                acquired_at=_opt_str(lease.get("acquiredAt")),
                released_at=_opt_str(lease.get("releasedAt")),
                last_used_at=_opt_str(lease.get("lastUsedAt")),
            )
        )
    return slots


def prune_orphaned_leases(pool_root: Path, slots: list[SlotInfo]) -> list[SlotInfo]:
    live: list[SlotInfo] = []
    for slot in slots:
        if not slot.exists:
            lease_path(pool_root, slot.slot).unlink(missing_ok=True)
            continue
        live.append(slot)
    return live


def classify_worktree(path: Path, main_root: Path, pool_root: Path) -> str:
    if path == main_root:
        return "main"
    if path.parent == pool_root and slot_number(path.name) is not None:
        return "pool-slot"
    codex_root = (Path.home() / ".codex/worktrees").resolve()
    if path.is_relative_to(codex_root):
        return "managed"
    if path.is_relative_to(main_root / ".agents/worktrees"):
        return "legacy-manual"
    return "external"


def scan_stale_caches(
    worktree: Path,
    *,
    owner: str,
    kind: str,
    cutoff: float,
    now: float,
) -> list[CacheTarget]:
    found: list[CacheTarget] = []
    for cache_dir, rel in build_cache_dirs(worktree):
        size, newest = directory_stats(cache_dir)
        if size == 0 or newest > cutoff:
            continue
        found.append(
            CacheTarget(
                worktree=worktree,
                owner=owner,
                kind=kind,
                target=cache_dir,
                relative=rel,
                bytes=size,
                age_days=round(max(0.0, (now - newest) / SECONDS_PER_DAY), 1),
            )
        )
    return found


def apply_cache_removals(targets: list[CacheTarget]) -> list[CacheTarget]:
    removed: list[CacheTarget] = []
    for item in targets:
        if has_active_build_lock(item.worktree):
            continue
        if not item.target.is_dir() or item.target.is_symlink():
            continue
        shutil.rmtree(item.target)
        removed.append(item)
    return removed


def scan_gc_candidates(
    main_root: Path,
    pool_root: Path,
    worktrees: list[Worktree],
    *,
    idle_days: float,
    cwd: Path,
    now: float | None = None,
    include_manual_review: bool = True,
    include_external: bool = False,
) -> dict[str, object]:
    current_time = time.time() if now is None else now
    cutoff = current_time - idle_days * SECONDS_PER_DAY
    candidates: list[CacheTarget] = []
    manual_review: list[dict[str, object]] = []
    skipped_busy: list[str] = []
    skipped_external: list[str] = []

    for wt in worktrees:
        kind = classify_worktree(wt.path, main_root, pool_root)
        if kind in ("main", "pool-slot"):
            continue
        if kind == "external" and not include_external:
            if wt.path.is_dir() and build_cache_dirs(wt.path):
                skipped_external.append(str(wt.path))
            continue
        if cwd.is_relative_to(wt.path) or wt.prunable or not wt.path.is_dir():
            continue
        if wt.locked or has_active_build_lock(wt.path):
            skipped_busy.append(str(wt.path))
            continue

        candidates.extend(
            scan_stale_caches(wt.path, owner=str(wt.path), kind=kind, cutoff=cutoff, now=current_time)
        )

        if include_manual_review:
            artifacts_dir = wt.path / ".artifacts"
            if artifacts_dir.is_dir() and not artifacts_dir.is_symlink():
                extra_bytes = 0
                extra_names = []
                for child in sorted(artifacts_dir.iterdir()):
                    if child.name in PRESERVED_ARTIFACTS:
                        continue
                    size = (
                        directory_stats(child)[0]
                        if child.is_dir()
                        else (child.lstat().st_size if child.exists() else 0)
                    )
                    if size > 0:
                        extra_bytes += size
                        extra_names.append(child.name)
                if extra_bytes > 0:
                    manual_review.append(
                        {
                            "worktree": str(wt.path),
                            "kind": kind,
                            "entries": extra_names,
                            "bytes": extra_bytes,
                        }
                    )

    candidates.sort(key=lambda entry: (-entry.bytes, str(entry.target)))
    manual_review.sort(key=lambda entry: (-int(entry["bytes"]), str(entry["worktree"])))
    return {
        "idleDays": idle_days,
        "reclaimable": candidates,
        "totalReclaimableBytes": sum(entry.bytes for entry in candidates),
        "skippedBusy": skipped_busy,
        "skippedExternal": skipped_external,
        "manualReview": manual_review,
        "totalManualReviewBytes": sum(int(entry["bytes"]) for entry in manual_review),
    }


def switch_slot_branch(
    slot_path: Path,
    branch: str,
    *,
    base: str,
    create: bool,
) -> None:
    exists = branch_exists(slot_path, branch)
    if create and exists:
        raise PoolError(f"Branch already exists locally: {branch} (omit --create to switch to it)")
    if exists:
        git(["switch", branch], cwd=slot_path)
    elif create:
        git(["switch", "-c", branch, base], cwd=slot_path)
    else:
        remote_ref = f"origin/{branch}"
        if git(["rev-parse", "--verify", "--quiet", f"{remote_ref}^{{commit}}"], cwd=slot_path, check=False).returncode == 0:
            git(["switch", "-c", branch, "--track", remote_ref], cwd=slot_path)
        else:
            raise PoolError(
                f"Branch '{branch}' does not exist locally or on origin; pass --create to create it from {base}"
            )


def select_idle_slot(slots: list[SlotInfo], *, stack: str | None) -> SlotInfo | None:
    idle = [slot for slot in slots if slot.state == "idle" and slot.exists]
    if not idle:
        return None

    def rank(slot: SlotInfo) -> tuple[int, int, int, float, int]:
        stack_match = 1 if (stack is not None and slot.last_stack == stack) else 0
        warm = 1 if slot.warm_build else 0
        unaffiliated = 1 if (not slot.last_stack or slot.last_stack == stack) else 0
        recency = parse_timestamp(slot.last_used_at)
        order = -(slot_number(slot.slot) or 0)
        return (stack_match, warm, unaffiliated, recency, order)

    return max(idle, key=rank)


def next_slot_name(pool_root: Path, existing_slots: list[SlotInfo], max_slots: int) -> str | None:
    used = {slot_number(slot.slot) for slot in existing_slots if slot.exists}
    for index in range(1, max_slots + 1):
        if index not in used and not (pool_root / f"slot-{index}").exists():
            return f"slot-{index}"
    return None


def clear_task_artifacts(slot_path: Path) -> list[str]:
    artifacts_dir = slot_path / ".artifacts"
    if not artifacts_dir.is_dir() or artifacts_dir.is_symlink():
        return []
    removed: list[str] = []
    for child in sorted(artifacts_dir.iterdir()):
        if child.name in PRESERVED_ARTIFACTS:
            continue
        if child.is_symlink() or child.is_file():
            child.unlink()
        elif child.is_dir():
            shutil.rmtree(child)
        removed.append(child.name)
    return removed


def format_slot_table(slots: list[SlotInfo], max_slots: int) -> str:
    if not slots:
        return f"No worktree pool slots created yet (capacity: {max_slots})."
    lines = [f"Pool slots ({len(slots)}/{max_slots}):"]
    for slot in slots:
        extras = []
        if slot.stack:
            extras.append(f"stack={slot.stack}")
        elif slot.last_stack:
            extras.append(f"lastStack={slot.last_stack}")
        if slot.task:
            extras.append(f"task={slot.task}")
        if slot.dirty_count:
            extras.append(f"dirty={slot.dirty_count}")
        if slot.in_progress_op:
            extras.append(f"git-op={slot.in_progress_op}")
        if slot.git_locked:
            extras.append("git-locked")
        if slot.unpushed_count:
            extras.append(f"unpushed={slot.unpushed_count}")
        if slot.build_lock_active:
            extras.append("build-lock=active")
        branch = slot.branch or "(detached)"
        size = f".build={format_bytes(slot.build_bytes)} .artifacts={format_bytes(slot.artifacts_bytes)}"
        suffix = f" ({', '.join(extras)})" if extras else ""
        lines.append(f"  {slot.slot} [{slot.state}] {branch}  {size}{suffix}")
    return "\n".join(lines)


def cmd_status(main_root: Path, pool_root: Path, args: argparse.Namespace) -> None:
    worktrees = list_worktrees(main_root)
    default_ref = default_branch_ref(main_root)
    slots = discover_slots(pool_root, worktrees, default_ref, include_sizes=True)
    if args.json:
        print(
            json.dumps(
                {
                    "poolRoot": str(pool_root),
                    "defaultRef": default_ref,
                    "maxSlots": args.max_slots,
                    "slots": [slot.to_json() for slot in slots],
                },
                indent=2,
            )
        )
        return
    print(f"Pool root: {pool_root}")
    print(format_slot_table(slots, args.max_slots))


def emit_acquire_result(
    slot_name: str,
    slot_path: Path,
    branch: str,
    lease: dict[str, object],
    *,
    reused: bool,
    as_json: bool,
) -> None:
    if as_json:
        print(
            json.dumps(
                {
                    "slot": slot_name,
                    "path": str(slot_path),
                    "branch": branch,
                    "reused": reused,
                    "lease": lease,
                },
                indent=2,
            )
        )
    else:
        print(slot_path)


def cmd_acquire(main_root: Path, pool_root: Path, args: argparse.Namespace) -> None:
    branch = validate_branch_name(main_root, args.branch)
    stack = validate_label("stack", args.stack)
    task = validate_label("task", args.task)
    if args.max_slots < 1:
        raise PoolError("--max-slots must be at least 1")

    with pool_lock(pool_root):
        if args.create and branch_exists(main_root, branch):
            raise PoolError(f"Branch already exists locally: {branch} (omit --create to switch to it)")
        worktrees = list_worktrees(main_root)
        default_ref = default_branch_ref(main_root)
        base = validate_base_ref(main_root, args.base or default_ref)
        slots = prune_orphaned_leases(
            pool_root,
            discover_slots(pool_root, worktrees, default_ref, include_sizes=False),
        )
        slot_by_path = {slot.path: slot for slot in slots}

        for wt in worktrees:
            if wt.branch != branch:
                continue
            existing_slot = slot_by_path.get(wt.path)
            if existing_slot is None:
                raise PoolError(
                    f"Branch '{branch}' is already checked out outside the pool at {wt.path}; reuse that worktree directly."
                )
            if stack and existing_slot.stack and existing_slot.stack != stack:
                raise PoolError(
                    f"Branch '{branch}' is already in {existing_slot.slot} under stack '{existing_slot.stack}'."
                )
            if stack:
                conflicting = [
                    slot for slot in slots
                    if slot.slot != existing_slot.slot and slot.lease_state == "leased" and slot.stack == stack
                ]
                if conflicting:
                    raise PoolError(
                        f"Stack '{stack}' is already active in {conflicting[0].slot} ({conflicting[0].branch}); "
                        f"cannot also bind {existing_slot.slot} to the same stack."
                    )
            now = utc_now()
            effective_stack = stack if stack is not None else existing_slot.stack
            lease = make_lease(
                existing_slot.slot,
                state="leased",
                branch=branch,
                base=existing_slot.base or base,
                task=task if task is not None else existing_slot.task,
                stack=effective_stack,
                last_stack=effective_stack or existing_slot.last_stack,
                acquired_at=existing_slot.acquired_at or now,
                released_at=None,
                last_used_at=now,
            )
            save_lease(pool_root, existing_slot.slot, lease)
            info(f"Reusing {existing_slot.slot} already on '{branch}'")
            emit_acquire_result(existing_slot.slot, wt.path, branch, lease, reused=True, as_json=args.json)
            return

        if stack is not None:
            stack_slots = [
                slot for slot in slots
                if slot.exists and slot.lease_state == "leased" and slot.stack == stack
            ]
            if stack_slots:
                chosen = stack_slots[0]
                if chosen.git_locked:
                    raise PoolError(f"Stack '{stack}' owns {chosen.slot}, which is locked by Git.")
                if chosen.in_progress_op:
                    raise PoolError(
                        f"Stack '{stack}' owns {chosen.slot}, which has an in-progress Git operation ({chosen.in_progress_op})."
                    )
                if chosen.dirty_count:
                    raise PoolError(
                        f"Stack '{stack}' owns {chosen.slot} ({chosen.branch}), which has "
                        f"{chosen.dirty_count} uncommitted change(s); commit or clean it before switching layers."
                    )
                if chosen.build_lock_active:
                    raise PoolError(
                        f"Stack '{stack}' owns {chosen.slot} ({chosen.branch}), which has an active build lock."
                    )
                switch_slot_branch(chosen.path, branch, base=base, create=args.create)
                now = utc_now()
                lease = make_lease(
                    chosen.slot,
                    state="leased",
                    branch=branch,
                    base=base,
                    task=task if task is not None else chosen.task,
                    stack=stack,
                    last_stack=stack,
                    acquired_at=chosen.acquired_at or now,
                    released_at=None,
                    last_used_at=now,
                )
                save_lease(pool_root, chosen.slot, lease)
                info(f"Reusing {chosen.slot} for stack '{stack}' -> '{branch}'")
                emit_acquire_result(chosen.slot, chosen.path, branch, lease, reused=True, as_json=args.json)
                return

        chosen = select_idle_slot(slots, stack=stack)
        created = False
        if chosen is not None:
            slot_name = chosen.slot
            slot_path = chosen.path
            switch_slot_branch(slot_path, branch, base=base, create=args.create)
        else:
            slot_name = next_slot_name(pool_root, slots, args.max_slots)
            if slot_name is None:
                summary = format_slot_table(
                    discover_slots(pool_root, worktrees, default_ref, include_sizes=True),
                    args.max_slots,
                )
                raise PoolError(
                    f"All {args.max_slots} worktree pool slots are currently unavailable.\n{summary}\n"
                    "Release a finished slot first instead of bypassing the pool limit."
                )
            slot_path = (pool_root / slot_name).resolve()
            slot_path.parent.mkdir(parents=True, exist_ok=True)
            git(["worktree", "add", "--detach", "--", str(slot_path), base], cwd=main_root)
            try:
                switch_slot_branch(slot_path, branch, base=base, create=args.create)
            except BaseException:
                git(["worktree", "remove", "--force", "--", str(slot_path)], cwd=main_root, check=False)
                raise
            created = True

        now = utc_now()
        lease = make_lease(
            slot_name,
            state="leased",
            branch=branch,
            base=base,
            task=task,
            stack=stack,
            last_stack=stack,
            acquired_at=now,
            released_at=None,
            last_used_at=now,
        )
        save_lease(pool_root, slot_name, lease)
        action = "Created" if created else "Acquired warm"
        stack_note = f" (stack={stack})" if stack else ""
        info(f"{action} {slot_name} on '{branch}'{stack_note}")
        emit_acquire_result(slot_name, slot_path, branch, lease, reused=not created, as_json=args.json)


def resolve_target_slot(target: str, pool_root: Path, slots: list[SlotInfo]) -> SlotInfo:
    resolved_target = Path(target).expanduser().resolve() if "/" in target or target == "." else None
    matches = [
        slot for slot in slots
        if slot.slot == target
        or slot.branch == target
        or (resolved_target is not None and slot.path == resolved_target)
    ]
    if not matches:
        raise PoolError(f"No pool slot matches '{target}' under {pool_root}")
    if len(matches) > 1:
        raise PoolError(f"Target '{target}' matches multiple slots: {[m.slot for m in matches]}")
    return matches[0]


def cmd_release(main_root: Path, pool_root: Path, args: argparse.Namespace) -> None:
    cwd = Path.cwd().resolve()
    with pool_lock(pool_root):
        worktrees = list_worktrees(main_root)
        default_ref = default_branch_ref(main_root)
        slots = discover_slots(pool_root, worktrees, default_ref, include_sizes=False)
        slot = resolve_target_slot(args.target, pool_root, slots)
        if not slot.exists:
            lease_path(pool_root, slot.slot).unlink(missing_ok=True)
            raise PoolError(f"{slot.slot} does not exist as a registered Git worktree; cleaned up orphaned lease.")
        if cwd.is_relative_to(slot.path):
            raise PoolError(f"Cannot release {slot.slot} while current directory is inside {slot.path}")
        if slot.git_locked:
            raise PoolError(f"Refusing to release {slot.slot}: worktree is locked by Git")
        if slot.in_progress_op:
            raise PoolError(
                f"Refusing to release {slot.slot}: Git operation '{slot.in_progress_op}' is in progress"
            )
        dirty = dirty_entries(slot.path)
        if dirty:
            sample = ", ".join(dirty[:5])
            raise PoolError(
                f"Refusing to release {slot.slot}: working tree has {len(dirty)} uncommitted entry(ies) ({sample})"
            )
        if has_active_build_lock(slot.path):
            raise PoolError(f"Refusing to release {slot.slot}: an active build lock is held")
        if not args.allow_unpushed:
            unpushed = unpushed_commit_count(slot.path, slot.branch, default_ref)
            if unpushed > 0:
                label = f"branch '{slot.branch}'" if slot.branch else "detached HEAD"
                raise PoolError(
                    f"Refusing to release {slot.slot}: {label} has {unpushed} unpushed commit(s). "
                    "Push first or pass --allow-unpushed to release while keeping the local branch."
                )

        removed_artifacts = [] if args.keep_artifacts else clear_task_artifacts(slot.path)
        git(["checkout", "--detach", default_ref], cwd=slot.path)
        now = utc_now()
        preserved_stack = slot.stack or slot.last_stack
        lease = make_lease(
            slot.slot,
            state="idle",
            branch=None,
            base=None,
            task=None,
            stack=None,
            last_stack=preserved_stack,
            acquired_at=slot.acquired_at,
            released_at=now,
            last_used_at=now,
        )
        save_lease(pool_root, slot.slot, lease)

    hint = None
    if not args.no_hint:
        gc_report = scan_gc_candidates(
            main_root,
            pool_root,
            worktrees,
            idle_days=DEFAULT_GC_IDLE_DAYS,
            cwd=cwd,
            include_manual_review=False,
        )
        reclaimable: list[CacheTarget] = gc_report["reclaimable"]  # type: ignore[assignment]
        total_bytes = int(gc_report["totalReclaimableBytes"])
        if reclaimable and total_bytes > 0:
            worktree_count = len({entry.worktree for entry in reclaimable})
            hint = (
                f"{worktree_count} idle non-pool worktree(s) hold {format_bytes(total_bytes)} "
                f"of build caches older than {DEFAULT_GC_IDLE_DAYS} days; run 'mise run wt:gc' to inspect."
            )
            info(f"Tip: {hint}")

    if args.json:
        print(
            json.dumps(
                {
                    "slot": slot.slot,
                    "path": str(slot.path),
                    "previousBranch": slot.branch,
                    "preservedLastStack": preserved_stack,
                    "removedArtifacts": removed_artifacts,
                    "gcHint": hint,
                },
                indent=2,
            )
        )
    else:
        cleaned = f"; cleared {len(removed_artifacts)} task artifact dir(s)" if removed_artifacts else ""
        info(f"Released {slot.slot} (detached at {default_ref}; kept build caches{cleaned})")


def cmd_prune(main_root: Path, pool_root: Path, args: argparse.Namespace) -> None:
    if args.idle_days < 0:
        raise PoolError("--idle-days must be non-negative")
    now = time.time()
    cutoff = now - args.idle_days * SECONDS_PER_DAY
    with pool_lock(pool_root):
        worktrees = list_worktrees(main_root)
        default_ref = default_branch_ref(main_root)
        slots = discover_slots(pool_root, worktrees, default_ref, include_sizes=False)
        targets: list[CacheTarget] = []
        for slot in slots:
            if slot.state != "idle" or not slot.exists or slot.git_locked or has_active_build_lock(slot.path):
                continue
            targets.extend(
                scan_stale_caches(slot.path, owner=slot.slot, kind="pool-slot", cutoff=cutoff, now=now)
            )
        removed = apply_cache_removals(targets) if args.apply else []

    reported = removed if args.apply else targets
    total = sum(item.bytes for item in reported)
    if args.json:
        print(
            json.dumps(
                {
                    "applied": args.apply,
                    "idleDays": args.idle_days,
                    "targets": [item.to_json() for item in targets],
                    "removed": [str(item.target) for item in removed],
                    "totalBytes": total,
                },
                indent=2,
            )
        )
        return
    if not reported:
        print(f"No idle pool slot build caches older than {args.idle_days} day(s).")
        return
    verb = "Removed" if args.apply else "Would remove"
    print(f"{verb} {len(reported)} idle slot build cache(s) ({format_bytes(total)}):")
    for item in reported:
        print(f"  {item.owner}/{item.relative}  {format_bytes(item.bytes)}  ({item.age_days}d old)")
    if not args.apply:
        print("Dry run only; pass --apply to delete.")


def cmd_gc(main_root: Path, pool_root: Path, args: argparse.Namespace) -> None:
    if args.idle_days < 0:
        raise PoolError("--idle-days must be non-negative")
    cwd = Path.cwd().resolve()
    worktrees = list_worktrees(main_root)
    report = scan_gc_candidates(
        main_root,
        pool_root,
        worktrees,
        idle_days=args.idle_days,
        cwd=cwd,
        include_external=args.include_external,
    )
    reclaimable: list[CacheTarget] = report["reclaimable"]  # type: ignore[assignment]
    removed = apply_cache_removals(reclaimable) if args.apply else []
    reported = removed if args.apply else reclaimable
    reported_bytes = sum(entry.bytes for entry in reported)

    if args.json:
        payload = {
            **report,
            "reclaimable": [entry.to_json() for entry in reclaimable],
            "applied": args.apply,
            "removed": [str(entry.target) for entry in removed],
            "removedBytes": sum(entry.bytes for entry in removed),
        }
        print(json.dumps(payload, indent=2))
        return
    if reported:
        verb = "Removed" if args.apply else "Reclaimable"
        print(f"{verb} non-pool build caches ({len(reported)} dir(s), {format_bytes(reported_bytes)}, >= {args.idle_days}d idle):")
        for entry in reported:
            print(f"  [{entry.kind}] {entry.target}  {format_bytes(entry.bytes)}  ({entry.age_days}d old)")
        if not args.apply:
            print("Dry run only; pass --apply to delete regenerable build caches (sources and worktrees stay intact).")
    else:
        print(f"No non-pool worktree build caches older than {args.idle_days} day(s).")
    if report["skippedBusy"]:
        print(f"Skipped {len(report['skippedBusy'])} worktree(s) with Git or active build locks.")
    if report["skippedExternal"]:
        print(
            f"Skipped {len(report['skippedExternal'])} external worktree(s) outside managed/.agents paths "
            "(pass --include-external to include)."
        )
    manual = report["manualReview"]
    if manual:
        print(
            f"\nManual review only (never deleted by gc; {format_bytes(int(report['totalManualReviewBytes']))}):"
        )
        for item in manual[:10]:
            entries = ", ".join(item["entries"][:4])
            if len(item["entries"]) > 4:
                entries += ", ..."
            print(f"  [{item['kind']}] {item['worktree']}  {format_bytes(int(item['bytes']))}  ({entries})")


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(
        description="Manage a fixed-slot Git worktree pool and stale worktree build cache GC.",
        allow_abbrev=False,
    )
    parser.add_argument("--repo", type=Path, default=None, help="Repository path (defaults to current directory).")
    parser.add_argument("--pool-root", type=Path, default=None, help="Override pool root directory.")
    subparsers = parser.add_subparsers(dest="command", required=True)

    status_parser = subparsers.add_parser("status", help="Show live status of pool slots.")
    status_parser.add_argument("--max-slots", type=int, default=DEFAULT_SLOTS)
    status_parser.add_argument("--json", action="store_true")

    acquire_parser = subparsers.add_parser("acquire", help="Acquire or reuse a pool slot for a branch or PR stack.")
    acquire_parser.add_argument("branch", help="Target branch name.")
    acquire_parser.add_argument("--base", default=None, help="Base ref when creating a branch or slot.")
    acquire_parser.add_argument("-c", "--create", action="store_true", help="Create the branch from --base.")
    acquire_parser.add_argument("--stack", default=None, help="Stack identifier for stacked-PR slot affinity.")
    acquire_parser.add_argument("--task", default=None, help="Short task label recorded in the lease.")
    acquire_parser.add_argument("--max-slots", type=int, default=DEFAULT_SLOTS)
    acquire_parser.add_argument("--json", action="store_true")

    release_parser = subparsers.add_parser("release", help="Release a clean slot back to the pool, keeping build caches.")
    release_parser.add_argument("target", help="Slot name (slot-1), branch name, or slot path.")
    release_parser.add_argument("--allow-unpushed", action="store_true", help="Allow releasing a branch with local-only commits.")
    release_parser.add_argument("--keep-artifacts", action="store_true", help="Keep non-build entries under .artifacts/.")
    release_parser.add_argument("--no-hint", action="store_true", help="Skip the read-only stale managed cache hint.")
    release_parser.add_argument("--json", action="store_true")

    prune_parser = subparsers.add_parser("prune", help="Prune stale build caches inside idle pool slots.")
    prune_parser.add_argument("--idle-days", type=float, default=DEFAULT_PRUNE_IDLE_DAYS)
    prune_parser.add_argument("--apply", action="store_true")
    prune_parser.add_argument("--json", action="store_true")

    gc_parser = subparsers.add_parser("gc", help="Inspect or remove stale build caches in non-pool worktrees.")
    gc_parser.add_argument("--idle-days", type=float, default=DEFAULT_GC_IDLE_DAYS)
    gc_parser.add_argument("--include-external", action="store_true", help="Also scan worktrees outside managed and .agents/worktrees roots.")
    gc_parser.add_argument("--apply", action="store_true")
    gc_parser.add_argument("--json", action="store_true")

    return parser


def main(arguments: list[str] | None = None) -> None:
    parser = build_parser()
    args = parser.parse_args(arguments)
    repo = (args.repo or Path.cwd()).resolve()
    main_root = main_worktree(repo)
    pool_root = resolve_pool_root(main_root, args.pool_root)
    if args.command == "status":
        cmd_status(main_root, pool_root, args)
    elif args.command == "acquire":
        cmd_acquire(main_root, pool_root, args)
    elif args.command == "release":
        cmd_release(main_root, pool_root, args)
    elif args.command == "prune":
        cmd_prune(main_root, pool_root, args)
    elif args.command == "gc":
        cmd_gc(main_root, pool_root, args)


if __name__ == "__main__":
    try:
        main()
    except (PoolError, OSError, ValueError) as error:
        print(f"error: {error}", file=sys.stderr)
        sys.exit(1)
