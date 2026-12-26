#!/bin/sh
# Agent Garrett installer for macOS and Linux.
#   curl -fsSL https://github.com/gary23w/agent-garrett/releases/latest/download/install.sh | sh
#
# Downloads the latest release for this computer, checks its SHA-256 against the release's checksum list,
# and installs it for the current user only (no sudo):
#   program   ~/.local/share/garrett                  (GARRETT_INSTALL_DIR overrides)
#   command   ~/.local/bin/garrett
#   launcher  Linux: an "Agent Garrett" entry in the applications menu
#             macOS: ~/Applications/Agent Garrett.app
#   remove    run this script with GARRETT_UNINSTALL=1
#
# Your data (chats, sign-in, settings) is the `data` folder inside the program folder. Installing over an
# existing install replaces the program files only. Uninstalling keeps `data` unless GARRETT_PURGE=1.
#
# Environment switches:
#   GARRETT_VERSION=v1.2.3     install that release instead of the latest
#   GARRETT_INSTALL_DIR=path   install somewhere else
#   GARRETT_NO_INTEGRATION=1   files only: no command, menu entry or app
#   GARRETT_UNINSTALL=1        remove the install     GARRETT_PURGE=1   also delete `data`
set -eu

REPO="gary23w/agent-garrett"
DIR="${GARRETT_INSTALL_DIR:-$HOME/.local/share/garrett}"
BIN="$HOME/.local/bin"
DESKTOP="${XDG_DATA_HOME:-$HOME/.local/share}/applications/garrett.desktop"
APP="$HOME/Applications/Agent Garrett.app"
INTEGRATE=1
[ "${GARRETT_NO_INTEGRATION:-}" = 1 ] && INTEGRATE=0

die() { echo "! $*" >&2; exit 1; }

case "$(uname -s)" in
  Linux) OS=linux ;;
  Darwin) OS=macos ;;
  *) die "This installer covers macOS and Linux. On Windows use install.ps1." ;;
esac

# The binary is `garrett`; it was `agent-garrett` through v1.1.50.
app_exe() {
  for name in garrett agent-garrett; do
    [ -f "$1/$name" ] && { echo "$1/$name"; return 0; }
  done
  return 1
}

