"""Release orchestration. The scheduled runner supplies a trusted, local build host."""
from __future__ import annotations

import json
import re
import subprocess
import sys
from pathlib import Path
import tempfile
import time

import publish
from linux_feeds import digest, output, read, require, save
from publish import OWNER, DESKTOP, LINUX, REPOS, api, git, tag_commit, check_publisher
from release_assets import check_assets
from release_plan import manifests, metadata, put

TARGETS = {"scoop": ("bucket/agent-garrett.json",),
           "brew": ("Formula/agent-garrett.rb", "Casks/agent-garrett-desktop.rb")}


def text_ok(s):
    require(not re.search("codex", s, re.I), "Check public name or text")


def url(repo):
    return f"https://github.com/{OWNER}/{repo}.git"


def main(repo):
    return output("git", "ls-remote", url(repo), "refs/heads/main").split()[0]


def stable_tags():
    result = {}
    for line in output("git", "ls-remote", "--tags", url(DESKTOP), "refs/tags/v*").splitlines():
        sha, ref = line.split()
        name = ref.removeprefix("refs/tags/").removesuffix("^{}")
        if name not in result or ref.endswith("^{}"):
            result[name] = sha
    return result


def clone(folder, repo, parent):
    if not folder.exists():
        output("git", "-c", "core.autocrlf=false", "clone", "-q", "--single-branch",
               "--no-tags", "--branch", "main", "--config", "core.autocrlf=false", url(repo), folder)
    require(git(folder, "remote", "get-url", "--push", "origin") == url(repo), "Wrong destination")
    # Scope identity to the isolated release clone. The host has no global Git identity.
    account = json.loads(output("gh", "api", "user"))
    require(account["login"] == OWNER and isinstance(account["id"], int), "Wrong publishing account")
    text_ok(str(account.get("name")))
    git(folder, "config", "--local", "user.name", OWNER)
    git(folder, "config", "--local", "user.email", f'{account["id"]}+{OWNER}@users.noreply.github.com')
    require(git(folder, "rev-parse", "HEAD") == parent, "The main branch moved during preparation")
    require(not git(folder, "status", "--porcelain"), "Release worktree has unrelated files")
    text_ok(git(folder, "var", "GIT_AUTHOR_IDENT") + git(folder, "var", "GIT_COMMITTER_IDENT"))


def checkout(b):
    for key, repo in {**REPOS, "desktop": DESKTOP}.items():
        directory = b.checkout if key == "desktop" else b.d / (key + "-repo")
        clone(directory, repo, b.job["parents"][key])
    git(b.checkout, "merge-base", "--is-ancestor", b.source, "HEAD")
    git(b.checkout, "merge-base", "--is-ancestor", b.job["trusted"], b.source)
    require(tag_commit(DESKTOP, "v" + b.v) == b.source, "Tag moved")
    text_ok(git(b.checkout, "log", "-1", "--format=%an %ae %cn %ce %B", b.source))
    # Do not mix a tag with later app changes. Non-code follow-ups are retained.
    changed = git(b.checkout, "diff", "--name-only", b.source, "HEAD").splitlines()
    require(all(n.startswith("docs/") or n == "README.md" for n in changed), "Release source superseded")
    review = git(b.checkout, "diff", "--stat", b.job["trusted"], b.source)
    put(b.e / "review.txt", review + "\n")


def commit(folder, parent, files, title):
    """One allowlisted fast-forward. Never add an entire working tree."""
    for n, sha in files.items():
        require(not n.startswith("/") and ".." not in n.split("/") and not (folder / n).is_symlink()
                and digest(folder / n) == sha, "Changed distribution input " + n)
    if main_local(folder) == parent:
        git(folder, "add", "-f", "--", *files)
        changed = set(git(folder, "diff", "--cached", "--name-only").splitlines())
        require(changed and changed <= files.keys(), "Unexpected staged changes")
        text_ok(title + git(folder, "var", "GIT_AUTHOR_IDENT") + git(folder, "var", "GIT_COMMITTER_IDENT"))
        git(folder, "commit", "-m", title + " [skip ci]")
    head = main_local(folder)
    require(git(folder, "rev-parse", "HEAD^") == parent, "Wrong commit parent")
    require(not git(folder, "status", "--porcelain"), "Unexpected changes after packaging")
    require(set(git(folder, "diff", "--name-only", parent, head).splitlines()) <= files.keys(),
            "Unexpected changes in commit")
    text_ok(git(folder, "log", "-1", "--format=%an %ae %cn %ce %B"))
    return head


