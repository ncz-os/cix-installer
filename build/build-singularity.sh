#!/bin/bash
# build-singularity.sh — reproducible build of the NCZ-OS Singularity Desktop
# payload (/opt/singularity) for the host's architecture: arm64 (CIX Sky1) and
# amd64 are both built natively; the .deb step selects the arch that matches.
#
# NCZ-OS 26.10 "Cygnus" ships Singularity Desktop (labwc/wlroots, GTK4/Vala,
# GLES on CIX libmali) as THE desktop, replacing XFCE/X11. This script produces
# the canonical, rebuildable `singularity-opt.tgz` artifact that
# post-install/20-desktop.sh extracts to /opt/singularity at desktop-layer bake
# time. Without this the tarball is a one-off; with it, the payload is
# reproducible from upstream sources.
#
# METHOD (matches the Sky1 bring-up build, docs/upstream/singularity/):
#   1. debian:<codename> container for this host's arch, matching release.conf
#      (native on any arm64 or amd64 host with docker/podman).
#   2. clone singularityos-lab/singularity-desktop --recursive.
#   3. build the `vetro` Go host tool (UI transpiler) and put it on PATH.
#   4. meson setup --prefix=/opt/singularity --libdir=lib ; ninja ; meson install
#      to a DESTDIR stage (top project + bundled labwc/wlroots).
#   5. tar the staged /opt/singularity tree -> out/singularity-opt.tgz.
#
# The tarball extracts to `opt/singularity/...` so `tar -C / -xzf` lands it at
# /opt/singularity (it touches ONLY /opt/singularity — never /lib — so it is
# safe on a live rootfs, unlike a full rootfs/module tarball).
#
# USAGE (on an arm64 build host):
#   ./build/build-singularity.sh
#   ./build/build-singularity.sh --push   # also stage on the artifact store
#     (destination [user@]host:/dir from NCZ_SINGULARITY_STAGE_DEST or
#      ~/.config/ncz/singularity-stage-dest; optional password auth via NCZ_STORE_PASS)
#
# Outputs:
#   $OUT/singularity-opt.tgz   (default: ./build/sinty-out/singularity-opt.tgz)
set -euo pipefail

# ---- config ----------------------------------------------------------------
REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
# The payload must link against the same distribution ABI as the installed
# system.  In particular Forky exposes libsodium.so.26, while an Ubuntu-built
# payload requires libsodium.so.23.
if [ -r "$REPO_ROOT/release.conf" ]; then
    # shellcheck source=../release.conf
    . "$REPO_ROOT/release.conf"
fi
# RULE (2026-08-17): NCZ-OS packages are NEVER built on Ubuntu.
# The payload is linked against the base it will RUN on. Forky exposes
# libsodium.so.26; an Ubuntu-built payload wants libsodium.so.23, so an
# Ubuntu build produces a package that cannot load on the shipped system.
# The base is taken from release.conf and pinned to the CODENAME, not the
# moving "testing" alias -- when forky is released, "testing" silently
# becomes the next suite and the payload would be built against the wrong
# libraries with no error.
METADATA_SEARCH_DEV="libtracker-sparql-3.0-dev"
DEFAULT_IMAGE="debian:${NCZ_BASE_CODENAME:-forky}"
IMAGE="${SINGULARITY_IMAGE:-$DEFAULT_IMAGE}"

case "$IMAGE" in
    ubuntu*|*/ubuntu*)
        echo "ERROR: refusing to build an NCZ-OS package on Ubuntu ($IMAGE)." >&2
        echo "       The payload must be linked against the base it runs on;" >&2
        echo "       Forky has libsodium.so.26, Ubuntu has libsodium.so.23." >&2
        exit 1
        ;;
esac
CONTAINER_NETWORK="${SINGULARITY_CONTAINER_NETWORK:-host}"
# UPSTREAM PINS (2026-10-06). Every upstream repository this build clones --
# the singularity-desktop superproject, each of its submodules, vetro, the
# boot splash and iride -- is checked out at the exact commit in
# assets/singularity/upstream-pins.tsv, through build/singularity-pins.sh.
# Until then the superproject was taken from master and every submodule was
# re-pinned to its tracked branch head on every run, so a stage-1 rebuild of
# a release was a build of whatever upstream had pushed that hour: the r199
# respin broke the same day because libsingularity f3d0f49 (15:01Z) no longer
# took our patch queue. A repository with no pin FAILS the build with its
# path named; nothing falls back to a branch head.
#
# NCZ_SINGULARITY_TRACK_HEAD=1 is the explicit opt-in to the old behaviour
# (superproject at SINGULARITY_REF, default master; submodules at their
# tracked branch heads), for evaluating an upstream bump before pinning it.
# Its output is not reproducible and says so.
PINS_FILE="${NCZ_SINGULARITY_PINS:-$REPO_ROOT/assets/singularity/upstream-pins.tsv}"
TRACK_HEAD="${NCZ_SINGULARITY_TRACK_HEAD:-0}"
SRC_REPO="${SINGULARITY_REPO:-https://github.com/singularityos-lab/singularity-desktop}"
if [ "$TRACK_HEAD" = 1 ]; then
    SRC_REF="${SINGULARITY_REF:-master}"
else
    if [ -n "${SINGULARITY_REF:-}" ]; then
        echo "ERROR: SINGULARITY_REF=$SINGULARITY_REF is not honoured in a pinned build." >&2
        echo "       Change the '.' row of $PINS_FILE, or set NCZ_SINGULARITY_TRACK_HEAD=1" >&2
        echo "       for an explicitly unpinned evaluation build." >&2
        exit 1
    fi
    NCZ_SINGULARITY_PINS="$PINS_FILE" bash "$REPO_ROOT/build/singularity-pins.sh" validate || {
        echo "ERROR: Singularity upstream pins are missing or invalid -- refusing to build from moving branch heads" >&2
        exit 1
    }
    SRC_REF="$(NCZ_SINGULARITY_PINS="$PINS_FILE" bash "$REPO_ROOT/build/singularity-pins.sh" sha .)" || exit 1
    # Mirror the pinned repos on the host BEFORE the container starts: the
    # container has no ssh credentials, so ssh:// pin rows are served from
    # the pin cache. Both steps are HARD failures: a pinned build must not
    # proceed without its pinned bytes (no fallback to branch heads exists),
    # and a container that cannot reach a URL fails late and expensively --
    # fail loud here instead, naming the URL (2026-11-13 lane A 07:0xZ).
    NCZ_SINGULARITY_PINS="$PINS_FILE" bash "$REPO_ROOT/build/singularity-pins.sh" reachable || {
        echo "ERROR: the build container cannot reach every pinned URL (rows above)." >&2
        echo "       Fix network access or the pin row, then re-run." >&2
        exit 1
    }
    NCZ_SINGULARITY_PINS="$PINS_FILE" bash "$REPO_ROOT/build/singularity-pins.sh" fetch-cache || {
        echo "ERROR: singularity pin cache refresh failed (rows above) -- a pinned build" >&2
        echo "       cannot proceed without its pinned commits. Fix network access or the" >&2
        echo "       pin row, then re-run. No fallback to branch heads is allowed." >&2
        exit 1
    }
    # Compute the cache location ONCE here and pass it explicitly to the
    # container (mounted read-only at /ncz-pin-cache): the far side must
    # never derive it from the tree layout.
    PIN_CACHE_HOST="$(NCZ_SINGULARITY_PINS="$PINS_FILE" bash "$REPO_ROOT/build/singularity-pins.sh" cache-path)" || exit 1
    [ -d "$PIN_CACHE_HOST" ] || { echo "ERROR: pin cache $PIN_CACHE_HOST missing after fetch-cache" >&2; exit 1; }
fi
# Optional checked-out superproject.  This is intentionally explicit: local
# NCZ fixes must never be mistaken for an upstream main build.
SRC_DIR="${SINGULARITY_SOURCE_DIR:-}"
VETRO_REPO="${VETRO_REPO:-https://github.com/singularityos-lab/vetro}"
PREFIX="/opt/singularity"
OUT="${OUT:-$(cd "$(dirname "$0")/.." && pwd)/build/sinty-out}"
# Host-owned container workspace. Inside the container /work holds the clone,
# the meson build tree, and DESTDIR staging; nothing inside the container
# must live on copy-on-write overlay scratch, because a hard kill of the
# container would erase it and a slow host would deadlock on overlay churn.
# NCZ_SINGULARITY_WORK_DIR overrides for build hosts that prefer a different
# mount; the default sits inside $OUT so every build owns its workspace
# (a shared $HOME/Projects/work can be written into by two parallel builds
# racing on the same /work bind). Do NOT delete a pre-existing workspace
# the caller did not ask us to create -- the actual native task uses
# its own task/work, not this default.
WORK_DIR="${NCZ_SINGULARITY_WORK_DIR:-$OUT/work}"
. "$(cd "$(dirname "$0")" && pwd)/lib/ncz-site.sh"
# Hard guard: refuse to start a build whose workspace would land on tmpfs,
# ramfs, or any overlay/aufs scratch. The workspace MUST exist before
# findmnt is consulted (otherwise findmnt walks up the parent path and
# reports the nearest mounted ancestor -- which can silently be the host
# root or something we never intended). A failed findmnt OR an empty
# successful probe OR a tmpfs/ramfs/overlay/aufs/fuse-overlayfs backing
# is a hard failure with the offending mount, before any apt fetch. Real
# disk filesystems (btrfs, ext4, xfs, zfs, f2fs, ...) are accepted. The
# guard itself lives in lib/ncz-work-dir-guard.sh so apt-sim-tests.sh can
# exercise the EXACT same policy without copying the case statement.
. "$(cd "$(dirname "$0")" && pwd)/lib/ncz-work-dir-guard.sh"
ncz_work_dir_guard "$WORK_DIR" || exit 1
ncz_work_dir_guard "$WORK_DIR/caches/go" || exit 1
ncz_work_dir_guard "$WORK_DIR/caches/go-build" || exit 1
ncz_work_dir_guard "$WORK_DIR/caches/go/pkg/mod" || exit 1
ncz_work_dir_guard "$WORK_DIR/caches/xdg" || exit 1
ncz_work_dir_guard "$WORK_DIR/tmp" || exit 1
mkdir -p "$WORK_DIR/tmp"
# Container TMPDIR is on the host-owned bind (not overlay /tmp), so any
# process the helper spawns that respawns apt or writes scratch state
# sees the same backing store the rest of the build is using.
export NCZ_SINGULARITY_TMPDIR="$WORK_DIR/tmp"
. "$(cd "$(dirname "$0")" && pwd)/lib/ncz-site.sh"
PUSH_STORE=0
case "${1:-}" in --push|--push-argonas) PUSH_STORE=1 ;; esac
STAGE_DEST="$(ncz_site_value NCZ_SINGULARITY_STAGE_DEST singularity-stage-dest)"
if [ "$PUSH_STORE" = 1 ] && [ -z "$STAGE_DEST" ]; then
    echo "ERROR: --push needs NCZ_SINGULARITY_STAGE_DEST (or ~/.config/ncz/singularity-stage-dest) = [user@]host:/dir" >&2
    exit 2