# The shell installer must never claim another channel's launcher or app bundle.
case "$DIR" in
  /*) ;;
  *) die "GARRETT_INSTALL_DIR must be an absolute path." ;;
esac
case "$DIR" in
  /|"$HOME"|*/..|*/../*|*/.|*/./*|*'"'*|*'$'*|*\\*|*'`'*|*'%'*|*'
'*) die "Choose a dedicated installation directory with a simple path." ;;
esac
if [ -L "$DIR" ] || [ -L "$DIR/bin" ] || [ -L "$DIR/data" ]; then
  die "Choose a dedicated installation directory without symlinks."
fi
owned=0
MARKER="$DIR/.agent-garrett-script"
if [ -f "$DIR/bin/neuron" ] && app_exe "$DIR" >/dev/null; then
  if [ -f "$MARKER" ] && [ ! -L "$MARKER" ] && [ "$(cat "$MARKER")" = agent-garrett-script-v1 ]; then
    owned=1
  elif [ -f "$DIR/veil-install.txt" ] && [ ! -L "$DIR/veil-install.txt" ] &&
       [ "$(tr -d '\r\n' < "$DIR/veil-install.txt")" = veil-bundle-v1 ]; then
    owned=1
  fi
fi
for item in garrett agent-garrett start start.cmd veil-install.txt .agent-garrett-script LICENSE README.txt bin/neuron; do
  if [ -L "$DIR/$item" ] || [ -d "$DIR/$item" ] || { [ -e "$DIR/$item" ] && [ "$owned" = 0 ]; }; then
    die "Another installation or file occupies $DIR/$item. Keep each channel in its own directory."
  fi
done
owns_launcher() {
  [ -f "$1" ] && [ ! -L "$1" ] && grep -Fq "exec \"$DIR/" "$1"
}
owns_desktop() {
  [ -f "$DESKTOP" ] && [ ! -L "$DESKTOP" ] && grep -Fxq "Path=$DIR" "$DESKTOP"
}
owns_mac() {
  [ ! -L "$APP" ] && [ ! -L "$APP/Contents" ] && [ ! -L "$APP/Contents/MacOS" ] &&
  [ ! -L "$APP/Contents/Info.plist" ] && [ ! -f "$APP/Contents/MacOS/AgentGarrett" ] &&
  owns_launcher "$APP/Contents/MacOS/garrett"
}
if [ -d "$DIR" ] && EXISTING="$(app_exe "$DIR")" && command -v pgrep >/dev/null 2>&1 && pgrep -f "^$EXISTING" >/dev/null 2>&1; then
  die "Agent Garrett is running from $DIR. Quit it, then run this again."
fi
if [ "${GARRETT_UNINSTALL:-}" = 1 ]; then
  if [ "$owned" = 1 ]; then
    rm -f "$MARKER" "$DIR/garrett" "$DIR/agent-garrett" "$DIR/start" "$DIR/start.cmd" "$DIR/veil-install.txt" "$DIR/LICENSE" "$DIR/README.txt" "$DIR/bin/neuron"
    rmdir "$DIR/bin" 2>/dev/null || true
    if [ "${GARRETT_PURGE:-}" = 1 ]; then rm -rf "$DIR/data"; fi
    rmdir "$DIR" 2>/dev/null || true
  fi
  if [ "$INTEGRATE" = 1 ]; then
    if owns_launcher "$BIN/garrett"; then rm -f "$BIN/garrett"; fi
    if [ "$OS" = linux ] && owns_desktop; then rm -f "$DESKTOP"; fi
    if [ "$OS" = macos ] && owns_mac; then
      rm -f "$APP/Contents/MacOS/garrett" "$APP/Contents/Info.plist"
      rmdir "$APP/Contents/MacOS" "$APP/Contents" "$APP" 2>/dev/null || true
    fi
  fi
  echo "Agent Garrett is removed."
  if [ -d "$DIR/data" ]; then echo "Your data is kept in $DIR/data."; fi
  exit 0
fi
if [ "$INTEGRATE" = 1 ]; then
  if { [ -e "$BIN/garrett" ] || [ -L "$BIN/garrett" ]; } && ! owns_launcher "$BIN/garrett"; then
    die "The garrett command is already in use. Set GARRETT_NO_INTEGRATION=1 to install the files only."
  fi
  if [ "$OS" = linux ] && { [ -e "$DESKTOP" ] || [ -L "$DESKTOP" ]; } && ! owns_desktop; then
    die "A different launcher is installed at $DESKTOP."
  fi
  if [ "$OS" = macos ] && { [ -e "$APP" ] || [ -L "$APP" ]; } && ! owns_mac; then
    die "An existing Mac app occupies $APP. Keep using that installer or set GARRETT_NO_INTEGRATION=1."
  fi
fi

case "$OS-$(uname -m)" in
  linux-x86_64|linux-amd64) PLATFORM=linux-x86_64 ;;
  linux-aarch64|linux-arm64) PLATFORM=linux-arm64 ;;
  macos-arm64) PLATFORM=macos-arm64 ;;
  macos-x86_64) PLATFORM=macos-x86_64 ;;
  *) die "No Agent Garrett build for $OS on $(uname -m)." ;;
esac

command -v curl >/dev/null 2>&1 || die "curl is needed to download Agent Garrett."
if command -v sha256sum >/dev/null 2>&1; then sha256() { sha256sum "$1" | cut -d' ' -f1; }
elif command -v shasum >/dev/null 2>&1; then sha256() { shasum -a 256 "$1" | cut -d' ' -f1; }
else die "sha256sum or shasum is needed to check the download."; fi

TAG="${GARRETT_VERSION:-}"
if [ -z "$TAG" ]; then
  # The latest release's page address ends in its tag.
  TAG="$(curl -fsSLI -o /dev/null -w '%{url_effective}' "https://github.com/$REPO/releases/latest")"
  TAG="${TAG##*/}"
fi
case "$TAG" in
  v[0-9]*.[0-9]*.[0-9]*) ;;
  *) die "Unexpected release name: $TAG" ;;
esac
case "$TAG" in *[!v0-9.]*) die "Unexpected release name: $TAG" ;; esac

