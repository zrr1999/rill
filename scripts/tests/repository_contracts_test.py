#!/usr/bin/env -S uv run --script
# /// script
# requires-python = ">=3.11"
# dependencies = []
# ///
"""Check repository inputs and verification commands at their executable boundaries."""

import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile
import tomllib
import unittest

PROJECT = Path(__file__).resolve().parents[2]


class RepositoryContractsTests(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name)

    def test_each_script_entry_point_retains_its_executable_mode_and_uv_metadata(self):
        index = subprocess.check_output(
            ["git", "ls-files", "-s", "scripts/*.sh", "scripts/*.py"], cwd=PROJECT, text=True,
        )
        for entry in index.splitlines():
            header, path = entry.split("\t", 1)
            lines = (PROJECT / path).read_text().splitlines()
            if not lines[0].startswith("#!"):
                continue  # Imported Python modules and sourced shell libraries are not entry points.
            with self.subTest(path=path):
                self.assertEqual(header.split()[0], "100755")
                if path.endswith(".py"):
                    self.assertEqual(lines[0], "#!/usr/bin/env -S uv run --script")
                    self.assertEqual(lines[1], "# /// script")
                    metadata = tomllib.loads("\n".join(line.removeprefix("# ") for line in lines[2:lines.index("# ///", 2)]))
                    self.assertIn("requires-python", metadata)
                    self.assertIn("dependencies", metadata)

    def test_script_lane_runs_indexed_suites_once_and_stops_on_failure(self):
        scripts = self.root / "scripts"
        tests = scripts / "tests"
        tests.mkdir(parents=True)
        for name in ("test.sh", "stage_report.sh"):
            (scripts / name).write_bytes((PROJECT / "scripts" / name).read_bytes())
        (tests / "a space_test.sh").write_text("echo first\n")
        (tests / "b_test.py").write_text('# /// script\n# dependencies = []\n# ///\nprint("second")\n')
        env = {k: v for k, v in os.environ.items() if not k.startswith("GIT_")}
        for args in (["init", "-q"], ["add", "scripts"]):
            subprocess.run(["git", *args], cwd=self.root, env=env, check=True)
        (tests / "untracked_test.sh").write_text("exit 90\n")
        command = ["bash", "scripts/test.sh", "--scripts"]
        output = subprocess.check_output(command, cwd=self.root, env=env, text=True)
        self.assertEqual([line for line in output.splitlines() if not line.startswith("Testing ")], ["first", "second"])
        (tests / "a space_test.sh").write_text("exit 47\n")
        result = subprocess.run(command, cwd=self.root, env=env, capture_output=True, text=True)
        self.assertEqual(result.returncode, 47)
        self.assertNotIn("second", result.stdout)

    def test_invalid_commands_stop_before_invoking_external_tools(self):
        for name in ("git", "codesign", "xcrun", "rsvg-convert", "swift", "osv-scanner"):
            tool = self.root / name
            tool.write_text('#!/bin/sh\ntouch "$SENTINEL"\nexit 99\n')
            tool.chmod(0o755)
        env = {**os.environ, "PATH": f"{self.root}:{os.environ['PATH']}", "SENTINEL": str(self.root / "invoked")}
        scripts = PROJECT / "scripts"
        for command in (
            ["bash", scripts / "sign_sparkle.sh", "Rill.app", "-", "extra"],
            ["bash", scripts / "resolve_release_tag.sh", "v1.0.0", "sha", "extra"],
            ["bash", scripts / "verify_release_dmg.sh", "Rill.dmg", "tag", "sha"],
            ["bash", scripts / "assemble_app_bundle.sh", "render-brand", "extra"],
            ["bash", scripts / "check_coverage.sh", "extra"],
            [sys.executable, scripts / "build_dmg.py", "Rill.app"],
            [sys.executable, scripts / "check_module_boundaries.py", "extra"],
            [sys.executable, scripts / "audit_dependencies.py", "extra"],
            [sys.executable, scripts / "sparkle_feed.py", "publish", "feed.xml", "extra"],
            [sys.executable, scripts / "sparkle_feed.py", "tag", "missing-commit"],
            [sys.executable, scripts / "assemble_input_method.py", "--sign-existing", "Rill.app", "--unsigned"],
            [sys.executable, scripts / "assemble_input_method.py", "--executable", "missing", "--output", "out.app",
             "--signing-identity", "unknown"],
            [sys.executable, scripts / "assemble_input_method.py", "--executable", "x", "--output", "out.app",
             "--unsigned", "--signing-identity", "-"],
            [sys.executable, scripts / "worktree_pool.py", "acquire"],
            [sys.executable, "-O", scripts / "validate_input_method.py", "bundle", "Rill.app"],
        ):
            with self.subTest(command=command):
                result = subprocess.run(command, cwd=self.root, env=env, capture_output=True, text=True, timeout=10)
                self.assertNotEqual(result.returncode, 0)
                self.assertIn("usage:", result.stderr.lower())
                self.assertNotIn("Traceback", result.stderr)
                self.assertFalse((self.root / "invoked").exists())

    def test_generated_toml_is_linted_and_only_authored_toml_is_formatted(self):
        paths = subprocess.check_output(
            ["git", "ls-files", "*.toml", "tools/uv.lock"], cwd=PROJECT, text=True,
        ).splitlines()
        self.assertIn("tools/uv.lock", paths)
        for path in paths:
            for hook in ("tombi-lint", "tombi-format"):
                with self.subTest(path=path, hook=hook):
                    result = subprocess.run(
                        ["prek", "run", hook, "--dry-run", "--color", "never", "--files", path],
                        cwd=PROJECT, capture_output=True, text=True, check=True,
                    )
                    excluded = path == "tools/uv.lock" and hook == "tombi-format"
                    self.assertIn("no files to check" if excluded else "Dry Run", result.stdout)

    def test_test_lanes_isolate_native_state_and_require_opt_in_for_desktop(self):
        script = self.root / "test.sh"
        script.write_bytes((PROJECT / "scripts/test.sh").read_bytes())
        (self.root / "stage_report.sh").write_text(
            """CLEAN_BUILD=false
start_report() { :; }
finish_report() { :; }
report_source_evidence() { :; }
info() { :; }
run_stage() { case "$1" in clean|*-tests) shift; "$@";; esac; }
locked_swift() { echo "$*"; }
"""
        )
        modules = ["RillRuntimeTests", "RillCoreTests", "RillUITests", "RillPlatformTests", "RillAppTests"]
        for no_mlx in (False, True):
            prefix = "test-no-mlx " if no_mlx else "test "
            for desktop in (False, True):
                command = ["bash", str(script), "--clean"]
                if desktop:
                    command.append("--desktop")
                if no_mlx:
                    command.append("--no-mlx")
                output = subprocess.check_output(command, text=True, env={
                    **os.environ, "PROJECT_DIR": str(self.root), "RILL_RECORD_STRESS": "0",
                })
                lines = output.splitlines()
                self.assertIn("clean-no-mlx" if no_mlx else "clean", lines)
                lanes = [line.split() for line in lines if line.startswith(prefix)]
                for module in modules:
                    for interactive in (False, True):
                        name = f"{module}.Fixture/test{'Desktop' if interactive else ''}Property"
                        with self.subTest(no_mlx=no_mlx, desktop=desktop, name=name):
                            matching = [
                                args for args in lanes
                                if ("--filter" not in args or re.search(args[args.index("--filter") + 1], name))
                                and ("--skip" not in args or not re.search(args[args.index("--skip") + 1], name))
                            ]
                            self.assertEqual(len(matching), int(desktop or not interactive))
                            if matching:
                                parallel = not interactive and module in ("RillCoreTests", "RillRuntimeTests")
                                self.assertEqual("--parallel" in matching[0], parallel)
                                if not parallel and not interactive:
                                    self.assertIn("--no-parallel", matching[0])

    def test_package_smoke_only_archives_a_verified_build_and_always_cleans_up(self):
        scripts = PROJECT / "scripts"
        entry = self.root / "package_smoke.sh"
        entry.symlink_to(scripts / entry.name)
        # Keep the real CLI, report writer and source checks. Stand in for the macOS build tools.
        (self.root / "stage_report.sh").write_text(
            """source "$SCRIPTS/stage_report.sh"
SCRIPT_DIR="$FIXTURE"
check_toolchain() { :; }
locked_swift() {
  case "$1" in
    release)
      echo "$5" >>"$REPORT_DIR/builds"
      if [[ "$FAIL_AT" == build ]]; then echo "build failed" >&2; return 47; fi
      touch "$5" ;;
    receipt) test -f "$2"; echo "$FIXTURE/Products/Release" ;;
  esac
}
codesign() {
  if [[ "$1" == --verify ]]; then
    if [[ "$FAIL_AT" == verify ]]; then return 48; fi
    echo verified >"${!#}/signature"
  elif [[ "${!#}" == *.app ]]; then
    printf '%s\\n' "$@" >"$REPORT_DIR/host-signing"
  fi
}
hdiutil() {
  [[ "$1" == verify && "$(cat "$2")" == verified ]] || return 1
  if [[ "$FAIL_AT" == dmg ]]; then return 49; fi
}
ditto() { cp "$5/signature" "$6"; }
"""
        )
        (self.root / "build_driver.py").symlink_to(scripts / "build_driver.py")
        (self.root / "build_dmg.py").write_text(
            "from pathlib import Path\nimport shutil, sys\n"
            'shutil.copyfile(Path(sys.argv[1]) / "signature", sys.argv[2])\n'
        )
        for helper in ("assemble_input_method.py", "validate_input_method.py", "sign_sparkle.sh"):
            (self.root / helper).touch()
        assembly = self.root / "assemble_app_bundle.sh"
        assembly.write_text(
            '#!/bin/bash -e\nmkdir -p "$4/Contents/Helpers"\n'
            'ln -s /usr/bin/true "$4/Contents/Helpers/RillSpeechWorker"\n'
        )
        assembly.chmod(0o755)
        accessor = self.root / "Intermediates.noindex/resource_bundle_accessor.swift"
        accessor.parent.mkdir()
        accessor.write_text('let bundleName = "RillMacOS_RillApp"\nlet bundleName = "RillMacOS_RillUI"\nBundle.main.resourceURL\n')

        for stage, code in (("build", 47), ("verify", 48), ("dmg", 49), ("success", 0)):
            with self.subTest(stage=stage):
                root = self.root / stage
                app, outputs = root / "app", root / "outputs"
                result = subprocess.run(["bash", str(entry)], capture_output=True, text=True, env={
                    **os.environ, "SCRIPTS": str(scripts), "FIXTURE": str(self.root), "FAIL_AT": stage,
                    "RILL_PREFLIGHT_REPORT_DIR": str(root), "RILL_PREFLIGHT_APP_DIR": str(app), "GITHUB_OUTPUT": str(outputs),
                })
                self.assertEqual(result.returncode, code, result.stdout + result.stderr)
                report, = root.glob("run.*")
                receipt, = (report / "builds").read_text().splitlines()
                self.assertFalse(Path(receipt).parent.exists())
                summary = (report / "summary.md").read_text()
                if code:
                    self.assertIn(f"| {stage} | failed |", summary)
                    self.assertIn(f"Result: **failed** (exit {code})", summary)
                    self.assertFalse(app.exists() or outputs.exists())
                    if stage == "build":
                        self.assertIn("build failed", (report / "build.log").read_text())
                    continue
                self.assertEqual(
                    re.findall(r"^\| (\S+) \| passed \|", summary, re.M),
                    ["toolchain", "build", "assemble", "verify", "dmg", "working-diff", "archive"],
                )
                revision = json.loads((report / "source.json").read_text())["revision"]
                signing = (report / "host-signing").read_text().splitlines()
                self.assertEqual(signing[signing.index("--sign") + 1], "-")
                self.assertNotIn("runtime", signing)
                archive = f"Rill-preflight-{revision}.zip"
                self.assertEqual(outputs.read_text(), f"app_archive={archive}\n")
                self.assertEqual((app / archive).read_text(), "verified\n")
                self.assertIn("build_kind=preflight", (app / f"{archive}.source.txt").read_text())
                subprocess.run(["shasum", "-a", "256", "-c", f"{archive}.sha256"], cwd=app, check=True)

    def test_llms_index_lists_only_navigable_pages_and_excludes_notices(self):
        with (PROJECT / "zensical.toml").open("rb") as source:
            project = tomllib.load(source)["project"]

        def pages(navigation):
            for item in navigation:
                if isinstance(item, str):
                    yield item
                else:
                    for child in item.values():
                        yield from pages(child if isinstance(child, list) else [child])

        nav = set(pages(project["nav"]))
        sections = project["plugins"]["llmstxt"]["sections"]
        selected = [page for group in sections.values() for page in group]
        self.assertIn("docs/input-method.md", selected)
        self.assertEqual(len(set(selected)), len(selected))
        notices = {"LICENSE", "LOCAL_MODEL_NOTICES.md", "THIRD_PARTY_NOTICES.md", "docs/input-method-dependencies.md"}
        self.assertLessEqual(set(selected), nav - notices)

    def test_benchmark_downloads_require_https_and_never_cache_incomplete_archives(self):
        script = self.root / "scripts/build_benchmarks.sh"
        script.parent.mkdir()
        script.write_bytes((PROJECT / "scripts/build_benchmarks.sh").read_bytes())
        commands = self.root / "curl.json"
        curl = self.root / "curl"
        curl.write_text(f"#!{sys.executable}\nimport json, os, sys\n"
                        "with open(os.environ['CURL_ARGS'], 'w') as f: json.dump(sys.argv[1:], f)\n"
                        "with open(sys.argv[sys.argv.index('-o') + 1], 'wb') as f: f.write(b'incomplete')\n"
                        "sys.exit(int(os.environ['CURL_STATUS']))\n")
        curl.chmod(0o755)
        uname = self.root / "uname"
        uname.write_text('#!/bin/sh\necho "$PLATFORM"\n')
        uname.chmod(0o755)
        for platform in ("Darwin", "Linux"):
            with self.subTest(platform=platform):
                env = {**os.environ, "PLATFORM": platform, "CURL_ARGS": str(commands),
                       "PATH": str(self.root) + os.pathsep + os.environ["PATH"]}
                # A failed transfer and a successful transfer with the wrong digest must both be retriable.
                for status, expected in ((23, 23), (0, 1)):
                    result = subprocess.run(
                        ["bash", str(script), "--codspeed", "--preview-only"],
                        env={**env, "CURL_STATUS": str(status)}, capture_output=True,
                    )
                    self.assertEqual(result.returncode, expected, result.stderr)
                    args = json.loads(commands.read_text())
                    self.assertEqual(args[args.index("--proto") + 1], "=https")
                    self.assertEqual(args[args.index("--proto-redir") + 1], "=https")
                    self.assertTrue(all(url.startswith("https://") for url in args if "://" in url))
                    self.assertEqual(list((self.root / ".artifacts/benchmarks/cache").iterdir()), [])
                    commands.unlink()

    def test_coverage_restores_the_lock_and_combines_every_test_binary(self):
        script = self.root / "scripts/check_coverage.sh"
        script.parent.mkdir()
        script.write_bytes((PROJECT / "scripts/check_coverage.sh").read_bytes())
        products = self.root / "products"
        coverage = products / "codecov"
        coverage.mkdir(parents=True)
        (coverage / "default.profdata").write_bytes(b"profile")
        lock = self.root / "Package.resolved"
        original = b'{"pins": ["full", "domain"]}\n'
        lock.write_bytes(original)
        commands = self.root / "arguments.jsonl"
        for tool, body in {
            "uv": 'Path("Package.resolved").write_bytes(b"pruned")\nprint(os.environ["REPORT"])',
            "xcrun": 'print("SF:/fixture/Sources/Example.swift")',
        }.items():
            stub = self.root / tool
            stub.write_text(
                f"#!{sys.executable}\nimport json, os, sys\nfrom pathlib import Path\n"
                f'with Path(os.environ["COMMANDS"]).open("a") as f: print(json.dumps(sys.argv), file=f)\n{body}\n'
            )
            stub.chmod(0o755)
        env = {**os.environ, "PATH": str(self.root) + os.pathsep + os.environ["PATH"],
               "COMMANDS": str(commands), "REPORT": str(coverage / "report.json")}
        binaries = []
        for count in range(4):
            with self.subTest(count=count):
                if count:
                    binary = products / f"Module {count}.xctest/Contents/MacOS/Test {count}"
                    binary.parent.mkdir(parents=True)
                    binary.touch(mode=0o755)
                    binaries.append(str(binary))
                commands.write_text("")
                result = subprocess.run(["bash", str(script)], env=env, capture_output=True, text=True)
                self.assertEqual(result.returncode == 0, bool(count), result.stderr)
                self.assertEqual(lock.read_bytes(), original)
                calls = [json.loads(line) for line in commands.read_text().splitlines()]
                swift = [args for args in calls if Path(args[0]).name == "uv"]
                self.assertEqual(len(swift), 2)
                skipped = swift[0][swift[0].index("--skip") + 1]
                self.assertNotRegex("RillPlatformTests.Fixture/testCapture", skipped)
                for name in ("testDesktopCapture", "testBenchmarkCapture"):
                    self.assertRegex("RillPlatformTests.Fixture/" + name, skipped)
                self.assertRegex("RillQualityEvaluations.Fixture/testProvider", skipped)
                for args in swift:
                    self.assertIn("-instrprof-atomic-counter-update-all", args)
                    self.assertIn("-fprofile-update=atomic", args)
                reports = [args for args in calls if Path(args[0]).name == "xcrun"]
                self.assertEqual(len(reports), 3 if count else 0)
                for args in reports:
                    self.assertEqual(args[3], binaries[0])
                    self.assertEqual([args[i + 1] for i, arg in enumerate(args) if arg == "-object"], binaries[1:])


if __name__ == "__main__":
    unittest.main()
