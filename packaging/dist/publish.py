#!/usr/bin/env python3
"""Promote prepared Agent Garrett releases and verify their signed Linux feeds."""

import argparse
import json
import os
import re
import subprocess
import sys
import tempfile
import time
from pathlib import Path

from linux_feeds import LinuxFeeds, output, read, require, save, version_number
from release_assets import check_assets, public_downloads

# A locally installed copy also serves release branches cut before this command existed.
DIST = Path(__file__).resolve().parent
ROOT = DIST.parents[1] if (DIST / "inputs.json").is_file() else Path.cwd()
DIST = ROOT / "packaging/dist"
OWNER = "gary23w"
DESKTOP = "agent-garrett"
LINUX = "agent-garrett-linux"
REPOS = {"linux": LINUX, "scoop": "scoop-agent-garrett", "brew": "homebrew-tap"}


def api(repo, path):
    return json.loads(output("gh", "api", f"repos/{OWNER}/{repo}/{path}"))


def tag_commit(repo, tag):
    """Resolve a lightweight tag or at most eight annotated tag objects."""
    ref = api(repo, "git/ref/tags/" + tag)
    require(isinstance(ref, dict), f"Invalid tag reference for {repo}")
    obj, seen = ref.get("object"), set()
    for depth in range(9):
        require(isinstance(obj, dict), f"Invalid tag object for {repo}")
        kind, sha = obj.get("type"), obj.get("sha")
        require(kind in ("commit", "tag") and isinstance(sha, str)
                and re.fullmatch("[0-9a-f]{40}", sha), f"Invalid tag object for {repo}")
        if kind == "commit":
            return sha
        require(depth < 8 and sha not in seen, f"Tag chain is cyclic or too deep for {repo}")
        seen.add(sha)
        record = api(repo, "git/tags/" + sha)
        require(isinstance(record, dict) and record.get("sha") == sha,
                f"Unexpected tag object identity for {repo}")
        obj = record.get("object")
    raise RuntimeError(f"Tag chain is too deep for {repo}")


def git(directory, *args):
    return output("git", "-C", directory, *args)


def check_publisher():
    account = json.loads(output("gh", "api", "user"))
    require(account["login"] == OWNER and not re.search("codex", str(account.get("name")), re.I),
            "Check the public GitHub identity")


def main_target(directory, repo, head, parent=None):
    """Refuse to publish extra commits or a branch that moved in the meantime."""
    url = f"https://github.com/{OWNER}/{repo}.git"
    require(git(directory, "remote", "get-url", "--push", "origin") == url, f"Wrong remote for {repo}")
    require(re.fullmatch("[0-9a-f]{40}", head), f"Invalid commit for {repo}")
    remote = git(directory, "ls-remote", "origin", "refs/heads/main").split()[0]
    # A retry can happen after later documentation changes have landed on main.
    if remote == head or subprocess.run(
            ["git", "-C", directory, "merge-base", "--is-ancestor", head, remote],
            stderr=subprocess.DEVNULL).returncode == 0:
        return None
    require(git(directory, "rev-parse", "HEAD") == head, f"Release checkout changed for {repo}")
    if parent is not None:
        require(remote == parent, f"Unexpected main for {repo}")
    git(directory, "merge-base", "--is-ancestor", remote, head)
    log = git(directory, "log", "--format=%an %ae %cn %ce %B", f"{remote}..{head}")
    require(not re.search("codex", log, re.I), f"Check commit messages and identities for {repo}")
    return remote


def advance(directory, repo, head, previous):
    remote = main_target(directory, repo, head, previous)
    if remote is not None:
        require(remote == previous, f"Unexpected main for {repo}")
        git(directory, "push", "origin", f"{head}:refs/heads/main")
        require(git(directory, "ls-remote", "origin", "refs/heads/main").split()[0] == head,
                f"Could not verify main for {repo}")
    print(f"Verified {repo} main includes {head}", flush=True)