def main_local(folder):
    return git(folder, "rev-parse", "HEAD")


def compile_metadata(b, tools):
    files = manifests(b.r, b.m, b.a, b.job["baseline"], b.v, b.old, b.sign)
    check_assets(b.a, b.v, files, tools)
    b.sh("verify-release-signatures")
    save(b.e / "expected.json", files)
    changed = metadata(b.r, b.m, files, b.job["baseline"], b.v, b.old, read(b.e / "build.json")["DATE"])
    if b.job.get("notes"):
        notes = b.p / "release.md"
        text_ok(b.job["notes"])
        put(notes, b.job["notes"] + "\n\n" + notes.read_text(encoding="utf-8"))
        changed["packaging/dist/release.md"] = digest(notes)
    save(b.e / "metadata.json", changed)


def prepare_commits(b):
    for key, repo in REPOS.items():
        folder = b.d / (key + "-repo")
        parent = b.job["parents"][key]
        if key == "linux":
            proof = read(b.e / "linux-public.json")
            files = proof["hashes"]
            for n, sha in proof["preserved_immutable_paths"].items():
                require(digest(folder / n) == sha, "Old Linux metadata was changed")
        else:
            files = {}
            for name in TARGETS[key]:
                p = b.p / (folder / name).name
                original = b.r / "packaging/dist" / p.name
                require(git(folder, "show", parent + ":" + name) == original.read_text(encoding="utf-8").strip(),
                        "Companion recipe changed independently")
                (folder / name).write_bytes(p.read_bytes())
                files[name] = digest(p)
        head = commit(folder, parent, files, "Update Garrett Linux packages" if key == "linux"
                      else "Update Garrett for " + ("Homebrew" if key == "brew" else "Scoop"))
        save(b.e / ("companion-" + key + ".json"),
             dict(slug=repo, version=b.v, head=head, parent=parent, files=files))

    changed = read(b.e / "metadata.json")
    for n, sha in changed.items():
        require(digest(b.m / n) == sha and digest(b.checkout / n) in (sha, digest(b.r / n)),
                "A generated file would overwrite another change")
        (b.checkout / n).write_bytes((b.m / n).read_bytes())
    expected = read(b.e / "expected.json")
    fixture = dict(tag_name="v" + b.v, draft=False, prerelease=False,
                   assets=[dict(name=n, state="uploaded", **meta) for n, meta in expected.items()])
    b.run("staged-links", sys.executable, "-B", b.checkout / "packaging/dist/check-links.py",
          data=json.dumps(fixture).encode())
    parent = b.job["parents"]["desktop"]
    head = commit(b.checkout, parent, changed, "Publish Garrett " + b.v + " installers")
    save(b.e / "distribution.json", dict(head=head, parent=parent, source=b.source, files=changed))
    put(b.e / "publish.txt", b.source + "\n")


def existing(repo, tag):
    found = [r for r in api(repo, "releases?per_page=30") if r["tag_name"] == tag]
    require(len(found) <= 1, "Multiple releases for " + tag)
    return found[0] if found else None


def uploaded(release, tag, source, expected):
    # upload() resolves the tag to the approved revision before every batch.
    require(release["tag_name"] == tag and release["target_commitish"] in (source, "main")
            and release["author"]["login"] == OWNER and not release["prerelease"], "Unexpected release")
    text_ok((release["name"] or "") + (release["body"] or ""))
    present = set()
    for asset in release["assets"]:
        n = asset["name"]
        require(n in expected and n not in present and asset["state"] == "uploaded"
                and asset["uploader"]["login"] == OWNER and asset["size"] == expected[n]["size"]
                and asset["digest"] == expected[n]["digest"], "Refusing to replace changed asset " + n)
        present.add(n)
    return present