fi

# Container engine: prefer docker, fall back to podman.
CE="$(command -v docker || command -v podman || true)"
[ -n "$CE" ] || { echo "ERROR: need docker or podman on the build host" >&2; exit 1; }
[ -z "$SRC_DIR" ] || [ -d "$SRC_DIR" ] || {
    echo "ERROR: SINGULARITY_SOURCE_DIR is not a directory: $SRC_DIR" >&2
    exit 1
}

# The container is debian:<codename> for the HOST's architecture, and the payload is
# built natively for it (no cross, no emulation). Both arches are supported: the
# amd64 payload was first built on an amd64 build host on 2026-11-06 (10236/10236 targets), and
# build-singularity-deb.sh takes NCZ_SINGULARITY_ARCH so the .deb always matches the
# tarball it packages. The only requirement is that the payload arch equals the arch
# of the image it is baked into -- a mismatched tarball is caught by the deb step and
# by the acceptance gate, not by refusing to build.
ARCH="$(uname -m)"
case "$ARCH" in
    aarch64|arm64|armv8l) PAYLOAD_ARCH=arm64 ;;
    x86_64|amd64)         PAYLOAD_ARCH=amd64 ;;
    *) echo "WARN: host arch=$ARCH is not one NCZ ships; the payload will be built natively for it and the deb step will refuse it." >&2 ;;
esac
echo "   arch   = ${PAYLOAD_ARCH:-unknown} (native, no emulation)"

mkdir -p "$OUT"
# The Depends sidecar is regenerated with the tarball; never let a previous
# run's sidecar sit next to a new tarball.
rm -f "$OUT/singularity-opt.tgz.depends" "$OUT/singularity-opt.tgz.sources"
echo "== build-singularity =="
echo "   image  = $IMAGE"
echo "   source = $SRC_REPO @ $SRC_REF"
if [ "$TRACK_HEAD" = 1 ]; then
    echo "   pins   = NONE (NCZ_SINGULARITY_TRACK_HEAD=1: branch heads, NOT reproducible)"
else
    echo "   pins   = $PINS_FILE"
fi
[ -z "$SRC_DIR" ] || echo "   local  = $SRC_DIR (explicit NCZ source override)"
echo "   prefix = $PREFIX"
echo "   out    = $OUT/singularity-opt.tgz"
echo "           $OUT/singularity-opt.tgz.depends (Depends sidecar)"
echo "           $OUT/singularity-opt.tgz.sources (upstream commit of every repo built)"

# ---- in-container build script ---------------------------------------------
# Everything below runs inside the arm64 debian:<codename> container. The DESTDIR
# stage is tarred and copied out via the bind-mounted /out.
BUILD_SCRIPT='
set -euo pipefail
export DEBIAN_FRONTEND=noninteractive
# The outer WORK_DIR is bind-mounted at /work; inside the container
# that is its only name (the outer variable is not passed in).
WORK_DIR=/work
# Host-owned cache directories for Go toolchain (module cache, build cache,
# XDG cache). Bound to /work/caches/* from the host before container launch.
export GOPATH=/work/caches/go
export GOCACHE=/work/caches/go-build
export GOMODCACHE=/work/caches/go/pkg/mod
export XDG_CACHE_HOME=/work/caches/xdg
# Keep apt scratch on the host-owned bind so the simulation and the real
# install do not race against overlay /tmp churn.
export TMPDIR=/work/tmp
mkdir -p "$TMPDIR"
apt-get update -q
# ZERO-REMOVALS GATE (NCZ-OS payload policy): run the simulation through
# the generic helper against the SAME package list and flag set as the
# real transaction, against the SAME base the real install will read.
# The helper takes the EXACT install arguments (already-expanded) and
# runs `apt-get install -s` with them; the simulation and the install
# use identical arguments by construction. The simulation must finish
# cleanly (exit 0) AND must not print any "Remv " line -- a Remv here
# means we are about to delete a package the shipped system still
# needs (e.g. pulling libfoo-dev which Conflicts/Replaces libfoo on the
# target). No bypass, no --allow-downgrades, no --no-trusted; if the
# dependency resolution itself is wrong, the build fails here with the
# exact Remv line, not silently later. On a clean simulation the
# helper runs the actual `apt-get install` with the SAME arguments.
# The install argument list is written ONCE below -- the helper
# receives it as "$@" verbatim, so BUILD_SCRIPT cannot drift its
# package list away from the gate.
# SIT (subprojects/sit, the toolkit the superproject builds since 615dba0) needs the
# gstreamer-play, vulkan/glslc, colord and X11 extension headers in the block before
# build-essential (meson setup with the superproject SIT_OPTIONS, measured 2026-10-13).
# Build deps (Debian 13 / Ubuntu 26.04 names — see docs/upstream/singularity/
# 20-pr-arm64-build.md). No arch guards needed; the tree builds clean on aarch64.
# $SINGULARITY_METADATA_SEARCH_DEV is set by the host build to the
# metadata-search -dev package for the chosen base (e.g. libtinysparql-dev
# on forky, libtracker-sparql-3.0-dev elsewhere); it appears exactly once
# in the install argument list below -- the helper reuses the same args.
bash /ncz-build/apt-sim-zero-removals.sh /work/tmp/apt-sim.log \
    -y --no-install-recommends \
    ca-certificates git golang-go curl xz-utils \
    libglib2.0-bin \
    valac meson ninja-build pkg-config gettext \
    libgtk-4-dev libadwaita-1-dev libgtk4-layer-shell-dev \
    libgtk-4-1 libgtk-4-bin xvfb xauth \
    libwayland-dev wayland-protocols \
    libvte-2.91-gtk4-dev libgtksourceview-5-dev \
    libgstreamer1.0-dev libgstreamer-plugins-base1.0-dev \
    gstreamer1.0-plugins-good gstreamer1.0-pipewire \
    libpulse-dev libpolkit-gobject-1-dev libpolkit-agent-1-dev \
    libjson-glib-dev libpeas-2-dev libpipewire-0.3-dev \
    libgee-0.8-dev libsoup-3.0-dev libenchant-2-dev \
    libgirepository-1.0-dev libgirepository1.0-dev gobject-introspection gir1.2-upowerglib-1.0 \
    libupower-glib-dev \
    libatspi2.0-dev libcmocka-dev libdbusmenu-glib-dev libfontconfig-dev \
    libglib2.0-dev libgudev-1.0-dev libinput-dev libnm-dev \
    libpng-dev librsvg2-dev libsecret-1-dev libxml2-dev libpixman-1-dev \
    libpoppler-glib-dev libsystemd-dev $SINGULARITY_METADATA_SEARCH_DEV \
    libupower-glib-dev \
    libwebkitgtk-6.0-dev libxcb1-dev libxcb-ewmh-dev \
    libxcb-icccm4-dev libxkbcommon-dev \
    libpam0g-dev libgcrypt20-dev libcrypt-dev libsodium-dev \
    hwdata xwayland libxcb-dri3-dev \
    libxcb-composite0-dev libxcb-render0-dev libxcb-res0-dev \
    libxcb-xfixes0-dev libxcb-errors-dev libxcb-present-dev \
    sassc scdoc \
    libsdl2-dev libgl-dev libglu1-mesa-dev libx11-dev \
    libcairo2-dev libpango1.0-dev libwayland-bin \
    libdisplay-info-dev \
    libseat-dev \
    libliftoff-dev \
    libnm-dev \
    libgoa-1.0-dev \
    sassc \
    libdrm-dev libcairo2-dev libpango1.0-dev libgdk-pixbuf-2.0-dev \
    libinput-dev \
    libpoppler-glib-dev \
    hwdata \
    scdoc \
    libdisplay-info-dev \
    libseat-dev \
    libliftoff-dev \
    flex bison help2man \
    cmake libcups2-dev libfuse3-dev libges-1.0-dev libgles-dev \
    libgnutls28-dev libharfbuzz-dev liblcms2-dev libsqlite3-dev zlib1g-dev \
    libgphoto2-dev libtiff-dev libwebp-dev \
    freerdp3-dev libarchive-dev libfido2-dev libfreetype-dev liblzma-dev \
    libsane-dev libxcb-render-util0-dev libxcb-xinput-dev libzbar-dev \
    libzstd-dev nettle-dev \
    libevdev-dev libmtdev-dev libwacom-dev \
    libsfdo-dev libudev-dev \
    libgstreamer-plugins-bad1.0-dev libvulkan-dev glslc libcolord-dev \
    libxcursor-dev libxdamage-dev libxi-dev libxinerama-dev libxrandr-dev \
    libxrender-dev libxext-dev libxfixes-dev libepoxy-dev libgraphene-1.0-dev \
    iso-codes libfribidi-dev libjpeg-dev \
    build-essential

mkdir -p /work && cd /work

# zig toolchain: libsingularity system core at the frozen 20261113 heads is a zig
# library (build.zig addLibrary API = zig 0.15+; 0.17.1 breaks that build.zig,
# 0.16.0 verified compile-clean against these exact sources 2026-11-13). Debian
# forky carries no zig package, so provision the pinned upstream tarball when the
# base image lacks one. sha256 per arch below (ziglang.org/download/index.json).
if ! command -v zig >/dev/null 2>&1; then
    case "$(uname -m)" in
        x86_64)  _zig_arch=x86_64;  _zig_sha=70e49664a74374b48b51e6f3fdfbf437f6395d42509050588bd49abe52ba3d00 ;;
        aarch64) _zig_arch=aarch64; _zig_sha=ea4b09bfb22ec6f6c6ceac57ab63efb6b46e17ab08d21f69f3a48b38e1534f17 ;;
        *) echo "zig provisioning: unsupported arch $(uname -m)" >&2; exit 1 ;;
    esac
    curl -fsSL -o /work/tmp/zig.tar.xz "https://ziglang.org/download/0.16.0/zig-${_zig_arch}-linux-0.16.0.tar.xz"
    echo "${_zig_sha}  /work/tmp/zig.tar.xz" | sha256sum -c -
    mkdir -p /work/caches/zig
    tar -xJf /work/tmp/zig.tar.xz -C /work/caches/zig --strip-components=1
    export PATH="/work/caches/zig:$PATH"
