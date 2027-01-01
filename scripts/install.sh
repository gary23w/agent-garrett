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
# A Linux computer with no desktop (a server, a single-board computer, a container) gets the server alone:
# the same folder and command, no window and no menu entry, and
#   service   garrett.service, a systemd user service that keeps the server running and starts it with the
#             computer. For that it asks systemd to keep your services running while you are logged out
#             (loginctl enable-linger), and leaves that on at removal: other services of yours may use it.
#   sentinel  one question at the end: let the sentinel watch this computer's programs
# From there everything is the garrett command: garrett login, garrett sentinel, garrett chat.
#
# Your data (chats, sign-in, settings) is the `data` folder inside the program folder. Installing over an
# existing install replaces the program files only. Uninstalling keeps `data` unless GARRETT_PURGE=1.
#
# Environment switches:
#   GARRETT_VERSION=v1.2.3     install that release instead of the latest
#   GARRETT_INSTALL_DIR=path   install somewhere else
#   GARRETT_NO_INTEGRATION=1   files only: no command, menu entry, app or service
#   GARRETT_SERVER=1           Linux: the server alone, also where there is a desktop     GARRETT_SERVER=0   the app
#   GARRETT_SENTINEL=pause|report|kill
#                              the server alone: switch the sentinel on in that mode without asking. Setting it
#                              is your consent: you own or manage this computer, and you authorize the sentinel
#                              to watch its running programs and connections and to act as that mode says
#   GARRETT_SENTINEL=off       do not ask
#   GARRETT_UNINSTALL=1        remove the install     GARRETT_PURGE=1   also delete `data`
set -eu

REPO="gary23w/agent-garrett"
DIR="${GARRETT_INSTALL_DIR:-$HOME/.local/share/garrett}"
BIN="$HOME/.local/bin"
DESKTOP="${XDG_DATA_HOME:-$HOME/.local/share}/applications/garrett.desktop"
APP="$HOME/Applications/Agent Garrett.app"
UNIT="${XDG_CONFIG_HOME:-$HOME/.config}/systemd/user/garrett.service"
SERVER_NOTE="$DIR/.agent-garrett-server"
INTEGRATE=1
[ "${GARRETT_NO_INTEGRATION:-}" = 1 ] && INTEGRATE=0

die() { echo "! $*" >&2; exit 1; }

case "${GARRETT_SERVER:-}" in ""|0|1) ;; *) die "GARRETT_SERVER is 1 or 0." ;; esac
case "${GARRETT_SENTINEL:-}" in ""|pause|report|kill|off) ;; *) die "GARRETT_SENTINEL is pause, report, kill or off." ;; esac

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
for item in garrett agent-garrett start start.cmd veil-install.txt .agent-garrett-script .agent-garrett-server LICENSE README.txt bin/neuron; do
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
owns_unit() {
  [ -f "$UNIT" ] && [ ! -L "$UNIT" ] && grep -Fxq "WorkingDirectory=$DIR" "$UNIT"
}
# systemd is running for this user and answers.
user_systemd() {
  command -v systemctl >/dev/null 2>&1 && systemctl --user show-environment >/dev/null 2>&1
}
remove_unit() {
  if user_systemd; then systemctl --user disable garrett.service >/dev/null 2>&1 || true; fi
  rm -f "$UNIT"
  if user_systemd; then systemctl --user daemon-reload >/dev/null 2>&1 || true; fi
}

# The server alone, or the desktop app. An install keeps its kind until GARRETT_SERVER says otherwise;
# a new one is the server alone where no desktop is running.
KIND=desktop
if [ "$OS" = linux ]; then
  case "${GARRETT_SERVER:-}" in
    1) KIND=server ;;
    0) ;;
    *) if [ "$owned" = 1 ]; then
         if [ -f "$SERVER_NOTE" ] && [ ! -L "$SERVER_NOTE" ]; then KIND=server; fi
       elif [ -z "${DISPLAY:-}" ] && [ -z "${WAYLAND_DISPLAY:-}" ]; then
         KIND=server
       fi ;;
  esac
elif [ "${GARRETT_SERVER:-}" = 1 ]; then
  die "GARRETT_SERVER=1 is for Linux."
fi

WORK=
RESTART=0
finish() {
  if [ -n "$WORK" ]; then rm -rf "$WORK"; fi
  # A change that did not happen leaves the service as it was found: running.
  if [ "$RESTART" = 1 ]; then systemctl --user start garrett.service >/dev/null 2>&1 || true; fi
}
trap finish EXIT
trap 'exit 1' INT TERM HUP

