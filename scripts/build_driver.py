#!/usr/bin/env -S uv run --script
# /// script
# requires-python = ">=3.11"
# dependencies = []
# ///
"""Locked SwiftPM builds, configuration ownership, and release build receipts."""

from __future__ import annotations

import argparse
import copy
from contextlib import contextmanager
import fcntl
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import signal
import stat
import subprocess
import sys
import tempfile

from file_io import atomic_write, read_json, sha256, write_json

PROJECT = Path(__file__).resolve().parent.parent
# Target the same macOS floor as Package.swift, including dependency resources.
# Otherwise SwiftBuild compiles MLX's Metal sources for macOS 14 with an older dialect.
APP_TARGET = ["--triple", "arm64-apple-macosx26.0"]
RELEASE_ARGUMENTS = ["--build-system", "swiftbuild", *APP_TARGET]
STALE_CACHE = re.compile(
    r"clang dependency scanning failure|unable to resolve module dependency|Failed to clone"
)
TEST_IDLE_SAMPLE_SECONDS = 300


class BuildError(Exception):
    pass


class IncompleteDebugInfo(BuildError):
    pass


class BuildFailure(BuildError):
    def __init__(self, subcommand: str, status: int, output: str):
        super().__init__(f"Swift {subcommand} failed (exit {status})")
        self.output = output


def info(message: str) -> None:
    print(f"▸ {message}", file=sys.stderr, flush=True)


def digest(value: object) -> str:
    return hashlib.sha256(
        json.dumps(value, sort_keys=True, separators=(",", ":")).encode()
    ).hexdigest()


def capture(command: list[str], cwd: Path = PROJECT) -> str:
    result = subprocess.run(command, cwd=cwd, capture_output=True, text=True)
    if result.returncode:
        raise BuildError(f"{' '.join(command)} failed: {result.stderr.strip()}")
    return result.stdout.strip()


def sample_test_processes(root_pid: int) -> str:
    """Sample only the Swift invocation and descendants owned by this build."""
    tree = subprocess.run(
        ["/bin/ps", "-axo", "pid=,ppid="],
        capture_output=True,
        text=True,
        check=True,
        timeout=5,
    )
    parents = [tuple(map(int, line.split())) for line in tree.stdout.splitlines()]
    owned = {root_pid}
    while children := {pid for pid, parent in parents if parent in owned} - owned:
        owned.update(children)
    samples = []
    with tempfile.TemporaryDirectory(prefix="rill-test-sample-") as directory:
        for pid in sorted(owned):
            path = Path(directory) / f"{pid}.txt"
            result = subprocess.run(
                ["/usr/bin/sample", str(pid), "1", "10", "-file", str(path)],
                capture_output=True,
                text=True,
                timeout=20,
            )
            samples.append(
                path.read_text() if path.exists() else result.stdout + result.stderr
            )
    return "\n".join(samples)


@contextmanager
def file_lock(path: Path, *, blocking: bool = True):
    path.parent.mkdir(parents=True, exist_ok=True)
    with path.open("a+b") as handle:
        try:
            fcntl.flock(handle, fcntl.LOCK_EX | (0 if blocking else fcntl.LOCK_NB))
        except BlockingIOError:
            yield False
            return
        try:
            yield True
        finally:
            fcntl.flock(handle, fcntl.LOCK_UN)


def parse_build_arguments(arguments: list[str]) -> tuple[dict[str, str], list[str]]:
    """Separate driver options from native SwiftPM arguments without reordering them."""
    owned = {
        "--package-path": "--package-path",
        "--configuration": "--configuration",
        "-c": "--configuration",
        "--scratch-path": "--scratch-path",
        "--build-path": "--scratch-path",
        "--build-system": "--build-system",
    }
    options: dict[str, str] = {}
    forwarded = []
    remaining = iter(arguments)
    for argument in remaining:
        if argument == "--":
            forwarded.extend([argument, *remaining])
            break
        name, equals, value = argument.partition("=")
        if name in owned:
            if not equals:
                value = next(remaining, "")
            if not value:
                raise BuildError(f"Missing value for {name}")
            options[owned[name]] = value
        else:
            forwarded.append(argument)
            if argument in {"-Xswiftc", "-Xcc", "-Xcxx", "-Xlinker", "-Xxcbuild"}:
                value = next(remaining, None)
                if value is None:
                    raise BuildError(f"Missing value for {argument}")
                forwarded.append(value)
            elif name in {"--arch", "--triple", "--swift-sdk"}:
                options["destination"] = name
            elif argument in {"--show-bin-path", "--help", "-h", "--help-hidden"}:
                options[argument] = ""
    return options, forwarded


def build_settings(arguments: list[str]) -> list[str]:
    """Product selection and test filters do not invalidate the build arena."""
    result = []
    valued = {
        "-Xswiftc",
        "-Xcc",
        "-Xcxx",
        "-Xlinker",
        "-Xxcbuild",
        "--build-system",
        "--arch",
        "--triple",
        "--sdk",
        "--toolchain",
        "--swift-sdk",
        "--toolset",
        "--sanitize",
        "--traits",
        "-debug-info-format",
        "--experimental-lto-mode",
    }
    index = 0
    while index < len(arguments):
        value = arguments[index]
        if value in valued:
            if index + 1 >= len(arguments):
                raise BuildError(f"Missing value for {value}")
            result.extend(arguments[index : index + 2])
            index += 2
            continue
        if any(value.startswith(name + "=") for name in valued) or value in {
            "--enable-code-coverage",
            "--disable-code-coverage",
            "--enable-all-traits",
            "--disable-default-traits",
        }:
            result.append(value)
        index += 1
    return result