fi

# cups.vapi stub: forky valac ships no cups binding (no package provides one;
# apt-file empty for cups.vapi and the Cups GIR) and libsingularity passes
# dependency(cups) to valac as --pkg cups. The Vala sources only mirror IPP
# constants locally (src/print/ipp.vala); the C side links the real libcups via
# pkg-config, so an empty Cups namespace satisfies the generator. Project-owned
# vapi dir + VALAFLAGS --vapidir (review 214: never write into the system
# vapidir); the export happens only when the base image lacks a real binding.
mkdir -p /work/caches/vapi
printf "[CCode (cheader_filename = \"cups/cups.h\")]\nnamespace Cups {\n}\n" > /work/caches/vapi/cups.vapi
if ! ls /usr/share/vala*/vapi/cups.vapi >/dev/null 2>&1; then
    export VALAFLAGS="--vapidir=/work/caches/vapi"
    echo "    NOTE: stub cups.vapi at /work/caches/vapi (no distro binding exists)"
fi


# vetro host tool (UI .vetro -> .ui transpiler). Go 1.24+.
if [ "$NCZ_SINGULARITY_TRACK_HEAD" = 1 ]; then
    git clone --depth 1 "'"$VETRO_REPO"'" vetro
else
    NCZ_SINGULARITY_URL_OVERRIDE="${VETRO_REPO_OVERRIDE:-}" bash /ncz-build/singularity-pins.sh clone vetro vetro
fi
( cd vetro && go build -o /usr/local/bin/vetro . )
vetro --version 2>/dev/null || true

# iride animated-icon renderer (standalone upstream repo, pinned like vetro and
# the boot splash). Built with the SAME zig 0.16 the libsingularity system core
# uses, at -Dcpu=baseline so the payload carries no build-host CPU (AVX-512)
# instructions. Installed to /usr so the iride icon compiler is on PATH and
# libiride is discoverable when libsingularity / singularity-shell /
# singularity-themes enable their iride meson options below. xvfb + xauth + the
# GTK4 runtime (installed above) let iride render headless during the build.
# The iride checkout lands in the container workspace (the /work bind of the
# host $WORK_DIR), beside the superproject clone rather than wherever this
# script was started.
command -v zig >/dev/null 2>&1 || {
    echo "ERROR: zig is required to build iride but is not on PATH" >&2; exit 1; }
# iride renders its icons through a display; xvfb/xauth come from the
# dependency install above, so name a missing one plainly instead of failing
# deep inside zig with an X connection error.
for _tool in xvfb-run Xvfb xauth; do
    command -v "$_tool" >/dev/null 2>&1 || {
        echo "ERROR: $_tool is required to build iride (headless X) but is not installed" >&2
        exit 1
    }
done
if [ "$NCZ_SINGULARITY_TRACK_HEAD" = 1 ]; then
    git clone --depth 1 https://github.com/singularityos-lab/iride.git "$WORK_DIR/iride"
else
    bash /ncz-build/singularity-pins.sh clone iride "$WORK_DIR/iride"
fi
( cd "$WORK_DIR/iride" && zig build -Doptimize=ReleaseSafe -Dcpu=baseline --prefix /usr )
[ -x /usr/bin/iride ] || {
    echo "ERROR: iride build did not install /usr/bin/iride" >&2; exit 1; }
[ -f /usr/include/libiride.h ] || {
    echo "ERROR: iride build did not install /usr/include/libiride.h" >&2; exit 1; }

# Singularity Desktop (recursive: bundled labwc/wlroots + subprojects).  The
# local override is for reviewed NCZ commits that have not yet been published
# upstream; it is mounted read-only and copied into the disposable container
# workspace before any build writes occur.
if [ -n "${SINGULARITY_SOURCE_DIR:-}" ]; then
    cp -a "$SINGULARITY_SOURCE_DIR" singularity-desktop
elif [ "$NCZ_SINGULARITY_TRACK_HEAD" = 1 ]; then
    git clone --recursive --branch "'"$SRC_REF"'" "'"$SRC_REPO"'" singularity-desktop
else
    # Superproject at its pin, then every submodule at ITS pin. checkout-tree
    # fails, naming the path, if .gitmodules declares a submodule the pin file
    # does not cover (or the pin file names one that no longer exists).
    NCZ_SINGULARITY_URL_OVERRIDE="${SINGULARITY_REPO_OVERRIDE:-}" \
        bash /ncz-build/singularity-pins.sh clone . singularity-desktop
    bash /ncz-build/singularity-pins.sh checkout-tree singularity-desktop
fi
cd singularity-desktop

