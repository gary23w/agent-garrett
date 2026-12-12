#!/bin/bash
# For clean, disposable Ubuntu runners only. Do not touch a developer's installed app.
set -euo pipefail
[ "${GITHUB_ACTIONS:-}" = true ] && [ "${RUNNER_ENVIRONMENT:-}" = github-hosted ] || exit 2
cpu=$(uname -m)
arch=$cpu
if [ "$cpu" = aarch64 ]; then arch=arm64; fi
version=$(python3 -c 'import json; print(json.load(open("packaging/dist/linux.json"))["version"])')
url="https://github.com/gary23w/agent-garrett/releases/download/v$version"
files="$RUNNER_TEMP/downloads"
mkdir -p "$files"
while read -r sha name; do
  case "$name" in
    *-"$cpu".AppImage|*."$cpu".rpm|*-"$cpu".pkg.tar.zst|*-"$arch".tar.gz|*_"$(dpkg --print-architecture)".deb)
      curl --retry 3 -fsSL "$url/$name" -o "$files/$name"
      echo "$sha  $files/$name" | sha256sum --check
      chmod +x "$files/$name"
      ;;
  esac
done < packaging/dist/checksums.txt
sudo apt-get update -q
sudo apt-get install -qy libarchive-tools squashfs-tools xvfb xauth x11-utils "$files"/agent-garrett_*.deb
python3 packaging/dist/test-linux.py "$cpu" "$files" "$RUNNER_TEMP/native"
python3 packaging/dist/smoke-managed.py /usr/bin/agent-garrett "$version"
export HOME="$RUNNER_TEMP/clean home"
mkdir -p "$HOME/.local/share/garrett/data"
echo "local history" > "$HOME/.local/share/garrett/data/state-test"
sudo apt-get install -qy --reinstall "$files"/agent-garrett_*.deb
test "$(agent-garrett --build-version)" = "$version"
sudo apt-get remove -qy agent-garrett
test ! -e /usr/lib/agent-garrett/garrett
test "$(cat "$HOME/.local/share/garrett/data/state-test")" = "local history"
echo "PASS apt install, reinstall and remove"