def toolchain_identity(root: Path, *, require_metal: bool) -> dict[str, str]:
    result = subprocess.run(
        ["xcrun", "metal", "-v"], cwd=root, capture_output=True, text=True
    )
    if result.returncode and require_metal:
        raise BuildError(
            "The selected Xcode cannot execute its Metal compiler. Install the matching "
            "component with 'xcodebuild -downloadComponent MetalToolchain' or select "
            f"a compatible Xcode using DEVELOPER_DIR. {result.stderr.strip()}"
        )
    sdk = os.environ.get("SDKROOT") or "macosx"
    identity = {
        "swift": capture(["swift", "--version"], root),
        "swiftc": capture(["xcrun", "-f", "swiftc"], root),
        "xcode": capture(["xcodebuild", "-version"], root),
        "sdk": capture(["xcrun", "--sdk", sdk, "--show-sdk-path"], root),
        "sdkBuild": capture(["xcrun", "--sdk", sdk, "--show-sdk-build-version"], root),
        # Metal toolchain mount paths are transient; hash the executable instead.
        "metal": "\n".join(
            line
            for line in (result.stdout + result.stderr).strip().splitlines()
            if not line.startswith("InstalledDir:")
        )
        if not result.returncode
        else "unavailable",
    }
    if not result.returncode:
        identity["metalCompilerSHA256"] = sha256(
            Path(capture(["xcrun", "-f", "metal"], root))
        )
    compiler_environment = {
        name: os.environ[name]
        for name in (
            "DEVELOPER_DIR",
            "TOOLCHAINS",
            "SDKROOT",
            "SWIFT_EXEC",
            "CC",
            "CXX",
            "MACOSX_DEPLOYMENT_TARGET",
            "CFLAGS",
            "CXXFLAGS",
            "OTHER_SWIFT_FLAGS",
            "CPATH",
            "C_INCLUDE_PATH",
            "CPLUS_INCLUDE_PATH",
            "LIBRARY_PATH",
        )
        if name in os.environ
    }
    if compiler_environment:
        identity["compilerEnvironment"] = digest(compiler_environment)
        if any(
            name in compiler_environment
            for name in (
                "SWIFT_EXEC",
                "CC",
                "CXX",
                "CFLAGS",
                "CXXFLAGS",
                "OTHER_SWIFT_FLAGS",
                "CPATH",
                "C_INCLUDE_PATH",
                "CPLUS_INCLUDE_PATH",
                "LIBRARY_PATH",
            )
        ):
            identity["untrackedCompilerInputs"] = "true"
    return identity


def source_inputs(root: Path) -> dict[str, str]:
    result = capture(
        ["git", "ls-files", "--cached", "--others", "--exclude-standard", "-z"], root
    )
    inputs = {}
    for name in sorted(set(result.split("\0")) - {""}):
        path = root / name
        if path.is_symlink():
            inputs[name] = "symlink:" + os.readlink(path)
        elif path.is_file():
            inputs[name] = sha256(path)
        elif not path.exists():
            inputs[name] = "deleted"
        else:
            raise BuildError(f"Unsupported source input: {name}")
    return inputs


def preflight_source_state(root: Path) -> dict[str, object]:
    inputs = source_inputs(root)
    observations = {}
    for name in inputs:
        try:
            metadata = (root / name).lstat()
        except FileNotFoundError:
            observations[name] = None
        else:
            # A write followed by a revert must invalidate tests that ran in between.
            observations[name] = [
                metadata.st_mode,
                metadata.st_ino,
                metadata.st_mtime_ns,
                metadata.st_ctime_ns,
            ]
    return {
        "revision": capture(["git", "rev-parse", "HEAD^{commit}"], root),
        "status": capture(
            ["git", "status", "--porcelain=v1", "-z", "--untracked-files=all"], root
        ),
        "sourceFingerprint": digest(inputs),
        "observations": observations,
    }


def preflight_source(arguments: list[str]) -> None:
    parser = argparse.ArgumentParser(description="Capture or verify preflight source inputs.")
    parser.add_argument("operation", choices=("snapshot", "verify"))
    parser.add_argument("root", type=Path)
    parser.add_argument("snapshot", type=Path)
    options = parser.parse_args(arguments)
    root = options.root.resolve()
    snapshot = options.snapshot.resolve()
    if snapshot.is_relative_to(root):
        ignored = subprocess.run(
            ["git", "check-ignore", "--quiet", "--", str(snapshot)], cwd=root
        )
        if ignored.returncode:
            raise BuildError("Preflight reports must be outside the checkout or Git-ignored")
    state = preflight_source_state(root)
    expected = (
        preflight_source_state(root)
        if options.operation == "snapshot"
        else read_json(snapshot)
    )
    if state != expected:
        raise BuildError("Source changed during preflight; retry from stable inputs")
    if options.operation == "snapshot":
        write_json(snapshot, state)
        print(state["revision"], str(bool(state["status"])).lower(), state["sourceFingerprint"])


