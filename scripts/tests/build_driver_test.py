#!/usr/bin/env -S uv run --script
# /// script
# requires-python = ">=3.11"
# dependencies = []
# ///
"""Behavioral checks for build ownership, invalidation and immutable receipts."""

from __future__ import annotations

import json
import multiprocessing
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import build_driver as build
import generate_third_party_notices as notices


def try_lock(path, connection):
    with build.file_lock(Path(path), blocking=False) as acquired:
        connection.send(acquired)
    connection.close()


class BuildDriverTests(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory()
        self.addCleanup(self.temporary.cleanup)
        self.root = Path(self.temporary.name).resolve()
        (self.root / "Package.swift").write_text("manifest")
        (self.root / ".gitignore").write_text(".build/\n.artifacts/\n")
        subprocess.run(["git", "init", "-q", str(self.root)], check=True)
        self.context = build.BuildContext(self.root, "release", build.RELEASE_ARGUMENTS)

    def test_profiles_keep_native_pins_and_warnings_scoped_to_owned_targets(self):
        lock = json.loads((build.PROJECT / "Package.resolved").read_text())
        pins = {pin["identity"]: pin["state"] for pin in lock["pins"]}
        native = {"mlx-audio-swift", "swift-huggingface", "mlx-swift", "mlx-swift-lm"}
        for profile in ("full", "no-mlx", "domain-tests"):
            with self.subTest(profile=profile):
                command = ["swift", "package", "--package-path", str(build.PROJECT),
                           "--scratch-path", str(self.root / f"manifest-{profile}"), "dump-package"]
                graph = json.loads(subprocess.check_output(
                    command, env={**os.environ, "RILL_BUILD_PROFILE": profile},
                ))
                platform = next(p for p in graph["platforms"] if p["platformName"] == "macos")
                self.assertEqual(build.APP_TARGET, ["--triple", "arm64-apple-macosx" + platform["version"]])
                packages = {source["identity"]: source for dep in graph["dependencies"]
                            for source in dep.get("sourceControl", [])}
                products = {
                    dep["product"][1].lower() for target in graph["targets"]
                    for dep in target["dependencies"] if "product" in dep
                }
                self.assertEqual(set(packages), products)
                target_names = {target["name"] for target in graph["targets"]}
                product_names = {product["name"] for product in graph["products"]}
                if profile == "full":
                    self.assertLessEqual(native, set(packages))
                    self.assertEqual(packages["mlx-swift-lm"]["traits"], [])
                    self.assertIn("RillSpeechWorker", product_names)
                elif profile == "no-mlx":
                    self.assertTrue(native.isdisjoint(packages))
                    self.assertIn("sparkle", packages)
                    self.assertEqual(product_names, {"RillApp", "RillInputMethod"})
                    self.assertTrue({"RillApp", "RillUI", "RillInputMethod", "RillAppTests", "RillUITests", "RillInputMethodTests"} <= target_names)
                    self.assertTrue({"RillMLXRuntime", "RillSpeechWorker", "RillMLXRuntimeTests"}.isdisjoint(target_names))
                else:
                    self.assertTrue(native.isdisjoint(packages))
                    self.assertEqual(product_names, set())
                    self.assertTrue({"RillPlatform", "RillPlatformTests"} <= target_names)
                    self.assertTrue({"RillUITests", "RillAppTests", "RillMLXRuntimeTests"}.isdisjoint(target_names))
                for identity, package in packages.items():
                    pin = pins[identity]
                    expected = (
                        {"exact": [pin["version"]]} if pin.get("version")
                        else {"revision": [pin["branch"]]}
                    )
                    self.assertEqual(package["requirement"], expected, identity)
                for target in graph["targets"]:
                    self.assertIn({"tool": "swift", "kind": {"treatAllWarnings": {"_0": "error"}}},
                                  target["settings"], target["name"])

    def test_every_release_cache_mode_uses_the_resource_compiling_build_engine(self):
        for ci in ("true", "false"):
            for mode in ("auto", "off"):
                with (
                    self.subTest(ci=ci, mode=mode),
                    patch.dict(os.environ, CI=ci),
                    patch.object(build, "PROJECT", self.root),
                    patch.object(build.BuildContext, "swift", return_value=str(self.root)) as swift,
                ):
                    build.release(["--worker-cache", mode, "--show-bin-path"])
                    subcommand, arguments = swift.call_args.args
                    self.assertEqual(subcommand, "build")
                    self.assertEqual(arguments[arguments.index("--build-system") + 1], "swiftbuild")
                    self.assertNotIn("-warnings-as-errors", arguments)
                    self.assertEqual(arguments[arguments.index("--triple") + 1], build.APP_TARGET[1])
                    self.assertNotIn("--arch", arguments)

    def test_swiftbuild_targets_the_app_floor_unless_the_caller_selects_a_destination(self):
        for command, flags, expected in (
            ("build", [], build.APP_TARGET),
            ("test", ["--build-system", "swiftbuild"], build.APP_TARGET),
            ("build", ["--swift-sdk", "custom"], ["--swift-sdk", "custom"]),
            ("build", ["--build-system", "native"], ["--build-system", "native"]),
            ("test", ["--arch", "arm64"], ["--arch", "arm64"]),
            ("build", ["--triple=arm64-apple-macosx27.0"], ["--triple=arm64-apple-macosx27.0"]),
            ("build-no-mlx", [], build.APP_TARGET),
            ("test-no-mlx", [], build.APP_TARGET),
            ("test-domain", [], []),
        ):
            with (
                self.subTest(command=command, flags=flags),
                patch.dict(os.environ),
                patch.object(build, "PROJECT", self.root),
                patch.object(build.BuildContext, "swift", return_value=str(self.root)) as swift,
            ):
                build.main([command, *flags, "--show-bin-path"])
                settings = build.build_settings(swift.call_args.args[1])
                if settings[:2] == ["--build-system", "swiftbuild"]:
                    settings = settings[2:]
                self.assertEqual(settings, expected)

    def test_no_mlx_commands_own_isolated_arena_profile_and_preserve_lockfile(self):
        for command in ("build-no-mlx", "test-no-mlx", "clean-no-mlx"):
            with (
                self.subTest(command=command),
                patch.dict(os.environ),
                patch.object(build, "PROJECT", self.root),
            ):
                with self.assertRaisesRegex(build.BuildError, "isolated build directory"):
                    build.main([command, "--scratch-path", ".build"])

        for command, expected_subcommand in (("build-no-mlx", "build"), ("test-no-mlx", "test")):
            recorded: dict[str, object] = {}

            def fake_swift(ctx, subcommand, arguments, *, quiet=False):
                recorded["scratch"] = ctx.scratch
                recorded["subcommand"] = subcommand
                recorded["profile"] = os.environ.get("RILL_BUILD_PROFILE")
                return ""

            with (
                self.subTest(command=command),
                patch.dict(os.environ),
                patch.object(build, "PROJECT", self.root),
                patch.object(build.BuildContext, "swift", autospec=True, side_effect=fake_swift),
            ):
                build.main([command, "--show-bin-path"])
                self.assertEqual(recorded["scratch"], self.root / ".artifacts/build/no-mlx/debug")
                self.assertEqual(recorded["subcommand"], expected_subcommand)
                self.assertEqual(recorded["profile"], "no-mlx")

        lock = self.root / "Package.resolved"
        original = b'{"pins":["full","mlx"]}\n'
        lock.write_bytes(original)
        ctx = build.BuildContext(self.root, "debug", [], scratch_path=".artifacts/build/no-mlx/debug")

        def prune_lock(subcommand, arguments):
            lock.write_bytes(b'{"pins":["pruned"]}\n')
            return ""

        with patch.object(ctx, "prepare"), patch.object(ctx, "swift", side_effect=prune_lock):
            ctx.build("build", [], {"profile": "no-mlx"})
        self.assertEqual(lock.read_bytes(), original)

    def test_only_older_swiftbuild_tests_need_an_explicit_sparkle_runpath(self):
        for xcode, needs_path in (
            ("26.4", True), ("27.0.1", True), ("27.1", False), ("28.0", False), ("custom", True),
        ):
            with (
                self.subTest(xcode=xcode),
                patch.dict(os.environ),
                patch.object(build, "toolchain_identity", return_value={"xcode": f"Xcode {xcode}\nBuild version 1"}),
                patch.object(build.BuildContext, "build"),
            ):
                build.main(["test"])
                manifest = json.loads(subprocess.check_output([
                    "swift", "package", "--package-path", str(build.PROJECT),
                    "--scratch-path", str(self.root / "manifest"), "dump-package",
                ]))
                app_tests = next(t for t in manifest["targets"] if t["name"] == "RillAppTests")
                flags = [arg for setting in app_tests["settings"] if setting["tool"] == "linker"
                         for arg in setting["kind"]["unsafeFlags"]["_0"]]
                self.assertEqual(flags.count("@loader_path/../../.."), int(needs_path))

    def test_release_notices_cover_locked_packages_and_bundled_json_license(self):
        pins = notices.load_resolved_pins(build.PROJECT / "Package.resolved")
        manifest = notices.load_manifest(notices.DEFAULT_MANIFEST)
        notices.validate_inventory(pins, manifest)
        for name, package in manifest.items():
            licenses = {item["path"] for item in package["evidence"] if item["kind"] == "license"}
            self.assertTrue(licenses, name)
            if name == "mlx-swift":
                self.assertTrue({"LICENSE", "Source/Cmlx/json/LICENSE.MIT"} <= licenses, licenses)

    def test_sdk_queries_agree_with_the_selected_macos_sdk(self):
        for sdk in ("", "/SDKs/Mac OS.sdk"):
            with (
                self.subTest(sdk=sdk),
                patch.dict(os.environ, SDKROOT=sdk),
                patch.object(build.subprocess, "run", return_value=subprocess.CompletedProcess([], 1)),
                patch.object(build, "capture", side_effect=lambda args, root: args),
            ):
                identity = build.toolchain_identity(self.root, require_metal=False)
            selector = ["xcrun", "--sdk", sdk or "macosx"]
            self.assertEqual(identity["sdk"], [*selector, "--show-sdk-path"])
            self.assertEqual(identity["sdkBuild"], [*selector, "--show-sdk-build-version"])
            output = subprocess.check_output(
                ["bash", "-ec", """
                    source scripts/stage_report.sh
                    verify_toolchain_versions() { :; }
                    xcodebuild() { :; }
                    sw_vers() { :; }
                    xcrun() { printf '%s\n' "$@"; }
                    check_toolchain
                """], env={**os.environ, "SDKROOT": sdk}, cwd=build.PROJECT, text=True,
            )
            self.assertEqual(output.splitlines(), [
                *selector[1:], "--show-sdk-version", *selector[1:], "--show-sdk-build-version",
            ])

    def test_metal_remount_reuses_outputs_but_compiler_changes_invalidate_them(self):
        first_mount = self.root / "mount-one/metal"
        second_mount = self.root / "mount-two/metal"
        for compiler in (first_mount, second_mount):
            compiler.parent.mkdir()
            compiler.write_bytes(b"same metal compiler")

        def environment(compiler, version="Metal version one"):
            def capture(command, root):
                if command == ["xcrun", "-f", "metal"]:
                    return str(compiler)
                return "stable toolchain"

            result = subprocess.CompletedProcess(
                args=["xcrun", "metal", "-v"],
                returncode=0,
                stdout="",
                stderr=f"{version}\nInstalledDir: {compiler.parent}\n",
            )
            with (
                patch.object(build, "capture", side_effect=capture),
                patch.object(build.subprocess, "run", return_value=result),
            ):
                return self.context.environment()

        with (
            patch.object(self.context, "swift"),
            patch.object(self.context, "clean") as clean,
        ):
            self.context.build("build", [], environment(first_mount))
            product = self.context.scratch / "built-product"
            product.write_bytes(b"compiled output")
            self.context.build("build", [], environment(second_mount))
            clean.assert_not_called()
            self.assertEqual(product.read_bytes(), b"compiled output")

            second_mount.write_bytes(b"changed metal compiler")
            self.context.build("build", [], environment(second_mount))
            self.assertEqual(clean.call_count, 1)
            self.context.build(
                "build", [], environment(second_mount, "Metal version two")
            )
            self.assertEqual(clean.call_count, 2)

    def test_stale_cache_retries_once_but_compile_error_does_not(self):
        with (
            patch.object(self.context, "prepare"),
            patch.object(self.context, "clean") as clean,
        ):
            with patch.object(
                self.context,
                "swift",
                side_effect=[
                    build.BuildFailure("build", 1, "clang dependency scanning failure"),
                    "",
                ],
            ) as swift:
                self.context.build("build", [], {})
                self.assertEqual(swift.call_count, 2)
                clean.assert_called_once()
            clean.reset_mock()
            with patch.object(
                self.context, "swift", side_effect=build.BuildFailure("build", 1, "type error")
            ):
                with self.assertRaises(build.BuildFailure):
                    self.context.build("build", [], {})
                clean.assert_not_called()

    def test_release_rejects_missing_debug_objects_after_one_clean_retry(self):
        warning = "warning: failed to load CAS object: unknown object 'llvmcas://abc'"
        with (
            patch.object(self.context, "clean") as clean,
            patch.object(self.context, "swift", return_value=warning) as swift,
        ):
            with self.assertRaisesRegex(build.BuildError, "debug"):
                self.context.build("build", [], {})
            self.assertEqual(swift.call_count, 2)
            clean.assert_called_once()

    def test_lock_blocks_second_process_and_release_recovers(self):
        receiver, sender = multiprocessing.Pipe(False)
        with self.context.lock():
            process = multiprocessing.Process(
                target=try_lock, args=(str(self.context.lock_path), sender)
            )
            process.start()
            self.assertTrue(receiver.poll(5))
            self.assertFalse(receiver.recv())
            process.join(5)
            self.assertEqual(process.exitcode, 0)
        with build.file_lock(self.context.lock_path, blocking=False) as acquired:
            self.assertTrue(acquired)

    def test_failed_json_replacement_keeps_prior_output_and_no_temporary_files(self):
        output = self.root / ".artifacts/report.json"
        build.write_json(output, {"state": "original"})
        with patch("os.replace", side_effect=OSError("cannot replace")):
            with self.assertRaisesRegex(OSError, "cannot replace"):
                build.write_json(output, {"state": "updated"})
        self.assertEqual(list(output.parent.iterdir()), [output])
        self.assertEqual(json.loads(output.read_bytes()), {"state": "original"})
        self.assertEqual(output.stat().st_mode & 0o777, 0o600)

    def test_receipt_rejects_duplicate_fields_even_inside_file_entries(self):
        receipt = self.root / "receipt.json"
        receipt.write_text('{"files":{"RillApp":{"mode":0,"mode":493}}}')
        with self.assertRaisesRegex(ValueError, "Duplicate JSON key"):
            build.receipt_products(receipt, self.root)

    def test_metadata_rejects_oversized_files_and_named_pipes(self):
        manifest = self.root / "manifest.json"
        with manifest.open("wb") as output:
            output.truncate(32 * 1024 * 1024 + 1)
        with self.assertRaisesRegex(notices.NoticeError, "exceeds"):
            notices.load_manifest(manifest)
        manifest.unlink()
        os.mkfifo(manifest)
        with self.assertRaisesRegex(ValueError, "regular file"):
            build.receipt_products(manifest, self.root)

    def test_receipt_preserves_products_and_rejects_changed_inputs(self):
        output = self.context.scratch / "out/Products/Release"
        output.mkdir(parents=True)
        worker = output / "RillSpeechWorker"
        worker.write_text("original")
        worker.chmod(0o755)
        app = output / "RillApp"
        app.write_text("app")
        app.chmod(0o755)
        receipt_path = self.root / ".artifacts/receipt.json"
        with self.assertRaisesRegex(build.BuildError, "App Intents compiler metadata"):
            build.make_receipt(
                self.context, output, receipt_path, build.source_inputs(self.root)
            )
        metadata_root = self.context.scratch / "out/Intermediates.noindex/RillMacOS.build"
        metadata_relative = Path("RillApp-product.build/Objects-normal/arm64/RillApp-primary.swiftconstvalues")
        metadata = metadata_root / "Release" / metadata_relative
        debug_metadata = metadata_root / "Debug" / metadata_relative
        test_metadata = metadata_root / "Release/RillApp-testable-t.build/Objects-normal/arm64" / metadata.name
        legacy_test_metadata = metadata_root / "Release/RillApp-1234-testable.build/Objects-normal/arm64" / metadata.name
        for path, content in (
            (metadata, "release"), (debug_metadata, "debug"),
            (test_metadata, "test"), (legacy_test_metadata, "legacy test"),
        ):
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text(content)
        framework = output / "Sparkle.framework"
        (framework / "Versions/B").mkdir(parents=True)
        (framework / "Versions/B/Sparkle").write_text("framework")
        (framework / "Versions/Current").symlink_to("B")
        (framework / "Sparkle").symlink_to("Versions/Current/Sparkle")
        extra_metadata = metadata.with_name("Other.swiftconstvalues")
        extra_metadata.write_text("other release values")
        build.make_receipt(
            self.context, output, receipt_path, build.source_inputs(self.root)
        )
        worker.write_text("concurrent rebuild")
        metadata.write_text("concurrent metadata")
        receipt = build.receipt_products(receipt_path, self.root)
        receipt_link = receipt_path.with_name("receipt-link.json")
        receipt_link.symlink_to(receipt_path)
        self.assertEqual(build.receipt_products(receipt_link, self.root), receipt)
        link = Path(receipt["productsDirectory"]) / "Sparkle.framework/Sparkle"
        self.assertEqual(link.read_text(), "framework")
        link.unlink()
        link.symlink_to("../RillApp")
        with self.assertRaisesRegex(build.BuildError, "Symlink"):
            build.receipt_products(receipt_path, self.root)
        link.unlink()
        link.symlink_to("Versions/Current/Sparkle")
        copied_metadata = Path(receipt["productsDirectory"]) / metadata.name
        self.assertEqual(copied_metadata.read_text(), "release")
        self.assertEqual(
            (Path(receipt["productsDirectory"]) / extra_metadata.name).read_text(),
            "other release values",
        )
        copied = Path(receipt["productsDirectory"]) / worker.name
        self.assertEqual(copied.read_text(), "original")
        copied.write_text("tampered")
        with self.assertRaisesRegex(build.BuildError, "products changed"):
            build.receipt_products(receipt_path, self.root)
        copied.write_text("original")
        copied_metadata.write_text("tampered")
        with self.assertRaisesRegex(build.BuildError, "products changed"):
            build.receipt_products(receipt_path, self.root)
        copied_metadata.write_text("release")
        (self.root / "new-source.swift").write_text("new code")
        with self.assertRaisesRegex(build.BuildError, "Source changed"):
            build.receipt_products(receipt_path, self.root)

if __name__ == "__main__":
    unittest.main()
