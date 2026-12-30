#!/usr/bin/env python3
"""Exercise a native release in a disposable install, never the user's running app/data.

Python is a maintainer/CI dependency only. The shipped updater is compiled Zig.
--release downloads a published, digest-verified bundle; --bundle tests a local archive.
--app and --server test a local build with the native engine in the repo's bin/.
--cloudflare checks HTTPS and runs a real quick tunnel exposing ONLY a random test marker.
"""
import argparse
import hashlib
import http.server
import json
import os
from pathlib import Path, PurePosixPath
import platform
import re
import shutil
import signal
import socket
import stat
import struct
import subprocess
import sys
import tarfile
import threading
import time
import urllib.error
import urllib.request
import uuid
import zipfile

REPO = "https://api.github.com/repos/gary23w/agent-garrett/releases/"
WINDOWS = os.name == "nt"


def fetch(url):
    headers = {"User-Agent": "agent-garrett-release-smoke", "Accept": "application/dns-json" if "cloudflare-dns.com/" in url else "application/json"}
    # Anonymous api.github.com calls share 60 an hour per IP, and the hosted macOS runners share IPs: v1.1.5's
    # arm64 bundle failed twice on "403 rate limit exceeded" fetching cloudflared's latest release. Authenticated
    # calls get the workflow token's own limit. Only ever sent to api.github.com.
    token = os.environ.get("GITHUB_TOKEN", "")
    if token and url.startswith("https://api.github.com/"):
        headers["Authorization"] = "Bearer " + token
    req = urllib.request.Request(url, headers=headers)
    with urllib.request.urlopen(req, timeout=30) as response:
        return response.read(2 << 20)


def download(asset, destination):
    digest = asset.get("digest") or ""
    if not re.fullmatch(r"sha256:[a-fA-F0-9]{64}", digest):
        raise RuntimeError("GitHub asset has no valid SHA-256 digest")
    h = hashlib.sha256()
    size = 0
    req = urllib.request.Request(asset["browser_download_url"], headers={"User-Agent": "agent-garrett-release-smoke"})
    with urllib.request.urlopen(req, timeout=60) as response, destination.open("wb") as out:
        while block := response.read(1 << 20):
            size += len(block)
            if size > 512 << 20:
                raise RuntimeError("Release download exceeds limit")
            h.update(block)
            out.write(block)
    if size != asset["size"] or h.hexdigest() != digest[7:].lower():
        raise RuntimeError("Release size/checksum mismatch")


def host():
    system = {"Windows": "windows", "Darwin": "macos", "Linux": "linux"}[platform.system()]
    arch = {"amd64": "x86_64", "x86_64": "x86_64", "arm64": "arm64", "aarch64": "arm64"}[platform.machine().lower()]
    return system, arch


def binary_target(path):
    """Read the executable header. An emulated x64 binary can start on ARM64."""
    with path.open("rb") as stream:
        header = stream.read(64)
        if len(header) == 64 and header[:2] == b"MZ":
            stream.seek(struct.unpack_from("<I", header, 60)[0])
            pe = stream.read(6)
            if len(pe) == 6 and pe[:4] == b"PE\0\0":
                return {0x8664: "windows-x86_64", 0xAA64: "windows-arm64"}.get(struct.unpack_from("<H", pe, 4)[0])
        if len(header) == 64 and header[:6] == b"\x7fELF\x02\x01":
            return {62: "linux-x86_64", 183: "linux-arm64"}.get(struct.unpack_from("<H", header, 18)[0])
        if len(header) == 64 and header[:4] == b"\xcf\xfa\xed\xfe":
            return {0x01000007: "macos-x86_64", 0x0100000C: "macos-arm64"}.get(struct.unpack_from("<I", header, 4)[0])
    return None


def check_target(path, target):
    expected = target.removesuffix("-avx2")
    actual = binary_target(path)
    if actual != expected:
        raise RuntimeError(f"{path.name} is {actual or 'unrecognized'}, expected {expected}")


