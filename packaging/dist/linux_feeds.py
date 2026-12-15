"""Stage one signed Linux release, switch Cloudflare traffic and check the live feeds."""

from __future__ import annotations

import gzip
import hashlib
import json
import os
import re
import shutil
import subprocess
import tarfile
import time
from pathlib import Path
from urllib.error import HTTPError, URLError
from urllib.request import Request, urlopen
from uuid import UUID
from xml.etree import ElementTree

DIST = Path(__file__).resolve().parent
WORKER = "agent-garrett-linux"
SITE = "https://linux.garrettstimpson.ca"
CPUS = {"x86_64": "amd64", "aarch64": "arm64"}
APP_ID = "io.github.gary23w.AgentGarrett"


def require(condition, message):
    if not condition:
        raise RuntimeError(message)


def version_number(value):
    require(re.fullmatch(r"[0-9]+\.[0-9]+\.[0-9]+", value), f"Invalid stable version {value!r}")
    return tuple(map(int, value.split(".")))


def read(path):
    return json.loads(path.read_text(encoding="utf-8-sig"))


def save(path, obj):
    temp = path.with_suffix(".tmp")
    temp.write_text(json.dumps(obj, indent=2) + "\n", encoding="utf-8", newline="\n")
    temp.replace(path)


def digest(path):
    with path.open("rb") as stream:
        return hashlib.file_digest(stream, "sha256").hexdigest()


def output(*command, cwd=None, env=None):
    return subprocess.check_output(command, cwd=cwd, env=env, encoding="utf-8").strip()


def verify_indexes(site, version, signed, assets):
    """Bind the signed indexes to actual release files, even if an old index is still valid."""
    apt = site / "apt/dists/stable"
    release = (apt / "Release").read_bytes()
    require(release in (apt / "InRelease").read_bytes(), "APT Release differs from InRelease")
    rpm = site / "rpm/repodata/repomd.xml"
    primary = ElementTree.parse(rpm).find("./{*}data[@type='primary']")
    location = primary.find("{*}location").get("href")
    require(re.fullmatch(r"repodata/[a-f0-9]{64}-primary\.xml\.gz", location), "Invalid RPM index")
    primary_file = site / "rpm" / location
    require(digest(primary_file) == primary.findtext("{*}checksum"), "RPM metadata hash mismatch")
    metadata = ElementTree.fromstring(gzip.decompress(primary_file.read_bytes()))
    rpms = {p.find("{*}location").get("href"): p.findtext("{*}checksum") for p in metadata.findall("{*}package")}
    require(len(rpms) == len(CPUS), "Expected both RPM architectures")
    for cpu, deb in CPUS.items():
        packages = apt / f"main/binary-{deb}/Packages"
        compressed = packages.with_suffix(".gz")
        for p in (packages, compressed):
            entry = f" {digest(p)} {p.stat().st_size} {p.relative_to(apt).as_posix()}\n"
            require(entry.encode() in release, f"Unpinned APT index for {cpu}")
        require(gzip.decompress(compressed.read_bytes()) == packages.read_bytes(), "APT index mismatch")
        deb_fields = dict(line.split(": ", 1) for line in packages.read_text().splitlines() if ": " in line)
        arch = site / "arch" / cpu
        with tarfile.open(arch / "agent-garrett.db", "r:gz") as db:
            desc, = (m for m in db if m.name.endswith("/desc"))
            fields = db.extractfile(desc).read().decode().splitlines()

        def arch_field(key):
            return fields[fields.index(f"%{key}%") + 1]

        deb_name = f"agent-garrett_{version}_{deb}.deb"
        rpm_name = f"agent-garrett-{version}-1.{cpu}.rpm"
        arch_name = f"agent-garrett-bin-{version}-1-{cpu}.pkg.tar.zst"
        require(deb_fields["Package"] == "agent-garrett" and deb_fields["Version"] == version
                and deb_fields["Architecture"] == deb and deb_fields["Filename"] == "pool/" + deb_name,
                f"Wrong APT package for {cpu}")
        require(arch_field("FILENAME") == arch_name and arch_field("VERSION") == version + "-1"
                and arch_field("ARCH") == cpu, f"Wrong pacman package for {cpu}")
        for file, checksum in (
            (site / "apt/pool" / deb_name, deb_fields["SHA256"]),
            (site / "rpm" / rpm_name, rpms.get(rpm_name)),
            (arch / arch_name, arch_field("SHA256SUM")),
        ):
            require(digest(file) == checksum == signed[file.name]
                    and assets[file.name]["digest"] == "sha256:" + checksum,
                    f"Release, signature and repository disagree for {file.name}")


def version_id(text):
    return str(UUID(text))


