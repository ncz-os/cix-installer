#!/bin/bash
# build-kernel-debs.sh — debianize the staged cixmini kernel for APT/OTA.
#
# Builds the cixmini boot transition, Linux image and matching headers.
# ncz-boot-refresh publishes the installed ESP menu.
#
# 2026-08-21: legacy 7.0.12-cix-sky1-next channel retired.
# The shipping channel is named "mainline" (assets/kernel/mainline): the single
# unified 7.3 Sky1 kernel; the DEFAULT kernel of every ncz image is named in
# assets/kernel/default-kernel.json (one source of truth, operator 2026-11-12
# 01:35Z). There is no edge channel
# (retired 2026-10-05). Both policy lines are packaged under their own
# linux-image-<KVER>/linux-headers-<KVER> names so they remain co-installable.
set -euo pipefail
umask 022   # reproducible file modes: the version gate compares content, modes included

# --print-build-rev: print the rNNN packaging revision this tree would build
# for the next (mainline) line and exit, before anything is written.
# Recognised in any argument position (it was $1 only, and anywhere else the
# full packaging path ran, starting with rm -rf $OUT). The rNNN shape is the
# historical CLI contract (docs/BUILD-RUNBOOK.md, test-kernel-revision-pin.sh).
# --print-pkg-version: print the FULL per-line Debian package version
# (<kver>+rNNN) instead: next line by default, stable with
# BUILD_REV_OVERRIDE=stable.
# --print-deb-epoch: print the SOURCE_DATE_EPOCH (member mtime) the debs of that
# revision would carry and exit, also before anything is written.
_PRINT_BUILD_REV=0
_PRINT_PKG_VERSION=0
_PRINT_DEB_EPOCH=0
for _arg in "$@"; do
    case "$_arg" in
        --print-build-rev) _PRINT_BUILD_REV=1 ;;
        --print-pkg-version) _PRINT_PKG_VERSION=1 ;;
        --print-deb-epoch) _PRINT_DEB_EPOCH=1 ;;
    esac
done

SCRIPT_PATH="$(readlink -f "${BASH_SOURCE[0]}")"
REPO="$(cd "$(dirname "$SCRIPT_PATH")/.." && pwd)"   # cix-installer/
ASSETS="$REPO/assets/kernel"
# shellcheck source=lib/kernel-lines.sh
. "$REPO/build/lib/kernel-lines.sh"
NCZ_KL_STRICT=1
export NCZ_KL_STRICT
ncz_kl_validate --strict
OUT="$REPO/build/kernel-debs"

# ---------------------------------------------------------------------------
# Reproducible .debs (r203 arm64 provenance finding, 2026-10-10).
#
# The kernel packages must be byte-identical across runs and hosts or their
# reviewed ledger rows in manifests/ncz-packages.tsv can never match: two
# builds of the SAME staged kernel 20 s apart produced four different sha256s
# because every staged file kept its wall-clock mtime and Installed-Size came
# from `du -sk` (allocated blocks, filesystem-dependent -- the same defect the
# peer fixed for ncz-apt-policy 1.0.1).  Anchor SOURCE_DATE_EPOCH to the PINNED
# substrate snapshot epoch (manifests/base.pin), NOT the packaging script's own
# commit time and NOT the build's global git-commit epoch: a commit anchor moves
# on every rebase (the arm64 "pinned reproduction" is a rebased branch) and
# forces a ledger re-derivation each time; the snapshot column is the stable
# build-wide temporal anchor.  Then clamp every staged mtime to it before
# dpkg-deb and compute Installed-Size from the actual file sizes.  The bytes
# change only when the package content changes.
_kernel_sde_stamp="$(awk -F'\t' '$1=="arm64"{print $4}' "$REPO/manifests/base.pin" 2>/dev/null | head -1)"
SOURCE_DATE_EPOCH="$(python3 -I "$REPO/build/lib/reproducible.py" snapshot-epoch \
    "${_kernel_sde_stamp:-20261005T120000Z}" 2>/dev/null || true)"
: "${SOURCE_DATE_EPOCH:=1791201600}"   # 20261005T120000Z fallback
export SOURCE_DATE_EPOCH
# host-independent Installed-Size (KiB, rounded up): sum real file sizes
installed_size_kb() {
    find "$1" -type f -printf '%s\n' 2>/dev/null \
        | awk '{s+=$1} END{printf "%d", (s+1023)/1024}'
}
# normalise modes + clamp every member mtime to SOURCE_DATE_EPOCH so dpkg-deb
# emits a deterministic control.tar + data.tar
repro_finalize_root() {
    local r="$1"
    find "$r" -type d -exec chmod 0755 {} + 2>/dev/null || true
    find "$r" -exec touch -h -d "@$SOURCE_DATE_EPOCH" {} + 2>/dev/null || true
}
# Default revision must never be older than what is already published, or the
# "new" kernel is a DOWNGRADE and apt silently keeps the installed one. r211 is
# the published rc7 build (2026-08-11); bump this when the kernel is rebuilt.
# r245 = the binder-enabled 7.2 build (CONFIG_ANDROID_BINDER_IPC/BINDERFS=y),
# staged in assets/kernel/edge and KVM-boot-gated. r212 was the last
# pre-binder revision. Bumping this is NOT cosmetic: the revision is the only
# thing that distinguishes the two packages, because the kernel VERSION string
# is 7.2.0-sky1-ncz in both. Leaving it at r212 would ship a binder kernel
# labelled as the non-binder one -- apt would consider it already installed,
# and anyone reading the version would be told something false.
# r246 = first OTA install with the headers .deb package fix included; same
# kernel VERSION, but the postinst is the OTA-DKMS-HEADER-FIX-2026-08-21
# sequence, so a board coming from r245 will accept the upgrade cleanly
# (without it, every r245 board has manually-fixed headers on disk that the
# r246 postinst must reconcile against).
# r247 = headers .deb postinst sequencing finalized; same fix, no behaviour
# change visible to the user. The revision is bumped because nothing else is.
# r248 = same fix, identical control; the bump exists to outrank any local
# rebuild of r247 that did NOT include the fix, so an installed board picks
# up the real fix on the next apt run.
# r249 = real post-0220/0221 kernel rebuild; also teaches the OTA boot helper
# to discover the current -sky1-ncz edge kernel suffix instead of only the
# retired -cix-sky1-next suffix.
# r250 = v7.2 MAINLINE release rebuild after the rc7 regression; same
# KERNELRELEASE, but the Image source identity is the v7.2 tag commit.
# r251 = same v7.2 release base plus patch 0222 for lost USB2 connect events
# on powered but runtime-suspended Sky1 hub ports.
# r252 = patch 0223, DisplayPort-audio ELD fix; same KERNELRELEASE.
# r253 = same r252 kernel content, but linux-headers-cixmini postinst now
# finds /usr/sbin/dkms even when dpkg invokes it with a non-sbin PATH.
# r254 = srcshelton audio follow-up: fold DPTX shutdown cleanup into 0223
# and add the reconciled CIX ASoC/I2S/HDMI-codec hardening patch as 0224.
# r255 = same r254 kernel content -- fixes linux-headers-cixmini postinst
# to FORCE dkms rebuilds (dkms remove + autoinstall) instead of relying on
# plain `dkms autoinstall`, which silently skips a package DKMS already
# considers installed for KVER. Confirmed live on O6N: a stale mali_kbase
# from a prior manual DKMS fix caused a symbol-CRC mismatch that hung the
# default boot after upgrading straight from r252 to r254.
# r256 = same r254 kernel content -- r255's fix was itself wrong: `dkms
# remove -k $KVER` on a package's only remaining kernel version drops it
# from `dkms status` entirely, not just its KVER build, so the follow-up
# `dkms autoinstall` had nothing registered left to rebuild -- confirmed
# live on O6N, dkms status came back completely empty after r255's
# postinst ran. r256 instead force-builds+force-installs each already-
# registered package directly (dkms build/install --force), matching the
# manual recovery that actually worked, and only uses `dkms autoinstall`
# afterward as a catch-all for genuinely new registrations.

# r257 = display-cluster synthesis (patch 0225) + NFS client + vhost-net.
# 0225 makes the driver synthesize the linlondp cluster when firmware omits
# the CIXH50C0 ACPI device, so MS-R1 gets ONE DRM card instead of four.
# Measured cause of Chromium losing gpu_compositing on MS-R1 (its Ozone layer
# logs "Preferred drm_render_node not found, picking linlondp" and then
# disables gpu compositing; O6N, which has a single card, shows neither).
# Also adds CONFIG_NFS_FS/NFS_V4/SUNRPC -- absent entirely before, so no Sky1
# board on this kernel could mount the NFS artifact-store shares -- and CONFIG_VHOST_NET
# for KVM hosts.
# r258 = r257 (patch 0225 display-cluster synthesis + NFS client + vhost-net)
# PLUS the restored desktop capability set. The defconfig was derived from a
# board-bringup config and whole categories were simply absent: CONFIG_TUN was
# missing, so NO VPN of any kind could work (OpenVPN/WireGuard/Tailscale/
# ZeroTier all need /dev/net/tun) while wireguard-tools shipped in
# manifests/desktop.pkgs against a kernel that could not run it. Same shape for
# USB audio and webcams (SND_USB_AUDIO, USB_VIDEO_CLASS), USB-serial adapters
# (CP210x/FTDI/CH341/PL2303 -- on a dev-board distro whose own docs drive
# boards over ttyUSB), exFAT, CIFS, LUKS (DM_CRYPT) and Bluetooth HID.
# All added as modules, so the boot path is unchanged. Verified present in the
# BUILT .config, not just the defconfig -- olddefconfig silently drops symbols
# whose dependencies are unmet.
# The revision must follow the kernel that is actually staged. It was a constant
# (r258) while assets/kernel/edge pointed at r277, so images shipped
# linux-image-cixmini 7.2.8-sky1-ncz+r258, which sorts BELOW the +r277 already
# installed on boards from the previous image and silently loses to it in apt.
# Derive it from the staging directory name (rNNN-<kver>-...) and refuse a
# BUILD_REV override that is older than the staged directory.
# The revision is PER LINE (docs/KERNEL-TWO-LINE-PLAN.md): each Sky1 line is
# packaged at its PKG_<line>_arm64 pin from assets/kernel/KERNEL-LINES (the
# versioned linux-image-<kver> / linux-headers-<kver> pairs are named
# <pkg-ver>_<pkg-ver>_arm64.deb and carry exactly that version). The two lines
# sort independently, so there is no single BUILD_REV any more.
#
# The mainline.deb-revision file (assets/kernel/mainline.deb-revision) still
# guards the NEXT line only: it is the packaging revision for the release that
# assets/kernel/mainline.release points at. It is checked against the staged
# release directory (never older) before anything is packaged, and -- when
# that release is the current next line -- against PKG_next_arm64 (the two
# must agree, so a repackaging bump can never be silently ignored).
_MAINLINE_DIR_NAME="$(sed 's/#.*//' "$REPO/assets/kernel/mainline.release" 2>/dev/null | tr -d '[:space:]')"
if [ -z "$_MAINLINE_DIR_NAME" ]; then
    _MAINLINE_LINK="$(readlink "$REPO/assets/kernel/mainline" 2>/dev/null || true)"
    _MAINLINE_DIR_NAME="$(basename "${_MAINLINE_LINK:-mainline}")"
