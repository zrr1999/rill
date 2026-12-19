"""Plan a daily build and publish one signed release item per Sparkle channel."""
import datetime
import os
from pathlib import Path
import re
import subprocess
import sys
import xml.etree.ElementTree as ET

SPARKLE = "http://www.andymatuschak.org/xml-namespaces/sparkle"
ET.register_namespace("sparkle", SPARKLE)
NS = "{" + SPARKLE + "}"
BRANCH = "refs/heads/updates"


def git(*args, data=None):
    return subprocess.check_output(["git", *args], input=data, text=True).strip()


def nightly():
    # The source job has a full checkout of main, including tags and remote branches.
    if git("branch", "-r", "--list", "origin/updates"):
        last = ET.fromstring(git("show", "origin/updates:appcast.xml"))
        tags = set(git("tag", "--points-at", "HEAD").splitlines())
        if any("v" + item.findtext(NS + "shortVersionString") in tags for item in last.findall("channel/item")):
            print("::notice::This commit is already in the update feed.", file=sys.stderr)
            return
    versions = [tuple(map(int, tag[1:].split("."))) for tag in git("tag", "--merged", "HEAD").splitlines()
                if re.fullmatch(r"v\d+\.\d+\.\d+", tag)]
    major, minor, patch = max(versions, default=(0, 0, 0))
    day = datetime.datetime.now(datetime.timezone.utc).strftime("%Y%m%d")
    version = f"{major}.{minor}.{patch + 1}-nightly.{day}.{os.environ['GITHUB_RUN_ID']}"
    commit = git("rev-parse", "HEAD")
    print(f"version={version}\ncommit={commit}\ntag_object={commit}")


def tag_nightly(tag, commit):
    if not re.fullmatch(r"v\d+\.\d+\.\d+-nightly\.\d{8}\.\d+", tag) or git("rev-parse", "HEAD") != commit:
        raise ValueError("Expected the scheduled main commit and a Nightly tag")
    # A retry may reuse the identical lightweight tag but can never move it.
    git("push", "origin", f"{commit}:refs/tags/{tag}")


def merge(current, previous):
    channel = current.find("channel")
    [new] = channel.findall("item")
    name = new.findtext(NS + "channel")
    build = int(new.findtext(NS + "version"))
    if name not in (None, "nightly"):
        raise ValueError("Unsupported Sparkle channel")
    if previous is not None:
        for old in previous.findall("channel/item"):
            if old.findtext(NS + "channel") != name:
                channel.append(old)
            elif int(old.findtext(NS + "version")) >= build:
                if ET.tostring(old).strip() != ET.tostring(new).strip():
                    raise ValueError("Refusing to replace a newer or conflicting build")
                return None
    return ET.tostring(current, encoding="unicode", xml_declaration=True) + "\n"


def publish(path):
    # Publish only after the immutable release assets are available. The feed branch
    # has its own history, with a fast-forward push to protect concurrent writers.
    current = ET.parse(path).getroot()
    parent = []
    previous = None
    if git("ls-remote", "--refs", "origin", BRANCH):
        git("fetch", "--no-tags", "origin", BRANCH)
        parent = ["-p", git("rev-parse", "FETCH_HEAD")]
        previous = ET.fromstring(git("show", "FETCH_HEAD:appcast.xml"))
    content = merge(current, previous)
    if content is None:
        return
    blob = git("hash-object", "-w", "--stdin", data=content)
    tree = git("mktree", data=f"100644 blob {blob}\tappcast.xml\n")
    commit = git("-c", "user.name=github-actions[bot]", "-c", "user.email=41898282+github-actions[bot]@users.noreply.github.com",
                 "commit-tree", tree, *parent, "-m", "Update Sparkle appcast")
    git("push", "origin", f"{commit}:{BRANCH}")


if __name__ == "__main__":
    args = sys.argv[1:]
    if args == ["nightly"]:
        nightly()
    elif len(args) == 3 and args[0] == "tag" and all(args[1:]):
        tag_nightly(*args[1:])
    elif len(args) == 2 and args[0] == "publish" and Path(args[1]).is_file():
        publish(Path(args[1]))
    else:
        sys.exit("Usage: sparkle_feed.py nightly | tag TAG COMMIT | publish APPCAST")