# The superproject commits fixed submodule pins, and they can be stale
# relative to the branch .gitmodules itself declares each one tracks --
# measured 2026-09-06: singularity-shell was dozens of commits behind its
# own main, and labwc was pinned to a commit on main (an unrelated branch)
# when .gitmodules says branch = singularity. A stale pin is not just
# missing recent work -- it changes the file layout our downstream patches
# expect, so a patch that applies cleanly against a subproject real branch
# tip can fail against whatever old commit the superproject happens to have
# committed.
#
# Re-pinning ONLY the subprojects carrying NCZ patches is not enough either:
# doing that alone left singularity-shell on its current main (freshly
# re-pinned) while libsingularity stayed on the superproject stale pin, and
# shell main calls UtilizationMonitor / UtilizationReading / CapacityReading
# APIs that the stale libsingularity does not define yet -- a real compile
# failure, not a patch-apply failure. Submodules are cross-coupled by API,
# not independent, so re-pin every submodule .gitmodules declares a tracked
# branch for, to one consistent all-current-upstream baseline -- this is the
# same policy already used to build this tree (see fc29d68, make the tree
# build again from upstream HEAD), not a new one.
# Since 2026-10-06 this re-pin runs ONLY in an explicit
# NCZ_SINGULARITY_TRACK_HEAD=1 evaluation build. A normal build already has
# every submodule at its pinned commit (singularity-pins.sh checkout-tree
# above), taken from one consistent upstream state, so the cross-coupling
# problem described here cannot arise and upstream pushes cannot reach it.
if [ -z "${SINGULARITY_SOURCE_DIR:-}" ] && [ "$NCZ_SINGULARITY_TRACK_HEAD" = 1 ]; then
    echo "    WARNING: NCZ_SINGULARITY_TRACK_HEAD=1 -- re-pinning submodules to branch heads (not reproducible)"
    git config -f .gitmodules --get-regexp "branch$" | while read -r _key _branch; do
        case "$_key" in
            submodule.*.branch) ;;
            *) continue ;;
        esac
        _tree=${_key#submodule.}
        _tree=${_tree%.branch}
        [ -d "$_tree" ] || continue
        echo "    re-pinning $_tree to its tracked branch ($_branch)"
        git -C "$_tree" fetch origin "$_branch"
        git -C "$_tree" checkout FETCH_HEAD
        if [ -f "$_tree/.gitmodules" ]; then
            git -C "$_tree" submodule update --init --recursive
        fi
    done
fi

# Apply the downstream patch queue inside the disposable build workspace.
# The helper is idempotent: already-applied patches are skipped, but a patch
# that no longer applies fails the build. This closes the clean-worktree trap
# where a package version could advertise the NCZ patch commit while the built
# binary was plain upstream.
if [ -x scripts/apply-downstream-patches.sh ]; then
    git config --global --add safe.directory /work/singularity-desktop || true
    git config --global --add safe.directory /work/singularity-desktop/subprojects/singularity-shell || true
    git config --global --add safe.directory /work/singularity-desktop/subprojects/libsingularity || true
    # ALWAYS run it -- the script above is already idempotent per patch (each
    # patch is individually reverse-apply-checked and skipped if already
    # present). A wholesale already-patched pre-check used to gate this on
    # marker greps for ONE specific patch set (the sensors-panel series).
    # That is exactly the silent-skip trap the comment above warns about: a
    # SOURCE_DIR checkout that already has the sensors-panel commits (e.g.
    # an active dev branch) but NOT a newer patch set (e.g. the ethernet
    # wired-port series) matched the sensors-only markers and skipped replay
    # entirely -- so the newer patch set silently never applied, with no
    # error, while the deb version string and package metadata looked
    # completely normal. Confirmed 2026-08-26: a build against such a tree
    # shipped a libsingularity.so byte-identical (md5) to the pre-vendor
    # build. Removed the pre-check; the per-patch idempotency in
    # apply-downstream-patches.sh is the correct and only gate.
    bash scripts/apply-downstream-patches.sh
fi

# NCZ downstream patches against the bundled subprojects. Applied after the
# upstream queue so upstream always wins a conflict. Each patch is checked with
# --check first and skipped when already applied, so re-running is safe; a
# patch that does not apply is a HARD failure rather than a warning, because a
# silently-unpatched build looks identical to a patched one and that is exactly
# how the labwc replug fix went missing from an earlier tarball.
# Layout is /ncz-patches/<subproject>/NNNN-*.patch, and each patch applies with
# paths relative to the root of THAT subproject. Keeping the subproject in the
# directory name rather than guessing from the patch content means a patch can
# never be applied against the wrong tree -- the first version of this assumed
# every patch was for labwc, which would have silently mis-targeted the shell.
# Queues whose upstream is cloned as a STANDALONE repository rather than a
# superproject submodule. Their patches are applied at the clone site further
# down, with the same apply/skip/hard-fail contract, so this loop must not
# require a subprojects/<name> tree for them. Adding a queue here without a
# clone site is caught by build/test-singularity-patch-queues.sh.
STANDALONE_QUEUES="singularity-boot-splash"

if [ -d /ncz-patches ]; then
    for _sub in /ncz-patches/*/; do
        [ -d "$_sub" ] || continue
        _name=$(basename "$_sub")
        case " $STANDALONE_QUEUES " in
            *" $_name "*)
                echo "    ncz patches ($_name): standalone repository, applied at its clone site"
                continue ;;
        esac
        _tree="subprojects/$_name"
        # A patch directory named after the ROOT repo itself (singularity-desktop
        # is not its own subproject/submodule) applies at the top level instead.
        # Added 2026-09-18 for the first such patch (PR #251, gschema keys) --
        # every prior ncz-patches entry targeted an actual subproject/submodule.
        if [ ! -d "$_tree" ] && [ "$_name" = "$(basename "$PWD")" ]; then
            _tree="."
        fi
        if [ ! -d "$_tree" ]; then
            echo "ERROR: ncz patches exist for $_name but $_tree is not in this tree" >&2
            exit 1
        fi
        for _p in "$_sub"*.patch; do
            [ -e "$_p" ] || continue
            if git -C "$_tree" apply --check "$_p" 2>/dev/null; then
                git -C "$_tree" apply "$_p"
                echo "    ncz patch applied: $_name/$(basename "$_p")"
            elif git -C "$_tree" apply --reverse --check "$_p" 2>/dev/null; then
                echo "    ncz patch already present: $_name/$(basename "$_p")"
            else
                echo "ERROR: ncz patch does not apply: $_name/$(basename "$_p")" >&2
                exit 1
            fi
        done
    done
fi

# NCZ shell integration: close the launcher popup before opening the full-screen
# workspace chooser. Applied by ANCHOR, not by line number. Upstream refactors
# this file often -- PR #15 moved every close path into layer_window.vala and
# shifted main.vala past 1900 lines -- and a line-addressed `git apply` fails
# the whole build when that happens (it did, on 2026-08-17).
#
# STILL REQUIRED as of upstream main f0792ab (2026-08-15). Upstream now has
# hide_overview(), which DOES close app_menu -- but toggle_workspace_overview(),
# the path the panel/dock actually uses, never calls it. Verified by reading
# both call sites, not by grepping for the symbol.
if [ -z "${SINGULARITY_SOURCE_DIR:-}" ]; then
python3 - <<'PY_NCZ_SHELL'
import sys
f = "subprojects/singularity-shell/src/core/main.vala"
import os
if not os.path.exists(f):
    # Foundation shell (upstream 906245c, 2026-12-12): the Vala sources moved to legacy/, nothing to patch
    print("    shell: no Vala main.vala (Foundation shell), launcher-popup fix not applicable"); raise SystemExit(0)
s = open(f, encoding="utf-8").read()
if "Close the launcher popup first" in s:
    print("    shell: launcher-popup fix already present"); raise SystemExit(0)
start = s.find("    private void toggle_workspace_overview() {")
end = s.find("\n    }", start)
if start < 0 or end < 0:
    raise SystemExit("ERROR: toggle_workspace_overview() gone -- upstream moved; rebase the NCZ launcher-popup fix")
body = s[start:end]
anchor = "        if (!ensure_workspace_overview()) return;"
if anchor not in body:
    raise SystemExit("ERROR: toggle_workspace_overview() anchor gone -- upstream moved; rebase the NCZ launcher-popup fix")
add = ("        // Close the launcher popup first: the workspace chooser is a\n"
       "        // full-screen TOP layer, and leaving AppMenu visible lets the\n"
       "        // chooser hover over (and visually occlude) the main menu when\n"
       "        // Workspaces is invoked from the panel/dock.\n"
       "        if (app_menu != null && app_menu.visible) {\n"
       "            app_menu.toggle();\n"
       "        }\n")
patched = body.replace(anchor, add + anchor, 1)
open(f, "w", encoding="utf-8").write(s[:start] + patched + s[end:])
print("    shell: launcher-popup fix applied")
PY_NCZ_SHELL
fi

# SKIP singularity-gestures on this build.
#
# Its meson.build requires include_directories(..., "runtime/include"), and
# runtime/ ships only a .gitignore -- the directory is populated by
# scripts/bootstrap-runtime.sh, which downloads MediaPipe and ONNX Runtime at
# build time. That script has NO architecture detection: it hardcodes
#   onnxruntime-linux-x64-$onnx_version.tgz
# so on aarch64 it fetches x86-64 binaries. The subproject is pulled in
# unconditionally by the top-level meson.build (there is no meson option to
# turn it off), so an arm64 build of singularity-desktop cannot configure at
# all as of upstream d642160.
#
# Dropping the subproject line is a BUILD workaround, not a fix, and it is
# deliberately confined to this staging copy -- nothing is committed upstream.
# Reported separately; the real fix belongs in bootstrap-runtime.sh.
if grep -q "subproject('"'"'singularity-gestures'"'"')" meson.build; then
    sed -i "/subproject('"'"'singularity-gestures'"'"')/d" meson.build
    echo "    NOTE: singularity-gestures skipped (bootstrap-runtime.sh is x86-64 only)"
fi

# SKIP singularity-edit on this build (TEMPORARY, 2026-09-05, wallpaper-UX
# verification build only -- NOT committed upstream, NOT a permanent fix).
#
# Its vendored tree-sitter runtime (subprojects/singularity-edit/vendor/
# tree-sitter/lib/src/lib.c) fails to compile under the GCC in this image
# (16.2.0-1, Debian forky) -- ninja stops with subcommand failed and ZERO
# compiler diagnostic output, reproduced identically 3 times at the exact
# same object (vendor_tree-sitter_lib_src_lib.c.o), which is a toolchain/
# vendored-code issue unrelated to any NCZ patch. singularity-edit is a
# standalone subproject() call in the top-level meson.build with no
# variable captured from it, so it is not a build dependency of
# singularity-shell/singularity-desktop -- safe to skip when the goal is
# testing shell-side changes, not the editor app itself.
if grep -q "subproject('"'"'singularity-edit'"'"')" meson.build; then
    sed -i "/subproject('"'"'singularity-edit'"'"')/d" meson.build
    echo "    NOTE: singularity-edit skipped (tree-sitter vendor build fails under this GCC, unrelated to NCZ patches)"
fi
# SIT payloads (2026-12-12): apps that need a web view hard-require sit-web-view (Fotone, the WebKit
# build upstream ships as webkitgtk-prebuilt in singularityos-lab/os) or the stock webkitgtk-6.0, which
# cannot be mixed with SIT. NCZ has neither, so those apps are left out of a SIT payload and listed.
if grep -q "dependency(.sit-1" subprojects/libsingularity/meson.build 2>/dev/null; then
    for _mb in $(grep -l -E "dependency\(.(sit-web-view|webkitgtk-6\.0|vte-2\.91-gtk4).\)" subprojects/*/meson.build 2>/dev/null); do
        _sp="$(basename "$(dirname "$_mb")")"
        if grep -q "subproject(.$_sp.)" meson.build; then
            sed -i "/subproject(.$_sp.)/d" meson.build
            echo "    NOTE: $_sp skipped (needs a SIT web engine or SIT-built VTE; neither is in the payload build)"
            echo "$_sp" >> /work/skipped-web-apps.txt
        fi
        # apps listed in apps.txt (the superproject foreach over app_entries) go the same way
        for _lst in apps.txt apps.local.txt; do
            if [ -f "$_lst" ] && grep -q "^$_sp[[:space:]]" "$_lst"; then
                sed -i "/^$_sp[[:space:]]/d" "$_lst"
                echo "    NOTE: $_sp skipped (needs sit-web-view/webkitgtk; removed from $_lst)"
                echo "$_sp" >> /work/skipped-web-apps.txt
            fi
        done
    done
fi
# The Makefile pulls the same bootstrap in independently of meson:
#   Makefile:8   $(BUILD_DIR)/build.ninja: | gesture-runtime
#   Makefile:17  compile: gesture-runtime $(BUILD_DIR)/build.ninja labwc
# so `make compile` runs scripts/bootstrap-runtime.sh even after the subproject
# is dropped. That script also hardcodes /usr/bin/python3.12, which does not
# exist in this container, so it dies with "Error 127" before any download is
# even attempted. Strip the prerequisite from both rules.
if [ -f Makefile ] && grep -q "gesture-runtime" Makefile; then
    sed -i "s/^compile: gesture-runtime /compile: /" Makefile
    sed -i "s/: | gesture-runtime$/:/" Makefile   # keep the rule colon
    echo "    NOTE: gesture-runtime make prerequisite removed"
fi
# The upstream `make compile` also builds libgusb and libfprint-TOD (git-cloned
# from freedesktop gitlab) since 2026-10-06. They are installed only by
# the upstream host helper scripts/install-fprint.sh, never by `meson install`, so
# building them here produced code that is not in the payload (and that is
# hardcoded to lib/x86_64-linux-gnu). Fingerprint support comes from the Debian
# libfprint-2-2 and fprintd, not from a vendored build. Drop the prerequisite.
if [ -f Makefile ] && grep -Eq "^compile:.* libfprint( |$)" Makefile; then
    sed -i -E "/^compile:/s/ libfprint( |$)/\\1/" Makefile
    echo "    NOTE: libfprint-TOD/libgusb make prerequisite removed (not packaged; use Debian libfprint-2-2/fprintd)"
fi

# Top project. --libdir=lib keeps libs at $PREFIX/lib (not lib/<triplet>) so the
# session launchers'"'"' fixed LD_LIBRARY_PATH=$PREFIX/lib resolves.
#
# -Dsingularity-shell:lock_framesrc=enabled turns on the out-of-process
# frame-source hook in the session lock client (ncz-patches
# singularity-shell/0014). The lock client then imports saver frames from a
# separate renderer (ncz-screensaver-feed) over a Unix socket instead of a
# static prompt. It is inert unless SINGULARITY_LOCK_RENDERER is set, which the
# image hook post-install/64-ncz-lock-saver-plan.sh does only when this patched
# lock and the feed are both present. The option lives in the singularity-shell
# subproject (see /ncz-patches/singularity-shell/0014), so it is passed as a
# subproject option; if the patch did not apply the option would not exist and
# meson would fail loudly here, which is the intended failure mode.
# iride animated icons (2026-11-25): the themes build compiles the iride/ icon
# sources next to the installed SVGs through tools/iride-icons.py, which only
# runs when the iride meson option is enabled. A source without its static SVG
# next to it aborts the install ("has no SVG next to it"), so it also fails the
# build here, naming the source. Counted again after install below.
# A source is one iride/<context>/<name> entry (an iride.json plus its layers),
# exactly what tools/iride-icons.py scans: it lists iride/ by context and
# compiles each entry to one <name>.iride next to the installed SVG. The themes
# pin 3fa9d2e8 ships sources in that layout and no .iride files at all, so the
# old "*.iride under iride/" count read 0 and failed every build. The
# pre-install count only needs to prove there is something to compile; the
# post-install gate below compares it to the regular .iride files that landed.
# _count_iride_sources <iride dir> counts the <context>/<name> entries.
# _count_iride_files <dir> prints one plain decimal count, or nothing at all if
# the walk itself failed, so a broken find can never read as "0 sources" and
# pass for an empty tree.
_count_iride_sources() {
    [ -d "$1" ] || return 1
    _cis_listing="$(find "$1" -mindepth 2 -maxdepth 2 -printf "x\n" 2>/dev/null)" || return 1
    if [ -z "$_cis_listing" ]; then
        printf "%d" 0
    else
        printf "%d" "$(printf "%s\n" "$_cis_listing" | wc -l)"
    fi
}
_count_iride_files() {
    [ -d "$1" ] || return 1
    _cif_listing="$(find "$1" -name "*.iride" -type f -printf "x\n" 2>/dev/null)" || return 1
    if [ -z "$_cif_listing" ]; then
        printf "%d" 0
    else
        printf "%d" "$(printf "%s\n" "$_cif_listing" | wc -l)"
    fi
}
_iride_count_or_die() {  # _iride_count_or_die <dir> <what> [sources|files]
    if [ "${3:-files}" = sources ]; then _icod_n="$(_count_iride_sources "$1")"; else _icod_n="$(_count_iride_files "$1")"; fi || {
        echo "ERROR: cannot count .iride files under $1 ($2)" >&2; exit 1; }
    case "$_icod_n" in
        ""|*[!0-9]*) echo "ERROR: .iride count for $1 ($2) is not a number: '"'"'$_icod_n'"'"'" >&2; exit 1 ;;
    esac
    printf "%s" "$_icod_n"
}
_iride_themes_srcs=0
if [ -d subprojects/singularity-themes/iride ]; then
    _iride_themes_srcs="$(_iride_count_or_die subprojects/singularity-themes/iride themes sources)"