fi
_MAINLINE_REV=""
case "$_MAINLINE_DIR_NAME" in r[0-9]*-*) _MAINLINE_REV="${_MAINLINE_DIR_NAME%%-*}" ;; esac
case "${_MAINLINE_REV#r}" in *[!0-9]*) _MAINLINE_REV="" ;; esac
# A repackaging of the staged release (same Image, different deb content) gets
# its own revision without a new staging directory: r293 (2026-10-27) is the
# r292 release with rebuilt overlays and a fixed headers tree.  The revision is
# tracked in assets/kernel/mainline.deb-revision, so a clean build produces the
# debs kernel-manifest.json pins instead of +r292 (the 2026-10-29 R2 failure).
_DEB_REV=""
_DEB_REV_FILE="$REPO/assets/kernel/mainline.deb-revision"
if [ -e "$_DEB_REV_FILE" ]; then
    _DEB_REV="$(sed 's/#.*//' "$_DEB_REV_FILE" | tr -s '[:space:]' ' ' | sed 's/^ //; s/ $//')"
    case "$_DEB_REV" in
        r[0-9]*) case "${_DEB_REV#r}" in *[!0-9]*) _DEB_REV="" ;; esac ;;
        *) _DEB_REV="" ;;
    esac
    if [ -z "$_DEB_REV" ]; then
        echo "ERROR: $_DEB_REV_FILE (assets/kernel/mainline.deb-revision) must hold exactly one rNNN value" >&2
        exit 1
    fi
    if [ -n "$_MAINLINE_REV" ] && [ "${_DEB_REV#r}" -lt "${_MAINLINE_REV#r}" ]; then
        echo "ERROR: assets/kernel/mainline.deb-revision $_DEB_REV is older than the staged kernel directory ($_MAINLINE_DIR_NAME)" >&2
        exit 1
    fi
fi
# Resolve the per-line package revisions from KERNEL-LINES.
_PKG_STABLE="$(ncz_kl_pkg stable arm64)" || { echo "ERROR: cannot resolve Sky1 stable package version" >&2; exit 1; }
_PKG_NEXT="$(ncz_kl_pkg next arm64)" || { echo "ERROR: cannot resolve Sky1 next package version" >&2; exit 1; }
# Extract the +rNNN packaging revision from the next-line package version
# (<kver>+rNNN): the trailing run after the last '+'.
_NEXT_REV=""
case "$_PKG_NEXT" in
    *+r[0-9]*) _NEXT_REV="${_PKG_NEXT##*+r}" ;;
    *) _NEXT_REV="" ;;
esac
case "${_NEXT_REV}" in *[!0-9]*) _NEXT_REV="" ;; esac
# A next-line pin without a usable +rNNN revision must fail CLOSED: an empty
# _NEXT_REV used to skip the downgrade guard below and leave CIXMINI_BOOT_VER
# falling back to the staged-directory revision (or an invalid "1.9+r").
if [ -z "$_NEXT_REV" ]; then
    echo "ERROR: PKG_next_arm64 ($_PKG_NEXT) carries no +rNNN packaging revision; refusing to build" >&2
    exit 1
fi
# The stable line sorts independently: extract its revision the same way and
# refuse a pin without one (it can never be packaged or epoch-frozen).
_STABLE_REV=""
case "$_PKG_STABLE" in
    *+r[0-9]*) _STABLE_REV="${_PKG_STABLE##*+r}" ;;
    *) _STABLE_REV="" ;;
esac
case "${_STABLE_REV}" in *[!0-9]*) _STABLE_REV="" ;; esac
if [ -z "$_STABLE_REV" ]; then
    echo "ERROR: PKG_stable_arm64 ($_PKG_STABLE) carries no +rNNN packaging revision; refusing to build" >&2
    exit 1
fi
if [ -n "$_MAINLINE_REV" ] && [ "$_NEXT_REV" -lt "${_MAINLINE_REV#r}" ] 2>/dev/null; then
    echo "ERROR: PKG_next_arm64 ($_PKG_NEXT, revision r$_NEXT_REV) is older than the staged kernel directory ($_MAINLINE_DIR_NAME)" >&2
    exit 1
fi
# Same downgrade guard for the stable line: PKG_stable_arm64 must never be
# older than the release assets/kernel/stable.release points at.
_STABLE_DIR_NAME="$(sed 's/#.*//' "$REPO/assets/kernel/stable.release" 2>/dev/null | tr -d '[:space:]' || true)"
_STABLE_RELEASE_REV=""
case "$_STABLE_DIR_NAME" in r[0-9]*-*) _STABLE_RELEASE_REV="${_STABLE_DIR_NAME%%-*}" ;; esac
case "${_STABLE_RELEASE_REV#r}" in *[!0-9]*) _STABLE_RELEASE_REV="" ;; esac
if [ -n "$_STABLE_RELEASE_REV" ] && [ "$_STABLE_REV" -lt "${_STABLE_RELEASE_REV#r}" ] 2>/dev/null; then
    echo "ERROR: PKG_stable_arm64 ($_PKG_STABLE, revision r$_STABLE_REV) is older than the staged stable kernel directory ($_STABLE_DIR_NAME)" >&2
    exit 1
fi
# mainline.deb-revision guards the release mainline.release points at. When
# that release IS the current next line, a repackaging bump must not be
# silently ignored: the versioned deb carries PKG_next_arm64, so the pin and
# the deb-revision must agree (bump KERNEL-LINES and the ledger together with
# the repackaging revision). A deb-revision for an older staged kver is out of
# scope here -- it only feeds the rNNN query below.
_NEXT_KVER="$(ncz_kl_kver next arm64)" || { echo "ERROR: cannot resolve Sky1 next KVER" >&2; exit 1; }
_QUERY_FALLBACK_REV="${_MAINLINE_REV:-r258}"
case "$_MAINLINE_DIR_NAME" in
    r[0-9]*-"$_NEXT_KVER"-[0-9]*)
        # The staged directory IS the next line: with no mainline.deb-revision the
        # next-line packaging revision is PKG_next_arm64's, not the directory's.
        _QUERY_FALLBACK_REV="r$_NEXT_REV"
        if [ -n "$_DEB_REV" ] && [ "$_DEB_REV" != "r$_NEXT_REV" ]; then
            echo "ERROR: assets/kernel/mainline.deb-revision ($_DEB_REV) disagrees with PKG_next_arm64 ($_PKG_NEXT); bump KERNEL-LINES and the ledger together with the repackaging revision" >&2
            exit 1
        fi ;;
esac
# Everything above only READS the tree.  The rNNN checks stay ahead of the
# query on purpose: a revision this script would refuse to build is not "the
# revision this tree would build", so the query fails exactly as the build does.
if [ "$_PRINT_BUILD_REV" = 1 ]; then
    # Historical rNNN contract (docs/BUILD-RUNBOOK.md: must equal
    # assets/kernel/mainline.deb-revision when present): the next-line
    # packaging revision. BUILD_REV env override wins, then the repackaging
    # file, then the staged directory. Query only -- the build itself is
    # per-line (PKG_<line>_arm64) and never reads this value.
    _query_rev="${BUILD_REV:-${_DEB_REV:-$_QUERY_FALLBACK_REV}}"
    # The rNNN contract binds the OUTPUT too: _DEB_REV and _MAINLINE_REV are
    # validated above, but a caller-supplied BUILD_REV override was not -- a
    # full Debian version (or any non-rNNN string) used to be printed verbatim
    # and its numeric downgrade check silently skipped. Refuse it instead.
    case "$_query_rev" in
        r[0-9]*) case "${_query_rev#r}" in *[!0-9]*) _query_rev="" ;; esac ;;
        *) _query_rev="" ;;
    esac
    if [ -z "$_query_rev" ]; then
        echo "ERROR: BUILD_REV=${BUILD_REV:-} is not an rNNN packaging revision; --print-build-rev reports rNNN (use --print-pkg-version for the full Debian version)" >&2
        exit 1
    fi
    if [ -n "$_MAINLINE_REV" ] && [ "${_query_rev#r}" -lt "${_MAINLINE_REV#r}" ] 2>/dev/null; then
        echo "ERROR: BUILD_REV=$_query_rev is older than the staged kernel directory ($_MAINLINE_DIR_NAME); refusing to build a downgrade-labelled kernel deb" >&2
        exit 1
    fi
    printf '%s\n' "$_query_rev"
    exit 0
fi
if [ "$_PRINT_PKG_VERSION" = 1 ]; then
    # Full per-line Debian version: next line by default, stable with
    # BUILD_REV_OVERRIDE=stable (the two-line replacement for the old
    # full-version --print-build-rev behaviour).
    case "${BUILD_REV_OVERRIDE:-}" in
        stable) printf '%s\n' "$_PKG_STABLE" ;;
        *) printf '%s\n' "$_PKG_NEXT" ;;
    esac
    exit 0
fi

# cixmini-boot retires the Preview 4 writer and pulls in the shared tool. Its
# revision follows the NEXT-line packaging revision (the default line is
# packaged with the mainline pointer's rNNN; the stable line sorts
# independently at its own PKG_stable_arm64 revision). _NEXT_REV is guaranteed
# non-empty above -- no silent fallback to the staged-directory revision.
CIXMINI_BOOT_VER="1.9+$(ncz_kl_get BOOT_REV_arm64)"
# The image/headers Depends floor is a constant, NOT the next-line revision: the
# cixmini-boot payload is the same transition package at every 1.9+rNNN, so any
# 1.9 build at or above the first two-line revision (r310) satisfies it. Tying
# the floor to _NEXT_REV changed the bytes of the STABLE line debs on every
# next-line bump while their version stayed the same (r315 stable vs the r316
# next bump, 2026-12-11), so a pinned stable pair could never rebuild
# byte-identically to its ledger row.
CIXMINI_BOOT_MIN_VER="1.9+r310"

