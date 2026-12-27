"""Upload or publish the verified Rill DMG from a tagged Actions run."""

import argparse
import base64
import hashlib
import json
import os
from pathlib import Path
import re
import subprocess
import tempfile
import xml.etree.ElementTree as ET


REPO = "zrr1999/rill"
OWNER, NAME = REPO.split("/", 1)
DMG = "Rill.dmg"
SUM = "Rill.dmg.sha256"
FEED = "appcast.xml"
NS = "{http://www.andymatuschak.org/xml-namespaces/sparkle}"
RELEASE_BY_TAG_QUERY = (
    "query($owner: String!, $name: String!, $tag: String!) {"
    " repository(owner: $owner, name: $name) { release(tagName: $tag) { databaseId } }"
    "}"
)


def gh(*args: str) -> str:
    return subprocess.check_output(["gh", *args], text=True).strip()


def asset_digests(dist: Path, tag: str) -> dict[str, str]:
    with (dist / DMG).open("rb") as disk_image:
        if not (dist / DMG).stat().st_size:
            raise ValueError("Empty release DMG")
        digest = hashlib.file_digest(disk_image, "sha256").hexdigest()
    checksum = (dist / SUM).read_bytes()
    if checksum != f"{digest}  {DMG}\n".encode("ascii"):
        raise ValueError("Rill.dmg.sha256 does not match the candidate")
    feed = (dist / FEED).read_bytes()
    [item] = ET.fromstring(feed).findall("channel/item")
    enclosure = item.find("enclosure")
    if (
        item.findtext(NS + "shortVersionString") != tag[1:]
        or item.findtext(NS + "channel") != ("nightly" if "-nightly." in tag else None)
        or int(item.findtext(NS + "version", "0")) <= 0
        or enclosure is None
        or enclosure.get("url") != f"https://github.com/{REPO}/releases/download/{tag}/{DMG}"
        or enclosure.get("length") != str((dist / DMG).stat().st_size)
        or len(base64.b64decode(enclosure.get(NS + "edSignature", ""), validate=True)) != 64
    ):
        raise ValueError("Sparkle item does not match the release")
    return {
        DMG: f"sha256:{digest}",
        SUM: "sha256:" + hashlib.sha256(checksum).hexdigest(),
        FEED: "sha256:" + hashlib.sha256(feed).hexdigest(),
    }


def verify_tag(tag: str, expected: str) -> None:
    if gh("api", f"repos/{REPO}/git/ref/tags/{tag}", "--jq", ".object.sha") != expected:
        raise ValueError(f"Remote {tag} changed after the build started")


def current_release(tag: str) -> dict | None:
    # The REST tag endpoint omits drafts, and the REST list endpoint lags behind newly created drafts.
    # GraphQL matches `gh release view` for draft lookups while distinguishing missing tags from API errors.
    release_id = gh(
        "api", "graphql",
        "-f", f"query={RELEASE_BY_TAG_QUERY}",
        "-f", f"owner={OWNER}",
        "-f", f"name={NAME}",
        "-f", f"tag={tag}",
        "--jq", ".data.repository.release.databaseId // empty",
    )
    if not release_id:
        return None
    if not release_id.isdecimal():
        raise ValueError(f"Unexpected release identifier for {tag}")
    return json.loads(gh("api", f"repos/{REPO}/releases/{release_id}"))


def missing_assets(release: dict, expected: dict[str, str]) -> list[str]:
    remote = {asset["name"]: asset.get("digest") for asset in release["assets"]}
    for name, digest in expected.items():
        if name in remote and remote[name] != digest:
            raise ValueError(f"The existing {name} differs from the verified candidate")
    return [name for name in expected if name not in remote]


def stage_release(tag: str, commit: str, tag_object: str, dist: Path, publish: bool) -> dict:
    if not re.fullmatch(r"v(?:0|[1-9][0-9]*)(?:\.(?:0|[1-9][0-9]*)){2}(?:-nightly\.[0-9]{8}\.[0-9]+)?", tag):
        raise ValueError("Invalid release tag")
    nightly = "-nightly." in tag
    prerelease_flag = "--prerelease=" + str(nightly).lower()
    expected = asset_digests(dist, tag)
    verify_tag(tag, tag_object)
    release = current_release(tag)
    if release is None and not publish:
        source = f"https://github.com/{REPO}/tree/{commit}"
        notes = (
            f"Download {DMG} and {SUM} for Apple silicon with macOS 26 or later. "
            f"Run `shasum -a 256 --check {SUM}` before installing.\n\n"
            f"[Corresponding source (AGPL-3.0-only)]({source}) · "
            f"[Release QA checklist](https://github.com/{REPO}/blob/{commit}/docs/release-qa-checklist.md)\n"
        )
        with tempfile.TemporaryDirectory() as temp:
            path = Path(temp) / "notes.md"
            path.write_text(notes, encoding="utf-8")
            gh("release", "create", tag, "--repo", REPO, "--verify-tag", "--target", commit,
               "--draft", prerelease_flag, "--title", f"Rill {tag}", "--notes-file", str(path), "--generate-notes")
        release = current_release(tag)
    if release is None:
        raise ValueError(f"No release draft for {tag}")
    missing = missing_assets(release, expected)
    if missing and release["draft"] and not publish:
        gh("release", "upload", tag, "--repo", REPO, *(str(dist / name) for name in missing))
        release = current_release(tag)
        if release is None:
            raise ValueError(f"Release {tag} disappeared during upload")
        missing = missing_assets(release, expected)
    if missing:
        raise ValueError(f"Missing verified assets: {', '.join(missing)}")
    verify_tag(tag, tag_object)
    if publish and release["draft"]:
        gh("release", "edit", tag, "--repo", REPO, "--verify-tag", "--draft=false", prerelease_flag)
        release = current_release(tag)
        if release is None or release["draft"] or missing_assets(release, expected):
            raise ValueError(f"GitHub did not publish the verified {tag} assets")
    if release["prerelease"] != nightly:
        raise ValueError(f"Release channel does not match {tag}")
    print(f"Verified {tag} assets at {release['html_url']}")
    return release


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("action", choices=["draft", "publish"])
    parser.add_argument("tag")
    parser.add_argument("commit")
    parser.add_argument("tag_object")
    parser.add_argument("dist", type=Path)
    args = parser.parse_args()
    try:
        result = stage_release(args.tag, args.commit, args.tag_object, args.dist, args.action == "publish")
        if args.action == "draft" and (outputs := os.getenv("GITHUB_OUTPUT")):
            with Path(outputs).open("a", encoding="utf-8") as out:
                out.write(f"pending={str(result['draft']).lower()}\nurl={result['html_url']}\n")
        if args.action == "draft" and result["draft"] and "-nightly." not in args.tag and (summary := os.getenv("GITHUB_STEP_SUMMARY")):
            with Path(summary).open("a", encoding="utf-8") as out:
                out.write(f"[Download the signed {args.tag} DMG and checksum]({result['html_url']}).\n\n"
                          f"`{(args.dist / SUM).read_text().strip()}`\n\n"
                          "After testing this DMG, approve the **release-publish** deployment in this run.\n")
    except (OSError, ValueError) as error:
        parser.exit(1, f"{error}\n")


if __name__ == "__main__":
    main()
