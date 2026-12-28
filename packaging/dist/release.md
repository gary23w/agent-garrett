## RSVP: replies at your reading speed

Tick **RSVP** above the chat and replies type out at the speed you choose, from 120 to 900 words a minute. The word just finished is drawn larger, with one letter marked for your eye to rest on. RSVP stands for Rapid Serial Visual Presentation.

While it's on, point at a reply for **replay**, which types it out again. **stop** shows all of it at once. RSVP is off until you tick it, and it's in the desktop app's chat only.

## A message box that works like a text editor

The arrow keys move through your message, up and down as well as left and right. So do Home, End, and Ctrl with the arrows to jump a word at a time.

- Select with Shift and the arrows, by dragging, or with a double or triple click. Copy, cut, paste, undo and redo work as they do elsewhere.
- Shift+Enter starts a new line. The box grows with a long message, then scrolls.
- The same keys work in every other text box in the app.

## Model stacks on one screen

**Settings > Models** shows your stacks in a row, and below them which model does what. Click a stack to use it, or a model to change it. Every click is saved and counts from your next message. Save your own mix as a stack and give it a name.

## Local mode

Private mode is now called local mode. One button at the bottom of **Settings > General** and **Settings > Models** switches to it, and the same button brings you back to Agent Garrett. `garrett --local` starts the app in it. `garrett --private` still works.

## Sentinel cases have a tab of their own

**Settings > Agent** now has three tabs: Account, Sentinel and Cases. Cases shows a page at a time and has a Clear button. The Sentinel tab holds only its settings.

## Also in this version

- The window opens where you left it, at the size you left it.
- Dataset recording can be switched on and off while you use Agent Garrett, under **Settings > Data**.
- Some replies left a wide empty space below them in the chat. They no longer do.
- In the Microsoft Store app, the chat's saved facts and skills were switched off by mistake. They work again.

