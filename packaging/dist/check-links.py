"""Check advertised filenames against live, hashed release assets and verify all internal anchors."""
import argparse
from html.parser import HTMLParser
import hashlib
import json
from pathlib import Path
import re
import subprocess
import sys
from urllib.parse import urlsplit

here = Path(__file__).resolve().parent
root = here.parents[1]
parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument("--live", action="store_true", help="Also check the latest desktop and Linux releases")
args = parser.parse_args()
release = json.load(sys.stdin)
version = json.loads((here / "inputs.json").read_text())["version"]
if release["tag_name"] != f"v{version}" or release["draft"] or release["prerelease"]:
    raise ValueError("Expected the published version")
assets = {a["name"]: a["digest"] for a in release["assets"] if a["state"] == "uploaded"}
pinned = {}
for line in ((here / "checksums.txt").read_text() + (here / "script-checksums.txt").read_text()).splitlines():
    sha, name = line.split()
    if name in pinned or assets.get(name) != "sha256:" + sha:
        raise ValueError(f"Missing or mismatched checksum for {name}")
    pinned[name] = sha

verification = {
    "agent-garrett-linux.asc": "526d046a6a3aeaa0b941f50b76fa3112274544527edeb7a701f6b1054ad435c3",
    "SHA256SUMS-packages-v1.1.79.txt": "e7a14db6c4937f127a0ec401263289c986d3a3389eba5345f548ed822ef1096c",
    "SHA256SUMS-packages-v1.1.79.txt.asc": "88decdc24d9e5cb768c2b13d176bd782296ca917963c977147dae1e1a1ed8fba",
}
for name, digest in verification.items():
    if assets.get(name) != "sha256:" + digest:
        raise ValueError(f"Unexpected verification file {name}")
if hashlib.sha256((root / "docs/agent-garrett-linux.asc").read_bytes()).hexdigest() != verification["agent-garrett-linux.asc"]:
    raise ValueError("Linux release key mismatch")
for script in ("install.sh", "install.ps1"):
    if hashlib.sha256((root / "scripts" / script).read_bytes()).hexdigest() != pinned[script]:
        raise ValueError(f"Website installer differs from reviewed file: {script}")


class Page(HTMLParser):
    def __init__(self):
        super().__init__()
        self.ids = set()
        self.links = []

    def handle_starttag(self, tag, attrs):
        a = dict(attrs)
        if "id" in a:
            if a["id"] in self.ids:
                raise ValueError(f"Duplicate id {a['id']}")
            self.ids.add(a["id"])
        for field in ("href", "src"):
            if field in a:
                self.links.append(a[field])


page = Page()
html = (root / "docs/index.html").read_text(encoding="utf-8")
page.feed(html)
# A desktop release can precede the installers. The package pins below must
# continue to refer to the signed distribution until those files exist.
desktop = re.search(r'\.version\s*=\s*"(\d+\.\d+\.\d+)"', (root / "build.zig.zon").read_text())
if not desktop:
    raise ValueError("Expected a stable desktop version in build.zig.zon")
latest = desktop.group(1)
if args.live:
    for repo, expected in (("agent-garrett", latest), ("agent-garrett-linux", version)):
        public = json.loads(subprocess.check_output(["gh", "api", f"repos/gary23w/{repo}/releases/latest"]))
        if public["tag_name"] != f"v{expected}" or public["draft"] or public["prerelease"]:
            raise ValueError(f"Expected {repo} v{expected}, got {public['tag_name']}")
tag_url = f"https://github.com/gary23w/agent-garrett/releases/tag/v{latest}"
if f'<a id="release-version" href="{tag_url}">{latest}</a>' not in html:
    raise ValueError(f"Download page should identify desktop release {latest}")
if f'id="installer-version">{version}</span>' not in html or f'id="mesh-version">{version}</strong>' not in html:
    raise ValueError(f"Installer and MeshTor labels should match the signed packages at {version}")
notice = re.search(r'id="portable-notice">([^<]*)</span>', html)
if (latest == version and "portable-notice" in page.ids) or (latest != version and (not notice or latest not in notice[1])):
    raise ValueError("Review the portable release notice when the package versions change")
if re.findall(r"GARRETT_VERSION='?v([\d.]+)", html) != [version, version]:
    raise ValueError("Both script commands must select the advertised installer version")
setup = Page()
setup_html = (root / "docs/meshtor.html").read_text(encoding="utf-8")
setup.feed(setup_html)
pages = {"index.html": page, "meshtor.html": setup}
# MeshTor Web accepts only these two links from the download page.
if not {"?upgrade=meshtor#meshtor", "meshtor.html"}.issubset(page.links):
    raise ValueError("MeshTor upgrade link changed")
setup_digest = hashlib.sha256((root / "docs/meshtor-setup.zip").read_bytes()).hexdigest()
if f'echo "{setup_digest}  $file" | sha256sum --check -' not in setup_html:
    raise ValueError("MeshTor setup checksum mismatch")
for cpu in ["x64", "ARM64"]:
    # The two sets must match even when the archive uses a distro-specific CPU alias.
    table = html.split('<table aria-label="Linux downloads by CPU">', 1)[1].split("</table>", 1)[0]
    downloads = set(re.findall(rf'aria-label="[^"]+ {cpu}" href="[^"]+/([^/"]+)"', table))
    commands = html.split(f'data-cpu="{cpu}">', 1)[1].split("</details>", 1)[0]
    files = set(re.findall(r"\./([Aa]gent-[Gg]arrett[-_][\w.-]+)", commands))
    if len(downloads) != 6 or downloads != files:
        raise ValueError(f"{cpu} download and command mismatch {downloads ^ files}")
notes = (here / "release.md").read_text(encoding="utf-8")
links = [(source, link) for source, parsed in pages.items() for link in parsed.links]
links.extend(("index.html", link) for link in re.findall(r"\]\((https://[^)]+)\)", notes))
base = f"https://github.com/gary23w/agent-garrett/releases/download/v{version}/"
for source, link in links:
    target = urlsplit(link)
    if not target.scheme:
        path = "index.html" if target.path == "./" else target.path or source
        if not (root / "docs" / path).is_file():
            raise ValueError(f"Missing local file {link}")
        if target.fragment and (path not in pages or target.fragment not in pages[path].ids):
            raise ValueError(f"Missing anchor {link}")
    elif target.scheme != "https":
        raise ValueError(f"Insecure link {link}")
    elif "/releases/download/" in link:
        file = link.removeprefix(base)
        if file not in assets or (file not in pinned and file not in verification):
            raise ValueError(f"Download not verified {link}")
print(f"PASS desktop {latest}, packages {version}, {len(pinned)} release checksums, "
      f"{len(verification)} verification files and {len(links)} links")
