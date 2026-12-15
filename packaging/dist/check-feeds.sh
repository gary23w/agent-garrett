#!/usr/bin/env bash
# Local release gate. Only the three disposable containers change a system package database.
set -euo pipefail
trap 'echo "Feed check failed at line $LINENO" >&2' ERR
export LC_ALL=C.UTF-8
phase=$1
version=$2
ship=$3
checkout=$4
site="$checkout/public"
origin=https://linux.garrettstimpson.ca
app=io.github.gary23w.AgentGarrett
[[ $version =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]
[[ $phase == prepare || $phase == verify ]]

# Use the same WSL packaging tools as the signer, or the host's installed tools.
tools=$5
if [[ -n $tools ]]; then
    export PATH="$tools/release-utils/usrroot/usr/bin:$tools/tools/usrroot/usr/bin:$PATH"
    export LD_LIBRARY_PATH="$tools/release-utils/usrroot/usr/lib/x86_64-linux-gnu:$tools/tools/usrroot/usr/lib/x86_64-linux-gnu"
    export RPM_CONFIGDIR="$tools/tools/usrroot/usr/lib/rpm"
fi

# Pin the test clients independently of the version under test.
debian=buildpack-deps@sha256:47829a8a72a39ce95fd43d0676572a3e6b7488caa2d6cadae9fe90b0ff77e755
fedora=fedora@sha256:a7d72ba2745b100a3351087472e5ee7b2450af7cf331e7673007e3817612839c
arch=archlinux@sha256:41533ff3bb032b592d715e3b9cb77853bb2135778af096eb618cec6e80eac08c
if [[ $phase == prepare ]]; then
    for program in gpgv rpmkeys flatpak ostree docker; do command -v "$program" >/dev/null; done
    docker version --format '{{.Server.Version}}' >/dev/null
    for image in "$debian" "$fedora" "$arch"; do
        docker image inspect "$image" >/dev/null 2>&1 || docker pull "$image"
    done
    python3 "$checkout/stage-feeds.py" "$version" "$ship/assets" "$ship/stage"
else
    # The companion rebuilds the expected file set and hashes every public HTTPS response.
    python3 "$checkout/stage-feeds.py" "$version" "$ship/assets" "$ship/stage" --verify-live
fi

tmp=$(mktemp -d /tmp/agent-garrett-feeds.XXXXXXXX)
trap 'rm -rf -- "$tmp"' EXIT
mkdir -m 700 "$tmp"/{cache,home,config,user,data,runtime,system,rpmdb}
export HOME="$tmp/home" XDG_CACHE_HOME="$tmp/cache" XDG_CONFIG_HOME="$tmp/config" XDG_DATA_HOME="$tmp/data"
export XDG_RUNTIME_DIR="$tmp/runtime" FLATPAK_USER_DIR="$tmp/user" FLATPAK_SYSTEM_DIR="$tmp/system"
export XDG_DATA_DIRS=/usr/share GIO_USE_VFS=local
key="$site/agent-garrett-linux.asc"
if [[ $phase == prepare ]]; then
    gpg --batch --dearmor < "$key" > "$tmp/keyring.gpg"
    sums="$ship/assets/SHA256SUMS-packages-v$version.txt"
    gpgv --keyring "$tmp/keyring.gpg" "$sums.asc" "$sums"
    rpmkeys --dbpath "$tmp/rpmdb" --import "$key"
    for cpu in x86_64 aarch64; do
        rpmkeys --dbpath "$tmp/rpmdb" --checksig -v "$site/rpm/agent-garrett-$version-1.$cpu.rpm" \
          | grep -E 'Signature.*: OK|signature.*: OK'
    done
    # Test the signed catalog and commits locally before any traffic moves.
    flatpak --user remote-add --gpg-import="$tmp/keyring.gpg" agent-garrett "file://$site/flatpak"
else
    flatpak --user remote-add --from agent-garrett "$origin/agent-garrett.flatpakrepo"
fi

for cpu in x86_64 aarch64; do
    flatpak --user update --appstream --arch="$cpu" agent-garrett >/dev/null
    flatpak --user search --arch="$cpu" --columns=application,version,remotes Garrett |
        awk -v id="$app" -v v="$version" '$1 == id && $2 == v && $3 == "agent-garrett" { ok=1 } END { exit !ok }'
    flatpak --user install -y --noninteractive --no-related --no-deps --arch="$cpu" agent-garrett "$app" >/dev/null
    test "$(flatpak --user info --show-commit --arch="$cpu" "$app")" = \
        "$(cat "$site/flatpak/refs/heads/app/$app/$cpu/stable")"
    echo "PASS Flatpak $version $cpu catalog and signed app commit"
done
ostree --repo="$tmp/user/repo" remote summary agent-garrett | grep -F 'Good signature'
if [[ $phase == prepare ]]; then exit 0; fi

# Use the verified key independently for RPM payloads and the repository metadata.
unset LD_LIBRARY_PATH RPM_CONFIGDIR
check_client() {
    local sha
    sha=$(sha256sum "$site/$2" | cut -d ' ' -f1)
    docker run --rm --pull=never -i "$1" bash -euo pipefail -s -- "$version" "$origin" "$sha" \
        "$(sha256sum "$key" | cut -d ' ' -f1)"
}

check_client "$debian" agent-garrett.sources <<'DEBIAN'
cd /tmp
curl -fsS --retry 2 --max-time 30 "$2/agent-garrett.sources" -o agent-garrett.sources
echo "$3  agent-garrett.sources" | sha256sum -c -
install -m 0644 agent-garrett.sources /etc/apt/sources.list.d/
dpkg --add-architecture arm64
opts=(-o Dir::Etc::sourcelist=/etc/apt/sources.list.d/agent-garrett.sources -o Dir::Etc::sourceparts=- -o Acquire::Retries=2 -o APT::Update::Error-Mode=any)
apt-get "${opts[@]}" update
for cpu in amd64 arm64; do
    apt-cache "${opts[@]}" policy "agent-garrett:$cpu" | grep -Fx "  Candidate: $1"
    apt-get "${opts[@]}" download "agent-garrett:$cpu"
    pkg="agent-garrett_${1}_$cpu.deb"
    test "$(dpkg-deb -f "$pkg" Version)" = "$1"
    test "$(dpkg-deb -f "$pkg" Architecture)" = "$cpu"
    echo "PASS APT $1 $cpu"
done
DEBIAN

check_client "$fedora" agent-garrett.repo <<'FEDORA'
cd /tmp
curl -fsS --retry 2 --max-time 30 "$2/agent-garrett.repo" -o agent-garrett.repo
echo "$3  agent-garrett.repo" | sha256sum -c -
install -m 0644 agent-garrett.repo /etc/yum.repos.d/
curl -fsS --retry 2 --max-time 30 "$2/agent-garrett-linux.asc" -o release.asc
echo "$4  release.asc" | sha256sum -c -
rpmkeys --import release.asc
for cpu in x86_64 aarch64; do
    opts=(-y --repo=agent-garrett --forcearch="$cpu")
    dnf "${opts[@]}" --refresh repoquery --queryformat '%{name} %{version}-%{release} %{arch}\n' agent-garrett | grep -Fx "agent-garrett $1-1 $cpu"
    dnf "${opts[@]}" download "agent-garrett.$cpu"
    pkg="agent-garrett-$1-1.$cpu.rpm"
    rpmkeys --checksig -v "$pkg" | grep -i 'signature.*: OK'
    test "$(rpm -qp --qf '%{version}-%{release} %{arch}' "$pkg")" = "$1-1 $cpu"
    echo "PASS RPM $1 $cpu"
done
FEDORA

check_client "$arch" agent-garrett-linux.asc <<'ARCH'
cd /tmp
curl -fsS --retry 2 --max-time 30 "$2/agent-garrett-linux.asc" -o release.asc
echo "$3  release.asc" | sha256sum -c -
pacman-key --init
pacman-key --add release.asc
pacman-key --lsign-key E6A21C1CF0EBAA4E35ED1F6912B6DBA030A69177
for cpu in x86_64 aarch64; do
    mkdir -p "$cpu"/{db,cache}
    cat > "$cpu/pacman.conf" <<CONFIG
[options]
Architecture = $cpu
DBPath = /tmp/$cpu/db
CacheDir = /tmp/$cpu/cache
[agent-garrett]
SigLevel = Required
Server = $2/arch/\$arch
CONFIG
    pacman --config="$cpu/pacman.conf" -Syy
    pacman --config="$cpu/pacman.conf" --noconfirm -Swdd agent-garrett/agent-garrett-bin
    test -s "$cpu/cache/agent-garrett-bin-$1-1-$cpu.pkg.tar.zst"
    echo "PASS pacman $1 $cpu"
done
ARCH
