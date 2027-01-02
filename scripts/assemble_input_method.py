#!/usr/bin/env -S uv run --script
# /// script
# requires-python = ">=3.11"
# dependencies = []
# ///
"""Assemble and sign the standalone InputMethodKit frontend and its pinned Rime runtime."""

import argparse
from concurrent.futures import ThreadPoolExecutor
from contextlib import contextmanager
import fcntl
import hashlib
import io
import os
from pathlib import Path, PurePosixPath
import plistlib
import re
import shutil
import stat
import subprocess
import tarfile
import tempfile
import urllib.request
from zipfile import ZipFile

from file_io import read_json, read_regular_file, sha256

ROOT = Path(__file__).resolve().parent.parent
RIME_MANIFEST = read_json(ROOT / "scripts/rime_runtime_manifest.json")
DATA_MANIFEST_PATH = ROOT / "scripts/input_method_data_manifest.json"
DATA_MANIFEST = read_json(DATA_MANIFEST_PATH)
DEFAULT_PROFILE = ROOT / "Resources/InputMethodDefaultProfile"
CODESIGN = "/usr/bin/codesign"


def default_cache_root() -> Path:
    configured = os.environ.get("RILL_INPUT_METHOD_CACHE_DIR")
    if configured:
        return Path(configured).expanduser()
    if os.environ.get("CI", "").lower() == "true":
        return ROOT / ".artifacts/input-method-cache"
    return Path.home() / "Library/Caches/Rill/InputMethodAssets"


def prepare_cache_root(root: Path | None = None) -> Path:
    cache_root = default_cache_root() if root is None else root
    if cache_root.is_symlink():
        raise ValueError("Input method cache root must not be a symlink")
    cache_root.mkdir(parents=True, exist_ok=True, mode=0o700)
    if cache_root.stat().st_uid != os.getuid():
        raise ValueError("Input method cache root must belong to the current user")
    cache_root.chmod(0o700)
    return cache_root


@contextmanager
def cache_lock(lock_dir: Path, name: str):
    if lock_dir.is_symlink():
        raise ValueError("Input method cache lock directory must not be a symlink")
    lock_dir.mkdir(parents=True, exist_ok=True, mode=0o700)
    lock_path = lock_dir / f"{name}.lock"
    flags = os.O_CREAT | os.O_RDWR | os.O_NOFOLLOW | os.O_CLOEXEC
    fd = os.open(lock_path, flags, 0o600)
    with os.fdopen(fd, "r+b") as handle:
        if not stat.S_ISREG(os.fstat(handle.fileno()).st_mode):
            raise ValueError("Input method cache lock must be a regular file")
        fcntl.flock(handle, fcntl.LOCK_EX)
        try:
            yield
        finally:
            fcntl.flock(handle, fcntl.LOCK_UN)


def verify_runtime(directory: Path) -> bool:
    if directory.is_symlink() or not directory.is_dir():
        return False
    return all(
        (directory / name).is_file()
        and not (directory / name).is_symlink()
        and sha256(directory / name) == digest
        for entry in RIME_MANIFEST["files"]
        for name, digest in [(entry["path"], entry["sha256"])]
    )


def _runtime_ready(destination: Path, digest: str) -> bool:
    receipt = destination / "archive.sha256"
    if destination.is_symlink() or not destination.is_dir():
        return False
    try:
        recorded = read_regular_file(receipt).decode("utf-8").strip()
    except (OSError, ValueError):
        return False
    return recorded == digest and verify_runtime(destination)


def prepare_runtime() -> Path:
    version = RIME_MANIFEST["version"]
    digest = RIME_MANIFEST["archive_sha256"]
    cache_root = prepare_cache_root()
    rime_root = cache_root / "rime"
    if rime_root.is_symlink():
        raise ValueError("Rime runtime cache directory must not be a symlink")
    cache_key = f"{version}-{digest[:16]}"
    destination = rime_root / cache_key
    with cache_lock(cache_root / "locks", f"rime-{cache_key}"):
        if _runtime_ready(destination, digest):
            return destination
        if destination.is_symlink():
            raise ValueError("Rime runtime cache destination must not be a symlink")
        archive_cache = rime_root / f"rime-{version}.tar.bz2"
        if archive_cache.is_file() and not archive_cache.is_symlink():
            archive = read_regular_file(archive_cache, max_bytes=256 * 1024 * 1024)
        else:
            with urllib.request.urlopen(RIME_MANIFEST["archive_url"], timeout=60) as response:
                archive = response.read()
        if hashlib.sha256(archive).hexdigest() != digest:
            raise ValueError("Rime archive checksum mismatch")
        rime_root.mkdir(parents=True, exist_ok=True, mode=0o700)
        with tempfile.TemporaryDirectory(dir=rime_root) as temporary:
            staging = Path(temporary)
            with tarfile.open(fileobj=io.BytesIO(archive), mode="r:bz2") as bundle:
                bundle.extractall(staging, filter="data")
            if not verify_runtime(staging / "dist"):
                raise ValueError("Rime runtime file checksum mismatch")
            (staging / "dist" / "archive.sha256").write_text(digest + "\n")
            if destination.is_dir():
                shutil.rmtree(destination)
            elif destination.exists():
                destination.unlink()
            os.replace(staging / "dist", destination)
    return destination