EXISTING="$(app_exe "$DIR" 2>/dev/null)" || EXISTING=
# Removing a server: switch the sentinel off first, while its server still answers, so every program it
# paused continues. A stopped server has no sentinel running.
if [ "${GARRETT_UNINSTALL:-}" = 1 ] && [ "$owned" = 1 ] && [ -f "$SERVER_NOTE" ] && [ -n "$EXISTING" ] &&
   command -v pgrep >/dev/null 2>&1 && pgrep -f "^$EXISTING" >/dev/null 2>&1 &&
   "$EXISTING" help 2>/dev/null | grep -q 'sentinel off'; then
  "$EXISTING" sentinel off >/dev/null 2>&1 || true
fi
# This installer's own service is stopped for the change.
if [ "$OS" = linux ] && [ "$INTEGRATE" = 1 ] && owns_unit && user_systemd && systemctl --user is-active --quiet garrett.service; then
  systemctl --user stop garrett.service >/dev/null 2>&1 || true
  [ "${GARRETT_UNINSTALL:-}" = 1 ] || RESTART=1
fi
if [ -n "$EXISTING" ] && command -v pgrep >/dev/null 2>&1 && pgrep -f "^$EXISTING" >/dev/null 2>&1; then
  if [ -f "$SERVER_NOTE" ]; then
    die "Agent Garrett is running from $DIR. Stop it (pkill -f '^$EXISTING'), then run this again."
  fi
  die "Agent Garrett is running from $DIR. Quit it, then run this again."
fi
if [ "${GARRETT_UNINSTALL:-}" = 1 ]; then
  if [ "$owned" = 1 ]; then
    rm -f "$MARKER" "$SERVER_NOTE" "$DIR/garrett" "$DIR/agent-garrett" "$DIR/start" "$DIR/start.cmd" "$DIR/veil-install.txt" "$DIR/LICENSE" "$DIR/README.txt" "$DIR/bin/neuron"
    rmdir "$DIR/bin" 2>/dev/null || true
    if [ "${GARRETT_PURGE:-}" = 1 ]; then rm -rf "$DIR/data"; fi
    rmdir "$DIR" 2>/dev/null || true
  fi
  if [ "$INTEGRATE" = 1 ]; then
    if owns_launcher "$BIN/garrett"; then rm -f "$BIN/garrett"; fi
    if [ "$OS" = linux ] && owns_desktop; then rm -f "$DESKTOP"; fi
    if [ "$OS" = linux ] && owns_unit; then remove_unit; fi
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
  if [ "$KIND" = desktop ] && [ "$OS" = linux ] && { [ -e "$DESKTOP" ] || [ -L "$DESKTOP" ]; } && ! owns_desktop; then
    die "A different launcher is installed at $DESKTOP."
  fi
  if [ "$KIND" = server ] && { [ -e "$UNIT" ] || [ -L "$UNIT" ]; } && ! owns_unit; then
    die "A different service is installed at $UNIT."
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
  if [ "$KIND" = server ]; then
    minimum_glibc 35 || die "The Agent Garrett server needs glibc 2.35 or later. This computer has ${libc:-another C library}."
  fi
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
      v1.1.72-linux-x86_64) NATIVE_SHA=689d5aee8687f349fc59fbdbfe5400fe3a8c683f30f7ce9cb135a44d32a46e29 ;;
      v1.1.72-linux-arm64) NATIVE_SHA=783ad04b4ad473e43f7db7f2a71ff56df25e1ee7cc8ee5cb9fb7c702d959537b ;;
      v1.1.73-linux-x86_64) NATIVE_SHA=f2da074a1990439e423bcc3621c745f5f1871b24984e70bf5ec51f2221389a5d ;;
      v1.1.73-linux-arm64) NATIVE_SHA=bb31316917dc011d44f940bef24aee5060f2d2a4a4621f8daa0dbb4113a19c0f ;;
      v1.1.74-linux-x86_64) NATIVE_SHA=6107a94ce2d60c51df197c8160ac28e2bb94c5863cd50b4528863248dfbbbefe ;;
      v1.1.74-linux-arm64) NATIVE_SHA=d31e2351b0d7a31cdec177a5b141d14c1b05564bdc10ea11284a41aebc4fc128 ;;
      v1.1.75-linux-x86_64) NATIVE_SHA=e51e9e0017014e1e6c49d4a241996e84141d3e140c80955c3cd38d502450a60c ;;
      v1.1.75-linux-arm64) NATIVE_SHA=eda2f66b1ce48b62eb0cf698709baa75195d87bcc4b74f39cd97f9b71c58fede ;;
      v1.1.76-linux-x86_64) NATIVE_SHA=40dd5f7180be03a984fa6142b3c5475df3e2203ad4e1528049ce39a1b9706988 ;;
      v1.1.76-linux-arm64) NATIVE_SHA=44ccaa31ae5119db1bb11b2e1deaf48b1ae90b6dc40d4e39cc4468065999252c ;;
      v1.1.77-linux-x86_64) NATIVE_SHA=364a8f10d457bdcf955811beb6e97cac229231a9e13c8737cfe6504a0521ebae ;;
      v1.1.77-linux-arm64) NATIVE_SHA=ce5ae0e2c43078d61be3e7ba852c49f34bbe7baff1891862f4cb10f58646e614 ;;
      v1.1.78-linux-x86_64) NATIVE_SHA=e9d5a896f0b1ba579f1fa0747c7e4bdda64c38a8d530eecb361e23d172721211 ;;
      v1.1.78-linux-arm64) NATIVE_SHA=d3b4047d0361be52890e79ecc6447ae41261a285518a099118ab102e7902dee9 ;;
      v1.1.79-linux-x86_64) NATIVE_SHA=7f085d930108f5eb1ebb96bf33236112089933b13b048cb3cab0735a677de5bb ;;
      v1.1.79-linux-arm64) NATIVE_SHA=915b4232d3e6278d39e9d9cdc1087bbad36c1ae6d89cb915f704f9f1ce175c5d ;;
      v1.1.80-linux-x86_64) NATIVE_SHA=18a5452285a0b53f22065f65004adfa0d8a7ac363bde941c396182a83de14135 ;;
      v1.1.80-linux-arm64) NATIVE_SHA=8cfc9842974521daa002254fb1816bd2e6b3c390b3604fbb2db2d7080b1df21f ;;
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