# mtime epoch of every deb this script writes, fixed per kernel revision once its debs are
# recorded in manifests/ncz-packages.tsv. The snapshot-derived value above moves with every
# base.pin refresh: the r289 debs were built at the 20261005 snapshot, and after the 20261012
# refresh the same inputs produced other bytes. NCZ_KERNEL_DEB_EPOCH overrides (one-off).
#
# The freeze is PER LINE: it keys on the package version of the line being
# packaged (<kver>+rNNN), never on a single global revision. Resolving it once
# from $_PKG_NEXT made the stable-line arms (*+r305) unreachable -- stable
# silently inherited next's epoch, which breaks byte-reproducibility the
# moment the two lines' frozen epochs differ. Each line resolves its own
# epoch below and again inside the build loop.
_SNAPSHOT_EPOCH="$SOURCE_DATE_EPOCH"
kernel_deb_epoch() {
    # $1 = package version (<kver>+rNNN) of the line being packaged.
    # A per-KVER revision that is already pinned keeps the epoch its debs were
    # built at; otherwise a substrate re-pin changes their bytes and the kernel
    # pin refuses the rebuild.
    case "$1" in
        7.4.0-sky1-ncz+r4) printf '%s\n' 1798252270; return ;;   # 2026-12-26T02:31:10Z (ledger rows for r4 and boot r328)
        7.4.0-sky1-ncz+r1) printf '%s\n' 1797216363; return ;;   # 2026-12-14T02:46:03Z (ledger rows for r1 and boot r323)
    esac
    # Final Sky1 releases from 7.4.0 use per-KVER revisions; do not
    # collide with historical wildcard revision entries below.
    if [[ "$1" =~ ^([0-9]+)\.([0-9]+)\.([0-9]+)(-[0-9]+)?-sky1-ncz\+r[0-9]+$ ]]; then
        if (( 10#${BASH_REMATCH[1]} > 7 || (10#${BASH_REMATCH[1]} == 7 && 10#${BASH_REMATCH[2]} >= 4) )); then
            printf '%s\n' "$_SNAPSHOT_EPOCH"; return
        fi
    fi
    case "$1" in
        *+r289) printf '%s\n' 1791201600 ;;   # 2026-10-05T12:00:00Z (ledger rows for r289)
        *+r290) printf '%s\n' 1791772496 ;;   # 2026-10-12T02:34:56Z, base.pin arm64 snapshot (ledger rows for r290)
        # r293 was pinned (100bd157) from debs built at the 20261018T082309Z snapshot; the
        # 20261102T082611Z re-pin (c9b4ef0d) moved every member mtime and the vendor-mirror
        # kernel pin refused the repack (2026-11-07).  Freeze each revision when it is pinned
        # (build/test-kernel-revision-pin.sh 3c fails otherwise).
        *+r293) printf '%s\n' 1792311789 ;;   # 2026-10-18T08:23:09Z, base.pin arm64 snapshot (kernel-manifest.json r293)
        *+r298) printf '%s\n' 1793607971 ;;   # 2026-11-02T08:26:11Z, base.pin arm64 snapshot (kernel-manifest.json r298)
        *+r299) printf '%s\n' 1793607971 ;;   # 2026-11-02T08:26:11Z, base.pin arm64 snapshot (kernel-manifest.json r299)
        # r304 was pinned but never frozen here (the 3c rule): the 2026-11-14 rebuild
        # re-derived member mtimes and both arm64 variants died at pin-coherence /
        # provenance-inputs.  Freeze r304 at its base.pin arm64 snapshot epoch like
        # r298/r299 -- 1794191120 = 20261109T022520Z, the epoch the r304 pin set was
        # built at (headers/image reproduce their pins byte-exact there; cixmini-boot
        # re-pinned for generator drift, see its ledger row).
        # r303 (7.4.0-rc3-sky1-ncz, the 26.10 Cygnus PR4 arm64 kernel) was staged with the
        # r298/r299 epoch (PROVENANCE: NCZ_KERNEL_DEB_EPOCH=1793607971) but never frozen here,
        # so a rebuild re-derived the member mtimes and produced other bytes than the ledger pins.
        *+r303) printf '%s\n' 1793607971 ;;   # 2026-11-02T08:26:11Z, as staged (kernel-manifest.json r303)
        *+r304) printf '%s\n' 1794191120 ;;   # 2026-11-09T02:25:20Z, base.pin arm64 snapshot (kernel-manifest.json r304)
        # r305 is the stable-line package revision (KERNEL-LINES PKG_stable_arm64 =
        # 7.3.5-sky1-ncz+r305).  It was pinned on 2026-11-23 (see docs/kernel/sky1-two-
        # line-packaging-20261123.md).  Freeze it at the base.pin arm64 snapshot epoch
        # used for the r304/r305 pair build (20261123 staging pool).
        *+r305) printf '%s\n' 1794191120 ;;   # 2026-11-09T02:25:20Z (base.pin arm64 snapshot; stable pair)
        # r306 (7.3.6-sky1-ncz, stable) and r307 (7.4.0-rc5-sky1-ncz, next) are the
        # 2026-11-30 respin pair.  Frozen at the base.pin arm64 snapshot epoch they
        # were first packaged at (2026-12-01T12:00:00Z) so a rebuild reproduces the
        # ledger-pinned bytes (build/test-kernel-revision-pin.sh 3c).
        *+r306) printf '%s\n' 1796083200 ;;   # 2026-12-01T12:00:00Z, base.pin arm64 snapshot (stable pair, ledger rows for r306)
        *+r307) printf '%s\n' 1796083200 ;;   # 2026-12-01T12:00:00Z, base.pin arm64 snapshot (next pair, ledger rows for r307)
        # r308 (7.3.7-sky1-ncz) replaces r306 as the stable line (2026-11-30).  Same frozen base.pin
        # arm64 snapshot epoch as the r306/r307 pair so the stable and next debs share one epoch.
        *+r308) printf '%s\n' 1796083200 ;;   # 2026-12-01T12:00:00Z, base.pin arm64 snapshot (stable line, ledger rows for r308)
        # r309 (7.3.8-sky1-ncz) replaces r308 as the stable line and r310 (7.4.0-rc6-sky1-ncz) replaces r307 as
        # the next line (2026-12-07).  Same frozen base.pin arm64 snapshot epoch as the r306-r308 debs.
        *+r309) printf '%s\n' 1796083200 ;;   # 2026-12-01T12:00:00Z, base.pin arm64 snapshot (stable line, ledger rows for r309)
        *+r310) printf '%s\n' 1796083200 ;;   # 2026-12-01T12:00:00Z, base.pin arm64 snapshot (next line, ledger rows for r310)
        # r315 (7.3.8-sky1-ncz: dptx audio-enable fix, arm-dma350 command-link window fix, CMA 256 MB,
        # SBSA watchdog) replaces r309 as the stable line (2026-12-11).  Same frozen base.pin arm64 epoch.
        *+r315) printf '%s\n' 1796083200 ;;   # 2026-12-01T12:00:00Z, base.pin arm64 snapshot (stable line, ledger rows for r315)
        # r316 (7.4.0-rc6-sky1-ncz: r313 source = arm-dma350 command-link window fix, plus the dptx
        # audio-enable fix, CMA 256 MB, SBSA watchdog) replaces r310 as the next line (2026-12-11).  Same frozen epoch.
        *+r316) printf '%s\n' 1796083200 ;;   # 2026-12-01T12:00:00Z, base.pin arm64 snapshot (next line, ledger rows for r316)
        # r318 (7.4.0-rc7-sky1-ncz: v7.4-rc7 rebase of the r316 line plus the scmi-hwmon fix that keeps sensors on a config_set error) replaces r316 as the next line (2026-12-14).  Same frozen epoch.
        *+r318) printf '%s\n' 1796083200 ;;   # 2026-12-01T12:00:00Z, base.pin arm64 snapshot (next line, ledger rows for r318)
        # r319 (7.3.9-sky1-ncz) replaces r315 as the stable line (2026-12-14).  Same frozen base.pin arm64 epoch.
        *+r319) printf '%s\n' 1796083200 ;;   # 2026-12-01T12:00:00Z, base.pin arm64 snapshot (stable line, ledger rows for r319)
        # r320 (7.3.9-sky1-ncz: r319 plus the arm-dma350 command-link window and coherency fixes and the dptx audio-enable fix) replaces r319 as the stable line (2026-12-15).  Same frozen base.pin arm64 epoch.
        *+r320) printf '%s\n' 1796083200 ;;   # 2026-12-01T12:00:00Z, base.pin arm64 snapshot (stable line, ledger rows for r320)
        # r321 (7.4.0-rc7-sky1-ncz: r318 plus the arm-dma350 source-trigger-bit and channel-coherency fixes that r320 carries) replaces r318 as the next line (2026-12-15).  Same frozen base.pin arm64 epoch.
        *+r321) printf '%s\n' 1796083200 ;;   # 2026-12-01T12:00:00Z, base.pin arm64 snapshot (next line, ledger rows for r321)
        *+r322) printf '%s\n' 1797216363 ;;   # frozen kernel package epoch
        *+r327) printf '%s\n' 1798252270 ;;   # frozen kernel package epoch
        *) printf '%s\n' "$_SNAPSHOT_EPOCH" ;;
    esac
}
case "${NCZ_KERNEL_DEB_EPOCH:-}" in
    '') _EPOCH_NEXT="$(kernel_deb_epoch "$_PKG_NEXT")"
        _EPOCH_STABLE="$(kernel_deb_epoch "$_PKG_STABLE")" ;;
    *[!0-9]*) echo "ERROR: NCZ_KERNEL_DEB_EPOCH must be an integer" >&2; exit 1 ;;
    *) _EPOCH_NEXT="$NCZ_KERNEL_DEB_EPOCH"; _EPOCH_STABLE="$NCZ_KERNEL_DEB_EPOCH" ;;
esac
# cixmini-boot retains the next line epoch for reproducible packaging.
SOURCE_DATE_EPOCH="$_EPOCH_NEXT"
export SOURCE_DATE_EPOCH
if [ "$_PRINT_DEB_EPOCH" = 1 ]; then
    case "${BUILD_REV_OVERRIDE:-}" in
        stable) printf '%s\n' "$_EPOCH_STABLE" ;;
        *) printf '%s\n' "$_EPOCH_NEXT" ;;
    esac
    exit 0
fi
MAINT="NCZ <nczero@nclawzero.dev>"

# KVER comes from the ASSET WE ARE ABOUT TO PACKAGE, not from a previous
# ISO staging run. build/iso-staging-di/ is a build OUTPUT dir: after a
# kernel bump it still holds the PREVIOUS KVER until an ISO is rebuilt, so
# preferring it made this script package the new Image under the old
# version string. Confirmed 2026-08-02 on the rc5 -> rc6 bump: it announced
# "[edge] 7.2.0-rc5-sky1-ncz" against an rc6 Image and then died with a bare
# "install: No such file or directory" when the rc5 config was gone.
# assets/kernel/mainline/KVER is written by the kernel build itself and is the
# only source of truth here; the staging sidecar stays as a fallback.
# Falling back to the staging sidecar is still allowed (a caller may package
# from a tree with no built kernel assets), but it must never be SILENT --
# a silent fallback re-creates exactly the stale-KVER mismatch this block
# exists to prevent. Say which source won.
echo "== build-kernel-debs =="
echo "   Sky1 lines=$(ncz_kl_all_kvers arm64 | tr '\n' ' ' )  stable=$_PKG_STABLE next=$_PKG_NEXT"
echo "   out=$OUT"

# Drift guard: verify the kernel/NPU manifest invariants before packaging the
# kernels. Catches e.g. an NPU module whose vermagic != the kernel KVER (the
# armchina_npu.ko is vermagic-locked). Non-fatal by default because the edge/next
# kernel may legitimately be ahead of its NPU rebuild; set STRICT_MANIFEST=1 to
# make any drift abort the build (recommended for release/CI).
if [ -f "$REPO/build/kernel-manifest.py" ]; then
    if ! python3 "$REPO/build/kernel-manifest.py" check; then
        if [ "${STRICT_MANIFEST:-0}" = 1 ]; then
            echo "ERROR: kernel manifest drift (STRICT_MANIFEST=1) — aborting" >&2
            exit 1
        fi
        echo "WARN: kernel manifest drift detected (continuing; set STRICT_MANIFEST=1 to enforce)" >&2
    fi
fi

rm -rf "$OUT"
mkdir -p "$OUT"
WORK="$(mktemp -d "$OUT/work.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT

# ----------------------------------------------------------------------
# Package cixmini-boot as the arm64 handoff to the shared refresh.
# ----------------------------------------------------------------------
build_cixmini_boot() {
    local root="$WORK/cixmini-boot"
    local ver="$CIXMINI_BOOT_VER"
    install -d "$root/DEBIAN"
    cat > "$root/DEBIAN/preinst" <<'EOF'
#!/bin/sh
set -e
if [ "$1" = upgrade ]; then /usr/lib/ncz/boot-refresh-adopt save; fi
EOF
    cat > "$root/DEBIAN/postinst" <<'EOF'
#!/bin/sh
set -e
if [ "$1" = configure ]; then
    /usr/lib/ncz/boot-refresh-adopt restore
    /usr/lib/ncz/boot-refresh-queue
fi
EOF
    chmod 0755 "$root/DEBIAN/preinst" "$root/DEBIAN/postinst"
    cat > "$root/DEBIAN/control" <<EOF
Package: cixmini-boot
Version: $ver
Architecture: arm64
Maintainer: $MAINT
Section: admin
Priority: optional
Pre-Depends: ncz-boot-refresh (>= 1.0.0)
Depends: ncz-usb-recovery
Description: NCZ Sky1 boot refresh transition package
EOF
    repro_finalize_root "$root"
    dpkg-deb --root-owner-group --build "$root" "$OUT/cixmini-boot_${ver}_arm64.deb"
}

