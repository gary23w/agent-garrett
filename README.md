# Agent Garrett

The Agent Garrett desktop app runs tools on your computer. By default, chats, scheduled tasks and
swarms use your hosted account. Prompts, saved facts and tool results can reach the hosted model.

## Privacy choices

- **Local text** runs with `garrett private --port 8080 --model LOCAL_MODEL`. Supply the port and model
  name of a trusted local inference server you already run. This command skips Garrett sign-in,
  hosted fallback, tools and saved chat history. The model server receives the conversation.
- **Temporary hosted** runs with `garrett temporary`. It sends one question under your account
  through the signed-in local app. It creates no harness conversation. Service records can remain.

Type the question when prompted. These commands are separate from desktop chat. See
[Privacy and data handling](docs/PRIVACY.md) for limits, upgrades and local verification.

Website and accounts: <https://agent.garrettstimpson.ca>

## What it does

- **Chat.** A chat that can act: it runs shell commands and Python, reads and writes files in its
  working folder, and fetches web pages, all on your computer. The tools from your Agent Garrett
  account are available in the same chat.
- **Dashboard chats.** Enable **Import recent web chats on this computer** in account settings to save read-only copies. Open **Dashboard chats** in the sidebar to read them without switching your active chat. Start and reply to dashboard chats on the [dashboard](https://agent.garrettstimpson.ca/chat). Importing stops at sign-out or restart. Existing copies remain.
- **Tasks.** Give a prompt a schedule and the app runs it for you.
- **Blue team prompts.** [Copy and paste prompts](https://github.com/gary23w/agent-garrett/tree/main/prompts/blue-team)
  for defending your own systems, from a live attack to a phishing inbox.
- **Swarms.** Several agents working one goal together. Swarms need the Max plan, and only
  the owner of the computer can start them.
- **Your account in Settings.** Plan, usage, purchased credits and account settings are read from your
  account and can be changed from the app. Buying credits and changing plan open your billing page in
  the browser.
- **Browser link.** An optional browser extension (`extension/`) lets the app drive one background tab
  in your own browser, with your own logins.
- **Light and dark.** Two themes, the same two as the dashboard.

## How it runs

The app is one program, `garrett`. It starts a local server bound to your computer and opens the
desktop window on top of it.

- **Sign-in** happens in your browser. The app keeps credentials to use your account and its local API.
- **Hosted chat** counts against your allowance and credits.
- **Local mode** lets you use your own model server or provider without a Garrett account. Choose
  **Local mode** on the sign-in screen, then pick your model in **Settings > Models**. The app remembers
  this choice. Turn off local mode there to return to hosted chat. If you're signed out, the sign-in screen returns.
- **Tools run locally.** Their results can be sent to the model. Files a chat writes land in its
  working folder.
- **Hosted chat requires an active plan.** Without one, or with the allowance and credits used up, the chat
  stops and says so, and Settings shows where to buy credits or change plan.

Models: `cyber-general-1` is the default. In **Settings > Models** you can choose the model for coding,
thinking and prompting. `cyber-router-2` uses fewer credits. `cyber-advanced-2` is listed and is given by
application.

## Install

Windows users can get Garrett from the [Microsoft Store](https://apps.microsoft.com/detail/9MVQ78SK0CW6). The same listing delivers updates from nl-veil.

[Choose your download](https://gary23w.github.io/agent-garrett/) or see the [latest GitHub release](https://github.com/gary23w/agent-garrett/releases/latest).

- **Windows** — Use `winget install --id 9MVQ78SK0CW6 --exact --source msstore` for the same product. The Store provides the signed Windows installation. Direct downloads are unsigned and may trigger a Windows warning. Standalone Setup, [Scoop](https://github.com/gary23w/scoop-agent-garrett), Chocolatey packages and portable ZIPs are available for x64 and ARM64.
- **Mac** — On macOS 13 or newer, run `brew install gary23w/tap/agent-garrett`, then `agent-garrett`. For an app in Applications, run `brew install --cask gary23w/tap/agent-garrett-desktop`. The universal Mac app works on Apple silicon and Intel. It is locally signed and macOS may block it because it lacks Apple notarization.
- **Linux** — Use the [signed repositories](https://github.com/gary23w/agent-garrett-linux#install) for updates through APT, DNF, Zypper, pacman or [Flatpak](https://linux.garrettstimpson.ca/agent-garrett.flatpakref). If you used the previous Linux repository, [update your feed address](https://github.com/gary23w/agent-garrett-linux#update-an-existing-installation). Direct downloads include DEB, RPM, Arch, AppImage, Flatpak and tar.gz for x86-64 or ARM64. The AppImage is in the [AM and AppMan catalog](https://github.com/ivan-hc/AM) as `agent-garrett`. [Homebrew](https://github.com/gary23w/homebrew-tap#agent-garrett) and [Nix](packaging/dist/templates/nix/flake.nix) are also available. Native packages require glibc 2.35 or newer. Flatpak has isolated storage and limited access to host tools.
- **iPhone, iPad, Android and ChromeOS** — [Install the web app](https://agent.garrettstimpson.ca/install) for chat and the dashboard. Local tools run in the desktop app.

Close the running app before updating and keep using the same installer. Back up your profile before changing channels. Windows Store, Setup, Scoop, portable ZIPs and Flatpak keep separate profiles. Linux packages outside Flatpak, the Mac app and Homebrew use `~/.local/share/garrett/data` by default.

### Updates

**Settings > General > Auto update** is on by default. Garrett checks at startup
and every six hours while it runs, including in the tray. **Dashboard > Updates**
shows your version and a manual check. When a newer release is available, the
Dashboard recommends the update and links to release notes or the Store.

- A writable official bundle downloads the matching app and engine in the
  background. Garrett verifies their sizes, SHA-256 digests and the app version.
  Choose **Update & restart** to install immediately, or **Quit** to install
  without reopening. Hiding the window keeps the current session running.
- Microsoft Store installs check with the Store. Use **Open Microsoft Store** for
  updates. Windows handles installation according to your Store settings.
- For a system package, read-only image or unmarked build, follow the Dashboard
  recommendation and use the original installer or system updater.

Turning off Auto update stops Garrett's automatic checks and downloads. It also
prevents installation on quit. You can still check manually.

### MeshTor OS

In the MeshTor launcher, enable desktop and browser tools for the session.
Choose the separate Neovim option if you want to edit code. In Garrett,
**Settings > Connection > Test MeshTor control** checks desktop access and Tor
readiness. Try asking Garrett to list applications, launch an app, tile two
windows, or read a page in a dedicated MeshTor Web tab.

The launcher controls access and handles sign-in. Browser tools use dedicated
tabs. The editor opens files in `~/Projects/Garrett`. Review edits in Neovim
and save with `:w`. **Stop control** ends access through the MeshTor bridge.
Quit Garrett to end the rest of the harness. Hosted models may receive tool
results, including code and page text.

### Neovim on this device or another device

Outside MeshTor OS, you can share a running editor with Garrett for a session.
Use a current Neovim with `--remote-expr` on the Garrett host. The editor can
run on any device with Neovim and a private connection to the host.

1. On the editor device, run `nvim --listen 127.0.0.1:7101 example.txt` with
   your file name. Keep the listener on loopback. Anyone with access to
   Neovim RPC can control the editor.
2. For a separate device with SSH access, run
   `ssh -N -L 127.0.0.1:7101:127.0.0.1:7101 user@device` on the Garrett host.
   Substitute your SSH destination and keep the connection open. Skip this
   step if both apps run on the same computer.
3. Quit any running Garrett server. On Linux or macOS, start it with
   `GARRETT_NVIM=127.0.0.1:7101 garrett --desk`. In Windows PowerShell,
   run `$env:GARRETT_NVIM='127.0.0.1:7101'` and then `.\garrett.exe --desk`
   from the Garrett folder. Use your installed executable name if it differs.
   Local Unix socket paths and Windows named pipes also work.
4. Choose **Settings > Connection > Test Neovim**. Ask Garrett to read a
   visible file or suggest an edit. Garrett checks the buffer revision before
   replacing lines and leaves the changes unsaved. Review them and save with
   `:w`. Close the private connection or quit the editor to disconnect.
   To start Garrett without this connection, unset `GARRETT_NVIM` first.

### Credits

**Settings > Credits** links to the [project](https://github.com/gary23w/agent-garrett)
where you can star it, [Discord](https://discord.gg/UkYYtJtE49) and
[open issues](https://github.com/gary23w/agent-garrett/issues) where you can contribute.

### Moving from nl-veil

For a Microsoft Store install, update Garrett through the existing Store listing. The package retains the nl-veil identity and Windows profile location. Avoid uninstalling the old Store app first.

For an unpacked nl-veil ZIP, quit all copies and back up the entire original folder. Its default profile is the `data` folder next to `veil` or `veil.exe`. The old source installer typically used `~/nl-veil/data` unless you selected a different location. Keep these files private. They may include sign-in details.

To carry a portable profile forward on the same computer, extract Agent Garrett into a new, empty folder. Before opening it, copy the complete old `data` directory beside the new `garrett` or `garrett.exe`. If the destination already has a profile, keep the copies separate. Do not merge database files. Open the new copy and check the history and settings you need before retiring the old one. For an existing custom profile, you can also set `NEURON_LOOPS_DATA` to the absolute path of a private working copy before starting the app.

### User install scripts

These scripts install Agent Garrett in your user account. They support Windows x64 and ARM64, Intel and Apple silicon Macs, and Linux x86-64 and ARM64 with glibc 2.35 or newer.

Check the [signed file list](https://github.com/gary23w/agent-garrett/releases/download/v1.1.79/SHA256SUMS-packages-v1.1.79.txt) and its [signature](https://github.com/gary23w/agent-garrett/releases/download/v1.1.79/SHA256SUMS-packages-v1.1.79.txt.asc). Run the Windows installer in PowerShell.

```powershell
irm https://github.com/gary23w/agent-garrett/releases/download/v1.1.79/install.ps1 | iex
```

Run the Mac or Linux installer in a terminal.

```sh
curl -fsSL https://github.com/gary23w/agent-garrett/releases/download/v1.1.79/install.sh | GARRETT_VERSION=v1.1.79 sh
```

The installer verifies the downloaded package, adds **Agent Garrett** to your applications and provides a `garrett` command. Run the same script with `GARRETT_UNINSTALL=1` set to remove it. For Linux ARM64 and x64 systems running glibc 2.35–2.38, use a current installer for each new release or the [signed repositories](https://github.com/gary23w/agent-garrett-linux#install) for package manager updates.

You can also download a zip from the
[latest release](https://github.com/gary23w/agent-garrett/releases/latest), unpack it, and run `garrett`.

On the opening screen, choose **Sign in with Agent Garrett**, **Sign in with Tor Browser** or **Local mode**.

For private sign-in, route the app through Tor separately if you want its network traffic to use Tor. Choose **Copy sign-in link** and paste it into Tor Browser on this computer. Keep cookies on. JavaScript can stay off. Use your saved sign-in key or create keys and save both. Existing subscribers can create desktop keys in their dashboard outside Tor.

If you need a plan, **Pay by phone** opens the Stripe payment link as a QR code. Check the merchant and price. Never share a sign-in key, payment link or reply. Back in Tor Browser, sign in with your saved key, compare the code with the app and choose **Connect** only if they match. Copy the one-time reply and click **Finish private sign-in** in the same app. If ten minutes pass, restart with your saved key.

## Build from source

You need [Zig 0.16](https://ziglang.org/download/).

```sh
zig build                 # the app: server and desktop window in one program
zig build -Dapp=false     # the server alone
zig build test            # the server's tests
```

The program is written to `zig-out/bin/`. Before sending a change, run the full check:

```sh
sh scripts/check.sh --full    # macOS / Linux
scripts\check.ps1 -Full       # Windows
```

The checks use Zig 0.16.0, Python 3 and, when available, Node.js for the web console syntax check. Set `ZIG`, `PYTHON` or `ZIG_CACHE` to override the executables or cache directory. Put a matching Neuron executable in `bin/neuron` or `bin/neuron.exe` to run the storage tests. Desktop builds on Linux also need the [graphics development packages used in CI](.github/actions/setup-desktop/action.yml).

### Platform checks

Run the full check locally on Windows, macOS and Linux, each on x86-64 and ARM64. It builds both executables and runs the server, catalog and desktop suites. Use a separate checkout for each concurrent run because some tests use fixed temporary directories.

Run `scripts/smoke-release.py` once with `--server` and once with `--app` to check the executable and Neuron architectures, load the console and sign in with a disposable local profile. The full check puts the server in `server/bin` and the desktop app in `bin` under `$TMPDIR/nlveil-check-out` (default `/tmp/nlveil-check-out`) or `$env:LOCALAPPDATA\zig-nlveil\check-out` on Windows. Use a fresh output directory for each run. For example, on Linux x64 with Xvfb installed, run the following commands from the repository root. Add `--neovim` with `nvim` on your PATH to test a disposable editor, including an unsaved edit and a rejected stale revision. The app check exercises both update paths on private copies of the executables.

```sh
prefix="${TMPDIR:-/tmp}/nlveil-check-out"
version=$(sed -n 's/^const VERSION = "\(.*\)";$/\1/p' src/main.zig)
work=$(mktemp -d)
python3 scripts/smoke-release.py --server "$prefix/server/bin/garrett" --version "$version" --target linux-x86_64 --output "$work/server"
xvfb-run -a python3 scripts/smoke-release.py --app "$prefix/bin/garrett" --desktop --version "$version" --target linux-x86_64 --output "$work/desktop"
```

On Windows x64, also run the console workflows in Chrome, Edge, Firefox and WebKit. They include phone and tablet viewport sizes, larger text and keyboard navigation. These browser checks do not cover physical devices or mobile installation.

To run a browser check locally, build the server first and install `playwright-core` 1.62.1 for Node.js 24. Run `node --test scripts/test-workflows.cjs` with local Chrome, or set `GARRETT_TEST_BROWSER` to `msedge`, `firefox` or `webkit`. For the latter two, run `npx playwright-core install firefox webkit` first. Set `GARRETT_TEST_EXE` to test a binary outside `zig-out/bin`.

To check another target from one computer, build the server and link the server, catalog and desktop tests without running them.

```sh
zig build install test-compile -Dapp=false -Dtarget=aarch64-windows --prefix zig-out/windows-arm64
(cd desk && zig build test-compile -Dtarget=aarch64-windows)
```

The release targets are `x86_64-windows`, `aarch64-windows`, `x86_64-macos`, `aarch64-macos`, `x86_64-linux-gnu` and `aarch64-linux-gnu`. Cross-compilation checks the compiler and linker. Use a native runner for the desktop, storage engine and installer. On Windows ARM64 the checks use the x64 Zig compiler under emulation and explicitly target ARM64.

## Layout

| Path | What is there |
|---|---|
| `src/` | The server: sign-in, the model relay, chat, tasks, swarms, tools |
| `desk/` | The desktop window |
| `extension/` | The browser link extension |
| `web/` | The local web console's files |
| `packaging/` | Store packaging |
| `scripts/` | Build, check and release scripts |
| `vendor/` | Vendored dependencies |

## License

MIT. See [LICENSE](LICENSE).

The project this app grew from is kept on the `legacy` branch.