fi
[ "$_iride_themes_srcs" -gt 0 ] || {
    echo "ERROR: subprojects/singularity-themes/iride has no .iride sources" >&2; exit 1; }
if ! grep -qF "option('"'"'iride'"'"'" subprojects/singularity-themes/meson_options.txt 2>/dev/null; then
    echo "ERROR: singularity-themes has no iride meson option; cannot compile the animated icons" >&2; exit 1
fi
# lock_framesrc exists only when the fork queue patch 0014 applied (pinned
# builds); a queue-less --sources latest head may not define it. Gate the flag
# on the option existing so both build lines work; the loud failure mode for a
# pinned build missing 0014 is preserved by the grep on the pinned tree.
# singularity-shell dropped its own iride option (the motion moved to
# libsingularity:iride; pin da25158 has none), and meson refuses an unknown
# subproject option, so pass it only when the pinned shell still defines it.
# SIT (libsit-1), 2026-12-12: upstream libsingularity and the shell now depend on
# sit-1 instead of gtk4, and the superproject Makefile builds subprojects/sit
# only AFTER the top-level meson setup, which therefore cannot find sit-1.pc.
# Build and stage SIT first (options as in the superproject Makefile), put
# it in the disposable container prefix so pkg-config and the loader find it,
# and merge the staged SIT into the payload after the main install. Pins from
# before the SIT switch (libsingularity still on gtk4) skip all of this.
NCZ_SIT_STAGE=""
# Foundation SDK (2026-12-12): sit/meson.build runs foundationc-selfhost since sit 1d3fa5d
# (2026-12-08). The host passes an unpacked upstream SDK (NCZ_FOUNDATION_SDK, mounted
# read-only) and its bin/ goes on PATH; pinned tarballs live in the build store build-inputs
# store (foundation/<version>/). SITs before 1d3fa5d ignore it.
if [ -n "${NCZ_FOUNDATION_BIN:-}" ]; then
    export PATH="$NCZ_FOUNDATION_BIN:$PATH"
    echo "    Foundation: $(foundationc --version)"
fi
if grep -q "dependency(.sit-1" subprojects/libsingularity/meson.build 2>/dev/null && [ -f subprojects/sit/meson.build ]; then
    # The superproject Makefile SIT_OPTIONS predate the SIT rename (it passes the
    # removed -Dx11-backend), so the options are repeated here and only those
    # the pinned SIT still defines are passed.
    NCZ_SIT_ARGS=""
    for _o in wayland-backend=true broadway-backend=false media-gstreamer=enabled print-cups=enabled colord=enabled vulkan=enabled introspection=enabled documentation=false screenshots=false man-pages=false build-demos=false build-testsuite=false build-examples=false build-tests=false; do
        grep -q "option(.${_o%%=*}." subprojects/sit/meson.options 2>/dev/null && NCZ_SIT_ARGS="$NCZ_SIT_ARGS -D$_o"
    done
    NCZ_GLIB_MINOR="$(pkg-config --modversion glib-2.0 | cut -d. -f2)"
    rm -rf build-sit gsv-build
    # sit-host-compat.h pins old glibc symbol versions and clamps GLib to the host. SIT before the
    # Foundation port took it through CFLAGS. Since sit 1d3fa5d the Foundation runtime (compiled with
    # the same compiler command) defines _GNU_SOURCE/_POSIX_C_SOURCE itself under -Werror, so a
    # preincluded features.h breaks it ("_POSIX_C_SOURCE redefined"). The payload is built and run on
    # the same Debian release, so with foundationc on PATH the header is not passed.
    if command -v foundationc-selfhost >/dev/null 2>&1 && grep -rqs --include=meson.build foundationc subprojects/sit; then
        NCZ_SIT_CFLAGS="-DSIT_GLIB_MINOR=$NCZ_GLIB_MINOR"
    else
        NCZ_SIT_CFLAGS="-include $PWD/scripts/sit-host-compat.h -DSIT_GLIB_MINOR=$NCZ_GLIB_MINOR"
    fi
    # SIT bundles CRoaring, whose AVX-512 paths are runtime-dispatched but still put zmm code in the .so; the
    # amd64 payload carries none (AVX-512 gate), so build the bundled copy without them.
    NCZ_SIT_CFLAGS="$NCZ_SIT_CFLAGS -DCROARING_COMPILER_SUPPORTS_AVX512=0"
    CFLAGS="$NCZ_SIT_CFLAGS" LDFLAGS=-lm \
        meson setup build-sit subprojects/sit --prefix="'"$PREFIX"'" --libdir=lib --buildtype=release --wrap-mode=nofallback $NCZ_SIT_ARGS
    xvfb-run -a meson compile -C build-sit
    rm -rf "$PWD/build-sit/stage"
    DESTDIR="$PWD/build-sit/stage" meson install -C build-sit --quiet
    NCZ_SIT_STAGE="$PWD/build-sit/stage"
    [ -f "$NCZ_SIT_STAGE'"$PREFIX"'/lib/pkgconfig/sit-1.pc" ] || { echo "ERROR: make sit did not stage sit-1.pc" >&2; exit 1; }
    mkdir -p "'"$PREFIX"'"
    cp -a "$NCZ_SIT_STAGE'"$PREFIX"'/." "'"$PREFIX"'/"
    export PKG_CONFIG_PATH="'"$PREFIX"'/lib/pkgconfig${PKG_CONFIG_PATH:+:$PKG_CONFIG_PATH}"
    export LD_LIBRARY_PATH="'"$PREFIX"'/lib${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
    # SIT ships sit-1.vapi under share/vala/vapi (introspection stays off), which valac
    # finds through XDG_DATA_DIRS.
    export XDG_DATA_DIRS="'"$PREFIX"'/share:${XDG_DATA_DIRS:-/usr/local/share:/usr/share}"
    echo "    SIT staged: $(ls "$NCZ_SIT_STAGE'"$PREFIX"'/lib" | grep -c "libsit") libsit files, sit-1.pc $(grep -m1 ^Version "'"$PREFIX"'/lib/pkgconfig/sit-1.pc")"
    # Upstream answer to the Gdk/Gsk vapi double definition (singularityos-lab/os, d4a18ac,
    # buildroot-source-patches 0031 and 0032, measured 2026-12-12): Vala sees only the Sit
    # namespace because (a) the C libraries libsingularity uses on top of the toolkit are
    # rebuilt against SIT with sit-migrate (gtksourceview, with a pixbuf patch) and (b) Vala
    # carries a patch that looks up Sit.Widget for the widget base type. Same here: Vala
    # 0.56.18 (0.56.19 turned brightness_manager.vala:213 into an error) plus that patch,
    # built from the pinned tarball, and gtksourceview 5.18.0 moved to SIT. Both tarballs
    # and the two patches are pinned by sha256; the patches live in assets/singularity/sit-stack/.
    NCZ_VALA_VER=0.56.18; NCZ_VALA_SHA=f2affe7d40ab63db8e7b9ecc3f6bdc9c2fc7e3134c84ff2d795f482fe926a382
    NCZ_GSV_VER=5.18.0;   NCZ_GSV_SHA=051a78fe38f793328047e5bcd6d855c6425c0b480c20d9432179e356742c6ac0
    _ncz_src_dir="$PWD"
    mkdir -p /work/caches/sit-stack && cd /work/caches/sit-stack
    curl -fsSL -o vala.tar.xz "https://download.gnome.org/sources/vala/0.56/vala-$NCZ_VALA_VER.tar.xz"
    echo "$NCZ_VALA_SHA  vala.tar.xz" | sha256sum -c -
    curl -fsSL -o gsv.tar.xz "https://download.gnome.org/sources/gtksourceview/${NCZ_GSV_VER%.*}/gtksourceview-$NCZ_GSV_VER.tar.xz"
    echo "$NCZ_GSV_SHA  gsv.tar.xz" | sha256sum -c -
    rm -rf vala-src gsv-src; mkdir vala-src gsv-src
    tar -xJf vala.tar.xz -C vala-src --strip-components=1
    tar -xJf gsv.tar.xz -C gsv-src --strip-components=1
    (cd vala-src && patch -p1 < /ncz-sit-stack/vala-0001-sit-namespace.patch >/dev/null &&         ./configure --prefix=/work/caches/vala --disable-valadoc --disable-docs >/work/caches/sit-stack/vala-conf.log 2>&1 &&         make -j"$(nproc)" >/work/caches/sit-stack/vala-make.log 2>&1 && make install >/dev/null 2>&1)
    export PATH="/work/caches/vala/bin:'"$PREFIX"'/bin:$PATH"
    echo "    Vala for SIT: $(valac --version)"
    # Foundation Build (the `foundation` CLI singularity-session and -calculator call from meson), built
    # from the commit singularityos-lab/os pins, with the SDK compiler; tarball pinned by sha256. It resolves
    # the packages a project needs from the Foundation registry by the digests the project lock pins.
    if command -v foundationc >/dev/null 2>&1 && ! command -v foundation >/dev/null 2>&1; then
        NCZ_FB_REV=ee67004c81394a2da46616a199ea145635c2deac; NCZ_FB_SHA=cc7a8600e3e0cf77d0675cf5a37c42577d5ddb3efb64cf3e037ec81d2caf65ae
        curl -fsSL -o fb.tar.gz "https://github.com/mirkobrombin/foundation-build/archive/$NCZ_FB_REV.tar.gz"
        echo "$NCZ_FB_SHA  fb.tar.gz" | sha256sum -c -
        rm -rf fb-src; mkdir fb-src; tar -xzf fb.tar.gz -C fb-src --strip-components=1
        (cd fb-src && HOME=/work/caches/sit-stack/fbhome FOUNDATION_BUILD_CACHE=/work/caches/sit-stack/fbcache \
            foundationc build . -o /work/caches/vala/bin/foundation >/work/caches/sit-stack/fb-build.log 2>&1)
        echo "    Foundation Build: $(command -v foundation)"
    fi
    (cd gsv-src && patch -p1 < /ncz-sit-stack/gtksourceview-0001-pixbuf.patch >/dev/null)
    sit-migrate gsv-src >/dev/null
    meson setup gsv-build gsv-src --prefix="'"$PREFIX"'" --libdir=lib --buildtype=release \
        -Dintrospection=enabled -Dvapi=true -Dbuild-testsuite=false -Dsysprof=false -Ddocumentation=false
    meson compile -C gsv-build
    DESTDIR="$NCZ_SIT_STAGE" meson install -C gsv-build --quiet
    cp -a "$NCZ_SIT_STAGE'"$PREFIX"'/." "'"$PREFIX"'/"
    # sit-migrate and its tables are build-only; they do not ship in the payload
    rm -f "$NCZ_SIT_STAGE'"$PREFIX"'/bin/sit-migrate"; rm -rf "$NCZ_SIT_STAGE'"$PREFIX"'/share/sit-1/migrate"
    [ -f "'"$PREFIX"'/share/vala/vapi/gtksourceview-5.vapi" ] || { echo "ERROR: SIT-native gtksourceview vapi missing" >&2; exit 1; }
    echo "    gtksourceview $NCZ_GSV_VER built against SIT"
    cd "$_ncz_src_dir"