# ----------------------------------------------------------------------
# linux-image-<KVER>
# ----------------------------------------------------------------------
build_kernel_deb() {
    local channel="$1"
    local kver="$2"
    local label="$3"
    local with_npu="$4"
    local ver="$5"
    local pkg="linux-image-$kver"
    local headers_pkg="linux-headers-$kver"
    local root="$WORK/$pkg"
    rm -rf "$root"
    install -d "$root/DEBIAN" "$root/boot" "$root/usr"

    echo "  [$channel] $kver -> $pkg ($ver)"
    install -D -m 0644 "$ASSETS/$label/Image-cixmini.bin" "$root/boot/vmlinuz-$kver"
    # No shared /usr/lib/ncz/kernel-sha256 here: the versioned image packages are
    # co-installable, so a fixed path would be owned by every one of them and dpkg
    # refuses the second ("trying to overwrite").  ncz-boot-refresh reads that file
    # only for the legacy linux-image-cixmini package; the versioned ones are
    # verified from dpkg's own checksum records.

    install -D -m 0644 "$ASSETS/$label/config-$kver"       "$root/boot/config-$kver"

    # Modules: tgz has top-level lib/modules/... -> extract into /usr so it
    # lands at /usr/lib/modules/$kver (usrmerge-safe; see 10-our-kernel.sh).
    tar xzf "$ASSETS/$label/modules-cixmini.tgz" -C "$root/usr" --keep-directory-symlink
    [ -d "$root/usr/lib/modules/$kver" ] || { echo "ERROR: modules tgz did not yield $kver"; exit 1; }
    # modules_install leaves build/source links to the build host's tree
    # (e.g. build -> /w/o). They dangle on a target, and build/ belongs to the
    # matching linux-headers package: shipping both made dpkg refuse to
    # unpack the image over its own headers ("trying to overwrite
    # .../build, which is also in package linux-headers-<KVER>").
    rm -f "$root/usr/lib/modules/$kver/build" "$root/usr/lib/modules/$kver/source"
    local mc
    # SHIP THE OUT-OF-TREE GPU MODULES WITH THE KERNEL THAT MATCHES THEM.
    #
    # WHY (2026-08-11, cost a working desktop): this package OWNS
    # /usr/lib/modules/$kver, so installing it over an existing board with the
    # SAME kernel version string replaces that tree wholesale -- deleting
    # everything DKMS had put in updates/. On O6N that silently removed
    # mali_kbase, memory_group_manager and protected_memory_allocator. Result:
    # /dev/mali0 gone, ncz-gpu-env fell back to llvmpipe/pixman, the whole
    # desktop went software-rendered, and Chromium consequently dropped
    # hardware video decode (V4L2VideoDecoder -> VpxVideoDecoder) so 4K video
    # crawled. Nothing reported an error; the box just got slow.
    #
    # DKMS is NOT installed on these images, so nothing rebuilds them. The
    # kernel and its GPU modules are one unit and must ship together, keyed on
    # the exact $kver they were built against. Same reasoning as the NPU module
    # installed just below, which already worked this way.
    #
    # /updates matches assets/kernel/mali/dkms.conf DEST_MODULE_LOCATION, so a
    # DKMS-built module lands in the same place and overrides cleanly.
    if [ -d "$ASSETS/mali/$kver" ]; then
        gm=0
        for _mod in mali_kbase memory_group_manager protected_memory_allocator; do
            _ko="$ASSETS/mali/$kver/$_mod.ko"
            [ -s "$_ko" ] || { echo "ERROR: required per-KVER Mali overlay missing: $_ko" >&2; exit 1; }
            _vm="$(modinfo -F vermagic "$_ko" 2>/dev/null | awk '{print $1}')"
            [ "$_vm" = "$kver" ] || { echo "ERROR: Mali overlay $_ko vermagic '${_vm:-missing}' != $kver" >&2; exit 1; }
            install -D -m 0644 "$_ko" "$root/usr/lib/modules/$kver/updates/$(basename "$_ko")"
            gm=$((gm + 1))
        done
        echo "  [$channel] staged $gm out-of-tree GPU module(s) into updates/"
        # r-npu-2026-09-26: was a WARN. Promote to a fatal gate. Same class
        # of defect as the proprietary CIX deb shortfall (r-cix1, 9e3e0a2)
        # and the missing-NPU-DKMS build (stage-canonical-assets.sh /
        # kernel-manifest.py this same commit): a silent accelerator
        # absence at build time becomes a black-screen, no-/dev/mali0
        # boot at flash time. kbase defers -517 without memory_group_manager,
        # which the original WARN warned about but did not block.
        if [ "$gm" -lt 3 ]; then
            echo "  ERROR: [$channel] only $gm/3 mali GPU modules staged" >&2
            echo "         (need mali_kbase, memory_group_manager, protected_memory_allocator)" >&2
            echo "         the kernel will boot with kbase deferring -517 'Memory group manager is not ready'" >&2
            echo "         -> no /dev/mali0 -> greetd crash-loop -> black screen." >&2
            echo "         this is the O6N 2026-09-26 GPU-less install class." >&2
            exit 1
        fi
    else
        echo "  ERROR: [$channel] no prebuilt GPU modules at $ASSETS/mali/$kver" >&2
        echo "         the installed system would have NO GPU and fall back to software rendering." >&2
        echo "         this is the O6N 2026-09-26 GPU-less install class." >&2
        exit 1
    fi

    mc=$(find "$root/usr/lib/modules/$kver" \( -name '*.ko' -o -name '*.ko.xz' \) | wc -l)
    [ "$mc" -ge 50 ] || { echo "ERROR: suspiciously few modules ($mc) for $kver"; exit 1; }

    if [ -n "$with_npu" ]; then
        local vm
        vm=$(modinfo -F vermagic "$with_npu" 2>/dev/null | awk '{print $1}')
        [ "$vm" = "$kver" ] || { echo "ERROR: NPU ko vermagic '$vm' != '$kver'"; exit 1; }
        install -D -m 0644 "$with_npu" "$root/usr/lib/modules/$kver/extra/armchina_npu.ko"
        echo "    baked OOT armchina_npu.ko (vermagic $vm)"
    fi
    local vpu_ko="$ASSETS/vpu/$kver/amvx.ko" vpu_vm
    [ -s "$vpu_ko" ] || { echo "ERROR: required per-KVER VPU overlay missing: $vpu_ko" >&2; exit 1; }
    vpu_vm="$(modinfo -F vermagic "$vpu_ko" 2>/dev/null | awk '{print $1}')"
    [ "$vpu_vm" = "$kver" ] || { echo "ERROR: VPU overlay $vpu_ko vermagic '${vpu_vm:-missing}' != $kver" >&2; exit 1; }
    install -D -m 0644 "$vpu_ko" "$root/usr/lib/modules/$kver/updates/amvx.ko"

    # Every out-of-tree module this package ships (updates/, extra/) must have
    # the kernel's struct module layout and vermagic. 2026-10-26 (r292): the
    # mali overlays had this_module 0x4c0 against the kernel's 0x500, the CRC
    # and vermagic checks passed, and the kernel refused all three on O6N
    # ("section size must match") -> no GPU, no desktop. Compare against an
    # in-tree module of this same package.
    python3 "$REPO/build/verify-module-abi.py" "$root/usr/lib/modules/$kver" \
        || { echo "ERROR: [$channel] out-of-tree modules do not match $kver (see above); refusing to package" >&2; exit 1; }

    # Drop stale dep maps; postinst regenerates with depmod on target.
    rm -f "$root/usr/lib/modules/$kver"/modules.dep* \
          "$root/usr/lib/modules/$kver"/modules.alias* \
          "$root/usr/lib/modules/$kver"/modules.symbols* 2>/dev/null || true

    cat > "$root/DEBIAN/postinst" <<EOF
#!/bin/sh
set -e
KVER="$kver"
# Guard against an empty KVER: a bare "/usr/lib/modules/" in the postrm
# would rm -rf every kernel's modules. Bail if the version is missing.
[ -n "\$KVER" ] || exit 0
if [ "\$1" = configure ]; then
    # The initramfs is regenerated by linux-headers-cixmini's postinst AFTER
    # dkms autoinstall has rebuilt every accelerator module. Regenerating
    # it HERE would race that step and bake in stale modules. The standard
    # Debian kernel-package postinst triggers (update-initramfs / dracut via
    # /etc/kernel/postinst.d/) would do exactly that, so we deliberately
    # do NOT call any initramfs builder in this postinst. See
    # docs/OTA-DKMS-HEADER-FIX-2026-08-21.md.
    #
    # The Depends: linux-headers-cixmini (= \$ver) in DEBIAN/control forces
    # apt to configure the headers package BEFORE this one, so by the time
    # we reach this line, the initrd at /boot/initrd.img-\$KVER is the one
    # built by the headers postinst and already contains the correct DKMS
    # modules. We only need to refresh the depmod maps (which the headers
    # postinst may or may not have done, depending on tool order) and the
    # bootloader entries.
    if [ -d /usr/lib/modules/\$KVER ]; then
        depmod -a "\$KVER" || true
    fi
    /usr/lib/ncz/boot-refresh-queue
fi
exit 0
EOF
    cat > "$root/DEBIAN/postrm" <<EOF
#!/bin/sh
set -e
KVER="$kver"
# Guard against an empty KVER: a bare "/usr/lib/modules/" here would
# rm -rf every kernel's modules. Bail if the version is missing.
[ -n "\$KVER" ] || exit 0
case "\$1" in
  remove|purge)
    rm -f "/boot/initrd.img-\$KVER" 2>/dev/null || true
    rm -rf "/usr/lib/modules/\$KVER" 2>/dev/null || true
    /usr/lib/ncz/boot-refresh-queue
    ;;
esac
exit 0
EOF
    chmod 0755 "$root/DEBIAN/postinst" "$root/DEBIAN/postrm"

    local isize
    isize=$(installed_size_kb "$root")
    cat > "$root/DEBIAN/control" <<EOF
Package: $pkg
Version: $ver
Architecture: arm64
Maintainer: $MAINT
Section: kernel
Priority: optional
Installed-Size: $isize
Depends: cixmini-boot (>= $CIXMINI_BOOT_MIN_VER), $headers_pkg (= $ver), kmod, dracut | initramfs-tools | linux-initramfs-tool, systemd
Description: NCZ cixmini Linux kernel ($kver)
 Prebuilt linux-cix-sky1 kernel image + modules for the NCZ cixmini (MS-R1).
 Installs vmlinuz, the module tree$( [ -n "$with_npu" ] && echo " (incl. armchina_npu)") and config,
 then queues the rEFInd ESP refresh. Depends on a
 matching $headers_pkg (= $ver); that package's postinst rebuilds
 every DKMS module against the new kernel and regenerates the initrd BEFORE
 this package's postinst runs (OTA-DKMS-HEADER-FIX-2026-08-21).
