#!/usr/bin/env -S uv run --script
# /// script
# requires-python = ">=3.11"
# dependencies = []
# ///
"""Check input method data and signing during packaging."""

from pathlib import Path
import hashlib
import io
import os
import plistlib
import subprocess
import sys
import tarfile
import tempfile
import unittest
from unittest.mock import patch

sys.dont_write_bytecode = True
sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import assemble_input_method as assembly


class InputMethodSigningTests(unittest.TestCase):
    def test_failed_nested_signature_stops_before_signing_the_bundle(self):
        with tempfile.TemporaryDirectory() as temporary:
            bundle = Path(temporary) / "RillInputMethod.app"
            library = bundle / "Contents/Frameworks/librime.dylib"
            helper = bundle / "Contents/Helpers/rime_deployer"
            for path in (library, helper):
                path.parent.mkdir(parents=True)
                path.touch()

            def codesign(command, *, check):
                if command[-1] == str(helper.resolve()):
                    raise subprocess.CalledProcessError(1, command)

            with patch.object(assembly.subprocess, "run", side_effect=codesign) as run:
                with self.assertRaises(subprocess.CalledProcessError):
                    assembly.sign_bundle(bundle, "-")
            self.assertNotIn(str(bundle.resolve()), [call.args[0][-1] for call in run.call_args_list])


