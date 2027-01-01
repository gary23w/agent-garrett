"""Decisions and versioned files shared by the local release runner and rehearsal."""
import json
from pathlib import Path
import re

from linux_feeds import digest, require, version_number
from release_assets import FULL, KEY, check_platforms, inventory, parse_sums, validate

TAG = re.compile(r"v(?:0|[1-9]\d{0,7})(?:\.(?:0|[1-9]\d{0,7})){2}")
RECIPES = (
    "agent-garrett.json", "agent-garrett.rb", "agent-garrett-desktop.rb", "inputs.json",
    "templates/agent-garrett-deb.pacscript", "templates/arch/.SRCINFO", "templates/arch/PKGBUILD",
    "templates/nix/flake.nix", "templates/snap/snap/snapcraft.yaml", "test-repositories.sh",
    "test-snap.sh", "test-website.ps1", "test-website.sh", "README.md",
    "templates/winget/GarrettStimpson.AgentGarrett.installer.yaml",
    "templates/winget/GarrettStimpson.AgentGarrett.locale.en-US.yaml",
    "templates/winget/GarrettStimpson.AgentGarrett.yaml",
)
BUILT = ("linux.json", "linux.py", "io.github.gary23w.AgentGarrett.metainfo.xml",
         "templates/chocolatey/agent-garrett.nuspec", "templates/chocolatey/tools/chocolateyinstall.ps1")


def next_tag(tags, previous, pending=None):
    """Numeric stable versions only. A retry must never jump to a different source."""
    if pending:
        require(tags.get("v" + pending["version"]) == pending["source"], "Pending release tag moved or disappeared")
        return pending["version"], pending["source"]
    candidates = [(t[1:], sha) for t, sha in tags.items()
                  if TAG.fullmatch(t) and version_number(t[1:]) > version_number(previous)]
    if not candidates:
        return None
    version, sha = min(candidates, key=lambda x: version_number(x[0]))
    require(re.fullmatch("[0-9a-f]{40}", sha), "Invalid source commit")
    return version, sha


def owner_signal(tag, events, release, owner):
    """Accept an intentional stable publication, never a pull request or a preview."""
    if not TAG.fullmatch(tag):
        return False
    if release:
        return (release["tag_name"] == tag and release["author"]["login"] == owner
                and not release["prerelease"])
    return any(item.get("type") == "CreateEvent" and item["actor"]["login"] == owner
               and item["payload"].get("ref_type") == "tag" and item["payload"].get("ref") == tag
               for item in events)


def owner_revision(source, owner, collaborators, activity):
    """Bind an existing stable tag to owner activity when the tag event aged out."""
    writers = {u["login"] for u in collaborators if u["permissions"]["push"]}
    return len(collaborators) < 100 and writers == {owner} and any(
        row["ref"] == "refs/heads/main" and row["activity_type"] in ("push", "pr_merge")
        and row.get("after") == source and (row.get("actor") or {}).get("login") == owner
        for row in activity)


def put(path, body):
    path.parent.mkdir(exist_ok=True, parents=True)
    path.write_text(body, encoding="utf-8", newline="\n")


def sum_text(assets, names):
    return "".join(f"{digest(assets / n)}  {n}\n" for n in names)


def stage_scripts(source, previous, assets, version, old):
    """Retain all older pins. Add both distribution archives before computing script hashes."""
    shell = (source / "scripts/install.sh").read_text(encoding="utf-8")
    for cpu in ("x86_64", "arm64"):
        match = re.findall(rf"^ +v{re.escape(old)}-linux-{cpu}\) NATIVE_SHA=([0-9a-f]{{64}}) ;;$", shell, re.M)
        require(match == [previous[f"agent-garrett-{old}-linux-{cpu}.tar.gz"]["digest"][7:]],
                f"Incorrect prior Linux pin for {cpu}")
    anchor = next(line for line in shell.splitlines() if line.strip().startswith(f"v{old}-linux-arm64)"))
    additions = []
    for cpu in ("x86_64", "arm64"):
        sha = digest(assets / f"agent-garrett-{version}-linux-{cpu}.tar.gz")
        additions.append(f"      v{version}-linux-{cpu}) NATIVE_SHA={sha} ;;")
    require(f"v{version}-linux-" not in shell, "New shell pins exist before packaging")
    put(assets / "install.sh", shell.replace(anchor, "\n".join([anchor, *additions])))
    (assets / "install.ps1").write_bytes((source / "scripts/install.ps1").read_bytes())
    prior = assets.parent / "previous/install.sh"
    require("sha256:" + digest(prior) == previous["install.sh"]["digest"], "Wrong previous installer")
    (assets / f"install-previous-v{version}.sh").write_bytes(prior.read_bytes())