# The checksum the release's list names for a file.
listed() {
  awk -v f="$1" '{ n=$2; sub(/^\*/, "", n); if (n == f) print tolower($1) }' "$WORK/sums.txt" | head -n 1
}

echo "Downloading Agent Garrett $TAG..."
curl -fsSL -o "$WORK/$ARCHIVE" "$BASE/$ARCHIVE"
if [ -z "$NATIVE_SHA" ] || [ "$KIND" = server ]; then
  curl -fsSL -o "$WORK/sums.txt" "$BASE/SHA256SUMS-$PLATFORM.txt"
fi
WANT="$NATIVE_SHA"
if [ -z "$WANT" ]; then
  WANT="$(listed "$ARCHIVE")"
  [ -n "$WANT" ] || die "The release's checksum list has no entry for $ARCHIVE."
fi
GOT="$(sha256 "$WORK/$ARCHIVE")"
[ "$GOT" = "$WANT" ] || die "Checksum mismatch for $ARCHIVE. Expected $WANT, got $GOT. Nothing was installed."
if [ "$KIND" = server ]; then
  # The server program is its own release file. The neuron beside it comes from the archive above.
  SERVER_FILE="agent-garrett-server-$TAG-$PLATFORM"
  WANT="$(listed "$SERVER_FILE")"
  [ -n "$WANT" ] || die "Release $TAG has no server-only build for $PLATFORM."
  curl -fsSL -o "$WORK/$SERVER_FILE" "$BASE/$SERVER_FILE"
  GOT="$(sha256 "$WORK/$SERVER_FILE")"
  [ "$GOT" = "$WANT" ] || die "Checksum mismatch for $SERVER_FILE. Expected $WANT, got $GOT. Nothing was installed."
fi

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
if [ "$KIND" = server ]; then
  # The server takes the app's place. This installer updates it: the app's own updater is not in it.
  rm -f "$BUNDLE/agent-garrett" "$BUNDLE/start.cmd" "$BUNDLE/veil-install.txt" "$BUNDLE/README.txt"
  cp "$WORK/$SERVER_FILE" "$BUNDLE/garrett"
  printf '%s\n' 'agent-garrett-script-v1' > "$BUNDLE/.agent-garrett-script"
  printf '%s\n' 'agent-garrett-server-v1' > "$BUNDLE/.agent-garrett-server"
  printf '#!/bin/sh\nset -eu\ncd "$(dirname "$0")"\nexec ./garrett --server-only "$@"\n' > "$BUNDLE/start"
fi

chmod +x "$BUNDLE/bin/neuron" "$(app_exe "$BUNDLE")"
reported="$("$(app_exe "$BUNDLE")" --build-version)" || die "The downloaded app cannot run on this computer. The existing installation is unchanged."
[ "$reported" = "${TAG#v}" ] || die "Unexpected version in $ARCHIVE. Nothing was installed."
mkdir -p "$DIR/bin"
# Use an explicit file list so reinstalling cannot overwrite a profile.
for item in garrett agent-garrett start start.cmd veil-install.txt .agent-garrett-script .agent-garrett-server LICENSE README.txt bin/neuron; do
  if [ -f "$BUNDLE/$item" ]; then cp "$BUNDLE/$item" "$DIR/$item"; fi