def extract(archive, target, *, bundle=False):
    def checked(name):
        path = PurePosixPath(name)
        if path.is_absolute() or ".." in path.parts or "\\" in name or ":" in name:
            raise RuntimeError(f"Unsafe archive member: {name}")
        if bundle and any(p in {"data", ".desktop_key", ".server.key"} or ".sqlite" in p for p in map(str.lower, path.parts)):
            raise RuntimeError(f"Runtime state shipped in release: {name}")
        return target.joinpath(*path.parts)

    if zipfile.is_zipfile(archive):
        with zipfile.ZipFile(archive) as z:
            for entry in z.infolist():
                dest = checked(entry.filename)
                if stat.S_ISLNK(entry.external_attr >> 16):
                    raise RuntimeError("Release must not contain symlinks")
                if entry.is_dir():
                    dest.mkdir(parents=True, exist_ok=True)
                else:
                    dest.parent.mkdir(parents=True, exist_ok=True)
                    with z.open(entry) as src, dest.open("wb") as out:
                        shutil.copyfileobj(src, out)
    else:
        with tarfile.open(archive) as tar:
            for entry in tar:
                dest = checked(entry.name)
                if entry.isdir():
                    dest.mkdir(parents=True, exist_ok=True)
                elif entry.isfile():
                    dest.parent.mkdir(parents=True, exist_ok=True)
                    with tar.extractfile(entry) as src, dest.open("wb") as out:
                        shutil.copyfileobj(src, out)
                else:
                    raise RuntimeError("Release must contain only regular files/directories")


def spawn(argv, **kwargs):
    return subprocess.Popen(argv, stdin=subprocess.DEVNULL,
                            creationflags=subprocess.CREATE_NO_WINDOW if WINDOWS else 0,
                            start_new_session=not WINDOWS, **kwargs)


def stop(process):
    if process.poll() is None:
        if WINDOWS:
            subprocess.run(["taskkill", "/PID", str(process.pid), "/T", "/F"],
                           stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=15)
        else:
            os.killpg(process.pid, signal.SIGTERM)
        try:
            process.wait(timeout=15)
        except subprocess.TimeoutExpired:
            if not WINDOWS:
                os.killpg(process.pid, signal.SIGKILL)
            else:
                process.kill()
            process.wait(timeout=10)


def smoke_bundle(archive, work, version, legacy, target=None):
    install = work / "install with spaces"
    install.mkdir()
    extract(archive, install, bundle=True)
    apps = list(install.glob("*/garrett.exe" if WINDOWS else "*/garrett"))
    if len(apps) != 1:
        raise RuntimeError("Bundle must contain exactly one app")
    app = apps[0]
    engine = app.parent / "bin" / ("neuron.exe" if WINDOWS else "neuron")
    if not engine.is_file():
        raise RuntimeError("Memory engine missing from bundle")
    if not (app.parent / "LICENSE").is_file():
        raise RuntimeError("App license missing from bundle")
    if not legacy and (app.parent / "veil-install.txt").read_text().strip() != "veil-bundle-v1":
        raise RuntimeError("Update install marker missing")
    smoke_install(app, engine, work, version, legacy, target)
    if not legacy:
        smoke_updater(app, engine, work, version)


def smoke_app(source, work, version, target, desktop, server_only, neovim=False):
    install = work / "Garrett test – café"
    (install / "bin").mkdir(parents=True)
    suffix = ".exe" if WINDOWS else ""
    app = install / ("garrett" + suffix)
    engine = install / "bin" / ("neuron" + suffix)
    shutil.copy2(source, app)
    shutil.copy2(Path(__file__).resolve().parents[1] / "bin" / engine.name, engine)
    smoke_install(app, engine, work, version, False, target, desktop, server_only, neovim)
    if not server_only:
        smoke_updater(app, engine, work, version)
        smoke_updater(app, engine, work, version, relaunch=False)