def file_manifest(root: Path) -> dict[str, dict[str, object]]:
    result = {}
    for path in sorted(root.rglob("*")):
        if path.is_symlink():
            # A versioned macOS framework uses relative links. Record their exact
            # targets and accept only links that stay inside this framework.
            framework = root / "Sparkle.framework"
            target = path.readlink()
            if (
                not path.is_relative_to(framework)
                or path == framework
                or target.is_absolute()
                or not path.resolve(strict=True).is_relative_to(framework.resolve())
            ):
                raise BuildError(f"Symlink in build artifact: {path}")
            result[path.relative_to(root).as_posix()] = {"link": str(target)}
            continue
        if path.is_file():
            result[path.relative_to(root).as_posix()] = {
                "sha256": sha256(path),
                "mode": stat.S_IMODE(path.stat().st_mode),
            }
        elif not path.is_dir():
            raise BuildError(f"Unsupported build artifact: {path}")
    return result


class BuildContext:
    def __init__(
        self, root: Path, configuration: str, arguments: list[str], *, scratch_path: str | None = None
    ):
        self.root = root.resolve()
        self.configuration = configuration
        default = ".artifacts/build/release" if configuration == "release" else ".build"
        self.scratch = (self.root / (scratch_path if scratch_path is not None else default)).resolve()
        if self.scratch == self.root or not self.scratch.is_relative_to(self.root):
            raise BuildError("A build scratch path must be inside its source checkout")
        self.lock_path = (
            self.root
            / ".artifacts/build/locks"
            / (digest(str(self.scratch))[:24] + ".lock")
        )
        if self.lock_path.is_relative_to(self.scratch):
            raise BuildError("The scratch path must not contain the build lock")
        self.arguments = arguments
        self.fingerprint_path = self.scratch / ".rill-build-fingerprint"

    def lock(self):
        return file_lock(self.lock_path)

    def clean(self, *, corrupt_checkout: bool = False) -> None:
        info(f"Cleaning {self.configuration} arena: {self.scratch}")
        if corrupt_checkout:
            shutil.rmtree(self.scratch, ignore_errors=True)
        elif self.scratch.exists():
            subprocess.run(
                ["swift", "package", "--scratch-path", str(self.scratch), "clean"],
                cwd=self.root,
                check=True,
            )
        self.fingerprint_path.unlink(missing_ok=True)

    def environment(self) -> dict[str, object]:
        return {
            "version": 1,
            "project": str(self.root),
            "toolchain": toolchain_identity(
                self.root, require_metal=self.configuration == "release"
            ),
            "configuration": self.configuration,
            "profile": os.environ.get("RILL_BUILD_PROFILE", "full"),
            "settings": build_settings(self.arguments),
            "manifest": sha256(self.root / "Package.swift"),
            "resolved": sha256(self.root / "Package.resolved")
            if (self.root / "Package.resolved").exists()
            else None,
        }

    def prepare(self, environment: dict[str, object]) -> None:
        cached = (
            self.fingerprint_path.read_text().strip()
            if self.fingerprint_path.exists()
            else ""
        )
        has_products = self.scratch.exists() and any(
            path.name
            not in {
                "artifacts",
                "checkouts",
                "repositories",
                "workspace-state.json",
                "prebuilts",
                "CACHEDIR.TAG",
                ".lock",
                ".buildSystem_debug",
                ".buildSystem_release",
            }
            for path in self.scratch.iterdir()
        )
        if (cached or has_products) and digest(environment) != cached:
            self.clean()
        self.scratch.mkdir(parents=True, exist_ok=True)
        atomic_write(self.fingerprint_path, digest(environment) + "\n")

    def swift(
        self, subcommand: str, arguments: list[str], *, quiet: bool = False
    ) -> str:
        command = [
            "swift", subcommand, "--force-resolved-versions",
            "--package-path", str(self.root),
            "--configuration", self.configuration,
            "--scratch-path", str(self.scratch),
            *arguments,
        ]
        if quiet:
            return capture(command, self.root)
        with tempfile.TemporaryFile(mode="w+t") as log:
            process = subprocess.Popen(
                command,
                cwd=self.root,
                stdout=subprocess.PIPE,
                stderr=subprocess.STDOUT,
                text=True,
                start_new_session=True,
            )
            diagnose_tests = (
                subcommand == "test"
                and sys.platform == "darwin"
                and os.environ.get("CI") == "true"
            )
            testing_started = False
            sampled = False

            def report(line: str) -> None:
                print(line, end="", flush=True)
                log.write(line)

            def sample_idle_tests(signum, frame):
                nonlocal sampled
                sampled = True
                report(
                    "\nSwift Testing has produced no output for 5 minutes; "
                    "sampling owned processes.\n"
                )
                try:
                    report(sample_test_processes(process.pid) + "\n")
                except (OSError, subprocess.SubprocessError) as error:
                    report(f"Test process sampling failed: {error}\n")

            previous_alarm = (
                signal.signal(signal.SIGALRM, sample_idle_tests)
                if diagnose_tests
                else None
            )
            try:
                assert process.stdout is not None
                for line in process.stdout:
                    report(line)
                    testing_started |= "◇ Test run started." in line
                    if diagnose_tests and testing_started and not sampled:
                        signal.setitimer(signal.ITIMER_REAL, TEST_IDLE_SAMPLE_SECONDS)
                status = process.wait()
            except BaseException:
                os.killpg(process.pid, signal.SIGTERM)
                process.wait()
                raise
            finally:
                if diagnose_tests:
                    signal.setitimer(signal.ITIMER_REAL, 0)
                    signal.signal(signal.SIGALRM, previous_alarm)
                if process.stdout is not None:
                    process.stdout.close()
            log.seek(0)
            output = log.read()
        if status:
            raise BuildFailure(subcommand, status, output)
        return output

    def build(
        self,
        subcommand: str,
        arguments: list[str],
        environment: dict[str, object],
        *,
        products: list[str] | None = None,
    ) -> None:
        # Cleaning a shared arena also removes products built earlier in the batch.
        commands = [[*arguments, "--product", name] for name in products] if products else [arguments]

        def build_once() -> None:
            for command in commands:
                output = self.swift(subcommand, command)
                # dsymutil can return success with missing SDK modules in the dSYM.
                if (
                    self.configuration == "release"
                    and subcommand == "build"
                    and "warning: failed to load CAS object: unknown object 'llvmcas://" in output
                ):
                    raise IncompleteDebugInfo("Release debug information references missing LLVM cache objects")

        self.prepare(environment)
        lock_path = self.root / "Package.resolved"
        reduced_profile = environment.get("profile", "full") != "full"
        lock_snapshot = lock_path.read_bytes() if reduced_profile and lock_path.is_file() else None
        try:
            try:
                build_once()
            except IncompleteDebugInfo:
                corrupt_checkout = False
            except BuildFailure as error:
                if not STALE_CACHE.search(error.output):
                    raise
                corrupt_checkout = "Failed to clone" in error.output
            else:
                return
            info("Detected a stale cache; cleaning this arena and retrying once")
            self.clean(corrupt_checkout=corrupt_checkout)
            self.prepare(environment)
            build_once()
        finally:
            if lock_snapshot is not None and (not lock_path.is_file() or lock_path.read_bytes() != lock_snapshot):
                atomic_write(lock_path, lock_snapshot, mode=0o644)