EOF
    # Renamed-package handoff. linux-image-cixmini-legacy ships the same
    # /boot and /usr/lib/modules paths the old linux-image-cixmini-lts did,
    # so without Replaces dpkg refuses to unpack it over a pre-rename board
    # ("trying to overwrite ... which is also in package ..."). VERSIONED,
    # and Breaks rather than Conflicts, because the old NAME survives as the
    # empty transitional package built below -- an unversioned Conflicts
    # would make that transitional package impossible to install alongside
    # the very package it depends on.
    # Take over from EVERY name this kernel was ever published under. Without
    # this dpkg refuses to unpack over an existing board ("trying to overwrite
    # ... which is also in package ...") because the file paths are identical,
    # and an upgrade would strand the old package installed alongside.
    # CONFLICTS, not Breaks. Breaks means "deconfigure the other package",
    # which dpkg refuses on its own -- MEASURED on O6N: "installing
    # linux-image-cixmini would break linux-image-cixmini-edge, and
    # deconfiguration is not permitted (--auto-deconfigure might help)".
    # Provides+Replaces+Conflicts is the canonical take-over triple: apt
    # REMOVES the retired name and installs this in its place.
    # ONE field each, comma-separated. dpkg-deb rejects a control file with the
    # same field repeated ("duplicate value for 'Replaces' field"), so these
    # cannot be emitted one relation per line.
    # Also take over the RAW kernel package name, linux-image-<kver>. The Yocto
    # build publishes one and it ships the identical /boot/vmlinuz-<kver> and
    # config-<kver> paths, so a board that ever installed it directly (every
    # kernel test board does) would otherwise hit "trying to overwrite ...
    # which is also in package linux-image-<kver>". Declaring it beats the
    # --force-overwrite that post-install/10-our-kernel.sh has been using to
    # push past exactly this collision.
    _OLD_NAMES="linux-image-cixmini, linux-image-cixmini-edge, linux-image-cixmini-lts, linux-image-cixmini-legacy"
    {
        printf 'Replaces: %s\n' "$_OLD_NAMES"
        printf 'Conflicts: %s\n' "$_OLD_NAMES"
        # NO Provides of the retired names: two versioned lines coexist, and a package that both
        # Provides and Conflicts a name conflicts with every OTHER package providing it, so the
        # stable and next images could never be installed together (held broken packages, arm64
        # run 75a). Replaces + Conflicts alone still move an old board off the retired package.
    } >> "$root/DEBIAN/control"
    repro_finalize_root "$root"
    dpkg-deb --root-owner-group --build "$root" "$OUT/${pkg}_${ver}_arm64.deb"
}

# ----------------------------------------------------------------------
# Versioned linux-headers-<KVER>
#
# WHY THIS PACKAGE EXISTS (r246/r247, both reproduced on O6N):
#
# Every CIX accelerator (mali_kbase, memory_group_manager,
# protected_memory_allocator, panthor, amvx, aipu) ships out-of-tree via
# DKMS. DKMS builds modules against /lib/modules/$KVER/build/, which must
# be a header tree whose Makefile/.config/Module.symvers all agree on the
# SAME $KVER. linux-image-cixmini ONLY shipped /usr/lib/modules/$KVER/kernel/
# and /boot/{vmlinuz,config} -- it did NOT ship the build/ tree, because
# before r246 the header tarball (assets/kernel/<ch>/headers-cixmini.tar.zst)
# was a build-side artifact that stayed in the source repo and was
# transferred to the target only by post-install/10-our-kernel.sh on a
# fresh install.
#
# On a FRESH INSTALL, that hand-off worked: post-install copied the tarball,
# 79-dkms-prep.sh repaired the localversion + foreign-binaries problems,
# 86-cix-dkms-register.sh registered the four packages, and dkms built
# the modules against the matching headers. First boot had correct vermagic.
#
# On an OTA KERNEL UPGRADE the .deb was the ONLY thing that ran. There was
# no post-install path, no header handoff, and the standard Debian kernel
# postinst regenerated the initramfs against whatever DKMS modules were
# already on disk -- the OLD ones, built against the PREVIOUS kernel's
# headers. The result was a fresh boot with mismatched vermagic on every
# accelerator module; vulkaninfo reported llvmpipe (software-rendered) on
# O6N both times. The operator had to manually stage the headers tarball,
# run `make modules_prepare`, dkms remove+install every package, then
# regenerate the initramfs. Same fix, twice. r246 and r247, both manual.
#
# This package carries the matching /lib/modules/$KVER/build/ tree and its
# postinst performs the full remediation automatically:
#
#   1. Stage the tarball content to /lib/modules/$KVER/build/ (idempotent
#      -- safe to re-run on a board that already has the headers).
#   2. Run `make ARCH=arm64 modules_prepare` to rebuild the host tools the
#      headers tarball omits (fixdep, modpost -- both unrunnable because
#      they are Yocto build-host binaries; see 79-dkms-prep.sh for the
#      full story). The expected late failure on kernel/bounds.s is
#      documented and harmless: modpost and fixdep are built by then.
#   3. Run `dkms autoinstall -k $KVER` to rebuild every registered DKMS
#      package against the now-correct headers. FAIL LOUDLY if any package
#      fails to build -- a silently-stale GPU driver is worse than a failed
#      dpkg transaction a human will notice.
#   4. Regenerate the initramfs (dracut primary, update-initramfs fallback)
#      so the freshly-rebuilt modules get baked into the new initrd.
#
# Each versioned linux-image-<KVER> declares its matching headers package, so
# apt always installs the headers package FIRST in the same transaction.
# By the time the image's own postinst runs, the build/ tree is in place
# and DKMS modules are correct -- the image's own (now-suppressed) initrd
# trigger would have raced against step 4 and baked in stale modules.
#
# Full root cause + reproduction: docs/OTA-DKMS-HEADER-FIX-2026-08-21.md.
# ----------------------------------------------------------------------
build_headers_deb() {
    local channel="$1"
    local kver="$2"
    local label="$3"
    local ver="$4"
    local pkg="linux-headers-$kver"
    local src_tar="$ASSETS/$label/headers-cixmini.tar.zst"
    local root="$WORK/$pkg"
    rm -rf "$root"

    if [ ! -s "$src_tar" ]; then
        # No headers tarball = no headers .deb. This is the failure mode that
        # made r245 and earlier r246 builds ship a kernel without a matching
        # build/ tree at all. Refuse to build silently: a board that takes
        # this .deb will reboot into a broken GPU. A loud error here is
        # strictly better than the silent-stale-modules outcome this package
        # exists to prevent.
        echo "  [$channel] $pkg: ERROR: $src_tar missing; cannot build" >&2
        echo "  [$channel]         headers .deb without it" >&2
        echo "  [$channel]         (linux-image-cixmini depends on this package, so" >&2
        echo "  [$channel]         a missing headers .deb will break the kernel install)" >&2
        return 1
    fi

    echo "  [$channel] $kver -> $pkg ($ver)"
    install -d "$root/DEBIAN" "$root/usr"

    # The tarball is rooted at lib/modules/$KVER/build/. Extract into /usr
    # so it lands at /usr/lib/modules/$KVER/build -- the path DKMS reads.
    # --keep-directory-symlink matches the modules tarball extraction above
    # (10-our-kernel.sh / post-install use the same flag).
    tar --zstd -xf "$src_tar" -C "$root/usr" --keep-directory-symlink
    [ -d "$root/usr/lib/modules/$kver/build" ] \
        || { echo "ERROR: $src_tar did not yield $root/usr/lib/modules/$kver/build" >&2; exit 1; }
    [ -f "$root/usr/lib/modules/$kver/build/Makefile" ] \
        || { echo "ERROR: $src_tar did not yield a complete build/ tree" >&2; exit 1; }

    # A kernel that versions symbols with gendwarfksyms (Rust with
    # MODVERSIONS) needs libdw and zlib on the target to rebuild that host
    # tool, or no DKMS module builds there.
    local hdr_depends="kmod, make"
    if grep -qx 'CONFIG_GENDWARFKSYMS=y' "$root/usr/lib/modules/$kver/build/.config"; then
        hdr_depends="$hdr_depends, libdw-dev, zlib1g-dev"
    fi

    # Postinst: the OTA-DKMS-HEADER-FIX-2026-08-21 sequence.
    # This is the file that does what the operator has been doing by hand
    # twice (r246, r247). Keep the rationale in the heredoc, not just in
    # docs/, because the heredoc is the ONLY place the next maintainer
    # will read when they are trying to figure out why a kernel upgrade
    # is hanging on a fresh install.
    #
    # Use a SINGLE-QUOTED heredoc so neither $ nor ` is interpreted at
    # write time. The build script and the target postinst are different
    # shells; a $KVER in the heredoc must be a literal $KVER (and the
    # shell on the target will expand it), not the build script's $kver.
    # A backtick in a heredoc comment MUST stay a backtick in the file --
    # an unquoted heredoc eats it as command substitution (measured 2026-08-21:
    # the r248 first build emitted a postinst that had silently dropped the
    # backticked words in the comments, and bash itself tripped over an
    # unbound $KVER in the build script while executing one of those
    # command substitutions). The kver is then substituted via sed from the
    # __KVER__ placeholder -- a unique enough token that it cannot collide
    # with anything in the comment text.
    sed -e "s|__KVER__|$kver|g" > "$root/DEBIAN/postinst" <<'POSTINST_EOF'
#!/bin/sh
set -e
# Debian maintainer scripts must not trust the caller's PATH. Tonight's r252
# O6N incident proved why: dkms existed at /usr/sbin/dkms, but the postinst
# inherited a PATH without sbin and skipped the whole autoinstall block.
PATH="/usr/sbin:/sbin:/usr/local/sbin:/usr/local/bin:/usr/bin:/bin${PATH:+:$PATH}"
export PATH
KVER="__KVER__"
[ -n "$KVER" ] || { echo "linux-headers-cixmini: empty KVER, aborting"; exit 1; }
B="/usr/lib/modules/$KVER/build"

log() { echo "linux-headers-cixmini[$KVER]: $*"; }
warn() { echo "linux-headers-cixmini[$KVER]: WARNING: $*" >&2; }

# 1. Stage the header tree to /lib/modules/$KVER/build.
#
# The .deb's data.tar already extracted it under /usr/lib/modules/$KVER/build,
# which IS the canonical path -- the /lib -> /usr/lib symlink in modern
# Debian/Trixie resolves /lib/modules/$KVER/build to /usr/lib/modules/$KVER/build
# transparently. This block is therefore almost a no-op on a fresh install
# (the files are already there), but it makes the postinst safe to re-run
# after a manual `rm -rf /usr/lib/modules/$KVER/build` and provides a
# single, debuggable "is the tree present?" check.
if [ ! -f "$B/Makefile" ] || [ ! -f "$B/.config" ] || [ ! -f "$B/Module.symvers" ]; then
    echo "linux-headers-cixmini: ERROR: $B is missing required build files" >&2
    echo "                       (Makefile/.config/Module.symvers -- all three required)" >&2
    echo "                       Refusing to run dkms autoinstall without a header tree" >&2
    exit 1
fi

# 2. modules_prepare -- rebuild the host tools the tarball omits.
#
# The headers tarball is built from a Yocto split build dir. The compiled
# host tools (scripts/basic/fixdep, scripts/mod/modpost) are Yocto
# build-host binaries linked against the uninative loader, which does not
# exist on the target. Running them produces
#   /bin/sh: 1: .../fixdep: not found
# which DKMS surfaces as a baffling "Error 127" on the first .o. Rebuild
# them natively here, before any dkms call.
#
# Pin the localversion while we are in the tree. The tarball already
# carries a localversion-ncz (see extract-kernel-headers.sh), but a manual
# re-extract or a re-run of `make modules_prepare` can REWRITE the kernel
# release string and silently stamp every rebuilt module with a vermagic
# that does not match the running kernel. This is the SECOND mode of the
# r246/r247 bug -- 79-dkms-prep.sh already guards it; do so again here so
# the OTA path is independent of any post-install step.
SUFFIX=""
case "$KVER" in
    *-sky1-ncz) SUFFIX="-sky1-ncz" ;;
    *-cix-sky1-next) SUFFIX="-cix-sky1-next" ;;