def check_console(client, origin, env):
    with client.open(origin + "/", timeout=10) as response:
        page = response.read(2 << 20)
    for asset in ("/app.js", "/styles.css"):
        with client.open(origin + asset, timeout=10) as response:
            if asset.encode() not in page or not response.read(1):
                raise RuntimeError(f"Missing console asset {asset}")
    credentials = {"email": env["NL_ADMIN_EMAIL"], "password": env["NL_ADMIN_PASSWORD"]}
    login = urllib.request.Request(origin + "/api/v1/auth/login", json.dumps(credentials).encode(),
                                   {"Content-Type": "application/json", "Origin": origin})
    with client.open(login, timeout=15) as response:
        if json.load(response).get("ok") is not True:
            raise RuntimeError("Local test account could not sign in")
    with client.open(origin + "/api/v1/auth/me", timeout=15) as response:
        user = json.load(response)
    if user.get("authed") is not True or user.get("email") != credentials["email"]:
        raise RuntimeError("Local session did not persist")
    print("PASS console assets and local sign-in", flush=True)


def check_metadata(app, flag, expected):
    result = subprocess.run([str(app), flag], capture_output=True, text=True, timeout=20)
    if result.returncode or result.stdout.strip() != expected or "error(DebugAllocator)" in result.stderr:
        raise RuntimeError(f"{flag} expected {expected}, got {result.stdout.strip()!r} "
                           f"(exit {result.returncode}) {result.stderr[:500]}")


def check_neovim(client, origin, env, work):
    """Use a disposable server and editor. No user configuration, credentials or files."""
    def edit(action, **kwargs):
        body = {"tool": "plug_neovim_editor", "args": json.dumps(dict(action=action, **kwargs))}
        req = urllib.request.Request(origin + "/api/v1/chat/tool", json.dumps(body).encode(),
                                     {"Content-Type": "application/json", "Origin": origin})
        with client.open(req, timeout=15) as response:
            return json.loads(json.load(response)["result"])

    ready = work / "editor.ready"
    with (work / "editor.log").open("wb") as log:
        editor = spawn(["nvim", "--headless", "-i", "NONE", "-u", "NONE", "--listen", env["GARRETT_NVIM"],
                        "example.py", "-c", "call writefile(['ready'], 'editor.ready')"],
                       cwd=work, env=env, stdout=log, stderr=log)
        try:
            deadline = time.monotonic() + 10
            while not ready.exists():
                if editor.poll() is not None or time.monotonic() >= deadline:
                    raise RuntimeError("Neovim did not start. See editor.log")
                time.sleep(0.1)
            buf = edit("list")["buffers"][0]["buffer"]
            read = edit("read", buffer=buf)
            text = "print('h\u00e9llo')\n# literal | q!"
            args = dict(buffer=buf, revision=read["revision"], first=1, count=1, text=text)
            if not edit("replace", **args)["modified"] or edit("read", buffer=buf)["text"] != text:
                raise RuntimeError("Visible Neovim edit did not round-trip")
            if "error" not in edit("replace", **args) or (work / "example.py").exists():
                raise RuntimeError("Stale edit accepted or file saved without review")
            print("PASS Neovim connection, literal edits, stale revision refused and file left unsaved", flush=True)
        finally:
            stop(editor)