def make_receipt(
    context: BuildContext,
    bin_path: Path,
    result_file: Path,
    inputs: dict[str, str],
    *,
    worker_products: Path | None = None,
    worker_cache: dict | None = None,
    products: list[str] | None = None,
) -> None:
    result_file.parent.mkdir(parents=True, exist_ok=True)
    directory = Path(
        tempfile.mkdtemp(prefix=result_file.name + ".products-", dir=result_file.parent)
    )
    try:
        sources = {}
        for path in bin_path.iterdir():
            if path.name.endswith(".bundle") or (
                path.is_file()
                and os.access(path, os.X_OK)
                and path.suffix == ""
                and (products is None or path.name in products)
            ):
                sources[path.name] = path
        if worker_products:
            for path in worker_products.iterdir():
                previous = sources.get(path.name)
                if previous is not None and path.is_dir():
                    if file_manifest(previous) != file_manifest(path):
                        raise BuildError(f"Conflicting resource bundle: {path.name}")
                sources[path.name] = path
        if products is not None and not set(products).issubset(sources):
            raise BuildError("A runtime product is missing from the release build")
        if "RillApp" in sources:
            sources["Sparkle.framework"] = bin_path / "Sparkle.framework"
            # Keep compiler metadata in the same immutable snapshot as the app.
            candidates = list(
                (bin_path.parents[1] / "Intermediates.noindex").glob(
                    f"*/{bin_path.name}/RillApp*.build/Objects-normal/arm64/*.swiftconstvalues"
                )
            )
            # SwiftPM 6.3 ends the target name with -testable; 6.4 adds -t.
            metadata = [path for path in candidates if "-testable" not in path.parts[-4]]
            if not metadata or len({path.parent for path in metadata}) != 1:
                paths = ", ".join(str(path) for path in candidates) or "none"
                raise BuildError(
                    "Expected App Intents compiler metadata from one release app target "
                    f"(products: {bin_path}; candidates: {paths})"
                )
            for path in metadata:
                sources[path.name] = path
        for name, path in sources.items():
            if path.is_symlink():
                raise BuildError(f"Symlink in build output: {path}")
            if path.is_dir():
                shutil.copytree(path, directory / name, symlinks=True)
            else:
                shutil.copy2(path, directory / name)
        write_json(
            result_file,
            {
                "schemaVersion": 1,
                "sourceRoot": str(context.root),
                "sourceFingerprint": digest(inputs),
                "configuration": "release",
                "architecture": "arm64",
                "buildDirectory": str(bin_path),
                "productsDirectory": str(directory),
                "checkoutsDirectory": str(context.scratch / "checkouts"),
                "workerCache": worker_cache or {"status": "off", "key": None},
                "files": file_manifest(directory),
            },
        )
    except BaseException:
        shutil.rmtree(directory)
        raise