fi
SHELL_IRIDE_OPT=""
if grep -qw iride subprojects/singularity-shell/meson_options.txt 2>/dev/null; then
    SHELL_IRIDE_OPT="-Dsingularity-shell:iride=enabled"
fi
if grep -q lock_framesrc subprojects/singularity-shell/meson_options.txt 2>/dev/null; then
# Zig system core CPU (2026-11-18): libsingularity builds libsinty-system-core.so with Zig, and Zig targets the
# native CPU of the BUILD HOST unless told otherwise. A payload built on an amd64 build host (Zen 4, AVX-512) therefore died with an
# illegal instruction on every Intel T2 test host (no AVX-512), and one built on an arm64 build host (Apple M) would carry the
# features of that CPU onto the Sky1 boards. The baseline model is the generic x86_64 or aarch64 target, valid on every shipped board.
    meson setup build --prefix='"$PREFIX"' --libdir=lib --buildtype=release \
        ${NCZ_SINGULARITY_APPS:+-Dapps=$NCZ_SINGULARITY_APPS} \
        -Dlibsingularity:zig-cpu=baseline \
        -Dlibsingularity:iride=enabled \
        ${SHELL_IRIDE_OPT:+"$SHELL_IRIDE_OPT"} \
        -Dsingularity-themes:iride=enabled \
        -Dsingularity-shell:lock_framesrc=enabled
else
    echo "    NOTE: singularity-shell has no lock_framesrc option (queue patch 0014 not applied); lock-saver plan inert"
    meson setup build --prefix='"$PREFIX"' --libdir=lib --buildtype=release \
        ${NCZ_SINGULARITY_APPS:+-Dapps=$NCZ_SINGULARITY_APPS} \
        -Dlibsingularity:zig-cpu=baseline \
        -Dlibsingularity:iride=enabled \
        ${SHELL_IRIDE_OPT:+"$SHELL_IRIDE_OPT"} \
        -Dsingularity-themes:iride=enabled
fi
# libmali / SceneFX (O6N black screen, 2026-10-10). The bundled SceneFX in
# labwc is a meson [wrap-git] subproject, invisible to singularity-pins.sh and
# /ncz-patches (both key on superproject submodule paths). Resolve the wrap and
# apply assets/singularity/scenefx-patches/ before the labwc build fetches it,
# so the meson builds are already libmali-clean. See the helper header for the
# full root cause (libmali rejects a quoted #error even in a disabled branch).
if [ -f subprojects/labwc/subprojects/scenefx.wrap ]; then
    NCZ_SCENEFX_PATCHES=/ncz-scenefx-patches \
        bash /ncz-build/patch-singularity-scenefx.sh subprojects/labwc
fi
# That wrap follows the wlroots 0.20 branch: pin it to one commit.
if [ -f subprojects/labwc/subprojects/wlroots.wrap ]; then
    bash /ncz-build/pin-singularity-wlroots.sh subprojects/labwc
fi
# Bundled labwc/wlroots (labwc uses the wlroots-0.20 fallback wrap upstream ships).
# iride renders its animated icons during the build and crashes without an X
# display, so the compile and install steps run under xvfb-run (xvfb + xauth +
# the GTK4 runtime are installed above). -a picks a free display number.
if [ -f Makefile ] && grep -q LABWC_BUILD Makefile; then
    # Since 2026-10-07 the upstream `make compile` re-runs `meson configure` with
    # PREFIX_OPTIONS (-Dprefix=$(DEPLOY_PREFIX), default /opt/local, and
    # -Dlocalstatedir=/var/local), which silently replaced the --prefix given to
    # `meson setup` above: the payload then staged under /opt/local and
    # `meson install` put nothing at $PREFIX. Pass the payload prefix and the
    # relative localstatedir this payload has always used (state stays inside
    # $PREFIX; the tarball carries only $PREFIX).
    # SIT_ENABLED= : SIT was already built and staged above (the Makefile sit target would
    # reconfigure it with the removed -Dx11-backend option and without -D_GNU_SOURCE, which the
    # Foundation runtime compiled through the same CFLAGS needs).
    # The SIT-side Vala (own prefix, not the distro one) has no upower-glib binding; the tree ships one.
    if [ -d /work/caches/vala/share ] && [ -f subprojects/libsingularity/src/vapi/upower-glib.vapi ]; then
        _vv=$(ls -d /work/caches/vala/share/vala-*/vapi | head -1)
        cp subprojects/libsingularity/src/vapi/upower-glib.vapi "$_vv/"
        echo "    NOTE: upower-glib.vapi added to the SIT-side Vala vapi dir"
    fi
    xvfb-run -a make compile DEPLOY_PREFIX='"$PREFIX"' ${NCZ_SIT_STAGE:+SIT_ENABLED=} ${NCZ_SINGULARITY_APPS:+APPS=$NCZ_SINGULARITY_APPS} \
        PREFIX_OPTIONS="-Dprefix='"$PREFIX"' -Dlibdir=lib -Dlocalstatedir=var"
else
    xvfb-run -a ninja -C build
    # labwc subproject, if the tree carries it as a separate meson project
    if [ -d subprojects/labwc ]; then
        meson setup build-labwc subprojects/labwc --prefix='"$PREFIX"' \
            --buildtype=release -Dxwayland=enabled --force-fallback-for=wlroots-0.20
        xvfb-run -a ninja -C build-labwc
    fi
fi

# The local wallpaper-selector branch provides these pure-logic regressions
# and a non-installed probe for comparing the gallery with live board state.
if [ -x build/subprojects/singularity-shell/wallpaper-gallery-probe ]; then
    meson test -C build --print-errorlogs wallpaper-gallery wallpaper-collections wallpaper-rotation-state
    cp build/subprojects/singularity-shell/wallpaper-gallery-probe /out/
fi

# Install into the DESTDIR stage.
rm -rf /work/stage
DESTDIR=/work/stage xvfb-run -a meson install -C build
if [ -n "$NCZ_SIT_STAGE" ]; then
    cp -a "$NCZ_SIT_STAGE'"$PREFIX"'/." "/work/stage'"$PREFIX"'/"
    echo "    SIT merged into the payload stage"
fi

# labwc is a separate Meson project.  `make install` in the desktop tree is a
# host-deployment helper and does not reliably honour DESTDIR, so it can leave
# the payload with the previous labwc even when `make compile` built a newer
# compositor.  Install the exact build directory explicitly and fail the
# artifact build if it cannot be staged.
LABWC_BUILD_DIR=""
if [ -d subprojects/labwc/build ]; then
    LABWC_BUILD_DIR="subprojects/labwc/build"
elif [ -d build-labwc ]; then
    LABWC_BUILD_DIR="build-labwc"
fi
[ -n "$LABWC_BUILD_DIR" ] || {
    echo "ERROR: labwc build directory is missing after compilation" >&2
    exit 1
}
# Upstream Makefile hardcodes --prefix=/usr for the labwc build directory, so a
# `make compile` tree stages the compositor outside the payload. Retarget the
# build directory before installing: the payload must be self-contained under
# PREFIX (the session launcher resolves labwc from there).
meson configure "$LABWC_BUILD_DIR" --prefix='"$PREFIX"' >/dev/null
DESTDIR=/work/stage xvfb-run -a meson install -C "$LABWC_BUILD_DIR"

# The upstream Meson install deliberately installs schema XML, but it does not
# install a compiled GSettings database.  Raw XML is not usable by GSettings at
# runtime: launching singularity-desktop then aborts with "Settings schema
# 'dev.sinty.desktop' is not installed".  Compile *inside the staged prefix*
# so the payload is self-contained and GSETTINGS_SCHEMA_DIR can point solely at
# /opt/singularity/share/glib-2.0/schemas.
SCHEMA_DIR="/work/stage'"$PREFIX"'/share/glib-2.0/schemas"
[ -f "$SCHEMA_DIR/dev.sinty.desktop.gschema.xml" ] || {
    echo "ERROR: staged tree is missing dev.sinty.desktop.gschema.xml" >&2; exit 1; }
glib-compile-schemas --strict "$SCHEMA_DIR"

# Sanity: the shell, session launcher, and compositor must all exist.  Report
# what is missing: a bare `test` exits 1 with no output, which reads as a silent
# build hang in the log.
for staged in "/work/stage'"$PREFIX"'/bin/singularity-desktop" \
              "/work/stage'"$PREFIX"'/bin/singularity-labwc-session" \
              "/work/stage'"$PREFIX"'/bin/labwc"; do
    [ -x "$staged" ] || {
        echo "ERROR: staged executable is missing: $staged" >&2; exit 1; }