def smoke_install(app, engine, work, version, legacy, target, desktop=False, server_only=False, neovim=False):
    if target:
        for path in (app, engine):
            check_target(path, target)
    app.chmod(0o700)
    engine.chmod(0o700)
    if not legacy:
        check_metadata(app, "--build-version", version)
        if target:
            check_metadata(app, "--package-support", "server-only" if server_only else "veil-msix-v1")
    # Reserve an ephemeral port, then hand it to the app. A bind race causes failure, never reuse of 8787.
    with socket.socket() as probe:
        probe.bind(("127.0.0.1", 0))
        port = probe.getsockname()[1]
    origin = f"http://127.0.0.1:{port}"
    client = urllib.request.build_opener(urllib.request.ProxyHandler({}), urllib.request.HTTPCookieProcessor())
    env = {k: v for k, v in os.environ.items() if not k.startswith(("NL_", "GARRETT_", "NEURON_", "MESHTOR_GARRETT_", "NVIM"))}
    env.update(NL_PORT=str(port), NL_BIND="127.0.0.1", NL_TUNNEL="0", NL_NO_OLLAMA_TUNE="1",
               NL_ADMIN_EMAIL="native-test@example.invalid", NL_ADMIN_PASSWORD=uuid.uuid4().hex,
               HOME=str(work), USERPROFILE=str(work), LOCALAPPDATA=str(work), APPDATA=str(work),
               NEURON_LOOPS_DATA=str(work / "test profile"), NL_MODELS_DIR=str(work / "models"))
    if neovim:
        if WINDOWS:
            env["GARRETT_NVIM"] = r"\\.\pipe\garrett-" + uuid.uuid4().hex
        else:
            with socket.socket() as probe:
                probe.bind(("127.0.0.1", 0))
                env["GARRETT_NVIM"] = f"127.0.0.1:{probe.getsockname()[1]}"
    if desktop:
        # Keep GLFW on the temporary X display even on a Wayland host.
        env.pop("WAYLAND_DISPLAY", None)
        env.update(XDG_SESSION_TYPE="x11", XDG_CONFIG_HOME=str(work / "config"), XDG_DATA_HOME=str(work / "data"))
    with (work / "server.log").open("wb") as log:
        process = spawn([str(app), "--desk" if desktop else "--server-only"], cwd=work, env=env, stdout=log, stderr=log)
        try:
            deadline = time.monotonic() + 75
            while time.monotonic() < deadline:
                if process.poll() is not None:
                    raise RuntimeError(f"Packaged app exited: {process.returncode}")
                try:
                    with client.open(origin + "/api/v1/health", timeout=3) as response:
                        reply = json.load(response)
                    if reply.get("ok") is True and reply.get("version") == version:
                        break
                except (OSError, ValueError):
                    pass
                time.sleep(0.5)
            else:
                raise RuntimeError("Packaged app did not serve matching health/version within 75s")
            print(f"PASS isolated server {version}", flush=True)
            if target:
                check_console(client, origin, env)
            if neovim:
                check_neovim(client, origin, env, work)
            if desktop:
                # A graphics failure falls back to a healthy headless server.
                while time.monotonic() < deadline and process.poll() is None:
                    window = subprocess.run(["xwininfo", "-name", "Agent Garrett"], capture_output=True, timeout=5)
                    if window.returncode == 0 and b"IsViewable" in window.stdout:
                        print("PASS visible desktop window", flush=True)
                        break
                    time.sleep(0.5)
                else:
                    raise RuntimeError("Desktop did not open a visible window")
        finally:
            stop(process)