Coming from 1.1.62 or earlier? [Version 1.1.63](https://github.com/gary23w/agent-garrett/releases/tag/v1.1.63) closes three privacy gaps and seals the key that protects your saved keys on Windows. On Windows, don't go back to a version before 1.1.63 after updating. It can't read the sealed key, and your saved provider keys and your Cloudflare and Garrett sign-ins are lost for good.

Quit Garrett before upgrading. Use your existing installation method to keep the same profile. Back up your data before switching methods.

## Download Agent Garrett

Choose a download below. Sign in with your [Agent Garrett account](https://agent.garrettstimpson.ca/). Hosted AI requires an active plan. The desktop app can run tools and work with files on your computer.

### Windows

**[Get Garrett from Microsoft Store](https://apps.microsoft.com/detail/9MVQ78SK0CW6)** for the Microsoft-signed installation and automatic updates. The Store has its own release schedule. Existing Store users can update in place. You can also install the same Store product from a terminal.

```powershell
winget install --id 9MVQ78SK0CW6 --exact --source msstore
```

- Get standalone setup for [Windows x64](https://github.com/gary23w/agent-garrett/releases/download/v1.1.73/Agent-Garrett-1.1.73-windows-x64-setup.exe) or [Windows ARM64](https://github.com/gary23w/agent-garrett/releases/download/v1.1.73/Agent-Garrett-1.1.73-windows-arm64-setup.exe). These direct installers are unsigned and run for the current user. Windows may warn about an unknown publisher. Choose Microsoft Store above for a signed installation. Neuron needs the matching [Microsoft Visual C++ v14 runtime](https://learn.microsoft.com/en-us/cpp/windows/latest-supported-vc-redist).
- [Scoop](https://github.com/gary23w/scoop-agent-garrett) installs a separate profile and the command `agent-garrett` on x64 and ARM64.
- For Chocolatey, download the [local package](https://github.com/gary23w/agent-garrett/releases/download/v1.1.73/agent-garrett.1.1.73.nupkg) into an empty folder. Run `choco install agent-garrett --version=1.1.73 --source=".;https://community.chocolatey.org/api/v2/"` there in PowerShell. It uses the same setup as the standalone installer. Choose a single update method.
- Portable ZIPs for [Windows x64](https://github.com/gary23w/agent-garrett/releases/download/v1.1.73/agent-garrett-v1.1.73-windows-x86_64.zip) and [Windows ARM64](https://github.com/gary23w/agent-garrett/releases/download/v1.1.73/agent-garrett-v1.1.73-windows-arm64.zip) include `garrett.exe` and its helper. Keep them together. The portable binaries are unsigned.

### Mac

Use [Homebrew](https://github.com/gary23w/homebrew-tap/blob/main/Formula/agent-garrett.rb) on Apple silicon or Intel, with macOS 13 or later.

```sh
brew install gary23w/tap/agent-garrett
agent-garrett
```

For an icon in Applications, run `brew install --cask gary23w/tap/agent-garrett-desktop`. The [universal Mac application](https://github.com/gary23w/agent-garrett/releases/download/v1.1.73/Agent-Garrett-1.1.73-universal-macos.zip) uses an ad hoc signature. It has no Apple Developer ID signature or notarization. macOS may block it. Individual [Apple silicon](https://github.com/gary23w/agent-garrett/releases/download/v1.1.73/agent-garrett-v1.1.73-macos-arm64.zip) and [Intel](https://github.com/gary23w/agent-garrett/releases/download/v1.1.73/agent-garrett-v1.1.73-macos-x86_64.zip) archives are also available.

### Linux

**[Set up a signed Linux repository](https://github.com/gary23w/agent-garrett-linux#install)** for updates through APT, DNF, Zypper, pacman or Flatpak. The repositories support x86-64 and ARM64. If you installed from the old GitHub Pages feed, [change the repository address once](https://github.com/gary23w/agent-garrett-linux#update-an-existing-installation) to receive 1.1.73 and future updates. The Arch package is called `agent-garrett-bin`. For standalone downloads, use the table below.

Use a desktop with OpenGL and X11 or XWayland. The packages in the table require glibc 2.35 or newer, except for Flatpak. The separate x86-64 portable ZIPs require glibc 2.39 or newer. Flatpak supplies its own runtime. Pick the package for your distribution and CPU.

| Format | x86-64 | ARM64 |
| --- | --- | --- |
| Ubuntu, Debian, Mint | [DEB](https://github.com/gary23w/agent-garrett/releases/download/v1.1.73/agent-garrett_1.1.73_amd64.deb) | [DEB](https://github.com/gary23w/agent-garrett/releases/download/v1.1.73/agent-garrett_1.1.73_arm64.deb) |
| Fedora, openSUSE | [RPM](https://github.com/gary23w/agent-garrett/releases/download/v1.1.73/agent-garrett-1.1.73-1.x86_64.rpm) | [RPM](https://github.com/gary23w/agent-garrett/releases/download/v1.1.73/agent-garrett-1.1.73-1.aarch64.rpm) |
| Arch | [pacman](https://github.com/gary23w/agent-garrett/releases/download/v1.1.73/agent-garrett-bin-1.1.73-1-x86_64.pkg.tar.zst) | [pacman](https://github.com/gary23w/agent-garrett/releases/download/v1.1.73/agent-garrett-bin-1.1.73-1-aarch64.pkg.tar.zst) |
| AppImage | [x86-64](https://github.com/gary23w/agent-garrett/releases/download/v1.1.73/Agent-Garrett-1.1.73-x86_64.AppImage) | [ARM64](https://github.com/gary23w/agent-garrett/releases/download/v1.1.73/Agent-Garrett-1.1.73-aarch64.AppImage) |
| Flatpak | [x86-64](https://github.com/gary23w/agent-garrett/releases/download/v1.1.73/Agent-Garrett-1.1.73-x86_64.flatpak) | [ARM64](https://github.com/gary23w/agent-garrett/releases/download/v1.1.73/Agent-Garrett-1.1.73-aarch64.flatpak) |
| Portable archive | [tar.gz](https://github.com/gary23w/agent-garrett/releases/download/v1.1.73/agent-garrett-1.1.73-linux-x86_64.tar.gz) | [tar.gz](https://github.com/gary23w/agent-garrett/releases/download/v1.1.73/agent-garrett-1.1.73-linux-arm64.tar.gz) |

When installing an RPM directly, verify the [Linux release key](https://github.com/gary23w/agent-garrett/releases/download/v1.1.73/agent-garrett-linux.asc) with `gpg --show-keys --fingerprint agent-garrett-linux.asc`. The fingerprint is `E6A2 1C1C F0EB AA4E 35ED 1F69 12B6 DBA0 30A6 9177`. If it matches, use `sudo rpm --import agent-garrett-linux.asc` before installing.

Install downloaded system packages using `sudo apt install ./file.deb`, `sudo dnf install ./file.rpm`, `sudo zypper install ./file.rpm` or `sudo pacman -U ./file.pkg.tar.zst` with the actual filename. Open Agent Garrett from your applications menu or run `agent-garrett`. For AppImage, make the downloaded file executable and run it. For a portable tarball, extract the entire folder and launch `agent-garrett/bin/agent-garrett`.

[Homebrew](https://github.com/gary23w/homebrew-tap/blob/main/Formula/agent-garrett.rb) also supports Linux x86-64 and ARM64. Use `brew install gary23w/tap/agent-garrett` for the terminal command or `brew install --cask gary23w/tap/agent-garrett-desktop` for the AppImage with an applications menu entry.

For the [AM catalog](https://github.com/ivan-hc/AM), run `am -i agent-garrett` or `appman -i agent-garrett` on x86-64 or ARM64. Other package managers may also provide the `agent-garrett` command. Use one manager for routine updates.

For Nix with flakes enabled, run `nix profile install 'github:gary23w/agent-garrett?dir=packaging/dist/templates/nix'`.

For Flatpak updates, open the [publisher’s Flatpak reference](https://linux.garrettstimpson.ca/agent-garrett.flatpakref) or follow the [install and migration instructions](https://github.com/gary23w/agent-garrett-linux#flatpak). To install a standalone Flatpak, run `flatpak install --user ./file.flatpak` with its actual filename. Launch with `flatpak run io.github.gary23w.AgentGarrett`. This sandbox has a separate profile and limited access to host files and tools.

### iPhone, iPad, Android and ChromeOS

[Install the web app](https://agent.garrettstimpson.ca/install). On iPhone or iPad, open the page in Safari, tap Share and choose Add to Home Screen. On Android or ChromeOS, use your browser's install option. The web dashboard and hosted chat work independently of the desktop's local tools.

### User install scripts

If you installed with a script, use the [Windows script](https://github.com/gary23w/agent-garrett/releases/download/v1.1.73/install.ps1) or the revised [macOS and Linux script](https://github.com/gary23w/agent-garrett/releases/download/v1.1.73/install.sh). The [signed checksum list](https://github.com/gary23w/agent-garrett/releases/download/v1.1.73/SHA256SUMS-packages-v1.1.73.txt) includes both scripts. The previous 1.1.72 macOS and Linux script remains available as `install-previous-v1.1.73.sh` for compatibility testing. The Linux installer for 1.1.73 supports x86-64 and ARM64 with glibc 2.35 or newer. Update ARM64 and older Linux systems through the installer or a signed repository.

### Upgrading and verifying

- Back up the existing profile before switching methods. Windows Store, Setup, Scoop and portable installations each keep separate local profiles. Use the original channel to update. Switching installers does not automatically transfer local history.
- For an old nl-veil portable ZIP, follow the [profile migration instructions](https://github.com/gary23w/agent-garrett#moving-from-nl-veil) before removing the original folder.
- Linux system packages, AppImage, the Mac app and Homebrew use `~/.local/share/garrett/data` by default. Close the previous copy before switching. Raw ZIP builds keep their profile next to the executable.
- Compare your file with the [SHA-256 list](https://github.com/gary23w/agent-garrett/releases/download/v1.1.73/SHA256SUMS-packages-v1.1.73.txt). Check its [detached signature](https://github.com/gary23w/agent-garrett/releases/download/v1.1.73/SHA256SUMS-packages-v1.1.73.txt.asc) with the Linux release key above. This list covers the installers, scripts and RPMs.
- Choose the desktop downloads above for everyday use. Files beginning with `agent-garrett-update-` or `agent-garrett-server-` are separate components for the updater and server.