esac
if [ -n "$SUFFIX" ]; then
    if [ "$(cat "$B/localversion-ncz" 2>/dev/null)" != "$SUFFIX" ]; then
        printf '%s\n' "$SUFFIX" > "$B/localversion-ncz"
        log "pinned localversion-ncz=$SUFFIX"
    fi
fi

# Detect-and-rebuild the foreign host tools, exactly as 79-dkms-prep.sh
# does. Reproduced here (rather than shelling out to 79) because the OTA
# path cannot assume the post-install hooks ever ran: a board that
# upgraded from a pre-79 world, or that was installed via a non-standard
# path, will never have invoked 79. The header tree must be self-healing.
#
# FIX 2026-10-21 (r291): the original was
#     "$1" --version >/dev/null 2>&1 || return 1
#     case $? in 126|127) return 1;; esac
#     return 0
# The `|| return 1` fires on ANY non-zero exit, so a tool that execs fine and
# then rejects the bogus `--version` argument -- which is what BOTH fixdep and
# modpost do, exit 1 with a usage message on stderr -- was reported UNUSABLE.
# The 126/127 case afterwards was dead code: `||` had already returned, so $?
# was always 0 there. Measured against the real r290 headers tree: both tools
# are native and execute, yet this function returned "unusable" for both,
# which forced a pointless modules_prepare on every install and then printed
# the alarming "fixdep/modpost still unusable; DKMS builds will fail"
# warning on boards where DKMS was about to work perfectly. The correct
# predicate is the one 79-dkms-prep.sh already uses: ONLY 126 (found but not
# executable) and 127 (interpreter/loader missing) mean "cannot exec", because
# those are the execve failures -- a Yocto uninative-linked binary whose
# loader path does not exist on the target. Any other exit means it ran.
# 79-dkms-prep.sh is the reference implementation; keep the two in step.
tool_usable() {
    [ -x "$1" ] || return 1
    "$1" --version </dev/null >/dev/null 2>&1
    case $? in
        126|127) return 1 ;;   # cannot exec: wrong ABI or missing loader
        *)       return 0 ;;   # ran (a usage error is still a successful exec)
    esac
}
# genksyms matters as much as fixdep/modpost and was missing here: a module
# that exports symbols (aipu) runs it for CONFIG_MODVERSIONS, and the shipped
# headers carry a genksyms linked against Yocto's uninative loader even when
# fixdep and modpost are already native (2026-10-06, r201 arm64 KVM gate:
# "genksyms: not found", no aipu.ko). 79-dkms-prep.sh hit exactly that and
# added genksyms to its list; this postinst never got the same change.
# The symbol-version tool is the one the kernel's configuration selects.
KSYMS_TOOL=scripts/genksyms/genksyms
if grep -qx 'CONFIG_GENDWARFKSYMS=y' "$B/.config" 2>/dev/null; then KSYMS_TOOL=scripts/gendwarfksyms/gendwarfksyms; fi
need_rebuild=0
for tool in scripts/basic/fixdep scripts/mod/modpost $KSYMS_TOOL; do
    tool_usable "$B/$tool" || need_rebuild=1
done

# >>> ncz_prepare_pristine (keep identical in build/build-kernel-debs.sh,
# post-install/79-dkms-prep.sh and post-install/10-our-kernel.sh;
# build/test-headers-prepare-pristine.sh checks that they match)
#
# Rebuild the kernel host tools (fixdep, modpost, genksyms) with
# `make modules_prepare` WITHOUT letting it change the kernel configuration the
# header tree describes. modules_prepare re-runs Kconfig (syncconfig) whenever
# the compiler differs from the one that built the kernel, which on these
# trees is always (OE gcc built the kernel, Debian gcc builds DKMS). Kconfig
# then re-derives every toolchain-dependent symbol for the NEW compiler and
# rewrites .config, include/config/auto.conf and include/generated/autoconf.h.
# Every DKMS module is compiled against that autoconf.h, so a dropped symbol
# changes the module ABI. 2026-10-26 (r292): on a host without pahole,
# CONFIG_PAHOLE_VERSION became 0, CONFIG_DEBUG_INFO_BTF_MODULES disappeared,
# struct module shrank from 0x500 to 0x4c0, and the kernel refused the Mali
# modules built there ("section size must match"). On O6N the same step also
# dropped CONFIG_GCC_PLUGINS and prompted for new symbols on the terminal.
# So: snapshot the Kconfig output, run modules_prepare with stdin closed (a new
# symbol takes its default instead of waiting for an answer on a terminal
# during an apt run), put the snapshot back, and verify it is byte-identical.
#
# tools/bpf/resolve_btfids fails to build here ("linux/kasan-checks.h: No such
# file or directory": the header tree carries no tools/ sources). DKMS does not
# need it: it is only used to add BTF to a module when vmlinux is present, and
# the header tree has no vmlinux, so kbuild prints "Skipping BTF generation"
# and the module loads without BTF. That failure, like the missing
# kernel/bounds.s and asm-offsets sources, is why make runs with -k.
#
# A listed file that make creates (the shipped tree has no
# include/config/auto.conf.cmd) is removed again, so the tree ends as shipped.
#
# Safe under set -e whether or not the caller tests its status.
#
# ncz_prepare_pristine <build-dir> <log>
#   returns 0 when make was clean, make's status when it was not (expected for
#   this trimmed tree; check the tools instead), 3 when the configuration could
#   not be restored (do NOT build modules against that tree).
# Also the generated headers the kernel build shipped (bounds.h, asm-offsets.h,
# timeconst.h are computed from the configuration; compile.h names the
# compiler): the kernel's copies are the right ones, whatever make regenerated.
NCZ_KCONFIG_FILES=".config include/config/auto.conf include/config/auto.conf.cmd include/generated/autoconf.h include/generated/rustc_cfg include/config/kernel.release include/generated/utsrelease.h include/generated/bounds.h include/generated/asm-offsets.h include/generated/timeconst.h include/generated/compile.h"
ncz_prepare_pristine() {
    _np_b=$1; _np_log=$2
    _np_snap=$(mktemp -d) || return 3
    for _np_f in $NCZ_KCONFIG_FILES; do
        [ -f "$_np_b/$_np_f" ] || continue
        mkdir -p "$_np_snap/$(dirname "$_np_f")" && cp -p "$_np_b/$_np_f" "$_np_snap/$_np_f" \
            || { rm -rf "$_np_snap"; return 3; }
    done
    _np_off=$(($({ wc -c <"$_np_log"; } 2>/dev/null || echo 0) + 1))
    _np_rc=0
    make -k -C "$_np_b" -j"$(nproc 2>/dev/null || echo 2)" modules_prepare </dev/null >>"$_np_log" 2>&1 || _np_rc=$?
    # 3 is reserved for "not restored"; GNU make never exits 3, but keep it unambiguous
    if [ "$_np_rc" = 3 ]; then _np_rc=2; fi
    _np_bad=0
    for _np_f in $NCZ_KCONFIG_FILES; do
        if [ ! -f "$_np_snap/$_np_f" ]; then
            [ -e "$_np_b/$_np_f" ] || continue
            echo "ncz_prepare_pristine: Kconfig created $_np_f; removed it (the kernel's tree has none)" >>"$_np_log"
            rm -rf "${_np_b:?}/$_np_f" 2>>"$_np_log"
            if [ -e "$_np_b/$_np_f" ]; then _np_bad=1; fi
            continue
        fi
        if cmp -s "$_np_snap/$_np_f" "$_np_b/$_np_f" 2>/dev/null; then continue; fi
        echo "ncz_prepare_pristine: Kconfig rewrote $_np_f; restored the kernel's copy" >>"$_np_log"
        # a path make turned into a directory: remove it so the copy can land
        if [ -d "$_np_b/$_np_f" ]; then rm -rf "${_np_b:?}/$_np_f"; fi
        cp -p "$_np_snap/$_np_f" "$_np_b/$_np_f" 2>>"$_np_log" || _np_bad=1
        cmp -s "$_np_snap/$_np_f" "$_np_b/$_np_f" 2>/dev/null || _np_bad=1
    done
    rm -rf "$_np_snap"
    if tail -c +"$_np_off" "$_np_log" 2>/dev/null | grep -q 'resolve_btfids'; then
        echo "ncz_prepare_pristine: tools/bpf/resolve_btfids not built (no tools/ sources in the header tree); not needed for DKMS: without vmlinux kbuild skips module BTF" >>"$_np_log"
    fi
    [ "$_np_bad" = 0 ] || return 3
    return "$_np_rc"
}
# <<< ncz_prepare_pristine

if [ "$need_rebuild" = "1" ]; then
    log "rebuilding host tools natively (shipped ones are Yocto build-host binaries)"
    SEL="$B/scripts/selinux/Makefile"
    SELBAK=""
    restore_selinux() {
        [ -n "${SELBAK:-}" ] && [ -f "$SELBAK" ] && cp -a "$SELBAK" "$SEL"
        [ -n "${SELBAK:-}" ] && rm -f "$SELBAK"
        SELBAK=""
    }
    trap 'restore_selinux' EXIT INT TERM
    if [ -f "$SEL" ]; then
        SELBAK="$(mktemp)"; cp -a "$SEL" "$SELBAK"; : > "$SEL"
    fi
    LOG=/var/log/ncz-headers-modules-prepare.log
    # -k matters here, and the reason is ordering, not the bounds failure per
    # se. The top-level Kbuild builds include/generated/bounds.h from
    # kernel/bounds.s, and arch/$(SRCARCH)/kernel/asm-offsets.s depends on that
    # header; the header extraction did not ship kernel/bounds.c, so without
    # it make stops at prepare0 on "No rule to make target 'kernel/bounds.s'"
    # (reproduced 2026-10-21 on an arm64 build host, logs/bounds-repro-before.txt). -k lets
    # make carry on past that stop so the host tools this block exists to
    # produce are still built and the verdict below is taken from re-running
    # tool_usable on each tool rather than from make's exit status. Shipping
    # kernel/bounds.c (extract-kernel-headers.sh) removes the stop at its
    # source; -k is kept because the tree has other generated-source gaps by
    # construction (any file outside include/ that the extension filters do not
    # match) and 79-dkms-prep.sh already depends on -k for exactly that reason.
    _prep_rc=0
    ncz_prepare_pristine "$B" "$LOG" || _prep_rc=$?
    case "$_prep_rc" in
        0) log "modules_prepare clean (log: $LOG)" ;;
        3)  restore_selinux
            warn "modules_prepare changed the kernel configuration in $B and it could not be restored"
            warn "Refusing to run dkms autoinstall: modules built against it would not load (see $LOG)"
            exit 1 ;;
        # Non-zero is EXPECTED: the headers tarball does not carry the full
        # source tree. The tools we actually needed are verified usable below,
        # so a non-zero exit here is not itself a failure.
        *) log "modules_prepare returned non-zero (expected: headers omit some generated sources; see $LOG)" ;;
    esac
    restore_selinux
    trap - EXIT INT TERM
    for tool in scripts/basic/fixdep scripts/mod/modpost $KSYMS_TOOL; do
        if tool_usable "$B/$tool"; then
            log "$tool -> native"
        else
            warn "$tool still unusable; DKMS builds will fail (see $LOG)"
        fi
    done