def smoke_updater(app, engine, work, version, relaunch=True):
    """Run the shipped helper for real, including waiting for the old process and replacing both files."""
    stage = app.parent / (".veil-update-smoke" if relaunch else ".veil-update-quit")
    stage.mkdir()
    helper = stage / ("helper.exe" if WINDOWS else "helper")
    staged_app = stage / ("app.exe" if WINDOWS else "app")
    shutil.copy2(app, helper)
    shutil.copy2(app, staged_app)
    shutil.copy2(engine, stage / "neuron")
    helper.chmod(0o700)
    def asset(path):
        return dict(name=path.name, browser_download_url="", size=path.stat().st_size,
                    digest="sha256:" + hashlib.sha256(path.read_bytes()).hexdigest())
    check_metadata(staged_app, "--build-version", version)
    plan = dict(app=asset(staged_app), engine=asset(stage / "neuron"),
                args=["--build-version"], cwd=str(app.parent))
    if not relaunch:
        # A spurious relaunch would fail with the intentionally missing cwd.
        plan.update(relaunch=False, cwd=str(stage / "no-such-directory"))
    (stage / "plan.json").write_text(json.dumps(plan))
    # Distinguish old and new bytes; overlays are only added to the disposable originals.
    with app.open("ab") as out:
        out.write(b"old-app-probe")
    with engine.open("ab") as out:
        out.write(b"old-engine-probe")
    old_app = hashlib.sha256(app.read_bytes()).hexdigest()
    old_engine = hashlib.sha256(engine.read_bytes()).hexdigest()
    sentinel = app.parent / "preserve-user-state"
    sentinel.write_text("unchanged")
    parent = spawn([sys.executable, "-c", "import time; time.sleep(90)"], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    log_file = work / ("updater.log" if relaunch else "updater-quit.log")
    with log_file.open("wb") as log:
        child = spawn([str(helper), "--veil-apply-update", str(parent.pid)], stdout=log, stderr=log)
        try:
            deadline = time.monotonic() + 15
            while not (stage / "ready").exists():
                if child.poll() is not None or time.monotonic() > deadline:
                    raise RuntimeError("Update helper did not acknowledge the parent")
                time.sleep(0.1)
            if hashlib.sha256(app.read_bytes()).hexdigest() != old_app:
                raise RuntimeError("Updater replaced a file before parent shutdown")
            stop(parent)
            if child.wait(timeout=30):
                raise RuntimeError(f"Update helper failed. See {log_file.name}")
            for current, backup, expected, old in ((app, stage / "old-app", plan["app"], old_app),
                                                   (engine, stage / "old-neuron", plan["engine"], old_engine)):
                if hashlib.sha256(current.read_bytes()).hexdigest() != expected["digest"][7:]:
                    raise RuntimeError("Updater did not install the expected component")
                if hashlib.sha256(backup.read_bytes()).hexdigest() != old:
                    raise RuntimeError("Updater did not preserve the old component")
            if sentinel.read_text() != "unchanged":
                raise RuntimeError("Updater modified user state")
            action = "relaunches" if relaunch else "stays closed"
            print(f"PASS update helper waits for exit, replaces both components, preserves backups/data and {action}", flush=True)
        finally:
            stop(parent)
            stop(child)


def smoke_cloudflare(work):
    # This checks TLS to Cloudflare without a token. It does not claim an account OAuth grant worked.
    if json.loads(fetch("https://api.cloudflare.com/client/v4/ips")).get("success") is not True:
        raise RuntimeError("Cloudflare HTTPS API probe failed")
    print("PASS Cloudflare HTTPS API on port 443", flush=True)
    system, arch = host()
    os_name = {"windows": "windows", "macos": "darwin", "linux": "linux"}[system]
    suffix = ".exe" if WINDOWS else ".tgz" if system == "macos" else ""
    connector_arch = "amd64" if arch == "x86_64" else "386" if WINDOWS else "arm64"
    asset_name = f"cloudflared-{os_name}-{connector_arch}{suffix}"
    rel = json.loads(fetch("https://api.github.com/repos/cloudflare/cloudflared/releases/latest"))
    asset = next(a for a in rel["assets"] if a["name"] == asset_name)
    connector = work / ("cloudflared.exe" if WINDOWS else "cloudflared")
    if suffix == ".tgz":
        archive = work / "cloudflared.tgz"
        download(asset, archive)
        extract(archive, work)
    else:
        download(asset, connector)
    connector.chmod(0o700)
    marker = "veil-release-probe-" + uuid.uuid4().hex

    class Probe(http.server.BaseHTTPRequestHandler):
        def do_GET(self):
            self.send_response(200)
            self.end_headers()
            self.wfile.write(marker.encode())

        def log_message(self, *_):
            pass

    server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Probe)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    try:
        # Prove both transports separately. No app, account data or filesystem is publicly served.
        for protocol in ("http2", "quic"):
            logfile = work / f"tunnel-{protocol}.log"
            with logfile.open("wb") as log:
                child = spawn([str(connector), "tunnel", "--no-autoupdate", "--protocol", protocol,
                               "--url", f"http://127.0.0.1:{server.server_port}"], cwd=work, stdout=log, stderr=log)
                try:
                    deadline = time.monotonic() + 100
                    url = None
                    while time.monotonic() < deadline:
                        if child.poll() is not None:
                            raise RuntimeError(f"cloudflared {protocol} exited; inspect {logfile}")
                        text = logfile.read_text(errors="replace")
                        match = re.search(r"https://[a-z0-9-]+\.trycloudflare\.com", text)
                        if match and "Registered tunnel connection" in text:
                            url = match.group(0)
                            break
                        time.sleep(1)
                    if not url:
                        raise RuntimeError(f"No {protocol} connection on outbound 7844; inspect {logfile}")
                    # Wait for authoritative publication via DoH before using the local DNS resolver.
                    deadline = time.monotonic() + 100
                    hostname = url.removeprefix("https://")
                    while time.monotonic() < deadline:
                        dns = json.loads(fetch(f"https://cloudflare-dns.com/dns-query?name={hostname}&type=A"))
                        if dns.get("Answer"):
                            try:
                                if fetch(url).decode() == marker:
                                    print(f"PASS Cloudflare {protocol}: outbound 7844 + public HTTPS round trip", flush=True)
                                    break
                            except OSError:
                                pass
                        time.sleep(2)
                    else:
                        raise RuntimeError(f"Connected tunnel {protocol} did not return the probe")
                finally:
                    stop(child)
    finally:
        server.shutdown()
        server.server_close()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    source = parser.add_mutually_exclusive_group(required=True)
    source.add_argument("--app", type=Path)
    source.add_argument("--server", type=Path)
    source.add_argument("--bundle", type=Path)
    source.add_argument("--release", help="GitHub tag, or latest")
    parser.add_argument("--version", help="Expected local app or bundle version")
    parser.add_argument("--target", help="Verify both native executables and exercise local sign-in")
    parser.add_argument("--desktop", action="store_true", help="Exercise the app window under Xvfb on Linux")
    parser.add_argument("--neovim", action="store_true", help="Check a disposable editor using nvim on PATH")
    parser.add_argument("--legacy", action="store_true", help="Older release without the updater/build-version flag")
    parser.add_argument("--cloudflare", action="store_true")
    parser.add_argument("--output", type=Path, required=True, help="New directory for isolated artifacts and diagnostic logs")
    args = parser.parse_args()
    if args.neovim and (not (args.app or args.server) or not shutil.which("nvim")):
        parser.error("--neovim requires --app or --server and nvim on PATH")
    if args.desktop and (not args.app or platform.system() != "Linux" or not os.environ.get("DISPLAY")):
        parser.error("--desktop requires --app on Linux with an isolated display")
    if (args.app or args.server) and (not args.target or args.legacy):
        parser.error("--app and --server require --target and a current build")
    work = args.output.resolve()
    work.mkdir(parents=True, exist_ok=False)
    archive = args.bundle.resolve() if args.bundle else None
    version = args.version
    if args.release:
        endpoint = "latest" if args.release == "latest" else "tags/" + args.release
        rel = json.loads(fetch(REPO + endpoint))
        version = rel["tag_name"].removeprefix("v")
        system, arch = host()
        stem = f"agent-garrett-v{version}-{system}-{arch}"
        asset = next(a for a in rel["assets"] if a["name"] in {stem + ".zip", stem + ".tar.gz"})
        archive = work / asset["name"]
        download(asset, archive)
        print(f"PASS GitHub asset digest: {asset['name']}", flush=True)
    if not version:
        parser.error("--version is required for a local build")
    if args.app or args.server:
        smoke_app(args.app or args.server, work, version, args.target, args.desktop, bool(args.server), args.neovim)
    else:
        smoke_bundle(archive, work, version, args.legacy, args.target)
    if args.cloudflare:
        # The tunnel probe exercises Cloudflare's network from this runner, not the bundle: quick tunnels are
        # refused or dropped on shared runner addresses. It is reported, and it does not fail the bundle.
        try:
            smoke_cloudflare(work)
        except (RuntimeError, OSError, StopIteration) as error:
            print(f"WARN Cloudflare tunnel probe did not pass on this runner: {error}", flush=True)
    print("PASS requested release checks. Logs: " + str(work), flush=True)


if __name__ == "__main__":
    main()