def receipt_products(path: Path, root: Path) -> dict[str, object]:
    receipt = read_json(path, follow_symlinks=True)
    if (
        not isinstance(receipt, dict)
        or receipt.get("schemaVersion") != 1
        or receipt.get("sourceRoot") != str(root.resolve())
    ):
        raise BuildError("Build receipt belongs to a different source checkout")
    if receipt.get("sourceFingerprint") != digest(source_inputs(root)):
        raise BuildError("Source changed after the release build; build again")
    if (
        receipt.get("configuration") != "release"
        or receipt.get("architecture") != "arm64"
    ):
        raise BuildError("Unsupported build receipt configuration")
    if not isinstance(receipt.get("productsDirectory"), str) or not receipt.get(
        "files"
    ):
        raise BuildError("Incomplete build receipt")
    if receipt.get("files") != file_manifest(Path(receipt["productsDirectory"])):
        raise BuildError("Build receipt products changed; build again")
    return receipt


def release(arguments: list[str]) -> None:
    parser = argparse.ArgumentParser(description="Build all arm64 Release products.")
    parser.add_argument("--show-bin-path", action="store_true")
    parser.add_argument("--result-file", type=Path)
    parser.add_argument("--worker-cache", choices=("auto", "off"), default="auto")
    options = parser.parse_args(arguments)
    mode = "off" if os.environ.get("CI", "").lower() == "true" else options.worker_cache
    if mode == "auto":
        # SwiftBuild treats a change in diagnostic color as a compiler input.
        swift_args = [*RELEASE_ARGUMENTS, "--manifest-cache", "local", "--color-diagnostics"]
    else:
        swift_args = [*RELEASE_ARGUMENTS, "--manifest-cache", "none"]
    context = BuildContext(PROJECT, "release", swift_args)
    with context.lock():
        bin_path = Path(
            context.swift("build", swift_args + ["--show-bin-path"], quiet=True)
        )
        if options.show_bin_path:
            print(bin_path)
            return
        environment = context.environment()
        inputs = source_inputs(PROJECT)
        graph = package_graph(PROJECT, context.scratch)
        with release_worker(context, graph, environment, mode) as (
            cache,
            entry,
            state,
        ):
            identity, cached_products = entry if entry else (None, None)

            def verify_inputs():
                if source_inputs(PROJECT) != inputs:
                    raise BuildError(
                        "Source changed during the release build; retry from stable inputs"
                    )
                if context.environment() != environment:
                    raise BuildError(
                        "Build environment changed during the release build"
                    )
                if (
                    identity is not None
                    and input_identity(PROJECT, graph, environment) != identity
                ):
                    raise BuildError(
                        "Worker inputs changed during the build; retry from stable inputs"
                    )

            products = None
            if cached_products:
                products = [name for name in runtime_products(graph) if name != WORKER]
            context.build("build", swift_args, environment, products=products)
            verify_inputs()
            if identity is not None:
                try:
                    verify_checkouts(PROJECT, context.scratch / "checkouts")
                except (Uncacheable, OSError) as error:
                    info(f"Worker cache bypass: {error}")
                    if cached_products:
                        # A worker-only build would remove the app's Sparkle.framework.
                        context.build("build", swift_args, environment)
                        verify_inputs()
                    cached_products = None
                    state["status"] = "bypass"
                else:
                    if not cached_products:
                        # Validate the executable before publishing; assembly verifies its copy again.
                        subprocess.run(
                            [
                                "bash",
                                str(PROJECT / "scripts/assemble_app_bundle.sh"),
                                "verify-executable",
                                str(bin_path / WORKER),
                            ],
                            check=True,
                        )
                        try:
                            cached_products = cache.publish(
                                state["key"],
                                bin_path,
                                identity,
                                graph,
                                validate_inputs=verify_inputs,
                            )
                        except OSError as error:
                            info(
                                f"Worker cache write failed; keeping the local build: {error}"
                            )
                            state["status"] = "bypass"
            if source_inputs(PROJECT) != inputs:
                raise BuildError(
                    "Source changed before the product snapshot; retry the build"
                )
            if options.result_file:
                make_receipt(
                    context,
                    bin_path,
                    options.result_file.resolve(),
                    inputs,
                    worker_products=cached_products,
                    worker_cache=state,
                    products=runtime_products(graph),
                )
            info(f"Release products ready; worker cache={state['status']}")


