"""Verify the complete distribution against the existing offline trust anchor."""
import os
from pathlib import Path
import re
import subprocess
import tempfile
import time
from urllib.request import urlopen

from linux_feeds import digest, require, version_number

KEY = "526d046a6a3aeaa0b941f50b76fa3112274544527edeb7a701f6b1054ad435c3"
FINGERPRINT = "E6A21C1CF0EBAA4E35ED1F6912B6DBA030A69177"
PLATFORMS = ("windows-x86_64", "windows-arm64", "macos-x86_64", "macos-arm64",
             "linux-x86_64", "linux-arm64", "linux-x86_64-avx2", "windows-x86_64-avx2")
FULL = "SHA256SUMS.txt"


def inventory(version):
    """Derive the required names independently from the files a build happens to produce."""
    version_number(version)
    packages = {"install.sh", "install.ps1", f"install-previous-v{version}.sh",
                f"Agent-Garrett-{version}-universal-macos.zip", f"agent-garrett.{version}.nupkg"}
    for cpu, win, deb, tar in (("x86_64", "x64", "amd64", "x86_64"), ("aarch64", "arm64", "arm64", "arm64")):
        packages.update((f"Agent-Garrett-{version}-windows-{win}-setup.exe",
                         f"agent-garrett_{version}_{deb}.deb", f"agent-garrett-{version}-1.{cpu}.rpm",
                         f"agent-garrett-bin-{version}-1-{cpu}.pkg.tar.zst",
                         f"Agent-Garrett-{version}-{cpu}.AppImage", f"Agent-Garrett-{version}-{cpu}.flatpak",
                         f"agent-garrett-{version}-linux-{tar}.tar.gz"))
    other = {"agent-garrett-linux.asc"}
    for platform in PLATFORMS:
        packages.add(f"agent-garrett-v{version}-{platform}.zip")
        other.add(f"SHA256SUMS-{platform}.txt")
        for kind in ("app", "neuron"):
            other.add(f"agent-garrett-update-v{version}-{platform}-{kind}")
        if not platform.endswith("-avx2"):
            other.add(f"agent-garrett-server-v{version}-{platform}" +
                      (".exe" if platform.startswith("windows") else ""))
    return packages, other


def parse_sums(body):
    rows = {}
    for row in body.decode("ascii").splitlines():
        match = re.fullmatch(r"([a-f0-9]{64}) [ *]([A-Za-z0-9][A-Za-z0-9._-]+)", row)
        require(match and match[2] not in rows, "Invalid or duplicate checksum entry")
        rows[match[2]] = match[1]
    require(rows, "Empty checksum list")
    return rows


def validate(version, files, full, packages):
    wanted, components = inventory(version)
    required = f"SHA256SUMS-packages-v{version}.txt"
    links = {n for n in files if re.fullmatch(r"agent-garrett-browser-link-\d+\.\d+\.\d+\.zip", n)}
    require(len(links) == 1, "Expected the browser extension")
    wanted.update(links)
    require(set(packages) == wanted, "Incomplete or unexpected installer list")
    signed = wanted | components | {required, required + ".asc"}
    require(set(full) == signed, "Full checksum list must cover all installers and components")
    expected = signed | {FULL, FULL + ".asc"}
    # The only release that retained historical signatures after an early publication.
    if version == "1.1.80" and "SHA256SUMS-before-rebuild.txt" in files:
        expected.update({"SHA256SUMS-before-rebuild.txt", "SHA256SUMS-before-rebuild.txt.asc"})
    require(set(files) == expected, "Release has missing or unexpected files")
    for table in (packages, full):
        for name, value in table.items():
            require(files[name]["digest"] == "sha256:" + value, f"Signed hash differs for {name}")
    require(files["agent-garrett-linux.asc"]["digest"] == "sha256:" + KEY, "Unexpected signing key")