# The 1.1.51 portable ZIP targets glibc 2.39. The distro builds support 2.35 and ARM64.
# Keep the original ZIP on compatible x64 systems so the existing updater remains available.
NATIVE_SHA=
if [ "$OS" = linux ]; then
  libc="$(getconf GNU_LIBC_VERSION 2>/dev/null || true)"
  minimum_glibc() {
    printf '%s\n' "$libc" | awk -v minor="$1" '$1 == "glibc" {split($2, v, "[.]"); ok=(v[1]>2 || (v[1]==2 && v[2]>=minor))} END {exit !ok}'
  }
  minimum_glibc 35 || die "Agent Garrett requires glibc 2.35 or later. For other Linux systems use Flatpak."
  if [ "$PLATFORM" = linux-arm64 ] || ! minimum_glibc 39; then
    case "$TAG-$PLATFORM" in
      v1.1.51-linux-x86_64) NATIVE_SHA=3a60c682739748c25435e7e97cf02319b9845e79647b2a740cfe5c416b213e4a ;;
      v1.1.51-linux-arm64) NATIVE_SHA=f63516dd726b9862d1991cb4a78686c289718a3834e801eeb026bb72bf63cf55 ;;
      v1.1.52-linux-x86_64) NATIVE_SHA=ae6025ac2ee3eb9f7dc5ee81939efa91d6e842349b488395493ae0a4368095a8 ;;
      v1.1.52-linux-arm64) NATIVE_SHA=7b07f559a0f52be5851ecdcdcbfbf4df4987bbfdfef1e8cb3f5433505c7ce3dd ;;
      v1.1.53-linux-x86_64) NATIVE_SHA=ec9b9b12e2db297372b468bb37c4ae2f005fe0ebe159257bce7ddf6116d7f90f ;;
      v1.1.53-linux-arm64) NATIVE_SHA=3e8a2cf1ee74233b7fbad39c3d795286dda627cb3afbb46f3fd514c6c3f84dd5 ;;
      v1.1.54-linux-x86_64) NATIVE_SHA=b0330fb3507790896c15c97659233fe965f24123075acee67c40944b2a596091 ;;
      v1.1.54-linux-arm64) NATIVE_SHA=b3f7fcdc40cd52dd8431da92710289eb1ddca36afe5083b1139521dea1985603 ;;
      v1.1.55-linux-x86_64) NATIVE_SHA=c60aab976f060a7f49778f2174e472ffea63aa5775c240f874dab4a0c796113d ;;
      v1.1.55-linux-arm64) NATIVE_SHA=8be23b57e2434ad85f22a563344c5fb6fe5c94b4556e5ccc1047d605e2aecb64 ;;
      v1.1.56-linux-x86_64) NATIVE_SHA=4da954493f6d0a64608d0a93a2510c14b8e85f4604a59da9562b1ec0095d5137 ;;
      v1.1.56-linux-arm64) NATIVE_SHA=d099c126214f81fd9f6be44573145f7ac4f49b4887b81eaac14d99e2266ad993 ;;
      v1.1.57-linux-x86_64) NATIVE_SHA=dfd13a4b87840686037b20a99fbb54926eb4b36fe631855549cfab1066707cee ;;
      v1.1.57-linux-arm64) NATIVE_SHA=5a4cf71d1fc6ab7ed8014c457c8a24d5470d703208126e5ab731c080f55c5502 ;;
      v1.1.58-linux-x86_64) NATIVE_SHA=1ec1a5b8e984f73a68dbab8404975952ce839a03689a68971a80414817716f76 ;;
      v1.1.58-linux-arm64) NATIVE_SHA=deeee7b594e98d74408095ef8c093f7615d540088311a7e9f8c8e9b1b91437f4 ;;
      v1.1.59-linux-x86_64) NATIVE_SHA=22f0efb9ff697383ccea67c31fd2ec3cbe33718b15e6591bc00c6fd194bebaf6 ;;
      v1.1.59-linux-arm64) NATIVE_SHA=db5ec18c6a0b1e17728758083dd730a9aa0453465c685ab1abf0e10dc50d8383 ;;
      v1.1.60-linux-x86_64) NATIVE_SHA=11583825037ba9927976551e4e6b216de08432dd2946e18873c7e7b495773ee2 ;;
      v1.1.60-linux-arm64) NATIVE_SHA=4a842402abfb24bd73f1c99a6e48ddd363891a26294e5bde495b49b7be4bd1cd ;;
      v1.1.61-linux-x86_64) NATIVE_SHA=7199da2520b6f9a51f3e04a091722224902ca10984c64fd3fddbe29093b4eda5 ;;
      v1.1.61-linux-arm64) NATIVE_SHA=1a4d6b0fed3bbf26fd6be48069068e0086e6c869fb1d0082dbba82b827eb8e5e ;;
      v1.1.62-linux-x86_64) NATIVE_SHA=99624389da923791ff3a262752260ca85c0636f6c5b48a3173108b8483daea9f ;;
      v1.1.62-linux-arm64) NATIVE_SHA=b4dd8c648f77d08dd16a5f4d482271cc1c5ef6eb3913daf7d6259506048f0118 ;;
      v1.1.63-linux-x86_64) NATIVE_SHA=52108dce04d34ced03309782933a0c977eb5c849590d9f0ced99408b9e4f3bb6 ;;
      v1.1.63-linux-arm64) NATIVE_SHA=f5144f8c5a286979f9d0509e55ba8ea77680f159f86d2a893413ba893a3e6005 ;;
      v1.1.64-linux-x86_64) NATIVE_SHA=ce405f3a758b8f2553848244e029ad28f9c935d57faeef7b002ada57fb832fbd ;;
      v1.1.64-linux-arm64) NATIVE_SHA=3ace165ca3acf866c5529793f21da929f832491dc87f478f5a4abc414304dee6 ;;
      v1.1.65-linux-x86_64) NATIVE_SHA=8bb01b38d7df0febc36c3ce97a211a13a38a7acffaef6bad16a5dcc6692d6c3e ;;
      v1.1.65-linux-arm64) NATIVE_SHA=a604878a4552883bf914d4b34cca3521293152cf3f0a084ef3c478900f50bd10 ;;
      v1.1.66-linux-x86_64) NATIVE_SHA=709e770940344a686d3a54a7e8e9fcac69eb062852c2921b2c9e64eb608e7475 ;;
      v1.1.66-linux-arm64) NATIVE_SHA=fe6f1abe9b96af9a19445f722cf45c8b6e29b248a0977e1cb45bbf81cbc55af9 ;;
      v1.1.67-linux-x86_64) NATIVE_SHA=db9456eba01490463d417d47d4a07d17781d03efbf145bfd18229f70868505c3 ;;
      v1.1.67-linux-arm64) NATIVE_SHA=1dc505e7a3cec51839b01977ff22005383d2486e62fbedc3105c64d24ad86d82 ;;
      v1.1.68-linux-x86_64) NATIVE_SHA=8b318bb796a4f8664887dac59bc458edf86ae6acceeadd918e0e78e39a3de84e ;;
      v1.1.68-linux-arm64) NATIVE_SHA=3e643106375918b4a9f1f69d1e78f268ab297d13695572e78f77f2854485ddac ;;
      v1.1.69-linux-x86_64) NATIVE_SHA=f9cd5a0a87cfbe5308de7cd4f29f2f234ded02dc61ab34c92b6906e5f8cd82b4 ;;
      v1.1.69-linux-arm64) NATIVE_SHA=a0ffa6372178df1086e85c3003997ea1a03fdc8e3597aa2abe4ceb2b38647e00 ;;
      v1.1.70-linux-x86_64) NATIVE_SHA=39ef039c21acf73b43e2cda9b8af143518717bc1f5b2b67746be95e31c7f2e0e ;;
      v1.1.70-linux-arm64) NATIVE_SHA=f8a5c66546e36d01e484314b33ad71a532b4e3c165c78f9e68b8156180be6bac ;;
      v1.1.71-linux-x86_64) NATIVE_SHA=1e6f3eff3b2cae8667557125d05e9995a11452f2321feb81ae4631395c142331 ;;
      v1.1.71-linux-arm64) NATIVE_SHA=e85d34d1fc2dcd69602f6b639afb38f7a823d108da00ab83c5e35d007a7ee0e3 ;;
      *) die "This installer has no verified build for $TAG and $PLATFORM. See https://gary23w.github.io/agent-garrett/#linux" ;;
    esac
  fi
