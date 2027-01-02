"""Select Rill checks from ordinary file changes in the tested tree."""

import re
import subprocess
import sys

FULL = (False, True, True)
WORKLOADS = (
    b"Sources/RillCore/", b"Sources/RillRecords/", b"Sources/RillPersistence/",
    b"Benchmarks/", b"scripts/build_benchmarks.sh", b".github/workflows/ci-tests.yml",
    b".github/actions/preview-simulation/",
)


def guide(path):
    # The app bundles README.md and the input method bundles the dependency notices.
    if path == b"docs/input-method-dependencies.md" or path.startswith(b"docs/release-"):
        return False
    return re.fullmatch(rb"CONTRIBUTING\.md|docs/[^./\r\n][^/\r\n]*\.md", path)


def select(base, head, event):
    if event not in ("pull_request", "merge_group"):
        return FULL
    revisions = subprocess.check_output(["git", "rev-parse", "HEAD", "HEAD^1"])
    if revisions.decode().splitlines() != [head, base]:
        return FULL

    # With renames disabled, a move into docs also reports its deletion.
    diff = subprocess.check_output([
        "git", "diff", "--raw", "-z", "--no-renames", "--ignore-submodules=none", "HEAD^1", "HEAD", "--",
    ])
    if not diff:
        return FULL

    paths = []
    records = iter(diff.split(b"\0"))
    for header in records:
        if not header:
            break
        old, new, _, _, status = header.split()
        path = next(records)
        if (old, new, status) not in {
            (b":000000", b"100644", b"A"),
            (b":100644", b"100644", b"M"),
        } or path.startswith(b".github/actions/detect-changes/"):
            return FULL
        paths.append(path)

    if all(guide(path) for path in paths):
        return True, False, False
    if event == "merge_group":
        return FULL
    # Keep the existing, narrower PR selections for site configuration and record workloads.
    app = any(not guide(path) and path not in (b"zensical.toml", b"wrangler.toml") for path in paths)
    return False, app, any(path.startswith(WORKLOADS) for path in paths)


if __name__ == "__main__":
    try:
        docs, app, workloads = select(*sys.argv[1:])
    except (OSError, subprocess.CalledProcessError, ValueError, StopIteration):
        print("::warning::Could not compare revisions. Running full checks.", file=sys.stderr)
        docs, app, workloads = FULL
    print(f"docs_only={str(docs).lower()}")
    print(f"app={str(app).lower()}")
    print(f"performance_workloads={str(workloads).lower()}")