def verify_signatures(root, lists, tools):
    # Use only the pinned public key, in an empty GnuPG home. There is no key-server fallback.
    public = root / "agent-garrett-linux.asc"
    require(digest(public) == KEY, "Wrong release key")
    binaries = tools.get("gpg_bin")
    prefix = ["wsl.exe", "-d", tools.get("wsl", "Ubuntu"), "--exec"] if os.name == "nt" and not binaries else []
    gpg = str(Path(binaries) / "gpg.exe") if binaries else "gpg"
    gpgv = str(Path(binaries) / "gpgv.exe") if binaries else "gpgv"

    def native(path):
        if binaries and os.name == "nt":
            # Git for Windows ships the MSYS build of GnuPG.
            return subprocess.check_output([Path(binaries) / "cygpath.exe", "-au", path], text=True).strip()
        return (subprocess.check_output(prefix + ["wslpath", "-a", "-u", path], text=True).strip()
                if prefix else Path(path).as_posix())

    with tempfile.TemporaryDirectory(prefix="garrett-verify-") as tmp:
        home = native(Path(tmp))
        ring = home + "/release.gpg"
        subprocess.run(prefix + [gpg, "--homedir", home, "--no-options", "--batch", "--dearmor",
                                 "-o", ring], input=public.read_bytes(), check=True)
        for name in lists:
            proof = subprocess.check_output(prefix + [gpgv, "--homedir", home, "--keyring", "release.gpg",
                                            "--status-fd=1", native(root / (name + ".asc")), native(root / name)],
                                            text=True, timeout=60)
            require(any(line.startswith("[GNUPG:] VALIDSIG " + FINGERPRINT + " ")
                        for line in proof.splitlines()), "Missing expected signature for " + name)


def check_platforms(root, version, full):
    for platform in PLATFORMS:
        rows = parse_sums((root / f"SHA256SUMS-{platform}.txt").read_bytes())
        required = {f"agent-garrett-v{version}-{platform}.zip",
                    f"agent-garrett-update-v{version}-{platform}-app",
                    f"agent-garrett-update-v{version}-{platform}-neuron"}
        require(required <= rows.keys() and all(full.get(n) == h for n, h in rows.items()),
                f"Platform checksums disagree for {platform}")


def check_assets(root, version, files, tools):
    package_list = f"SHA256SUMS-packages-v{version}.txt"
    for name, record in files.items():
        require(re.fullmatch("[A-Za-z0-9][A-Za-z0-9._-]+", name), "Invalid asset name")
        f = root / name
        require(f.is_file() and not f.is_symlink() and f.stat().st_size == record["size"] > 0 and
                "sha256:" + digest(f) == record["digest"], "Missing or changed release file " + name)
    verify_signatures(root, (FULL, package_list), tools)
    full = parse_sums((root / FULL).read_bytes())
    packages = parse_sums((root / package_list).read_bytes())
    validate(version, files, full, packages)
    check_platforms(root, version, full)
    shell = (root / "install.sh").read_text(encoding="utf-8")
    for cpu in ("x86_64", "arm64"):
        expected = packages[f"agent-garrett-{version}-linux-{cpu}.tar.gz"]
        require(shell.count(f"v{version}-linux-{cpu}) NATIVE_SHA={expected} ;;") == 1,
                f"Shell installer does not pin {cpu} archive")
    print(f"PASS {version} signatures, {len(full)} release hashes and {len(packages)} installer hashes", flush=True)


def public_downloads(version, files, tools):
    """Check public bytes as well as GitHub metadata before switching the feed."""
    with tempfile.TemporaryDirectory(prefix="garrett-public-") as tmp:
        for name, expected in files.items():
            require(re.fullmatch("[A-Za-z0-9][A-Za-z0-9._-]+", name), "Invalid asset name")
            url = f"https://github.com/gary23w/agent-garrett/releases/download/v{version}/{name}"
            path = Path(tmp) / name
            for delay in (0, 4, 12):
                time.sleep(delay)
                try:
                    size = 0
                    with urlopen(url, timeout=90) as response, path.open("wb") as out:
                        require(response.url.startswith("https://"), "Insecure asset redirect")
                        while chunk := response.read(1024 * 1024):
                            size += len(chunk)
                            require(size <= expected["size"], "Unexpected asset length " + name)
                            out.write(chunk)
                    if size == expected["size"] and "sha256:" + digest(path) == expected["digest"]:
                        break
                except (OSError, EOFError):
                    if delay == 12:
                        raise
            else:
                raise RuntimeError("Public download differs from reviewed build " + name)
        check_assets(Path(tmp), version, files, tools)
        print(f"PASS {len(files)} public downloads for {version}", flush=True)