def manifests(source, stage, assets, previous, version, old, sign):
    """Build the installer list first. Its signature is covered by the full release list."""
    stage_scripts(source, previous, assets, version, old)
    packages, components = inventory(version)
    extension = json.loads((source / "extension/manifest.json").read_text(encoding="utf-8"))["version"]
    require(re.fullmatch(r"\d+\.\d+\.\d+", extension), "Invalid browser extension version")
    packages.add(f"agent-garrett-browser-link-{extension}.zip")
    short = assets / f"SHA256SUMS-packages-v{version}.txt"
    # A previous invocation may have stopped after signing the first list.
    lists = {short.name, short.name + ".asc", FULL, FULL + ".asc"}
    require({p.name for p in assets.iterdir()} - lists == packages | components,
            "Unexpected build outputs before signing")
    for name in packages | components:
        p = assets / name
        require(p.is_file() and not p.is_symlink() and p.stat().st_size > 0, "Invalid build output " + name)
    require(digest(assets / "agent-garrett-linux.asc") == KEY, "Wrong release key")
    check_platforms(assets, version, {n: digest(assets / n) for n in packages | components})
    scripts = [f"install-previous-v{version}.sh", "install.ps1", "install.sh"]
    dist = stage / "packaging/dist"
    main = sum_text(assets, sorted(packages - set(scripts)))
    installer = sum_text(assets, scripts)
    put(dist / "checksums.txt", main)
    put(dist / "script-checksums.txt", installer)
    put(short, main + installer)
    sign(short)
    full = assets / FULL
    put(full, sum_text(assets, sorted(packages | components | {short.name, short.name + ".asc"})))
    sign(full)
    files = {p.name: {"size": p.stat().st_size, "digest": "sha256:" + digest(p)}
             for p in sorted(assets.iterdir())}
    validate(version, files, parse_sums(full.read_bytes()), parse_sums(short.read_bytes()))
    return files


def metadata(source, stage, files, previous, version, old, date):
    """Generate updated manifests and the page from the same exact file set."""
    dist, out = source / "packaging/dist", stage / "packaging/dist"
    mapping = {}
    for file in ("checksums.txt", "script-checksums.txt"):
        for oldname, sha in parse_sums((dist / file).read_bytes()).items():
            require(previous[oldname]["digest"] == "sha256:" + sha, "Unverified predecessor " + oldname)
            name = oldname.replace(old, version)
            if name.startswith("agent-garrett-browser-link-"):
                name = next(x for x in files if x.startswith("agent-garrett-browser-link-"))
            mapping[sha] = files[name]["digest"][7:]
    for name in (FULL, f"SHA256SUMS-packages-v{old}.txt"):
        for suffix in ("", ".asc"):
            mapping[previous[name + suffix]["digest"][7:]] = files[name.replace(old, version) + suffix]["digest"][7:]

    def replace(match):
        value = match[0]
        mapped = mapping.get(value.lower(), value)
        return mapped.upper() if value.isupper() else mapped

    def update(text):
        s = text.replace(old, version).replace(old.replace(".", "[.]"), version.replace(".", "[.]"))
        extension = next(n for n in files if n.startswith("agent-garrett-browser-link-"))
        s = re.sub(r"agent-garrett-browser-link-\d+\.\d+\.\d+\.zip", extension, s)
        return re.sub("[0-9a-fA-F]{64}", replace, s)

    for rel in (*RECIPES, "check-links.py"):
        s = update((dist / rel).read_text(encoding="utf-8"))
        if rel.endswith("installer.yaml"):
            s = re.sub(r"(?m)^ReleaseDate: \d{4}-\d\d-\d\d", "ReleaseDate: " + date, s)
        put(out / rel, s)
    cfg = json.loads((out / "inputs.json").read_text())
    require(cfg["version"] == version, "Stale package version")
    for platform, sha in cfg["sha256"].items():
        require(files[f"agent-garrett-v{version}-{platform}.zip"]["digest"] == "sha256:" + sha,
                "Stale build input pin")
    header = dist / "notes" / (version + ".md")
    intro = header.read_text(encoding="utf-8").strip() if header.is_file() else "## Agent Garrett " + version
    require("codex" not in intro.lower(), "Review release byline")
    prior = (dist / "release.md").read_text(encoding="utf-8")
    body = update(prior[prior.index("## Download Agent Garrett"):])
    body = re.sub(r"previous \d+\.\d+\.\d+ macOS", "previous " + old + " macOS", body)
    put(out / "release.md", intro + "\n\n" + body)
    html = update((source / "docs/index.html").read_text(encoding="utf-8"))
    require("portable-notice" not in html and old not in html, "Stale download page")
    put(stage / "docs/index.html", html)
    (stage / "scripts/install.sh").write_bytes((stage.parent / "assets/install.sh").read_bytes())
    names = [f"packaging/dist/{n}" for n in (*RECIPES, *BUILT, "checksums.txt", "script-checksums.txt",
                                               "check-links.py", "release.md")]
    names.extend(["docs/index.html", "scripts/install.sh"])
    return {f: digest(stage / f) for f in names}