fi
if [ -n "$NATIVE_SHA" ]; then
  command -v tar >/dev/null 2>&1 || die "tar is needed to unpack the Linux release."
  ARCHIVE="agent-garrett-${TAG#v}-$PLATFORM.tar.gz"
else
  ARCHIVE="agent-garrett-$TAG-$PLATFORM.zip"
fi
BASE="https://github.com/$REPO/releases/download/$TAG"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/garrett-install.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT INT TERM

echo "Downloading Agent Garrett $TAG..."
curl -fsSL -o "$WORK/$ARCHIVE" "$BASE/$ARCHIVE"
WANT="$NATIVE_SHA"
if [ -z "$WANT" ]; then
  curl -fsSL -o "$WORK/sums.txt" "$BASE/SHA256SUMS-$PLATFORM.txt"
  WANT="$(awk -v f="$ARCHIVE" '{ n=$2; sub(/^\*/, "", n); if (n == f) print tolower($1) }' "$WORK/sums.txt" | head -n 1)"
  [ -n "$WANT" ] || die "The release's checksum list has no entry for $ARCHIVE."
fi
GOT="$(sha256 "$WORK/$ARCHIVE")"
[ "$GOT" = "$WANT" ] || die "Checksum mismatch for $ARCHIVE. Expected $WANT, got $GOT. Nothing was installed."

