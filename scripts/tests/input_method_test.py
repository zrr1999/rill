#!/usr/bin/env -S uv run --script
# /// script
# requires-python = ">=3.11"
# dependencies = []
# ///
"""Check input method data and signing during packaging."""

from pathlib import Path
import plistlib
import subprocess
import sys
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
            root = Path(temporary)
            dictionary = root / "pinyin_simp.dict.yaml"
            dictionary.write_bytes(b"original")
            manifest = {"pinyin": {"filename": dictionary.name, "sha256": assembly.checksum(dictionary)}}
            dictionary.write_bytes(b"modified")
            with patch.object(assembly, "DATA_CACHE", root), patch.object(assembly, "DATA_MANIFEST", manifest):
                with self.assertRaisesRegex(ValueError, "checksum mismatch"):
                    assembly.prepare_data(root / "resources")


if __name__ == "__main__":
    unittest.main()