def upload(b, repo):
    check_publisher()
    tag = "v" + b.v
    desktop = repo == DESKTOP
    target = b.source if desktop else read(b.e / "companion-linux.json")["head"]
    root = b.a if desktop else b.m
    if desktop:
        files = read(b.e / "expected.json")
        notes = b.p / "release.md"
    else:
        folder = b.d / "linux-repo"
        ref = "refs/tags/" + tag
        if not git(folder, "ls-remote", "origin", ref):
            git(folder, "push", "origin", target + ":" + ref)
        archive = f"agent-garrett-flatpak-repository-{b.v}.tar"
        files = {n: dict(size=(root / n).stat().st_size, digest="sha256:" + digest(root / n))
                 for n in (archive, archive + ".asc")}
        require({n: a["digest"][7:] for n, a in files.items()} == read(b.e / "linux-signed.json"),
                "Linux archive differs from signed inputs")
        notes = b.e / "linux-notes.md"
        put(notes, f"Signed repositories and Flatpak catalog for Agent Garrett {b.v}.\n\n"
                   f"[Desktop downloads](https://github.com/{OWNER}/{DESKTOP}/releases/tag/{tag})\n")
    require(tag_commit(repo, tag) == target, "Release tag points at a different commit")
    title = "Agent Garrett " + ("" if desktop else "Linux ") + b.v
    body = notes.read_text(encoding="utf-8").strip()
    text_ok(title + body)
    slug = OWNER + "/" + repo
    release = existing(repo, tag)
    if release is None:
        output("gh", "release", "create", tag, "-R", slug, "--verify-tag", "--target", target,
               "--draft", "--title", title, "--notes-file", notes)
        for _ in range(10):
            time.sleep(2)
            release = existing(repo, tag)
            if release:
                break
        require(release, "New draft is not visible yet")
    have = uploaded(release, tag, target, files)
    received = (release["body"] or "").replace("\r\n", "\n").strip()
    require(received == body or (desktop and received == b.job.get("notes", "")), "Release notes changed")
    require(desktop or release["target_commitish"] == target, "Unpinned Linux release")
    remaining = sorted(files.keys() - have)
    for i in range(0, len(remaining), 3):
        group = remaining[i:i + 3]
        require(tag_commit(repo, tag) == target, "Tag moved during upload")
        for name in group:
            require("sha256:" + digest(root / name) == files[name]["digest"], "File changed before upload")
        output("gh", "release", "upload", tag, "-R", slug, *(root / n for n in group))
    for _ in range(12):
        live = api(repo, "releases/" + str(release["id"]) + "?verify=" + str(time.time_ns()))
        if uploaded(live, tag, target, files) == files.keys():
            break
        time.sleep(2)
    else:
        raise RuntimeError("Incomplete upload, retained for safe retry")
    if received != body:
        require((live["body"] or "").replace("\r\n", "\n").strip() == received, "Release notes changed")
        output("gh", "release", "edit", tag, "-R", slug, "--notes-file", notes)
    save(b.e / ("draft-verified.json" if desktop else "linux-verified.json"),
         dict(id=release["id"], assets=files if desktop else {n: a["digest"] for n, a in files.items()}))


def run(b, tools):
    """All operations use the installed runner. Never import a publisher from a pending tag."""
    check_publisher()
    require(not b.job.get("replay"), "A replay cannot publish")
    b.phase("checkout", lambda: checkout(b))
    b.phase("source", b.source_files)
    b.phase("linux-toolchain", b.prepare_linux)
    b.phase("compile", b.compile)
    b.phase("bundles", b.bundles)
    b.phase("native", b.linux_mac)
    b.phase("flatpak", b.flatpak)
    b.phase("test", b.test)
    require(tag_commit(DESKTOP, "v" + b.v) == b.source, "Tag moved before signing")
    b.phase("signed", b.signed)
    b.phase("indexes", b.indexes)
    b.phase("manifests", lambda: compile_metadata(b, tools))
    b.phase("commits", lambda: prepare_commits(b))
    check_assets(b.a, b.v, read(b.e / "expected.json"), tools)
    for k, repo in {**REPOS, "desktop": DESKTOP}.items():
        receipt = read(b.e / ("distribution.json" if k == "desktop" else "companion-" + k + ".json"))
        folder = b.checkout if k == "desktop" else b.d / (k + "-repo")
        require(main_local(folder) == receipt["head"] and not git(folder, "status", "--porcelain"),
                "Packaging checkout changed")
        for n, sha in receipt["files"].items():
            require(digest(folder / n) == sha, "Prepared file changed")
        publish.main_target(folder, repo, receipt["head"], receipt["parent"])
    # A failed upload is resumed by inspecting the server, never by overwriting a file.
    upload(b, LINUX)
    upload(b, DESKTOP)
    publish.ROOT = b.checkout
    publish.DIST = b.checkout / "packaging/dist"
    for mode in ("dry-run", "publish"):
        with tempfile.TemporaryDirectory(prefix="feed-", dir=b.d) as tmp:
            publish.publish(b.d, mode, Path(tmp) / "linux", tools)
    b.phase("published", b.live)
