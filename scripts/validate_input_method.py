#!/usr/bin/env -S uv run --script
# /// script
# requires-python = ">=3.11"
# dependencies = []
# ///
"""Validate a signed input method bundle or compare frozen migration profiles."""

import argparse
from collections import Counter
import hashlib
import json
from pathlib import Path
import plistlib
import shutil
import subprocess
import tempfile

from file_io import read_json, sha256, write_json


def check_bundle(bundle: Path) -> None:
    bundle = bundle.resolve()
    contents = bundle / "Contents"
    info = plistlib.loads((contents / "Info.plist").read_bytes())
    identifier = info["CFBundleIdentifier"]
    assert identifier == "dev.zrr.inputmethod.Rill"
    assert ".inputmethod." in identifier
    mode = info["ComponentInputModeDict"]["tsInputModeListKey"][identifier + ".Hans"]
    assert mode["TISInputSourceID"] == identifier + ".Hans"
    assert mode["tsInputModeIsVisibleKey"] is True
    repertoire = mode["tsInputModeCharacterRepertoireKey"]
    assert "Hans" in repertoire and "Latn" not in repertoire, "Caps Lock needs a non-Latin input source"

    # Keep macOS template tint and refresh its icon cache when the asset changes.
    source = Path(__file__).resolve().parents[1] / "Resources/AppIcon/RillInputMethodTemplate.tiff"
    icon_bytes = source.read_bytes()
    digest = hashlib.sha256(icon_bytes).hexdigest()[:16]
    name = f"RillInputMethod-{digest}Template.tiff"
    assert info["TISIconIsTemplate"] is True, "The input source icon must be marked as a template"
    for key in ("CFBundleIconFile", "tsInputMethodIconFileKey"):
        assert info[key] == name, f"{key} does not reference the packaged template icon"
    for key in ("tsInputModeMenuIconFileKey", "tsInputModeAlternateMenuIconFileKey", "tsInputModePaletteIconFileKey"):
        assert mode[key] == name, f"{key} does not reference the packaged template icon"
    icon = contents / "Resources" / name
    assert icon.is_file() and not icon.is_symlink(), "The packaged template icon must be a regular file"
    assert icon.read_bytes() == icon_bytes, "The packaged template icon differs from this checkout"

    for language in ("en", "zh-Hans", "zh-Hant"):
        names = plistlib.loads((contents / "Resources" / f"{language}.lproj/InfoPlist.strings").read_bytes())
        assert names[identifier + ".Hans"] == "Rill"
    subprocess.run(["codesign", "--verify", "--deep", "--strict", str(bundle)], check=True)
    with tempfile.TemporaryDirectory(prefix="rill-ime-test-") as temporary:
        root = Path(temporary)
        profile = root / "profile"
        shutil.copytree(contents / "Resources/SharedData", profile)
        (profile / "default.yaml").write_text(
            "config_version: '1'\nschema_list:\n  - schema: wanxiang\nmenu:\n  page_size: 6\n"
        )
        (profile / "wanxiang.schema.yaml").write_text(
            """schema:
  schema_id: wanxiang
  name: Rill integration fixture
  version: '1'
engine:
  processors: [ascii_composer, speller, selector, navigator, express_editor]
  segmentors: [ascii_segmentor, abc_segmentor, fallback_segmentor]
  translators: [table_translator]
  filters: [simplifier]
switches:
  - {name: simplification, reset: 1}
simplifier:
  option_name: simplification
  opencc_config: s2t.json
speller:
  alphabet: abcdefghijklmnopqrstuvwxyz
translator:
  dictionary: wanxiang
  enable_sentence: false
  enable_user_dict: true
menu:
  page_size: 6
"""
        )
        (profile / "wanxiang.dict.yaml").write_text(
            "---\nname: wanxiang\nversion: '1'\nsort: by_weight\n"
            "use_preset_vocabulary: false\n...\n你好\tnihao\t100\n泥好\tnihao\t10\n"
            "世界\tshijie\t100\n汉字\thanzi\t100\n漢語\thanyu\t100\n"
        )
        reverse = root / "traditional-source"
        shutil.copytree(profile, reverse)
        (reverse / "wanxiang.custom.yaml").write_text(
            'patch:\n  "simplifier/opencc_config": t2s.json\n'
        )
        for directory in (profile, reverse):
            subprocess.run(
                [str(contents / "Helpers/rime_deployer"), "--build",
                 str(directory), str(directory), str(directory / "build")],
                check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=60,
            )
        inputs = root / "inputs.json"
        output = root / "output.json"
        executable = contents / "MacOS/RillInputMethod"

        def probe(directory: Path, readings: list[str], timeout: int = 30) -> list[dict]:
            inputs.write_text(json.dumps(readings))
            subprocess.run([executable, "--probe-profile", str(directory), str(inputs), str(output)],
                           check=True, timeout=timeout, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            return read_json(output)

        installation = profile / "installation.yaml"
        previous = "installation_id: rill-upgrade-test\nrime_version: '1.16.0'\n"
        installation.write_text(previous)
        # A newer engine must rebuild from the profile sources before accepting input.
        shutil.rmtree(profile / "build")
        dictionary = profile / "wanxiang.dict.yaml"
        saved = root / dictionary.name
        dictionary.rename(saved)
        try:
            probe(profile, ["hanzi"])
        except subprocess.CalledProcessError:
            pass
        else:
            raise AssertionError("Opened a profile whose dictionary could not be rebuilt")
        assert installation.read_text() == previous, "Failed deployment marked the engine current"
        saved.rename(dictionary)
        readings = ["nihao", "shijie", "hanzi"]
        first = probe(profile, readings)
        assert (profile / "build/wanxiang.prism.bin").is_file()
        updated = installation.read_text()
        assert "rill-upgrade-test" in updated and "1.16.0" not in updated
        assert first[0]["candidates"][:2] == ["你好", "泥好"], first
        assert first[0]["committed"] == "你好"
        assert first[1]["committed"] == "世界"
        assert first[2]["committed"] == "漢字", first
        simplified = probe(reverse, ["hanyu"])
        assert simplified[0]["committed"] == "汉语", simplified
        assert (profile / "wanxiang.userdb").is_dir()
        copied = root / "copied"
        shutil.copytree(profile, copied)
        # A current profile can reopen the compiled cache without a deployment.
        (copied / dictionary.name).unlink()
        assert probe(copied, readings) == first
        check_dictionary_exchange(executable, profile, reverse)
        check_spelling_candidates(root / "spelling", probe)
        # Fresh daily-use profile, entirely from the app; Squirrel and ~/Library/Rime are never read.
        default = root / "default"
        shutil.copytree(contents / "Resources/SharedData", default)
        shutil.copytree(contents / "Resources/DefaultProfile", default, dirs_exist_ok=True)
        assert not list(default.glob("*.userdb")), "Packaged default must not include personal databases"
        model = read_json(Path(__file__).with_name("input_method_data_manifest.json"))["octagram"]
        grammar = default / model["filename"]
        assert list(default.rglob("*.gram")) == [grammar] and sha256(grammar) == model["sha256"]
        assert not list(default.rglob("*.lua")), "The default profile must work without Lua scripts"
        subprocess.run(
            [str(contents / "Helpers/rime_deployer"), "--build", str(default), str(default), str(default / "build")],
            check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=180,
        )
        compiled = (default / "build/default.yaml").read_text().splitlines()
        assert "  good_old_caps_lock: true" in compiled, "Keep locked letters uppercase"
        fresh = probe(default, ["nihao", "shurufa", "zhongwen"], timeout=60)
        assert [item["committed"] for item in fresh] == ["你好", "输入法", "中文"], fresh
        assert all(len(item["candidates"]) == 6 for item in fresh), fresh
        assert (default / "pinyin_simp.userdb").is_dir(), "Preserve the learning dictionary identity"
        # Without contextual ranking the base dictionary picks 链接 instead of 连接.
        phrases = probe(default, ["fuwuqilianjieshibai", "srf", "pignguo", "github", "ipdizhi", "blend\r"])
        assert [item["committed"] for item in phrases] == [
            "服务器连接失败", "输入法", "苹果", "GitHub", "IP地址", "blend",
        ], phrases
        punctuation = probe(default, ["\\", "pingguo\\"])
        assert [item.get("committed") for item in punctuation] == ["、", "苹果、"], punctuation
        assert all(not item["preedit"] and not item["candidates"] for item in punctuation), punctuation
    print("Packaged input method: Pinyin, Octagram, spelling candidates, Rime plugins, commits, userdb and OpenCC in both directions passed.")


def check_spelling_candidates(profile: Path, probe) -> None:
    """Exercise the real Lua plugin and script translator without a personal profile."""
    data = profile / "lua/data"
    data.mkdir(parents=True)
    (profile / "default.yaml").write_text("config_version: '1'\nschema_list:\n  - schema: wanxiang\n")
    schema = profile / "wanxiang.schema.yaml"
    schema.write_text("""schema:
  schema_id: wanxiang
  name: Spelling fixture
  version: '1'
  dependencies: [wanxiang_en]
switches:
  - {name: corrector, reset: 1}
engine:
  processors: [key_binder, "lua_processor@*typo_corrector", speller, selector, navigator, express_editor]
  segmentors: [ascii_segmentor, abc_segmentor, fallback_segmentor]
  translators: [script_translator, table_translator@wanxiang_en]
  filters: [uniquifier]
key_binder:
  bindings:
    - {when: composing, accept: slash, toggle: corrector}
speller:
  alphabet: abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ
translator:
  dictionary: wanxiang
  enable_user_dict: false
  initial_quality: 3
wanxiang_en:
  dictionary: wanxiang_en
  enable_user_dict: false
""")
    for name, entries in (
        ("wanxiang", "苹果\tping guo\n冷了\tleng le\n风景\tfeng jing\n你好\tni hao\n变冷淡\tb len d\n"),
        ("wanxiang_en", "blend\tblend\nblender\tblender\n.gitignore\tgitignore\t100\ngitignore\tgitignore\t10\n"),
    ):
        (profile / f"{name}.dict.yaml").write_text(
            f"---\nname: {name}\nversion: '1'\nsort: by_weight\nuse_preset_vocabulary: false\n...\n{entries}"
        )
    (profile / "wanxiang_en.schema.yaml").write_text(
        "schema: {schema_id: wanxiang_en, name: English, version: '1'}\ntranslator: {dictionary: wanxiang_en}\n"
    )
    table = data / "typo_pinyin.txt"
    table.write_text("lengd\tlend\nlengl\tlenl\nping\tpign\nfeng\tfegn\njing\tjign\nting\ttign\n")
    # Model a suffix rewrite that corrupts both the English lookup and Return.
    processor = profile / "lua/typo_corrector.lua"
    processor.write_text("""return {
    init = function(env)
        env.watch = env.engine.context.update_notifier:connect(function(ctx)
            if ctx:get_option("corrector") and ctx.input:match("lend$") then ctx.input = ctx.input:sub(1, -2) .. "gd" end
        end)
    end,
    func = function() return 2 end
}
""")
    originals = {path: path.read_bytes() for path in (schema, processor, table)}
    raw = ["blend", "Blend", "blender", "blendMode", "calendar", "gitignore", "pignguo", "lenle"]
    editing = {"blend\b\r": "blen", "blend\bder\r": "blender", "blend\x1bnihao1": "你好"}
    expected = {**{word + "\r": word for word in raw}, **editing}
    candidates = {"blend": "blend", "gitignore": "gitignore", "pignguo": "苹果", "lenle": "冷了", "fegnjign": "风景"}
    expected.update({word + "1": value for word, value in candidates.items()})
    results = probe(profile, [*candidates, *expected])
    assert len(results) == len(candidates) + len(expected)
    for row in results:
        code = row["input"]
        if code in candidates:
            assert row["preedit"] == code and row["candidates"][:1] == [candidates[code]], row
        else:
            assert row.get("committed") == expected[code], row
    assert all(path.read_bytes() == contents for path, contents in originals.items())
    compiled = profile / "build/wanxiang.schema.yaml"
    saved = compiled.read_bytes()
    assert b"lua_processor@*typo_corrector" in saved and b"rill_correction" not in saved
    disabled, partial = probe(profile, ["pign/guo", "pignguoz"])
    assert disabled["preedit"] == "pignguo" and "苹果" not in disabled["candidates"], disabled
    assert "苹果" not in partial["candidates"], partial
    table.unlink()
    missing = probe(profile, ["blend\r", "pignguo"])
    assert missing[0]["committed"] == "blend" and "苹果" not in missing[1]["candidates"], missing
    assert compiled.read_bytes() == saved


def check_dictionary_exchange(executable: Path, first: Path, second: Path) -> None:
    """Exercise the production maintenance command with two disposable profiles."""
    def refresh(profile: Path) -> None:
        request = profile / "sync/.rill-refresh-request"
        request.touch()
        subprocess.run([executable, "--refresh-dictionaries", profile], check=True,
                       stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=60)
        assert not request.exists(), "Rime did not finish the requested refresh"

    exports = []
    for index, profile in enumerate((first, second), 1):
        owner = f"rill-00000000-0000-4000-8000-{index:012d}"
        sync = profile / "sync"
        sync.mkdir(exist_ok=True)
        (profile / "installation.yaml").write_text(f"installation_id: '{owner}'\nsync_dir: '{sync}'\n")
        seed = profile / "fixture-terms.txt"
        phrase, code = ("同步甲词", "tong bu jia ci") if index == 1 else ("同步乙词", "tong bu yi ci")
        seed.write_text(f"{phrase}\t{code}\t12\n")
        manager = executable.parents[1] / "Helpers/rime_dict_manager"
        subprocess.run([manager, "--import", "wanxiang", seed], cwd=profile, check=True,
                       stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=60)
        refresh(profile)
        exports.append(sync / owner / "wanxiang.userdb.txt")
    snapshot, peer = exports
    def rows(path: Path) -> set[str]:
        return {line.split("\t")[1] for line in path.read_text().splitlines() if line and not line.startswith("#")}
    assert "同步甲词" in rows(snapshot) and "同步甲词" not in rows(peer)
    assert "同步乙词" in rows(peer)
    inbox = second / "sync" / snapshot.parent.name
    inbox.mkdir(exist_ok=True)
    shutil.copy2(snapshot, inbox / snapshot.name)
    refresh(second)
    assert {"同步甲词", "同步乙词"} <= rows(peer), "Rime failed to merge the other Mac's learned words"


def database_hashes(profile: Path) -> dict[str, str]:
    return {str(path.relative_to(profile)): sha256(path)
            for path in sorted(profile.glob("*.userdb/*")) if path.is_file()}


def prepare_copy(source: Path, target: Path, shared: Path) -> None:
    shutil.copytree(source, target, ignore=shutil.ignore_patterns("engine.lock", "sync"))
    for path in shared.rglob("*"):
        relative = path.relative_to(shared)
        destination = target / relative
        if path.is_file() and not destination.exists() and relative.parts[0] != "build":
            destination.parent.mkdir(parents=True, exist_ok=True)
            shutil.copy2(path, destination)
    sync = str(target / "sync").replace("'", "''")
    (target / "installation.yaml").write_text(
        f"installation_id: 'rill-validation'\nsync_dir: '{sync}'\n"
    )


def backup(profile: Path, helper: Path) -> list[tuple[str, str, str]]:
    subprocess.run([str(helper), "-b", "wanxiang"], cwd=profile, check=True,
                   stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=60)
    text = (profile / "sync/rill-validation/wanxiang.userdb.txt").read_text()
    rows = [tuple(line.split("\t")) for line in text.splitlines() if line and not line.startswith("#")]
    assert rows and all(len(row) == 3 for row in rows), "Unexpected database backup format"
    assert all({v.split("=")[0] for v in row[2].split()} == {"c", "d", "t"} for row in rows)
    return rows


def check_migration(args: argparse.Namespace) -> None:
    original, migrated, bundle = args.original.resolve(), args.migrated.resolve(), args.bundle.resolve()
    before = database_hashes(original)
    assert before and before == database_hashes(migrated), "Complete database files differ"
    contents = bundle / "Contents"
    shared = args.shared or contents / "Resources/SharedData"
    inputs = ["nihao", "shurufa", "jianqieban", "yuyinshibie", "gongzuoliu", "zhongwen", "ceshi", "rill"]
    with tempfile.TemporaryDirectory(prefix="rill-migration-") as temporary:
        root = Path(temporary)
        copies = [root / "original", root / "migrated"]
        for source, target in zip((original, migrated), copies, strict=True):
            prepare_copy(source, target, shared)
        old_rows, new_rows = [backup(copy, contents / "Helpers/rime_dict_manager") for copy in copies]
        assert Counter(old_rows) == Counter(new_rows), "Reading, phrase, count or dynamic weight differs"
        input_file = root / "inputs.json"
        input_file.write_text(json.dumps(inputs))
        outputs = []
        for index, copy in enumerate(copies):
            output = root / f"output-{index}.json"
            subprocess.run([str(contents / "MacOS/RillInputMethod"), "--probe-profile", str(copy),
                            str(input_file), str(output)], check=True, stdout=subprocess.DEVNULL,
                           stderr=subprocess.DEVNULL, timeout=60)
            outputs.append(read_json(output))
        matches = sum(old == new for old, new in zip(*outputs, strict=True))
        assert matches == len(inputs), f"Candidate/commit replay matched only {matches}/{len(inputs)} inputs"
    assert database_hashes(original) == before == database_hashes(migrated), "Frozen snapshots changed"
    report = {
        "complete_database_files_identical": len(before),
        "reading_phrase_rows": len(old_rows),
        "unique_phrases": len({row[1] for row in old_rows}),
        "reading_phrase_count_weight_tick_equal": True,
        "fixed_inputs": inputs,
        "identical_candidate_and_commit_replays": matches,
        "engine": "packaged Rime for both copies",
        "engine_sha256": sha256(contents / "Frameworks/librime.1.dylib"),
        "source_profiles_unchanged": True,
    }
    write_json(args.report, report, sort_keys=False)
    print(json.dumps(report, ensure_ascii=False))


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest="command", required=True)
    bundle = commands.add_parser("bundle", help="Validate a signed input method bundle")
    bundle.add_argument("bundle", type=Path)
    migration = commands.add_parser("migration", help="Compare frozen profiles on disposable copies")
    migration.add_argument("--original", type=Path, required=True, help="Already frozen Squirrel snapshot")
    migration.add_argument("--migrated", type=Path, required=True, help="Imported Rill snapshot")
    migration.add_argument("--bundle", type=Path, required=True)
    migration.add_argument("--shared", type=Path, help="Defaults to the packaged Rill SharedData")
    migration.add_argument("--report", type=Path, required=True)
    args = parser.parse_args()
    if not __debug__:
        parser.error("Input method validation requires Python assertions. Run without -O or PYTHONOPTIMIZE.")
    if args.command == "bundle":
        check_bundle(args.bundle)
    else:
        check_migration(args)