else
    log "host tools already native"
fi

# Verify the release string the tree will stamp equals KVER. If it does
# not, every module DKMS is about to build will be stamped with a vermagic
# the running kernel will reject. Refuse to continue -- this is the
# silent-stale-modules failure mode this whole package exists to prevent.
REL="$(cat "$B/include/config/kernel.release" 2>/dev/null || true)"
if [ -n "$REL" ] && [ "$REL" != "$KVER" ]; then
    warn "build tree reports release '$REL' but kernel is '$KVER'"
    warn "DKMS modules would be stamped with the wrong vermagic and refuse to load"
    warn "Refusing to run dkms autoinstall -- investigate the headers tree"
    exit 1
fi
log "release string OK (${REL:-$KVER})"

# 3. dkms autoinstall -- rebuild every registered DKMS package against the
# now-correct headers. Use `autoinstall`, not a manual loop: it walks
# /var/lib/dkms and handles ordering, locks, and the modules_dep rebuild
# automatically. A package that fails to build here is a REAL defect, not
# a deferral: with the headers tree now present, a build failure means the
# source no longer compiles against this kernel, and the operator needs
# to know RIGHT NOW -- not at the next reboot when the GPU is missing.
#
# Loud failure is mandatory (set -e + explicit check). Dpkg surfaces a
# postinst failure as a package-install error on the user's terminal, and
# the apt transaction leaves the package in a half-configured state that
# every subsequent apt invocation reports until the operator runs
# `dpkg --configure -a` or `apt install -f`. A silently-stale GPU driver
# is the worse outcome (the r246/r247 bug), so we err toward visibility.
DKMS_BIN="$(command -v dkms 2>/dev/null || true)"
[ -n "$DKMS_BIN" ] || [ ! -x /usr/sbin/dkms ] || DKMS_BIN=/usr/sbin/dkms
if [ -n "$DKMS_BIN" ] && [ -x "$DKMS_BIN" ]; then
    # This project pins the SAME kernel uname release string ($KVER,
    # "7.2.0-sky1-ncz") across every content change -- only the .deb's
    # +rNNN revision differs (see kernel-build-checklist.md). `dkms
    # autoinstall` treats a package already marked "installed" for KVER as
    # up to date and silently skips rebuilding it -- confirmed live on O6N
    # 2026-08-25: a prior manual DKMS fix (r252-era) left mali_kbase and its
    # siblings registered as installed for 7.2.0-sky1-ncz. The r254 upgrade
    # ran `dkms autoinstall` (produced a 0-byte log, nothing to do by its
    # own bookkeeping) instead of actually rebuilding, so mali_kbase stayed
    # stale and failed to load with a real symbol-CRC mismatch, which hung
    # the default boot.
    #
    # FIRST FIX ATTEMPT (also caught live on O6N, do not repeat): running
    # `dkms remove -m PKG -v VER -k $KVER` on every already-registered
    # package before calling autoinstall does NOT make autoinstall rebuild
    # them -- `dkms remove` with the package's only remaining kernel
    # version drops it from `dkms status` entirely (not just the KVER-
    # specific build), and `autoinstall` only rebuilds packages it already
    # knows should exist for KVER. The result was dkms status coming back
    # completely EMPTY after the "fixed" postinst ran -- WORSE than stale,
    # zero accelerators registered at all.
    #
    # SECOND BUG (caught live on O6N 2026-08-28, r256 -> r257): the NCZ
    # kernel packages use a KVER that does NOT change between revisions --
    # KERNELRELEASE is "7.2.0-sky1-ncz" for both r256 and r257; only the
    # Debian package revision differs. On such a same-KVER upgrade the
    # package is already registered as "installed" for KVER from the prior
    # revision, and `dkms install ... --force` short-circuits with
    # "Error! This module/version combo is already installed for kernel
    # 7.2.0-sky1-ncz" -- `--force` does NOT override that check (verified
    # live on the board; every one of aipu/6.2.0, cix-gpu-kmd/1.0,
    # cix-vpu-driver/1.0.2-ncz1 and panthor-cix/7.2.0 hit it). The build
    # step right before it succeeds, so the only real failure is the
    # install -- but the postinst (below) treated any non-zero exit as
    # FATAL, leaving the machine half-configured (headers in iF, image in
    # iU) for EVERY same-KVER upgrade. Verified live that the right
    # sequence is `dkms uninstall -m PKG -v VER -k KVER` immediately
    # before the build+install pair: uninstall drops only the installed
    # .ko for that kernel and KEEPS the package's registration in
    # `dkms status` (so it is still in our loop next time and autoinstall
    # still picks it up), which is exactly what we want.
    #
    # `dkms uninstall` (NOT `dkms remove`) is the right tool here. The
    # r255 attempt used `dkms remove -k $KVER`; on a package whose only
    # remaining kernel version was $KVER, `dkms remove` deletes the
    # package's registration entirely (not just the KVER-specific build),
    # so `dkms status` comes back empty after the postinst and autoinstall
    # has nothing to rebuild. uninstall is the surgical equivalent --
    # it removes the .ko for KVER only, leaves the source registration
    # intact, and lets the subsequent build+install --force land cleanly.
    # The uninstall itself may legitimately fail (module not installed
    # yet, e.g. a brand-new package on its first KVER), so its exit
    # status is tolerated -- what matters is whether build+install then
    # succeeds.
    #
    # CORRECT FIX: uninstall + force-build + force-install each already-
    # registered package DIRECTLY, by name. Do not depend on `dkms remove`
    # or `dkms autoinstall`'s own staleness heuristics at all. An install
    # that fails ONLY because the combo is already present is also
    # tolerated -- if `dkms status` still shows the package installed for
    # $KVER after the attempt, the package is fine regardless of the
    # install command's exit status (this can happen if a prior
    # postinst's build step landed the .ko but crashed before the
    # status record was updated, or after a manual recovery).
    # Parse `dkms status` into unique `name/version` lines. dkms emits
    # two shapes and the original `awk -F, ... | awk '{print $1}'`
    # pipeline mishandled the registered-but-never-built one:
    #   name/version: added                                 (registered, never built)
    #   name/version, kver, arch: installed|built           (built for some kernel)
    #   name/version, kver, arch: installed (Original modules exist)
    # The `added` form has NO comma before the colon, so the pipeline
    # never split on one and the trailing colon survived into `ver=`,
    # making every dkms uninstall/build/install call below die with
    # `The module/version combo: panthor-cix/7.2.0: is not located in
    # the DKMS tree`. Reproduced on O6N upgrading 7.2.8 -> 7.2.9 on
    # 2026-10-04; the whole postinst exited 1 and left headers+image
    # half-configured. This function strips the status chunk correctly
    # for both shapes and tolerates leading whitespace, the
    # `(Original modules exist)` suffix, and blank lines.
    # BEGIN ncz_dkms_registered_pkgvers
    ncz_dkms_registered_pkgvers() {
        awk '
            {
                # trim leading/trailing whitespace so leading-space garbage
                # and trailing-space garbage never reach the parser
                sub(/[ \t\r]+$/, "")
                sub(/^[ \t]+/, "")
                # the package/version chunk is everything before the first
                # comma OR the first colon -- whichever comes first is the
                # boundary between the `name/version` and the
                # `, kver, arch: status` tail. This collapses both forms:
                #   name/version: added                       -> name/version
                #   name/version, kver, arch: installed      -> name/version
                #   name/version, kver, arch: installed (...) -> name/version
                if (match($0, /[,:]/)) {
                    $0 = substr($0, 1, RSTART - 1)
                }
                if ($0 == "" || $0 !~ /\//) next
                print
            }
        ' | sort -u
    }
    # END ncz_dkms_registered_pkgvers

    log "forcing DKMS rebuild for every already-registered package (KVER-invariant versioning defeats autoinstall's own staleness check)"
    DKMS_LOG=/var/log/ncz-dkms-autoinstall.log
    : > "$DKMS_LOG"
    dkms_force_failed=0
    for pkgver in $("$DKMS_BIN" status 2>/dev/null | ncz_dkms_registered_pkgvers); do
        pkg="${pkgver%%/*}"
        ver="${pkgver#*/}"
        [ -n "$pkg" ] && [ -n "$ver" ] || continue
        log "  forcing $pkg/$ver for $KVER"
        # Uninstall first to clear any stale installed .ko for this KVER
        # from a prior same-KVER revision. Tolerate failure -- the module
        # may not be installed yet (first-KVER install of a new package).
        "$DKMS_BIN" uninstall -m "$pkg" -v "$ver" -k "$KVER" >>"$DKMS_LOG" 2>&1 || true
        if "$DKMS_BIN" build -m "$pkg" -v "$ver" -k "$KVER" --force >>"$DKMS_LOG" 2>&1 \
           && "$DKMS_BIN" install -m "$pkg" -v "$ver" -k "$KVER" --force >>"$DKMS_LOG" 2>&1; then
            log "  $pkg/$ver OK"
        else
            # The build almost always succeeds; the install may still
            # complain that the combo is already installed for KVER
            # despite the uninstall above (e.g. uninstall did not clear
            # the status record on this DKMS version). If `dkms status`
            # confirms the package is installed for $KVER, the postinst's
            # job is done -- do not fail the package upgrade over it.
            if "$DKMS_BIN" status -m "$pkg" -v "$ver" -k "$KVER" 2>/dev/null \
               | grep -q "$KVER"; then
                log "  $pkg/$ver already installed for $KVER (install reported a non-zero exit but the .ko is in place); treating as OK"
            else
                echo "linux-headers-cixmini[$KVER]: FATAL: forced rebuild of $pkg/$ver failed" >&2
                dkms_force_failed=1
            fi
        fi
    done
    # Catch anything registered under /usr/src but never built for KVER at
    # all (genuinely new, not a stale-KVER case) -- autoinstall is the
    # right tool for that, it is only the "already installed" skip that is
    # wrong for already-registered packages.
    "$DKMS_BIN" autoinstall -k "$KVER" >>"$DKMS_LOG" 2>&1 || true
    if [ "$dkms_force_failed" -eq 0 ]; then
        log "dkms forced rebuild OK"
        "$DKMS_BIN" status 2>/dev/null | sed 's/^/           /'
    else
        echo "linux-headers-cixmini[$KVER]: FATAL: one or more forced DKMS rebuilds failed" >&2
        echo "                              see $DKMS_LOG" >&2
        if [ -s "$DKMS_LOG" ]; then
            tail -30 "$DKMS_LOG" | sed 's/^/                              /' >&2
        fi
        # Surface the per-package failure mode for the four packages this
        # project's post-install registers. This is not exhaustive -- new
        # packages get the same treatment automatically -- but it gives the
        # operator the exact name+ver to grep /var/lib/dkms/.../build/make.log
        # for. dkms status AFTER a failed forced rebuild is the only ground
        # truth for "which package broke".
        echo "                              current dkms status:" >&2
        "$DKMS_BIN" status 2>/dev/null | sed 's/^/                              /' >&2
        exit 1
    fi
else
    warn "dkms binary not found; skipping autoinstall"
    warn "install dkms + the four CIX DKMS packages separately, then re-run"
    warn "  apt install --reinstall -y linux-headers-cixmini=\$(dpkg-query -W -f='\${Version}' linux-headers-cixmini)"
fi

# 4. Regenerate the initramfs. dracut is the primary builder (see
# post-install/94-dracut-config.sh), initramfs-tools is the fallback. By
# the time we reach this line DKMS has just produced fresh .ko files in
# /usr/lib/modules/$KVER/updates/, so the initrd we build NOW will
# contain the correct vermagic -- which is the whole point of the fix.
# depmod is implicit in both dracut and initramfs-tools, but call it
# explicitly first so /lib/modules/$KVER/modules.dep is in sync even if
# both builders are absent (a minimum rescue image).
if command -v depmod >/dev/null 2>&1; then
    depmod -a "$KVER" || warn "depmod -a $KVER failed (continuing)"
fi
if command -v dracut >/dev/null 2>&1; then
    log "regenerating initrd via dracut"
    if dracut --force --kver "$KVER" "/boot/initrd.img-$KVER"; then
        log "initrd regenerated (dracut)"
    else
        echo "linux-headers-cixmini[$KVER]: FATAL: dracut failed" >&2
        exit 1
    fi
elif command -v update-initramfs >/dev/null 2>&1; then
    log "regenerating initrd via update-initramfs (dracut absent)"
    if update-initramfs -c -k "$KVER" 2>/dev/null \
       || update-initramfs -u -k "$KVER" 2>/dev/null; then
        log "initrd regenerated (update-initramfs)"
    else
        echo "linux-headers-cixmini[$KVER]: FATAL: update-initramfs failed" >&2
        exit 1
    fi
else
    warn "neither dracut nor update-initramfs present; initrd not regenerated"
fi

/usr/lib/ncz/boot-refresh-queue
log "OTA-DKMS-HEADER-FIX sequence complete"
exit 0
POSTINST_EOF
    chmod 0755 "$root/DEBIAN/postinst"

    # postrm: drop the build tree on remove, but ONLY for this $KVER (and
    # only if it is empty -- a manual /usr/src/ that is still referenced
    # must not be wiped). Matches the kernel .deb's own postrm style.
    sed -e "s|__KVER__|$kver|g" > "$root/DEBIAN/postrm" <<'POSTRM_EOF'
#!/bin/sh
set -e
KVER="__KVER__"
[ -n "$KVER" ] || exit 0
case "$1" in
  remove|purge)
    # Refuse to remove a non-empty tree -- a hand-installed src/ lives
    # next to the build/ tree and must survive a package uninstall.
    if [ -d "/usr/lib/modules/$KVER/build" ]; then
        other=$(ls -A "/usr/lib/modules/$KVER" 2>/dev/null | grep -v '^build$' | wc -l)
        if [ "$other" = "0" ]; then
            rm -rf "/usr/lib/modules/$KVER/build" 2>/dev/null || true
        fi
    fi
    # Best-effort depmod: kernel .deb's own postrm may have removed
    # /usr/lib/modules/$KVER entirely already; ignore the error.
    command -v depmod >/dev/null 2>&1 && depmod -a "$KVER" 2>/dev/null || true
    ;;