done
[ -s "$SCHEMA_DIR/gschemas.compiled" ] || {
    echo "ERROR: compiled GSettings schema cache is missing or empty" >&2; exit 1; }

# GATE (static, O6N/Mali SceneFX): the staged labwc must not embed SceneFX GLSL
# with a quoted `#error` -- libmali (CIX Sky1, Valhall r53p0) rejects the double
# quote even inside a disabled preprocessor branch, so labwc cannot create its fx
# renderer and the Mali boot black-screens. This fails the payload build (amd64
# and arm64) if build/patch-singularity-scenefx.sh ever silently stops reaching
# the wrap. STAGE_PREFIX is derived from SCHEMA_DIR (already a staged path) so it
# needs no new host/container prefix splice. Hardware smoke:
# assets/singularity/scenefx-smoke/run_probe.sh on a Mali board.
STAGE_PREFIX="${SCHEMA_DIR%/share/glib-2.0/schemas}"
bash /ncz-build/check-singularity-shaders.sh "$STAGE_PREFIX/bin/labwc"

# --- singularity-boot-splash (NATIVE KMS boot splash — Plymouth replacement) --
# Separate upstream repo (github.com/singularityos-lab/singularity-boot-splash),
# NOT part of singularity-desktop. Toolkit-less libdrm + shared singularity-
# loginui Cairo renderer: owns the DRM device directly, animates the branded
# logo/loading-bar, hands off to the labwc greeter. Built here so it ships INSIDE
# the /opt/singularity payload alongside the greeter/lock/splash, all on the same
# loginui pixels. Replaces plymouth (which never covered Sky1s late KMS).
cd /work
command -v zig >/dev/null 2>&1 || {
    echo "ERROR: zig is required to build iride but is not on PATH" >&2; exit 1; }
if [ "$NCZ_SINGULARITY_TRACK_HEAD" = 1 ]; then
    git clone --depth 1 --recurse-submodules \
        https://github.com/singularityos-lab/singularity-boot-splash.git
else
    bash /ncz-build/singularity-pins.sh clone singularity-boot-splash singularity-boot-splash