done
if [ "$KIND" = server ]; then
  rm -f "$DIR/veil-install.txt" "$DIR/start.cmd" "$DIR/README.txt"
else
  rm -f "$SERVER_NOTE"
  if [ -n "$NATIVE_SHA" ]; then rm -f "$DIR/veil-install.txt"; else rm -f "$MARKER"; fi
fi
EXE="$(app_exe "$DIR")"
[ "$(basename "$EXE")" = garrett ] && rm -f "$DIR/agent-garrett"
chmod +x "$EXE" "$DIR/bin/neuron" "$DIR/start" 2>/dev/null || true
SERVICE_ON=0
LINGER=0

if [ "$INTEGRATE" = 1 ]; then
  mkdir -p "$BIN"
  rm -f "$BIN/garrett"
  printf '#!/bin/sh\nexec "%s" "$@"\n' "$EXE" > "$BIN/garrett"
  chmod +x "$BIN/garrett"
  if [ "$KIND" = server ]; then
    if owns_desktop; then rm -f "$DESKTOP"; fi # it was the desktop app before
    if user_systemd; then
      mkdir -p "$(dirname "$UNIT")"
      # KillMode=mixed: a stop asks the server alone, which stops its own sentinel and lets go of what it paused.
      cat > "$UNIT" <<SERVICE
[Unit]
Description=Agent Garrett server
After=network-online.target
Wants=network-online.target

[Service]
ExecStart="$EXE" --server-only
WorkingDirectory=$DIR
Restart=on-failure
RestartSec=5
KillMode=mixed

[Install]
WantedBy=default.target
SERVICE
      systemctl --user daemon-reload >/dev/null 2>&1 || true
      if systemctl --user enable garrett.service >/dev/null 2>&1 && systemctl --user restart garrett.service >/dev/null 2>&1; then
        SERVICE_ON=1
        RESTART=0
        # Without this the user's services stop at logout and start at login, not with the computer.
        if command -v loginctl >/dev/null 2>&1 && loginctl enable-linger "$(id -un)" >/dev/null 2>&1; then LINGER=1; fi
      fi
    fi
  elif [ "$OS" = linux ]; then
    if owns_unit; then remove_unit; RESTART=0; fi # it was the server alone before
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

if [ "$KIND" = server ]; then
  # What this release's command line can do: an older one has no splash and no sentinel commands.
  HELP="$("$EXE" help 2>/dev/null || true)"
  can() { printf '%s\n' "$HELP" | grep -q "^  $1"; }
  if [ -t 1 ] && can 'splash'; then "$EXE" splash || true; fi
  echo ""
  echo "Installed the Agent Garrett server $reported in $DIR"
  if [ "$INTEGRATE" = 0 ]; then
    echo "Run it: $EXE --server-only"
    exit 0
  fi
  if [ "$SERVICE_ON" = 1 ]; then
    echo "It runs as the service garrett.service (systemctl --user status garrett)."
    if [ "$LINGER" = 1 ]; then echo "It starts with this computer and keeps running while you are logged out."
    else echo "It starts when you log in. To start it with the computer: sudo loginctl enable-linger $(id -un)"; fi
    # Wait for it to answer, so the first command below talks to the service and starts no second server.
    tries=0
    while [ "$tries" -lt 20 ] && ! curl -fs -o /dev/null --max-time 2 "http://127.0.0.1:${NL_PORT:-8787}/api/v1/health"; do
      tries=$((tries + 1)); sleep 1
    done
  else
    echo "No systemd user service could be set up here, so nothing starts it with the computer."
    echo "Any garrett command starts it for now. To keep it running, have your service manager run:"
    echo "  $EXE --server-only"
  fi
  if can 'sentinel on'; then
    case "${GARRETT_SENTINEL:-}" in
      off) ;;
      pause|report|kill)
        "$EXE" sentinel on --mode "$GARRETT_SENTINEL" --yes || echo "The sentinel is not on. Try again: garrett sentinel on" ;;
      *)
        # The script itself may be arriving on standard input (curl | sh): ask at the terminal.
        if [ -t 1 ] && (exec < /dev/tty) 2>/dev/null; then
          echo ""
          "$EXE" sentinel on < /dev/tty || echo "The sentinel is not on. Switch it on any time: garrett sentinel on"
        else
          echo "The sentinel is not on. Switch it on: garrett sentinel on"
        fi ;;
    esac
  fi
  echo ""
  if can 'login'; then echo "Sign in to Agent Garrett:  garrett login"; fi
  echo "Everything it can do:      garrett help"
  case ":$PATH:" in
    *":$BIN:"*) ;;
    *) echo "To use the garrett command, add ~/.local/bin to your PATH:  export PATH=\"\$HOME/.local/bin:\$PATH\"" ;;
  esac
  exit 0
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