def main(arguments: list[str] | None = None) -> None:
    arguments = sys.argv[1:] if arguments is None else arguments
    if not arguments:
        raise BuildError(
            "usage: uv run --no-build --script scripts/build_driver.py "
            "<build|build-no-mlx|test|test-domain|test-no-mlx|clean|clean-no-mlx|release|receipt|cache> [arguments...]"
        )
    subcommand, *arguments = arguments
    if os.environ.get("RILL_BUILD_PROFILE"):
        raise BuildError("Select reduced build profiles through the build driver; full builds cannot inherit a reduced graph")
    if subcommand == "preflight-source":
        preflight_source(arguments)
        return
    if subcommand == "toolchain-key":
        argparse.ArgumentParser(description="Identify the Swift build toolchain for CI caching.").parse_args(arguments)
        identity = toolchain_identity(PROJECT, require_metal=True)
        # These are install locations, not versions or compiler contents.
        for location in ("swiftc", "sdk"):
            del identity[location]
        print(digest(identity))
        return
    if subcommand == "source-inputs":
        argparse.ArgumentParser(description="Read the current source input digests.").parse_args(arguments)
        print(json.dumps(source_inputs(PROJECT)))
        return
    if subcommand == "release":
        release(arguments)
        return
    if subcommand == "cache":
        parser = argparse.ArgumentParser()
        parser.add_argument("operation", choices=("status", "clean"))
        options = parser.parse_args(arguments)
        cache = WorkerCache()
        if options.operation == "clean":
            print(json.dumps(cache.prune(0), indent=2))
        else:
            entries = cache.status()
            print(
                json.dumps(
                    {
                        "directory": str(cache.root),
                        "entries": len(entries),
                        "bytes": sum(item["bytes"] for item in entries),
                        "limitBytes": LIMIT_BYTES,
                    },
                    indent=2,
                )
            )
        return
    if subcommand == "receipt":
        parser = argparse.ArgumentParser()
        parser.add_argument("path", type=Path)
        output = parser.add_mutually_exclusive_group(required=True)
        output.add_argument(
            "--field",
            choices=("productsDirectory", "checkoutsDirectory", "buildDirectory"),
        )
        output.add_argument("--json", action="store_true", help="Print the complete verified receipt.")
        options = parser.parse_args(arguments)
        receipt = receipt_products(options.path, PROJECT)
        print(json.dumps(receipt) if options.json else receipt[options.field])
        return
    if subcommand not in ("build", "build-no-mlx", "test", "test-domain", "test-no-mlx", "clean", "clean-no-mlx"):
        raise BuildError(f"unsupported SwiftPM subcommand: {subcommand}")
    original_arguments = arguments
    options, arguments = parse_build_arguments(arguments)
    root = Path(options.get("--package-path", str(PROJECT))).resolve()
    configuration = options.get("--configuration", "debug")
    if configuration not in ("debug", "release"):
        raise BuildError(f"Unsupported configuration: {configuration}")
    scratch_path = options.get("--scratch-path")
    domain_tests = subcommand == "test-domain"
    no_mlx = subcommand in ("build-no-mlx", "test-no-mlx", "clean-no-mlx")
    if domain_tests:
        if scratch_path is not None:
            raise BuildError("Domain tests own their isolated build directory")
        scratch_path = f".artifacts/build/domain-tests/{configuration}"
        os.environ["RILL_BUILD_PROFILE"] = "domain-tests"
        subcommand = "test"
    elif no_mlx:
        if scratch_path is not None:
            raise BuildError("Non-MLX builds own their isolated build directory")
        scratch_path = f".artifacts/build/no-mlx/{configuration}"
        os.environ["RILL_BUILD_PROFILE"] = "no-mlx"
        subcommand = subcommand.removesuffix("-no-mlx")
    # The native engine copies .xcstrings without compiling localized resources.
    # Builds and tests share the arena and must use the same resource compiler.
    engine = options.get("--build-system")
    if engine is None and subcommand in ("build", "test") and not domain_tests:
        engine = "swiftbuild"
        arguments = ["--manifest-cache", "none", *arguments]
    if engine == "swiftbuild" and "destination" not in options:
        arguments = [*APP_TARGET, *arguments]
    if engine:
        arguments = ["--build-system", engine, *arguments]
    context = BuildContext(root, configuration, arguments, scratch_path=scratch_path)
    with context.lock():
        if subcommand == "clean":
            parser = argparse.ArgumentParser()
            parser.add_argument("--configuration", "-c", choices=("debug", "release"))
            parser.add_argument("--package-path")
            parser.add_argument("--scratch-path", "--build-path")
            parser.parse_args(original_arguments)
            context.clean()
        elif "--show-bin-path" in options:
            print(context.swift(subcommand, arguments, quiet=True))
        elif any(
            argument in options
            for argument in ("--help", "-h", "--help-hidden")
        ):
            context.swift(subcommand, arguments)
        else:
            environment = context.environment()
            if engine == "swiftbuild" and subcommand == "test":
                # swiftlang/swift-package-manager#10394 ships with Xcode 27.1.
                xcode = environment["toolchain"]["xcode"]
                version = re.match(r"Xcode (\d+)(?:\.(\d+))?", xcode)
                provides_rpath = version is not None and tuple(map(int, version.groups("0"))) >= (27, 1)
                os.environ["RILL_SWIFTPM_PROVIDES_TEST_RPATH"] = "1" if provides_rpath else "0"
            context.build(subcommand, arguments, environment)


WORKER = "RillSpeechWorker"
MLX_BUNDLE = "mlx-swift_Cmlx.bundle"
LIMIT_BYTES = 10 * 1024**3


class Uncacheable(BuildError):
    """A graph/input that cannot be represented safely by the artifact key."""


def package_graph(root: Path, scratch: Path) -> dict:
    return json.loads(
        capture(
            ["swift", "package", "--scratch-path", str(scratch), "dump-package"], root
        )
    )


def runtime_products(graph: dict) -> list[str]:
    # SwiftBuild removes processed XCFrameworks unused by the current product.
    # Build RillApp last on worker cache hits so Sparkle survives until the receipt.
    names = (p["name"] for p in graph["products"] if "executable" in p["type"])
    return sorted(names, key=lambda name: (name == "RillApp", name))