fi
cd singularity-boot-splash
# The boot splash is its own repository, so its OWN sources take a queue too
# (the loginui queue below patches the renderer it bundles, not this repo).
if [ -d /ncz-patches/singularity-boot-splash ]; then
    for _p in /ncz-patches/singularity-boot-splash/*.patch; do
        [ -e "$_p" ] || continue
        if git apply --check "$_p" 2>/dev/null; then
            git apply "$_p"
            echo "    ncz patch applied (boot-splash repo): $(basename "$_p")"
        elif git apply --reverse --check "$_p" 2>/dev/null; then
            echo "    ncz patch already present (boot-splash repo): $(basename "$_p")"
        else
            echo "ERROR: ncz patch does not apply to singularity-boot-splash: $(basename "$_p")" >&2
            exit 1
        fi
    done
fi
# The boot splash bundles its OWN copy of singularity-loginui (the Cairo
# renderer that draws the logo and loading bar), so the loginui patches the
# desktop tree received above must be applied here as well, or the boot splash
# keeps the unpatched renderer while the session splash gets the fixed one.
# Same contract as the desktop loop: apply, or skip when already present, or
# fail the build. Only the loginui queue applies here; the other patch
# directories target subprojects this repository does not bundle.
if [ -d /ncz-patches/singularity-loginui ]; then
    for _p in /ncz-patches/singularity-loginui/*.patch; do
        [ -e "$_p" ] || continue
        # session-only patches target code the bundled loginui copy lacks
        # (the session splash renderer, brand.c).
        case "$_p" in *session-only*) echo "    ncz patch skipped (session-only): singularity-loginui/$(basename "$_p")"; continue ;; esac
        _lt=subprojects/singularity-loginui
        if git -C "$_lt" apply --check "$_p" 2>/dev/null; then
            git -C "$_lt" apply "$_p"
            echo "    ncz patch applied (boot-splash): singularity-loginui/$(basename "$_p")"
        elif git -C "$_lt" apply --reverse --check "$_p" 2>/dev/null; then
            echo "    ncz patch already present (boot-splash): singularity-loginui/$(basename "$_p")"
        else
            echo "ERROR: ncz patch does not apply to the boot-splash loginui: $(basename "$_p")" >&2
            exit 1
        fi
    done
fi
meson setup build --prefix='"$PREFIX"' --libdir=lib --buildtype=release
ninja -C build
DESTDIR=/work/stage meson install -C build
test -x "/work/stage'"$PREFIX"'/bin/singularity-boot-splash"

# ncz-loginui-reinstall-after-boot-splash - see the commit message: the boot-splash
# repo bundles its own loginui and installs it after the superproject, overwriting
# the patched header and archive. Put the superproject copies back.
_ncz_inc="/work/stage/opt/singularity/include"
_ncz_lib="/work/stage/opt/singularity/lib"
# Every one of the three must be present: a silent skip here would leave a mixed
# stage (patched header, unpatched archive) and the acceptance gate would be the
# only thing between that and a pinned payload.
for _lf in loginui.h widget.h; do
    [ -f "/work/singularity-desktop/subprojects/singularity-loginui/${_lf}" ] || {
        echo "ERROR: cannot reinstall ${_lf}: superproject copy missing" >&2; exit 1; }
    install -m 644 "/work/singularity-desktop/subprojects/singularity-loginui/${_lf}" "${_ncz_inc}/${_lf}"
done
[ -f /work/singularity-desktop/build/subprojects/singularity-loginui/libloginui.a ] || {
    echo "ERROR: cannot reinstall libloginui.a: superproject build archive missing" >&2; exit 1; }
install -m 644 /work/singularity-desktop/build/subprojects/singularity-loginui/libloginui.a "${_ncz_lib}/libloginui.a"

# --- iride runtime + compiled animated icons (fail-closed) -------------------
# libiride ships beside libsingularity so the fixed session LD_LIBRARY_PATH
# (= $PREFIX/lib) resolves it. Copy the zig-installed shared objects into the
# staged payload lib; the .deb packs the whole opt/singularity tree.
[ -e /usr/lib/libiride.so ] || {
    echo "ERROR: /usr/lib/libiride.so missing after the iride build" >&2; exit 1; }
cp -a /usr/lib/libiride.so* "${_ncz_lib}/"

# The iride icon compiler must have produced the animated icons: hold the staged
# count against the build tree, fail-closed (a green compile that installed
# nothing is exactly the silent miss this guards). No single named icon is
# asserted: the themes rename and move icons between theme directories (pin
# 3fa9d2e8 installs them under icons/Singularity, and the old
# hicolor singularity-account-secure-mail icon no longer exists).
# One installed .iride per iride/ source: compare the source count in the
# themes tree beside the superproject clone with the .iride files meson install
# left in $STAGE_PREFIX ($WORK_DIR is the /work bind, so either path names the
# same tree). Both counts are printed whatever the outcome; a source whose
# compile produced nothing, or a theme installed without its animated icons,
# shows up as a shortfall.
_iride_src_root="$WORK_DIR/singularity-desktop/subprojects/singularity-themes/iride"
_iride_themes_root=subprojects/singularity-themes/iride
[ -d "$_iride_themes_root" ] || _iride_themes_root="$_iride_src_root"
# Both are plain decimal counts (see _iride_count_or_die), never a path list.
_iride_src_count="$(_iride_count_or_die "$_iride_themes_root" themes sources)"
_iride_staged_count="$(_iride_count_or_die "$STAGE_PREFIX" stage)"
echo "    iride: iride/ .iride sources: $_iride_src_count ($_iride_themes_root), .iride files staged: $_iride_staged_count ($STAGE_PREFIX)"
if [ "$_iride_src_count" -le 0 ]; then
    echo "ERROR: no iride/ .iride sources under $_iride_themes_root; cannot verify the staged icons" >&2; exit 1
fi
[ "$_iride_staged_count" -ge "$_iride_src_count" ] || {
    echo "ERROR: staged $_iride_staged_count .iride icons for $_iride_src_count iride/ sources" >&2; exit 1; }

# AVX-512 gate (amd64): the baseline zig CPU must leave ZERO zmm / opmask
# instructions in any staged ELF, or the payload SIGILLs on Intel hosts without
# AVX-512 (the 2026-11-18 r2d incident). Only executables and shared objects are
# candidates (libraries need not be executable, so *.so* is matched by name as
# well), so icons and text files never reach objdump, and readelf settles
# ELF-ness and the machine instead of a magic-byte peek.
if [ "$(uname -m)" = x86_64 ]; then
    command -v objdump >/dev/null 2>&1 || {
        echo "ERROR: objdump (binutils) is required for the AVX-512 gate" >&2; exit 1; }
    command -v readelf >/dev/null 2>&1 || {
        echo "ERROR: readelf (binutils) is required for the AVX-512 gate" >&2; exit 1; }
    # AVX-512 is a zmm register operand (%zmm0..%zmm31) or an opmask register in
    # braces ({k1}..{k7}); objdump without -M intel prints operands AT&T-style,
    # so every register carries a leading %. Kept in a variable so the pattern
    # is not re-parsed by the shell.
    _avx512_re="%zmm[0-9]+|[{]%k[1-7][}]"
    _zmm_total=0
    # Executables carry the execute bit; shared objects often do not (0755 is
    # not required for a .so), so match their names too rather than trust the
    # mode alone.
    while IFS= read -r -d "" _elf; do
        _eh="$(readelf -h "$_elf" 2>/dev/null)" || continue
        case "$_eh" in
            *"Machine:"*"X86-64"*) ;;
            *) continue ;;
        esac
        # One instruction per disassembly line, and grep -o yields one match
        # per AVX-512 operand on it (a zmm operand AND an opmask on the same
        # line counts as two), so neither is under-counted.
        _n="$(objdump -d "$_elf" 2>/dev/null | grep -Eo "$_avx512_re" | wc -l || true)"
        case "$_n" in ""|*[!0-9]*) _n=0 ;; esac
        _zmm_total=$((_zmm_total + _n))
    done < <(find "$STAGE_PREFIX" -type f \( -perm -u+x -o -name "*.so" -o -name "*.so.*" \) -print0)
    [ "$_zmm_total" -eq 0 ] || {
        echo "ERROR: $_zmm_total AVX-512 (zmm/opmask) instructions in staged amd64 ELFs" >&2; exit 1; }
    echo "    AVX-512 gate: 0 zmm/opmask instructions in staged amd64 ELFs"
fi

# Package. Paths are opt/singularity/... so `tar -C /` lands at /opt/singularity.
cd /work/stage
tar -czf /out/singularity-opt.tgz opt/singularity
echo "STAGED $(du -h /out/singularity-opt.tgz | cut -f1)"

# Provenance sidecar: the upstream commit of every repository that went into
# this tarball, bound to it by sha256. Recovering what r199 was built from
# took a time-window argument over upstream history because nothing recorded
# it; this is that record.
_tgz_sha="$(sha256sum /out/singularity-opt.tgz | cut -d" " -f1)"
[ -n "$_tgz_sha" ]
{
    echo "# singularity-opt.tgz sha256 $_tgz_sha"
    if [ "$NCZ_SINGULARITY_TRACK_HEAD" = 1 ]; then echo "# mode track-head (NOT pinned)";
    elif [ -n "${SINGULARITY_SOURCE_DIR:-}" ]; then echo "# mode local-source-dir (NOT pinned)";
    else echo "# mode pinned"; fi
    bash /ncz-build/singularity-pins.sh provenance /work/singularity-desktop /work/vetro /work/singularity-boot-splash /work/iride
} > /out/singularity-opt.tgz.sources
echo "== upstream sources =="; cat /out/singularity-opt.tgz.sources

# Depends sidecar for build-singularity-deb.sh. Derived HERE because this
# container is the one userland where every library the payload links is
# installed, at exactly the versions it was linked against (dpkg-shlibdeps
# reads their shlibs/symbols files). Bound to the tarball by sha256 so a
# stale sidecar can never describe a different payload.
bash /ncz-build/singularity-deb-depends.sh --direct \
    --payload-sha256 "$(sha256sum /out/singularity-opt.tgz | cut -d" " -f1)" \
    -o /out/singularity-opt.tgz.depends /work/stage
grep "^Depends: " /out/singularity-opt.tgz.depends
'

# Pin the container platform explicitly. Without this, a locally-cached
# image under the SAME tag but a DIFFERENT architecture (e.g. pulled earlier
# in a session doing arm64 work) is reused as-is by both docker and podman --
# no re-resolve, no warning -- and the whole build silently runs under qemu
# emulation for the wrong target. Caught 2026-09-15 building this natively
# on an amd64 build host: "debian:forky" was still cached from an arm64 pipeline
# run earlier the same session, so uname -m inside the container reported
# aarch64 despite the host being amd64, and apt pulled arm64 packages the
# whole way through with no visible error.
case "$(dpkg --print-architecture 2>/dev/null || uname -m)" in
    amd64|x86_64) NCZ_CONTAINER_PLATFORM=linux/amd64 ;;
    arm64|aarch64) NCZ_CONTAINER_PLATFORM=linux/arm64 ;;
    *) NCZ_CONTAINER_PLATFORM="" ;;
esac

echo "== running build in $IMAGE ($CE)${NCZ_CONTAINER_PLATFORM:+ platform=$NCZ_CONTAINER_PLATFORM} =="
CE_ARGS=(--rm --network="$CONTAINER_NETWORK" -v "$OUT":/out \
         -v "$WORK_DIR":/work \
         -v "$REPO_ROOT/build":/ncz-build:ro \
         -e SRC_REF="$SRC_REF" -e SINGULARITY_METADATA_SEARCH_DEV="$METADATA_SEARCH_DEV" \
         -e NCZ_SINGULARITY_TRACK_HEAD="$TRACK_HEAD" \
         -e NCZ_SINGULARITY_TMPDIR="$NCZ_SINGULARITY_TMPDIR")
# Optional exact SceneFX commit for the wrap the compositor-pins resolver
# freezes (build/patch-singularity-scenefx.sh honours it). Unset -> the helper
# resolves labwc's scenefx.wrap revision itself.
[ -n "${NCZ_SCENEFX_SHA:-}" ] && CE_ARGS+=(-e NCZ_SCENEFX_SHA="$NCZ_SCENEFX_SHA")
# Another wlroots commit than the one build/pin-singularity-wlroots.sh names.
[ -n "${NCZ_WLROOTS_COMMIT:-}" ] && CE_ARGS+=(-e NCZ_WLROOTS_COMMIT="$NCZ_WLROOTS_COMMIT")
# Which bundled apps to build (meson -Dapps: all, core, essential). Default: the superproject default (all).
[ -n "${NCZ_SINGULARITY_APPS:-}" ] && CE_ARGS+=(-e NCZ_SINGULARITY_APPS="$NCZ_SINGULARITY_APPS")
if [ "$TRACK_HEAD" != 1 ]; then
    CE_ARGS+=(-v "$PINS_FILE":/ncz-pins.tsv:ro -e NCZ_SINGULARITY_PINS=/ncz-pins.tsv)
    # Host-refreshed mirror at an explicitly computed path, mounted read-only
    # at a fixed container path -- decoupled from the tree layout.
    CE_ARGS+=(-v "$PIN_CACHE_HOST":/ncz-pin-cache:ro -e NCZ_SINGULARITY_PIN_CACHE=/ncz-pin-cache)
    # An explicit SINGULARITY_REPO / VETRO_REPO (e.g. a local mirror) still
    # supplies the bytes; the commit still comes from the pin file.
    [ -n "${SINGULARITY_REPO:-}" ] && CE_ARGS+=(-e SINGULARITY_REPO_OVERRIDE="$SINGULARITY_REPO")
    [ "$VETRO_REPO" != "https://github.com/singularityos-lab/vetro" ] && CE_ARGS+=(-e VETRO_REPO_OVERRIDE="$VETRO_REPO")
fi
[ -n "$NCZ_CONTAINER_PLATFORM" ] && CE_ARGS+=(--platform "$NCZ_CONTAINER_PLATFORM")
# On an SELinux-enforcing host the bind mount is unwritable from inside the
# container, and the build only discovers it at the very END -- every subproject
# compiles and installs to /work/stage, then the final tar dies with
#     tar (child): /out/singularity-opt.tgz: Cannot open: Permission denied
#     tar: /out/singularity-opt.tgz: Cannot write: Broken pipe
# The "Broken pipe" is the visible line and is a red herring; the permission
# error above it is the cause. Disable labelling for the mount rather than
# relabelling the tree, which is what y6-run-ultra.sh already does on this host
# for the same reason. Podman only -- docker does not take this flag the same
# way, and this was written on a host without SELinux enforcing.
# NOTE (2026-09-05): basename "$CE" alone is NOT reliable -- podman-docker
# installs a /usr/bin/docker that IS podman under the hood (command -v docker
# picks it first, so $CE resolves to "docker" even on a podman-only host).
# "$CE --version" still prints "podman version ..." in that case since it is
# literally exec-ing the podman binary, so check the version STRING instead
# of the resolved binary's name.
if "$CE" --version 2>/dev/null | grep -qi podman && [ "$(getenforce 2>/dev/null)" = Enforcing ]; then
    CE_ARGS+=(--security-opt label=disable)
    echo "   note: SELinux enforcing -- adding --security-opt label=disable for the /out mount"
fi
if [ -d "$REPO_ROOT/assets/singularity/sit-stack" ]; then
    CE_ARGS+=(-v "$REPO_ROOT/assets/singularity/sit-stack":/ncz-sit-stack:ro)
fi
if [ -n "${NCZ_FOUNDATION_SDK:-}" ]; then
    [ -x "$NCZ_FOUNDATION_SDK/bin/foundationc" ] || { echo "ERROR: NCZ_FOUNDATION_SDK=$NCZ_FOUNDATION_SDK has no bin/foundationc" >&2; exit 1; }
    CE_ARGS+=(-v "$NCZ_FOUNDATION_SDK":/opt/foundation:ro -e NCZ_FOUNDATION_BIN=/opt/foundation/bin)
fi
if [ -n "$SRC_DIR" ]; then
    CE_ARGS+=(-v "$SRC_DIR":/src:ro -e SINGULARITY_SOURCE_DIR=/src)
fi
# Our downstream patch queue. The build clones its own copy of the source
# INSIDE the container, so assets/singularity/patches/ is invisible to it
# unless mounted -- which is why a tarball built here was a clean upstream
# baseline and silently did NOT contain our labwc fix. Mount it read-only.
NCZ_PATCHES="${NCZ_SINGULARITY_PATCHES:-$REPO_ROOT/assets/singularity/patches}"
if [ -d "$NCZ_PATCHES" ]; then
    CE_ARGS+=(-v "$NCZ_PATCHES":/ncz-patches:ro)
fi
# SceneFX patches for labwc's meson wrap (not a superproject submodule, so it
# cannot live under assets/singularity/patches/). Applied by
# build/patch-singularity-scenefx.sh. Mounted read-only like the main queue.
NCZ_SCENEFX_PATCHES="$REPO_ROOT/assets/singularity/scenefx-patches"
if [ -d "$NCZ_SCENEFX_PATCHES" ]; then
    CE_ARGS+=(-v "$NCZ_SCENEFX_PATCHES":/ncz-scenefx-patches:ro)
fi
"$CE" run "${CE_ARGS[@]}" "$IMAGE" bash -euo pipefail -c "$BUILD_SCRIPT"

echo ""
echo "== done =="
ls -lh "$OUT/singularity-opt.tgz"
echo "  top entries:"; tar tzf "$OUT/singularity-opt.tgz" | awk 'NR <= 3 { print }'

if [ "$PUSH_STORE" = 1 ]; then
    STAGE_HOST="${STAGE_DEST%%:*}"; STAGE_DIR="${STAGE_DEST#*:}"
    echo "== staging on the artifact store ($STAGE_DEST) =="
    # Maintainer push path: NCZ_STORE_PASS from the environment (sshpass -e), else SSH keys.
    if [ -n "${NCZ_STORE_PASS:-}" ]; then
        export SSHPASS="$NCZ_STORE_PASS"
        GIT_SSH="${GIT_SSH:-sshpass -e ssh -o PubkeyAuthentication=no}"
        SCP_CMD="sshpass -e scp -o PubkeyAuthentication=no"
    else
        GIT_SSH="${GIT_SSH:-ssh}"
        SCP_CMD="scp"
    fi
    $GIT_SSH "$STAGE_HOST" "mkdir -p $STAGE_DIR" || true
    $SCP_CMD \
        "$OUT/singularity-opt.tgz" "$STAGE_DEST/" \
        && echo "  pushed to $STAGE_DEST/singularity-opt.tgz"
fi

echo ""
echo "Next: stage into the repo for the image build:"
echo "  cp $OUT/singularity-opt.tgz assets/singularity/singularity-opt.tgz"
echo "(the blob is gitignored — build-squashfs-layers.sh bakes it into desktop.squashfs.)"