esac
exit 0
POSTRM_EOF
    chmod 0755 "$root/DEBIAN/postrm"

    local isize
    isize=$(installed_size_kb "$root")
    # Control: unquoted heredoc is fine here (no backticks in the body), and
    # we WANT the build-side values ($pkg, $ver, $isize, $kver, ...) substituted.
    cat > "$root/DEBIAN/control" <<EOF
Package: $pkg
Version: $ver
Architecture: arm64
Maintainer: $MAINT
Section: kernel
Priority: optional
Installed-Size: $isize
Depends: cixmini-boot (>= $CIXMINI_BOOT_MIN_VER), $hdr_depends
Recommends: dkms, build-essential, flex, bison, bc, libelf-dev, dracut | initramfs-tools | linux-initramfs-tool
Description: NCZ cixmini kernel headers ($kver) with OTA-DKMS rebuild
  Header tree for linux-image-cixmini-$kver, packaged as a separate .deb
  so an OTA install pulls both together. The postinst performs the full
  OTA-DKMS-HEADER-FIX-2026-08-21 sequence: stage the build/ tree, rebuild
  the host tools, run dkms autoinstall, and regenerate the initramfs.
  Without this package the kernel .deb boots with stale (previous-kernel)
  vermagic on every DKMS-built accelerator module -- confirmed on O6N
  against r246 and r247. See docs/OTA-DKMS-HEADER-FIX-2026-08-21.md.
EOF
    {
        printf 'Replaces: linux-headers-cixmini\n'
        printf 'Conflicts: linux-headers-cixmini\n'
        # no Provides: see the versioned image control (the two lines must stay co-installable)
    } >> "$root/DEBIAN/control"
    repro_finalize_root "$root"
    dpkg-deb --root-owner-group --build "$root" "$OUT/${pkg}_${ver}_arm64.deb"
}

# ---------------------------------------------------------------------------
# MANDATORY KERNEL BOOT GATE (2026-08-14).
#
# No kernel gets packaged without being booted first. r236 shipped a kernel
# that panicked at 1.2s into every boot of the installed system
# (cdns3_pci_probe NULL deref, PID 1, reboot loop) -- the installer booted
# fine, so nothing downstream of this script could have caught it.
#
# The gate boots the staged Image under qemu/KVM and additionally refuses any
# builtin driver whose PCI match table collides with an ID Sky1 itself
# presents. See build/kvm-kernel-gate.sh for why both halves are needed.
#
# It runs PER LINE inside the loop below (each line boots its own staged
# Image); there is no single mainline gate any more.
# ---------------------------------------------------------------------------

build_cixmini_boot

# The contract's stable and next lines are both built, each from its own
# per-line asset directory (stable -> assets/kernel/stable, next ->
# assets/kernel/mainline) and at its own package revision taken from the
# PKG_<line>_arm64 pin in assets/kernel/KERNEL-LINES (never derived from a
# single BUILD_REV). Each headers .deb is built in lockstep with its image. A
# kernel without a matching build/ tree was the entire r246/r247 defect, and
# silently skipping the headers .deb would reproduce it on the very next OTA.
# Set -e in this script means a failed build_headers_deb aborts the build,
# which is correct.
for _line in stable next; do
    _kver="$(ncz_kl_kver "$_line" arm64)" || { echo "ERROR: cannot resolve Sky1 $_line KVER" >&2; exit 1; }
    _pkgver="$(ncz_kl_pkg "$_line" arm64)" || { echo "ERROR: cannot resolve Sky1 $_line package version" >&2; exit 1; }
    # Per-line epoch freeze: each line's debs carry the mtime epoch their OWN
    # revision was pinned at (resolved from $_pkgver, never inherited from the
    # other line). NCZ_KERNEL_DEB_EPOCH overrides both lines (one-off).
    case "$_line" in
        stable) SOURCE_DATE_EPOCH="$_EPOCH_STABLE" ;;
        *)      SOURCE_DATE_EPOCH="$_EPOCH_NEXT" ;;
    esac
    export SOURCE_DATE_EPOCH
    # Per-line asset directory name: each line is packaged from its own pinned
    # link (stable -> assets/kernel/stable, next -> assets/kernel/mainline).
    # SKY1_KERNEL_ASSET_<line> overrides the default.
    case "$_line" in
        stable) _asset_default="stable" ;;
        *)      _asset_default="mainline" ;;
    esac
    _asset_var="SKY1_KERNEL_ASSET_$_line"
    _asset="${!_asset_var:-$_asset_default}"
    [ -d "$ASSETS/$_asset" ] || { echo "ERROR: Sky1 $_line asset directory missing: $ASSETS/$_asset (P2b must stage this input; for the stable line run build/link-kernel-mainline.sh --name stable)" >&2; exit 1; }
    [ -s "$ASSETS/$_asset/Image-cixmini.bin" ] || { echo "ERROR: Sky1 $_line image missing: $ASSETS/$_asset/Image-cixmini.bin" >&2; exit 1; }
    "$REPO/build/kvm-kernel-gate.sh" "$ASSETS/$_asset/Image-cixmini.bin" || { echo "ERROR: Sky1 $_line KVM kernel gate failed" >&2; exit 1; }
    echo "== Sky1 $_line: $_kver ($_pkgver) =="
    _npu="$ASSETS/npu/$_kver/aipu.ko"
    _vpu="$ASSETS/vpu/$_kver/amvx.ko"
    [ -s "$_npu" ] || { echo "ERROR: required per-KVER NPU overlay missing: $_npu" >&2; exit 1; }
    [ -s "$_vpu" ] || { echo "ERROR: required per-KVER VPU overlay missing: $_vpu" >&2; exit 1; }
    build_kernel_deb "$_line" "$_kver" "$_asset" "$_npu" "$_pkgver"
    build_headers_deb "$_line" "$_kver" "$_asset" "$_pkgver"
    unset _npu _vpu _asset_var
done
unset _line _kver _pkgver _asset

# ----------------------------------------------------------------------
# The versioned image control declares the old cixmini names in its
# Replaces/Conflicts/Provides handoff, so upgraded devices can move to both
# co-installable package names without an overwrite failure.
# ----------------------------------------------------------------------

# Co-installable versioned packages must not own the same path.  Fail closed on any
# shared non-directory path between the versioned image/headers debs.
_dup="$(for _d in "$OUT"/linux-image-*_*.deb "$OUT"/linux-headers-*_*.deb; do
            [ -f "$_d" ] && dpkg-deb -c "$_d" | awk '$1 !~ /^d/ {print $6}'
        done | sort | uniq -d)"
if [ -n "$_dup" ]; then
    echo "ERROR: versioned kernel packages share file paths (not co-installable):" >&2
    printf '  %s\n' $_dup >&2
    exit 1
fi
# A path that is a directory in one package and a file or link in another is
# the same conflict (dpkg refuses the unpack); the check above only sees files.
_kind="$(for _d in "$OUT"/linux-image-*_*.deb "$OUT"/linux-headers-*_*.deb; do
             [ -f "$_d" ] && dpkg-deb -c "$_d" | awk '{p=$6; sub(/\/$/, "", p); print p "\t" ($1 ~ /^d/ ? "d" : "f")}'
         done | LC_ALL=C sort -u | cut -f1 | LC_ALL=C uniq -d)"
if [ -n "$_kind" ]; then
    echo "ERROR: kernel packages ship a path as a directory and as a file or link (not co-installable):" >&2
    printf '  %s\n' $_kind >&2
    exit 1
fi
unset _dup _d

echo ""
echo "== built debs =="
ls -lh "$OUT"
echo ""
echo "== control summaries =="
for d in "$OUT"/*.deb; do
    echo "--- $d ---"
    dpkg-deb -f "$d" Package Version Architecture Depends Installed-Size
done

# ----------------------------------------------------------------------
# Manifest-order fix (2026-11-10): assets/kernel-manifest.json must be
# generated AFTER the final deb bytes exist.  release-kernel.sh runs gen at
# its end, but a standalone packaging run (the r299 forky-rebuild class)
# used to leave the manifest pinning PRE-rebuild shas -- the pin-coherence
# kernel-revision rule caught it only at the next image cycle.  Re-gen and
# check here so packaging can never leave a stale manifest behind.
# ----------------------------------------------------------------------
echo ""
echo "== kernel manifest (post-packaging) =="
( cd "$REPO" && python3 build/kernel-manifest.py gen ) \
    || { echo "build-kernel-debs: kernel-manifest.py gen FAILED after packaging" >&2; exit 1; }
( cd "$REPO" && python3 build/kernel-manifest.py check --strict ) \
    || { echo "build-kernel-debs: kernel-manifest check FAILED -- do not ship these debs" >&2; exit 1; }