class Release:
    def __init__(self, repo, tag, head, evidence, sizes=None):
        self.repo, self.tag, self.head = repo, tag, head
        self.number = evidence["id"]
        self.digests = evidence["assets"]
        self.sizes = sizes

    def inspect(self, release, *, allow_draft=False):
        # GitHub's form can retain "main" as descriptive metadata even when
        # the owner selected an existing tag. Resolve the actual tag again.
        target = release["target_commitish"]
        if self.repo == DESKTOP and target == "main":
            target = tag_commit(self.repo, self.tag)
        require(release["id"] == self.number and release["tag_name"] == self.tag
                and target == self.head and release["author"]["login"] == OWNER
                and not release["prerelease"] and (allow_draft or not release["draft"]),
                f"Unexpected release for {self.repo} {self.tag}")
        require(not re.search("codex", (release["name"] or "") + (release["body"] or ""), re.I),
                f"Check visible publishing text for {self.repo}")
        actual = release["assets"]
        require(len(actual) == len(self.digests) > 0, f"Unexpected asset count for {self.repo}")
        require({a["name"]: a["digest"] for a in actual
                 if a["state"] == "uploaded" and a["uploader"]["login"] == OWNER} == self.digests,
                f"Unexpected release files for {self.repo}")
        if self.sizes:
            require(all(a["size"] == self.sizes[a["name"]] for a in actual),
                    f"Unexpected asset sizes for {self.repo}")

    def preflight(self):
        require(tag_commit(self.repo, self.tag) == self.head, f"Wrong tag for {self.repo}")
        release = api(self.repo, f"releases/{self.number}")
        self.inspect(release, allow_draft=True)
        if release["draft"]:
            latest = api(self.repo, "releases/latest")
            require(version_number(latest["tag_name"].removeprefix("v")) < version_number(self.tag[1:]),
                    f"Refusing to replace a newer release of {self.repo}")
        else:
            self.confirm_latest()
        if self.repo == DESKTOP:
            if release["draft"]:
                notes = (DIST / "release.md").read_text(encoding="utf-8").strip()
                require(release["body"].replace("\r\n", "\n").strip() == notes, "Draft release notes changed")
            # Validate the links before promotion, with all uploaded draft digests intact.
            subprocess.run([sys.executable, DIST / "check-links.py"],
                           input=json.dumps({**release, "draft": False}).encode(), check=True)
        return release

    def confirm_latest(self):
        release = api(self.repo, "releases/latest")
        self.inspect(release)
        return release

    def promote(self):
        release = self.preflight()
        if release["draft"]:
            print(f"Publishing {self.repo} {self.tag}", flush=True)
            output("gh", "release", "edit", self.tag, "-R", f"{OWNER}/{self.repo}", "--draft=false", "--latest")
            for _ in range(10):
                if api(self.repo, "releases/latest")["id"] == self.number:
                    break
                time.sleep(3)
        return self.confirm_latest()


def publish(ship, mode, checkout, tools):
    evidence = ship / "evidence"
    version = read(DIST / "linux.json")["version"]
    version_number(version)
    require(read(DIST / "inputs.json")["version"] == version, "Release manifests disagree")
    tag = "v" + version
    head = (evidence / "publish.txt").read_text().strip()
    files = read(evidence / "expected.json")
    draft = read(evidence / "draft-verified.json")
    require(draft["assets"] == files, "Desktop release inputs changed")
    check_assets(ship / "assets", version, files, tools)
    linux = read(evidence / "companion-linux.json")
    require(linux["slug"] == LINUX, "Unexpected Linux repository")
    desktop = Release(DESKTOP, tag, head,
                      {"id": draft["id"], "assets": {n: a["digest"] for n, a in files.items()}},
                      {n: a["size"] for n, a in files.items()})
    catalog = Release(LINUX, tag, linux["head"], read(evidence / "linux-verified.json"))
    check_publisher()
    for release in (desktop, catalog):
        release.preflight()

    targets = []
    if mode != "verify-live":
        for key, repo in REPOS.items():
            meta = read(evidence / f"companion-{key}.json")
            require(meta["slug"] == repo, f"Wrong companion for {key}")
            directory = ship / f"{key}-repo"
            parent = main_target(directory, repo, meta["head"], meta["parent"])
            targets.append((directory, repo, meta["head"], parent))
        # A source tag may already be on main. Never move the tag to add the
        # final installer hashes. Advance the page only after all feeds pass.
        site = evidence / "distribution.json"
        site_head, parent = head, None
        if site.is_file():
            receipt = read(site)
            site_head, parent = receipt["head"], receipt["parent"]
            require(receipt["source"] == head and git(ROOT, "rev-parse", site_head + "^") == parent,
                    "Wrong release metadata revision")
            git(ROOT, "merge-base", "--is-ancestor", head, parent)
        targets.append((ROOT, DESKTOP, site_head, main_target(ROOT, DESKTOP, site_head, parent)))

    def promote():
        check_publisher()
        save(evidence / "published.json", desktop.promote())
        save(evidence / "published-linux.json", catalog.promote())
        public_downloads(version, files, tools)

    def confirm_latest():
        desktop.confirm_latest()
        catalog.confirm_latest()

    feeds = LinuxFeeds(ship, checkout, version, tools)
    feeds.stage(linux["head"], files, catalog.digests)
    if mode == "verify-live":
        public_downloads(version, files, tools)
    feeds.release(mode, promote, confirm_latest)
    if mode == "publish":
        for target in targets:
            advance(*target)
    print(f"PASS {mode} {tag}", flush=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--ship", type=Path, default=os.environ.get("SHIP"),
                        help="Prepared local release directory (defaults to SHIP)")
    modes = parser.add_mutually_exclusive_group(required=True)
    for name, description in (
        ("dry-run", "Check inputs and rehearse the Worker upload without publishing"),
        ("verify-live", "Verify the published release and feeds without changing traffic"),
        ("publish", "Promote the verified drafts, publish and test Linux, then advance main branches"),
    ):
        modes.add_argument("--" + name, action="store_const", dest="mode", const=name, help=description)
    args = parser.parse_args()
    if not args.ship:
        parser.error("Set SHIP or pass --ship")
    ship = args.ship.resolve(strict=True)
    (ship / "logs").mkdir(exist_ok=True)
    tools = {}
    if os.name == "nt":
        config = Path(os.environ["LOCALAPPDATA"]) / "AgentGarrett-Releases" / "release-tools.json"
        if config.is_file():
            tools = read(config)
    with tempfile.TemporaryDirectory(prefix="feed-stage-", dir=ship) as tmp:
        publish(ship, args.mode, Path(tmp) / "linux", tools)


if __name__ == "__main__":
    main()