def deployment(status):
    versions = status["versions"]
    require(len(versions) == 1 and versions[0]["percentage"] == 100,
            "Refusing to replace a split Cloudflare deployment")
    return {"id": status["id"], "version": version_id(versions[0]["version_id"])}


def uploaded_version(path):
    rows = (json.loads(line) for line in path.read_text(encoding="utf-8").splitlines() if line.strip())
    upload, = (row for row in rows if row["type"] == "version-upload")
    require(upload["worker_name"] == WORKER, "Wrangler uploaded the wrong Worker")
    return version_id(upload["version_id"])


def public_file(name):
    url = f"{SITE}/{name}"
    request = Request(url, headers={"User-Agent": "Agent-Garrett-Release", "Cache-Control": "no-cache"})
    with urlopen(request, timeout=30) as response:
        require(response.status == 200 and response.url == url, f"Unexpected response for {name}")
        return response.read(2 << 20)


def current_version():
    versions = []
    for arch in CPUS.values():
        body = public_file(f"apt/dists/stable/main/binary-{arch}/Packages")
        match = re.search(rb"^Version: ([0-9.]+)$", body, re.M)
        require(match, f"Missing APT version for {arch}")
        versions.append(version_number(match[1].decode()))
    return max(versions)


def feed_heads():
    yield "apt/dists/stable/InRelease"
    for arch in CPUS.values():
        yield f"apt/dists/stable/main/binary-{arch}/Packages"
    yield "rpm/repodata/repomd.xml"
    yield "rpm/repodata/repomd.xml.asc"
    yield "flatpak/summary"
    yield "flatpak/summary.sig"
    for cpu in CPUS:
        yield f"arch/{cpu}/agent-garrett.db"
        yield f"flatpak/refs/heads/app/{APP_ID}/{cpu}/stable"