def asset(name: str) -> Path:
    entry = DATA_MANIFEST[name]
    digest = entry["sha256"]
    cache_root = prepare_cache_root()
    data_root = cache_root / "default-assets"
    if data_root.is_symlink():
        raise ValueError("Input method data cache directory must not be a symlink")
    entry_dir = data_root / digest
    target = entry_dir / entry["filename"]
    with cache_lock(cache_root / "locks", f"asset-{name}-{digest[:16]}"):
        if entry_dir.is_symlink():
            raise ValueError("Input method data cache entry must not be a symlink")
        entry_dir.mkdir(parents=True, exist_ok=True, mode=0o700)
        if not target.exists() and not target.is_symlink():
            with tempfile.TemporaryDirectory(dir=entry_dir) as temporary:
                download = Path(temporary) / "download"
                with urllib.request.urlopen(entry["url"], timeout=60) as response, download.open("wb") as output:
                    shutil.copyfileobj(response, output)
                if sha256(download) != digest:
                    raise ValueError(f"{name} download checksum mismatch")
                os.replace(download, target)
        if target.is_symlink() or not target.is_file() or sha256(target) != digest:
            raise ValueError(f"{name} cached asset checksum mismatch")
    return target


def prepare_data(resources: Path) -> None:
    profile = resources / "DefaultProfile"
    shared = resources / "SharedData/opencc"
    for directory in (profile, shared.parent):
        if directory.exists():
            shutil.rmtree(directory)
        directory.mkdir(parents=True)
    shutil.copytree(DEFAULT_PROFILE, profile, dirs_exist_ok=True)
    for name in ("pinyin", "octagram"):
        shutil.copy2(asset(name), profile)
    # Rime dictionaries have a YAML header followed by tab-separated entries.
    with (profile / "rill_pinyin.dict.yaml").open("ab") as dictionary:
        dictionary.write((ROOT / "Resources/rill_terms.tsv").read_bytes())
    # Only architecture-independent dictionaries/configs, never the wheel's Python or native code.
    prefix = "opencc/clib/share/opencc/"
    with ZipFile(asset("opencc")) as archive:
        for name in archive.namelist():
            if name.startswith(prefix) and name.endswith((".json", ".ocd2")):
                relative = PurePosixPath(name.removeprefix(prefix))
                if relative.is_absolute() or ".." in relative.parts:
                    raise ValueError("Unsafe input method data path")
                if stat.S_ISLNK(archive.getinfo(name).external_attr >> 16):
                    raise ValueError("Input method data must not contain symbolic links")
                target = shared.joinpath(*relative.parts)
                target.parent.mkdir(parents=True, exist_ok=True)
                with archive.open(name) as source, target.open("wb") as output:
                    shutil.copyfileobj(source, output)
    for required in (profile / "rill_pinyin.schema.yaml", profile / "default.yaml", shared / "s2t.json"):
        if not required.is_file():
            raise ValueError(f"Missing bundled input method data: {required.name}")
    shutil.copy2(DATA_MANIFEST_PATH, resources / "InputMethodDataManifest.json")
    # Runtime-only translator. Keep it out of SharedData, which is copied into the user's profile.
    (resources / "lua").mkdir(exist_ok=True)
    shutil.copy2(ROOT / "Resources/rill_correction.lua", resources / "lua")