def worker_targets(graph: dict) -> set[str]:
    targets = {target["name"]: target for target in graph["targets"]}
    product = next((p for p in graph["products"] if p["name"] == WORKER), None)
    if not product:
        raise Uncacheable("package has no speech worker product")
    # Local dependencies can change independently of Package.resolved.
    if any("fileSystem" in dependency for dependency in graph.get("dependencies", [])):
        raise Uncacheable("local package dependencies require a source build")
    pending, visited = list(product["targets"]), set()
    while pending:
        name = pending.pop()
        if name in visited:
            continue
        target = targets.get(name)
        if not target or target.get("type") not in ("regular", "executable"):
            raise Uncacheable(f"unsupported worker target: {name}")
        if target.get("pluginUsages"):
            raise Uncacheable("local worker plugins require a source build")
        if any(
            setting.get("data", {}).get("name") == "unsafeFlags"
            for setting in target.get("settings", [])
        ):
            raise Uncacheable(
                "unsafe worker build flags can reference untracked inputs"
            )
        visited.add(name)
        for dependency in target.get("dependencies", []):
            reference = dependency.get("target", dependency.get("byName"))
            if reference:
                if reference[0] in targets:
                    pending.append(reference[0])
                elif "target" in dependency:
                    raise Uncacheable("unresolved local target dependency")
            elif "product" not in dependency:
                raise Uncacheable("unknown worker dependency kind")
    return visited


def input_identity(root: Path, graph: dict, environment: dict) -> dict:
    if environment["toolchain"].get("untrackedCompilerInputs"):
        raise Uncacheable("custom compiler environment requires a source build")
    names = worker_targets(graph)
    files = {}
    for target in graph["targets"]:
        if target["name"] not in names:
            continue
        directory = root / (target.get("path") or ("Sources/" + target["name"]))
        if (
            not directory.is_dir()
            or directory.is_symlink()
            or not directory.resolve().is_relative_to(root)
        ):
            raise Uncacheable("worker inputs must be directories inside this checkout")
        for path in sorted(directory.rglob("*")):
            if path.is_symlink():
                raise Uncacheable("symlink worker inputs require a source build")
            if path.is_file():
                files[path.relative_to(root).as_posix()] = sha256(path)
            elif not path.is_dir():
                raise Uncacheable("non-regular worker input")
    lock = root / "Package.resolved"
    if graph.get("dependencies") and not lock.is_file():
        raise Uncacheable("worker dependencies have no lockfile")
    evaluated = {key: value for key, value in graph.items() if key != "packageKind"}
    if str(root) in json.dumps(evaluated):
        raise Uncacheable("absolute checkout paths in evaluated package settings")
    return {
        "evaluatedPackage": evaluated,
        "schemaVersion": 1,
        "product": WORKER,
        "targets": sorted(names),
        "packageName": graph["name"],
        "sources": files,
        "manifest": sha256(root / "Package.swift"),
        "resolved": sha256(lock) if lock.exists() else None,
        "toolchain": copy.deepcopy(environment["toolchain"]),
        "configuration": environment["configuration"],
        "settings": list(environment["settings"]),
        "driver": sha256(Path(__file__)),
        "fileIO": sha256(Path(__file__).with_name("file_io.py")),
    }


def verify_checkouts(root: Path, checkouts: Path) -> None:
    import generate_third_party_notices as notices
    lock = root / "Package.resolved"
    if not lock.exists():
        return
    try:
        for pin in notices.load_resolved_pins(lock).values():
            checkout = notices.find_checkout(checkouts, pin)
            notices.verify_checkout_worktree(checkout, pin)
    except notices.NoticeError as error:
        raise Uncacheable(str(error)) from error


def payload_names(bin_path: Path, identity: dict, graph: dict) -> list[str]:
    """External resource bundles are immutable at the exact locked revisions."""
    local_bundles = {
        f"{graph['name']}_{target['name']}.bundle": target["name"]
        for target in graph["targets"]
    }
    result = [WORKER]
    for path in sorted(bin_path.glob("*.bundle")):
        owner = local_bundles.get(path.name)
        if owner is None or owner in identity["targets"]:
            result.append(path.name)
    if "RillMLXRuntime" in identity["targets"] and MLX_BUNDLE not in result:
        raise BuildError("Worker build is missing the MLX resource bundle")
    return result