class InputMethodIconTests(unittest.TestCase):
    def test_each_input_source_icon_reference_tracks_the_asset_bytes(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            icon = root / "Resources/AppIcon/RillInputMethodTemplate.tiff"
            icon.parent.mkdir(parents=True)
            (root / "Resources/InputMethodLicenses").mkdir()
            (root / "docs").mkdir()
            (root / "docs/input-method-dependencies.md").touch()
            runtime = root / "runtime"
            (runtime / "lib/rime-plugins").mkdir(parents=True)
            (runtime / "bin").mkdir()
            (runtime / "lib" / f"librime.{assembly.RIME_MANIFEST['version']}.dylib").touch()
            for name in ("rime_deployer", "rime_dict_manager"):
                (runtime / "bin" / name).touch()
            executable = root / "input-method"
            executable.touch()
            template = (assembly.ROOT / icon.relative_to(root)).read_bytes()
            names = []
            for index, suffix in enumerate((b"", b"revision B", b"")):
                contents = root / str(index) / "Contents"
                icon.write_bytes(template + suffix)
                with (
                    patch.object(assembly, "ROOT", root),
                    patch.object(assembly, "prepare_runtime", return_value=runtime),
                    patch.object(assembly, "prepare_data"),
                    patch.object(assembly.subprocess, "run"),
                ):
                    assembly.assemble(executable, contents.parent)
                info = plistlib.loads((contents / "Info.plist").read_bytes())
                name = info["CFBundleIconFile"]
                names.append(name)
                self.assertTrue(info["TISIconIsTemplate"])
                self.assertTrue(name.endswith("Template.tiff"), name)
                self.assertEqual((contents / "Resources" / name).read_bytes(), icon.read_bytes())
                self.assertEqual(info["tsInputMethodIconFileKey"], name)
                modes = info["ComponentInputModeDict"]["tsInputModeListKey"]
                self.assertTrue(modes)
                for mode in modes.values():
                    for key in ("tsInputModeMenuIconFileKey", "tsInputModeAlternateMenuIconFileKey", "tsInputModePaletteIconFileKey"):
                        self.assertEqual(mode[key], name, key)
            self.assertNotEqual(names[0], names[1])
            self.assertEqual(names[0], names[2])


class InputMethodDataTests(unittest.TestCase):
    def test_modified_cache_is_rejected(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary).resolve()
            original_digest = hashlib.sha256(b"original").hexdigest()
            cached = root / "default-assets" / original_digest / "pinyin_simp.dict.yaml"
            cached.parent.mkdir(parents=True)
            cached.write_bytes(b"modified")
            manifest = {"pinyin": {"filename": cached.name, "sha256": original_digest}}
            with (
                patch.dict(os.environ, {"RILL_INPUT_METHOD_CACHE_DIR": str(root)}, clear=False),
                patch.object(assembly, "DATA_MANIFEST", manifest),
            ):
                with self.assertRaisesRegex(ValueError, "checksum mismatch"):
                    assembly.prepare_data(root / "resources")

    def test_shared_cache_root_respects_override_ci_and_rejects_symlinks(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary).resolve()
            override = root / "custom-cache"
            with patch.dict(os.environ, {"RILL_INPUT_METHOD_CACHE_DIR": str(override), "CI": "true"}, clear=False):
                self.assertEqual(assembly.default_cache_root(), override)
            with patch.dict(os.environ, {"CI": "true"}, clear=False):
                os.environ.pop("RILL_INPUT_METHOD_CACHE_DIR", None)
                self.assertEqual(assembly.default_cache_root(), assembly.ROOT / ".artifacts/input-method-cache")
            with patch.dict(os.environ, {"CI": "false"}, clear=False):
                os.environ.pop("RILL_INPUT_METHOD_CACHE_DIR", None)
                self.assertEqual(assembly.default_cache_root(), Path.home() / "Library/Caches/Rill/InputMethodAssets")

            link = root / "linked-cache"
            target = root / "real"
            target.mkdir()
            link.symlink_to(target)
            with self.assertRaisesRegex(ValueError, "symlink"):
                assembly.prepare_cache_root(link)

            lock_dir = root / "locks"
            lock_dir.mkdir()
            outside = root / "outside.lock"
            outside.touch()
            (lock_dir / "bad.lock").symlink_to(outside)
            with self.assertRaises(OSError):
                with assembly.cache_lock(lock_dir, "bad"):
                    pass

    def test_runtime_and_data_assets_are_reused_across_checkouts_and_digest_bumps(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary).resolve()
            shared_cache = root / "shared-cache"
            checkout_a = root / "checkout-a"
            checkout_b = root / "checkout-b"
            checkout_a.mkdir()
            checkout_b.mkdir()

            payload_bytes = b"rime-runtime-binary"
            archive_buffer = io.BytesIO()
            with tarfile.open(fileobj=archive_buffer, mode="w:bz2") as bundle:
                info = tarfile.TarInfo("dist/lib/librime.1.0.0.dylib")
                info.size = len(payload_bytes)
                bundle.addfile(info, io.BytesIO(payload_bytes))
            archive_bytes = archive_buffer.getvalue()
            rime_manifest = {
                "version": "1.0.0",
                "archive_url": "https://example.invalid/rime.tar.bz2",
                "archive_sha256": hashlib.sha256(archive_bytes).hexdigest(),
                "files": [
                    {
                        "path": "lib/librime.1.0.0.dylib",
                        "sha256": hashlib.sha256(payload_bytes).hexdigest(),
                    }
                ],
            }
            dict_v1 = b"pinyin-dictionary-v1"
            dict_v2 = b"pinyin-dictionary-v2"
            manifest_v1 = {
                "pinyin": {
                    "filename": "pinyin_simp.dict.yaml",
                    "url": "https://example.invalid/pinyin-v1.yaml",
                    "sha256": hashlib.sha256(dict_v1).hexdigest(),
                }
            }
            manifest_v2 = {
                "pinyin": {
                    "filename": "pinyin_simp.dict.yaml",
                    "url": "https://example.invalid/pinyin-v2.yaml",
                    "sha256": hashlib.sha256(dict_v2).hexdigest(),
                }
            }

            downloads = []

            def fake_urlopen(url, timeout=60):
                downloads.append(url)
                if url.endswith(".tar.bz2"):
                    return io.BytesIO(archive_bytes)
                return io.BytesIO(dict_v1 if "v1" in url else dict_v2)

            with (
                patch.dict(os.environ, {"RILL_INPUT_METHOD_CACHE_DIR": str(shared_cache), "CI": "false"}, clear=False),
                patch.object(assembly, "RIME_MANIFEST", rime_manifest),
                patch.object(assembly, "DATA_MANIFEST", manifest_v1),
                patch.object(assembly.urllib.request, "urlopen", side_effect=fake_urlopen),
            ):
                with patch.object(assembly, "ROOT", checkout_a):
                    runtime_a = assembly.prepare_runtime()
                    asset_a = assembly.asset("pinyin")
                with patch.object(assembly, "ROOT", checkout_b):
                    runtime_b = assembly.prepare_runtime()
                    asset_b = assembly.asset("pinyin")

                # Corrupting the extracted runtime triggers verified recovery on the next prepare.
                (runtime_a / "lib/librime.1.0.0.dylib").write_bytes(b"corrupted")
                runtime_recovered = assembly.prepare_runtime()

                # A newer manifest digest for the same filename never collides with the older cached file.
                with patch.object(assembly, "DATA_MANIFEST", manifest_v2):
                    asset_v2 = assembly.asset("pinyin")

            self.assertEqual(runtime_a, runtime_b)
            self.assertEqual(runtime_recovered, runtime_a)
            self.assertEqual((runtime_recovered / "lib/librime.1.0.0.dylib").read_bytes(), payload_bytes)
            self.assertEqual(asset_a, asset_b)
            self.assertNotEqual(asset_a, asset_v2)
            self.assertEqual(asset_a.read_bytes(), dict_v1)
            self.assertEqual(asset_v2.read_bytes(), dict_v2)
            self.assertTrue(runtime_a.is_relative_to(shared_cache))
            self.assertTrue(asset_a.is_relative_to(shared_cache))
            self.assertEqual(len(downloads), 4)
            self.assertFalse((checkout_a / ".artifacts").exists())
            self.assertFalse((checkout_b / ".artifacts").exists())

            # A symlink placed at the cached asset target is rejected.
            other = root / "other.yaml"
            other.write_bytes(dict_v2)
            asset_v2.unlink()
            asset_v2.symlink_to(other)
            with (
                patch.dict(os.environ, {"RILL_INPUT_METHOD_CACHE_DIR": str(shared_cache), "CI": "false"}, clear=False),
                patch.object(assembly, "DATA_MANIFEST", manifest_v2),
            ):
                with self.assertRaisesRegex(ValueError, "checksum mismatch"):
                    assembly.asset("pinyin")


if __name__ == "__main__":
    unittest.main()