class LinuxFeeds:
    def __init__(self, ship, checkout, version, tools):
        self.ship = ship
        self.checkout = checkout
        self.site = checkout / "public"
        self.version = version
        self.logs = ship / "logs"
        self.evidence = ship / "evidence"
        self.wrangler = os.environ.get("WRANGLER_CLI") or tools.get("wrangler") or shutil.which("wrangler")
        require(self.wrangler, "Install Wrangler 4 or set WRANGLER_CLI")
        self.tools = os.environ.get("GARRETT_LINUX_TOOLS", tools.get("linux_tools", ""))
        self.wsl = ["wsl.exe", "-d", tools.get("wsl", "Ubuntu"), "--exec"] if os.name == "nt" else []

    def linux_path(self, path):
        return output(*self.wsl, "wslpath", "-a", "-u", path) if self.wsl else str(path)

    def check(self, phase):
        log = self.logs / f"feed-{phase}.log"
        print(f"Linux {phase} log {log}", flush=True)
        # wsl.exe may reopen stdout and stderr with independent file offsets on Windows.
        # Keep the machine-checked results separate from diagnostics until both pipes close.
        result = subprocess.run([
            *self.wsl, "bash", self.linux_path(DIST / "check-feeds.sh"), phase, self.version,
            self.linux_path(self.ship), self.linux_path(self.checkout), self.tools,
        ], capture_output=True)
        log.write_bytes(result.stdout + b"\n" + result.stderr)
        require(result.returncode == 0, f"Linux {phase} failed. See {log}")
        lines = result.stdout.decode("utf-8", errors="replace").splitlines()
        if phase == "verify":
            audit = re.compile(r"PASS [1-9]\d* responses, [1-9]\d* bytes and all SHA-256 digests at "
                               + re.escape(SITE + "/"))
            require(any(audit.fullmatch(line) for line in lines),
                    "Missing public file audit")
            for client in ("APT", "RPM", "pacman", "Flatpak"):
                for cpu in (CPUS.values() if client == "APT" else CPUS.keys()):
                    expected = f"PASS {client} {self.version} {cpu}"
                    if client == "Flatpak":
                        expected += " catalog and signed app commit"
                    require(expected in lines, f"No result for {client} {cpu}")
        for line in lines:
            if line.startswith(("PASS ", "Prepared ")):
                print(line, flush=True)

    def stage(self, commit, assets, catalog):
        # Only materialize the signed revision. A prior public/ tree or local files must never leak.
        source = self.ship / "linux-repo"
        output("git", "clone", "--quiet", "--shared", "--no-checkout", "--", source, self.checkout)
        output("git", "restore", f"--source={commit}", "--staged", "--worktree", "--",
               ".gitattributes", "site", "stage-feeds.py", "wrangler.jsonc", "packages.sha256",
               "arch-x86_64.sha256", "arch-aarch64.sha256", cwd=self.checkout)
        config = read(self.checkout / "wrangler.jsonc")
        require(config["name"] == WORKER and config["assets"]["directory"] == "./public"
                and config["routes"] == [{"pattern": SITE.split("//")[1], "custom_domain": True}]
                and "main" not in config, "Unexpected Linux Worker configuration")
        archive = f"agent-garrett-flatpak-repository-{self.version}.tar"
        for name in (archive, archive + ".asc"):
            require("sha256:" + digest(self.ship / "stage" / name) == catalog[name], f"Bad {name}")
        sums = self.ship / "assets" / f"SHA256SUMS-packages-v{self.version}.txt"
        for path in (sums, sums.with_suffix(".txt.asc")):
            require("sha256:" + digest(path) == assets[path.name]["digest"], f"Bad {path.name}")
        self.check("prepare")
        signed = {name: sha for sha, name in (row.split() for row in sums.read_text().splitlines())}
        verify_indexes(self.site, self.version, signed, assets)

    def wrangle(self, *args, env=None):
        return output(self.wrangler, *args, "--config", "wrangler.jsonc", cwd=self.checkout, env=env)

    def active(self):
        return deployment(json.loads(self.wrangle("deployments", "status", "--json")))

    def upload(self, dry_run):
        result = self.checkout / "wrangler.ndjson"
        env = dict(os.environ, WRANGLER_OUTPUT_FILE_PATH=str(result))
        message = f"Stage signed Linux packages {self.version}"
        log = self.wrangle("versions", "upload", "--message", message,
                           *(["--dry-run"] if dry_run else []), env=env)
        (self.logs / "feed-upload.log").write_text(log, encoding="utf-8")
        if not dry_run:
            return uploaded_version(result)

    def activate(self, version, rollback=False):
        action = "Restore previous feeds after" if rollback else "Publish signed Linux packages"
        log = self.wrangle("versions", "deploy", version + "@100%", "--yes",
                           "--message", f"{action} {self.version}")
        name = "feed-rollback.log" if rollback else "feed-activation.log"
        (self.logs / name).write_text(log, encoding="utf-8")
        require(self.active()["version"] == version, f"Expected active Cloudflare version {version}")

    def heads_match(self):
        return all(public_file(name) == (self.site / name).read_bytes() for name in feed_heads())

    def wait_for_indexes(self, candidate):
        # Different requests can hit different edge versions during a rollout.
        # A stale response resets the streak, it does not end the retry window.
        matches = 0
        for delay in (30,) + (15,) * 10:
            time.sleep(delay)
            require(self.active()["version"] == candidate, "Cloudflare changed during propagation")
            try:
                ready = self.heads_match()
            except HTTPError as exc:
                if exc.code not in (404, 408, 429, 500, 502, 503, 504):
                    raise
                ready = False
            except (URLError, TimeoutError):
                ready = False
            matches = matches + 1 if ready else 0
            print(f"Matching public feed indexes on {matches} of 3 consecutive checks", flush=True)
            if matches == 3:
                return
        raise RuntimeError("The new feed indexes did not propagate consistently")

    def rollback(self, candidate, previous):
        active = self.active()["version"]
        if active == candidate:
            print(f"Live checks failed. Restoring Cloudflare version {previous}", flush=True)
            self.activate(previous, rollback=True)
        elif active != previous:
            raise RuntimeError("Cloudflare changed concurrently. Left the other deployment untouched.")

    def release(self, mode, promote, confirm_latest):
        """Upload without traffic, publish both verified releases, then activate and verify."""
        previous = self.active()
        requested = version_number(self.version)
        require(current_version() <= requested, "A newer Linux release is already live")
        if mode == "dry-run":
            self.upload(dry_run=True)
            require(self.active() == previous, "Deployment changed during rehearsal")
            return

        candidate = None
        if mode == "publish":
            if not self.heads_match():
                candidate = self.upload(dry_run=False)
                require(candidate and candidate != previous["version"], "Invalid candidate version")
                save(self.evidence / "feed-previous.json", previous)
            require(self.active() == previous, "Cloudflare changed during staging")
            promote()

        confirm_latest()
        require(self.active() == previous, "Cloudflare changed before activation")
        try:
            if candidate:
                self.activate(candidate)
                self.wait_for_indexes(candidate)
            self.check("verify")
            final = self.active()
            require(final["version"] == (candidate or previous["version"]),
                    "Cloudflare changed during verification")
        except BaseException:
            if candidate:
                self.rollback(candidate, previous["version"])
            raise

        confirm_latest()
        save(self.evidence / "feed-current.json", final)
        print(f"Verified all four Linux feeds for {self.version} on {final['version']}", flush=True)