def assemble(executable: Path, output: Path) -> None:
    executable = executable.resolve(strict=True)
    output = output.resolve()
    runtime = prepare_runtime()
    contents = output / "Contents"
    for name in ("MacOS", "Frameworks", "Helpers", "Resources"):
        (contents / name).mkdir(parents=True, exist_ok=True)
    prepare_data(contents / "Resources")
    icon = ROOT / "Resources/AppIcon/RillInputMethodTemplate.tiff"
    icon_name = f"RillInputMethod-{sha256(icon)[:16]}Template.tiff"
    shutil.copy2(icon, contents / "Resources" / icon_name)
    shutil.copy2(executable, contents / "MacOS/RillInputMethod")
    subprocess.run(["install_name_tool", "-add_rpath", "@executable_path/../Frameworks",
                    str(contents / "MacOS/RillInputMethod")], check=True)
    shutil.copy2(runtime / "lib" / f"librime.{RIME_MANIFEST['version']}.dylib", contents / "Frameworks/librime.1.dylib")
    shutil.copytree(runtime / "lib/rime-plugins", contents / "Frameworks/rime-plugins", dirs_exist_ok=True)
    for name in ("rime_deployer", "rime_dict_manager"):
        target = contents / "Helpers" / name
        shutil.copy2(runtime / "bin" / name, target)
        subprocess.run(["install_name_tool", "-add_rpath", "@loader_path/../Frameworks", str(target)], check=True)
    identifier = "dev.zrr.inputmethod.Rill"
    input_source_id = identifier + ".Hans"
    info = {
        "CFBundleIdentifier": identifier, "CFBundleName": "Rill", "CFBundleDisplayName": "Rill",
        "CFBundleDevelopmentRegion": "en",
        "CFBundleExecutable": "RillInputMethod", "CFBundlePackageType": "APPL",
        # Increment for input method updates independently of the host application's build.
        "CFBundleVersion": "12", "CFBundleShortVersionString": "0.1.0", "LSMinimumSystemVersion": "26.0",
        "CFBundleIconFile": icon_name,
        "LSUIElement": True, "NSPrincipalClass": "NSApplication",
        "InputMethodConnectionName": "RillInputMethodConnection",
        "InputMethodServerControllerClass": "RillInputController",
        "TISInputSourceID": identifier,
        "TISIconIsTemplate": True, "tsInputMethodIconFileKey": icon_name,
        "ComponentInputModeDict": {
            "tsInputModeListKey": {input_source_id: {
                "TISInputSourceID": input_source_id, "TISIntendedLanguage": "zh-Hans",
                "tsInputModeMenuIconFileKey": icon_name,
                "tsInputModeAlternateMenuIconFileKey": icon_name,
                "tsInputModePaletteIconFileKey": icon_name,
                # Including Latn makes macOS group Rill with ABC for Caps Lock switching.
                "tsInputModeCharacterRepertoireKey": ["Hans", "Hant"],
                "tsInputModeDefaultStateKey": True, "tsInputModeIsVisibleKey": True,
                "tsInputModePrimaryInScriptKey": True, "tsInputModeScriptKey": "smUnicodeScript",
            }}, "tsVisibleInputModeOrderedArrayKey": [input_source_id],
        },
    }
    (contents / "Info.plist").write_bytes(plistlib.dumps(info))
    for language in ("en", "zh-Hans", "zh-Hant"):
        localized = contents / "Resources" / f"{language}.lproj"
        localized.mkdir(parents=True, exist_ok=True)
        (localized / "InfoPlist.strings").write_bytes(plistlib.dumps({
            "CFBundleName": "Rill", "CFBundleDisplayName": "Rill",
            identifier: "Rill", input_source_id: "Rill",
        }))
    notices = ROOT / "docs/input-method-dependencies.md"
    shutil.copy2(notices, contents / "Resources/THIRD_PARTY_NOTICES.md")
    shutil.copytree(notices.parent.parent / "Resources/InputMethodLicenses",
                    contents / "Resources/Licenses", dirs_exist_ok=True)


def signing_identity(identity: str) -> str:
    if identity != "-" and re.fullmatch(r"[0-9A-Fa-f]{40}", identity) is None:
        raise ValueError("Signing identity must be '-' or a SHA-1 certificate hash")
    return identity


def sign_bundle(output: Path, identity: str) -> None:
    signing_identity(identity)
    output = output.resolve(strict=True)
    if output.suffix != ".app" or not output.is_dir():
        raise ValueError("Signing target must be an existing app bundle")
    contents = output / "Contents"
    timestamp = ["--timestamp"] if identity != "-" else []
    # Ad-hoc signatures have no team identity for hardened library validation.
    options = "runtime" if identity != "-" else "0"
    binaries = [*sorted((contents / "Frameworks").rglob("*.dylib")),
                *sorted((contents / "Helpers").iterdir())]
    file_ids = set()
    for binary in binaries:
        target = binary.resolve(strict=True)
        if not target.is_file() or not target.is_relative_to(output):
            raise ValueError(f"Signing target escapes the app bundle: {binary}")
        metadata = target.stat()
        file_ids.add((metadata.st_dev, metadata.st_ino))

    def sign(path: Path) -> None:
        subprocess.run([CODESIGN, "--force", "--options", options,
                        *timestamp, "--sign", identity, "--", str(path)], check=True)

    # Preserve signing order when multiple paths name the same file.
    workers = 3 if len(file_ids) == len(binaries) else 1
    with ThreadPoolExecutor(max_workers=workers) as pool:
        list(pool.map(sign, binaries))
    sign(output)
    subprocess.run([CODESIGN, "--verify", "--deep", "--strict", "--", str(output)], check=True)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__, allow_abbrev=False)
    source = parser.add_mutually_exclusive_group(required=True)
    source.add_argument("--executable", type=Path)
    source.add_argument("--sign-existing", type=Path)
    parser.add_argument("--output", type=Path)
    signing = parser.add_mutually_exclusive_group()
    signing.add_argument("--unsigned", action="store_true")
    signing.add_argument("--signing-identity", type=signing_identity, default="-")
    args = parser.parse_args()
    if args.sign_existing:
        if args.output or args.unsigned:
            parser.error("--sign-existing cannot be combined with --output or --unsigned")
        try:
            sign_bundle(args.sign_existing, args.signing_identity)
        except (OSError, ValueError) as error:
            parser.error(str(error))
    else:
        if not args.executable.is_file() or not args.output or args.output.resolve().suffix != ".app":
            parser.error("assembly requires an existing --executable and an --output ending in .app")
        assemble(args.executable, args.output)
        if not args.unsigned:
            sign_bundle(args.output, args.signing_identity)