class WorkerCache:
    def __init__(self, root: Path | None = None):
        configured = os.environ.get("RILL_BUILD_CACHE_DIR")
        self.root = root or (
            Path(configured).expanduser()
            if configured
            else Path.home() / "Library/Caches/Rill/BuildArtifacts/worker-v1"
        )
        if self.root.is_symlink():
            raise BuildError("Worker cache root must not be a symlink")
        self.root.mkdir(parents=True, exist_ok=True, mode=0o700)
        if self.root.stat().st_uid != os.getuid():
            raise BuildError("Worker cache must belong to the current user")
        self.root.chmod(0o700)
        self.entries = self.root / "entries"
        if self.entries.is_symlink() or (self.root / "locks").is_symlink():
            raise BuildError("Worker cache directories must not be symlinks")
        self.entries.mkdir(exist_ok=True)

    def lock(self, key: str, *, blocking: bool = True):
        return file_lock(self.root / "locks" / (key + ".lock"), blocking=blocking)

    def read(self, key: str) -> Path | None:
        entry = self.entries / key
        try:
            if entry.is_symlink():
                return None
            manifest = read_json(entry / "manifest.json")
            payload = entry / "products"
            if (
                not isinstance(manifest, dict)
                or payload.is_symlink()
                or manifest.get("schemaVersion") != 1
                or manifest.get("key") != key
            ):
                return None
            if digest(manifest.get("inputs")) != key:
                return None
            if not manifest.get("files") or manifest["files"] != file_manifest(
                payload
            ):
                return None
            worker = payload / WORKER
            if not worker.is_file() or not os.access(worker, os.X_OK):
                return None
            (entry / "used").touch()
            return payload
        except (OSError, ValueError, BuildError):
            return None

    def publish(
        self,
        key: str,
        bin_path: Path,
        identity: dict,
        graph: dict,
        *,
        validate_inputs=None,
    ) -> Path:
        stage = Path(tempfile.mkdtemp(prefix=f".pending-{key}-", dir=self.entries))
        try:
            payload = stage / "products"
            payload.mkdir()
            for name in payload_names(bin_path, identity, graph):
                source = bin_path / name
                if source.is_symlink():
                    raise BuildError("Symlink in worker build output")
                if source.is_dir():
                    shutil.copytree(source, payload / name, symlinks=True)
                else:
                    shutil.copy2(source, payload / name)
            files = file_manifest(payload)
            if not (payload / WORKER).is_file() or not os.access(
                payload / WORKER, os.X_OK
            ):
                raise BuildError("Worker output is missing or not executable")
            write_json(
                stage / "manifest.json",
                {
                    "schemaVersion": 1,
                    "key": key,
                    "inputs": identity,
                    "files": files,
                },
            )
            (stage / "used").touch()
            if validate_inputs is not None:
                validate_inputs()
            destination = self.entries / key
            if destination.is_symlink():
                destination.unlink()
            elif destination.is_dir():
                shutil.rmtree(destination)
            elif destination.exists():
                destination.unlink()
            os.replace(stage, destination)
            return destination / "products"
        finally:
            if stage.exists():
                shutil.rmtree(stage)

    def status(self) -> list[dict]:
        entries = []
        for entry in self.entries.iterdir():
            if not re.fullmatch("[0-9a-f]{64}", entry.name):
                continue
            try:
                if entry.is_symlink() or not entry.is_dir():
                    size, used = entry.lstat().st_size, 0
                else:
                    size = sum(
                        path.lstat().st_size
                        for path in entry.rglob("*")
                        if not path.is_dir()
                    )
                    marker = entry / "used"
                    used = marker.stat().st_mtime if marker.exists() else 0
                entries.append({"key": entry.name, "bytes": size, "lastUsed": used})
            except OSError:
                continue
        return sorted(entries, key=lambda item: item["lastUsed"])

    def prune(self, limit: int = LIMIT_BYTES) -> dict:
        removed, busy = 0, 0
        with file_lock(self.root / "maintenance.lock"):
            for pending in self.entries.glob(".pending-*"):
                key = pending.name[len(".pending-") : len(".pending-") + 64]
                if not re.fullmatch("[0-9a-f]{64}", key):
                    continue
                with self.lock(key, blocking=False) as acquired:
                    if acquired and pending.is_dir() and not pending.is_symlink():
                        shutil.rmtree(pending)
            entries = self.status()
            total = sum(item["bytes"] for item in entries)
            for item in entries:
                if total <= limit:
                    break
                with self.lock(item["key"], blocking=False) as acquired:
                    if not acquired:
                        busy += 1
                        continue
                    # Recheck LRU data after acquiring the key; a consumer may have used it.
                    used = self.entries / item["key"] / "used"
                    if used.exists() and used.stat().st_mtime != item["lastUsed"]:
                        continue
                    entry = self.entries / item["key"]
                    if entry.is_symlink() or not entry.is_dir():
                        entry.unlink(missing_ok=True)
                    else:
                        shutil.rmtree(entry)
                    total -= item["bytes"]
                    removed += 1
        return {"removed": removed, "busy": busy, "remainingBytes": total}


@contextmanager
def release_worker(context, graph, environment, mode):
    """Hold the entry lease until the caller snapshots its products."""
    if mode == "off":
        yield None, None, {"status": "off", "key": None}
        return
    try:
        identity = input_identity(context.root, graph, environment)
    except Uncacheable as error:
        info(f"Worker cache bypass: {error}")
        yield None, None, {"status": "bypass", "key": None}
        return
    try:
        cache = WorkerCache()
    except (OSError, BuildError) as error:
        info(f"Worker cache unavailable: {error}")
        yield None, None, {"status": "bypass", "key": None}
        return
    key = digest(identity)
    try:
        with cache.lock(key):
            payload = cache.read(key)
            state = {"status": "hit" if payload else "miss", "key": key}
            info(f"Worker cache {state['status']}: {key[:12]}")
            yield cache, (identity, payload), state
    finally:
        try:
            cache.prune()
        except OSError as error:
            info(f"Worker cache maintenance failed: {error}")


def interrupt_build(signum, frame):
    raise KeyboardInterrupt


if __name__ == "__main__":
    sys.modules["build_driver"] = sys.modules[__name__]
    signal.signal(signal.SIGTERM, interrupt_build)
    try:
        main()
    except KeyboardInterrupt:
        sys.exit(130)
    except (BuildError, OSError, ValueError, subprocess.CalledProcessError) as error:
        print(f"error: {error}", file=sys.stderr)
        sys.exit(1)