mkdir "$WORK/x"
if [ -n "$NATIVE_SHA" ]; then
  tar -xzf "$WORK/$ARCHIVE" -C "$WORK/x" agent-garrett/lib/agent-garrett
  BUNDLE="$WORK/x/agent-garrett/lib/agent-garrett"
  # The distro payload is managed by this installer, without the portable updater.
  printf '%s\n' 'agent-garrett-script-v1' > "$BUNDLE/.agent-garrett-script"
  cat > "$BUNDLE/start" <<'LAUNCH'
#!/bin/sh
set -eu
cd "$(dirname "$0")"
exec ./garrett "$@"
LAUNCH
else
  if command -v unzip >/dev/null 2>&1; then unzip -q "$WORK/$ARCHIVE" -d "$WORK/x"
  elif command -v python3 >/dev/null 2>&1; then python3 -c 'import sys,zipfile; zipfile.ZipFile(sys.argv[1]).extractall(sys.argv[2])' "$WORK/$ARCHIVE" "$WORK/x"
  else die "unzip or python3 is needed to unpack the download."; fi
  BUNDLE="$WORK/x/agent-garrett-$TAG-$PLATFORM"
fi
[ -d "$BUNDLE" ] || die "The release archive is not laid out as expected."
if ! app_exe "$BUNDLE" >/dev/null || [ ! -f "$BUNDLE/bin/neuron" ]; then die "The release archive is missing the app."; fi

chmod +x "$BUNDLE/bin/neuron" "$(app_exe "$BUNDLE")"
reported="$("$(app_exe "$BUNDLE")" --build-version)" || die "The downloaded app cannot run on this computer. The existing installation is unchanged."
[ "$reported" = "${TAG#v}" ] || die "Unexpected version in $ARCHIVE. Nothing was installed."
mkdir -p "$DIR/bin"
# Use an explicit file list so reinstalling cannot overwrite a profile.
for item in garrett agent-garrett start start.cmd veil-install.txt .agent-garrett-script LICENSE README.txt bin/neuron; do
  if [ -f "$BUNDLE/$item" ]; then cp "$BUNDLE/$item" "$DIR/$item"; fi
done
if [ -n "$NATIVE_SHA" ]; then
  rm -f "$DIR/veil-install.txt"
else
  rm -f "$MARKER"
fi
EXE="$(app_exe "$DIR")"
[ "$(basename "$EXE")" = garrett ] && rm -f "$DIR/agent-garrett"
chmod +x "$EXE" "$DIR/bin/neuron" "$DIR/start" 2>/dev/null || true

if [ "$INTEGRATE" = 1 ]; then
  mkdir -p "$BIN"
  rm -f "$BIN/garrett"
  printf '#!/bin/sh\nexec "%s" "$@"\n' "$EXE" > "$BIN/garrett"
  chmod +x "$BIN/garrett"
  if [ "$OS" = linux ]; then
    mkdir -p "$(dirname "$DESKTOP")"
    printf '[Desktop Entry]\nType=Application\nName=Agent Garrett\nExec="%s"\nPath=%s\nTerminal=false\nCategories=Utility;Development;\n' "$EXE" "$DIR" > "$DESKTOP"
  else
    mkdir -p "$APP/Contents/MacOS"
    printf '#!/bin/sh\ncd "%s" && exec "%s" "$@"\n' "$DIR" "$EXE" > "$APP/Contents/MacOS/garrett"
    chmod +x "$APP/Contents/MacOS/garrett"
    cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleName</key><string>Agent Garrett</string>
<key>CFBundleDisplayName</key><string>Agent Garrett</string>
<key>CFBundleIdentifier</key><string>ca.garrettstimpson.agent.desktop</string>
<key>CFBundleExecutable</key><string>garrett</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>${TAG#v}</string>
<key>CFBundleVersion</key><string>${TAG#v}</string>
</dict></plist>
PLIST
  fi
fi

echo ""
echo "Installed Agent Garrett $reported in $DIR"
if [ "$INTEGRATE" = 1 ]; then
  if [ "$OS" = linux ]; then echo "Open it from your applications menu (Agent Garrett), or run: garrett"
  else echo "Open it from ~/Applications (Agent Garrett), or run: garrett"; fi
  case ":$PATH:" in
    *":$BIN:"*) ;;
    *) echo "To use the garrett command, add ~/.local/bin to your PATH:  export PATH=\"\$HOME/.local/bin:\$PATH\"" ;;
  esac
else
  echo "Run it: $EXE"
fi
echo 'Then choose "Sign in with Agent Garrett" in Settings.'
