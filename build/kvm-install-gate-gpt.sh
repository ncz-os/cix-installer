#!/bin/bash
# kvm-install-gate-gpt.sh — architecture-generic unattended install gate for the RAW GPT USB
# image built by build/iso/write-usb-image.py.
#
# WHY A SEPARATE GATE (2026-09-24). build/kvm-install-gate-amd64.sh is
# GRUB/ISO9660-based end to end: it xorriso-extracts the artifact, edits
# boot/grub/grub.cfg, and xorriso-repacks it. The amd64 installer is no longer
# an ISO and has no grub.cfg -- it is a two-partition GPT disk image booted by
# rEFInd from its ESP. That gate cannot run against this artifact at all, and
# until now the new writer had NO automated boot gate of any kind; today's QEMU
# validation was entirely manual.
#
# Same two-phase shape as the gate it parallels: phase 1 drives an unattended
# install from a THROWAWAY COPY of the image, phase 2 boots the installed disk
# and checks it reaches userspace. The shipped image is never modified.
#
# HOW THE UNATTENDED ANSWERS GET IN. Not by editing a preseed on the medium:
# since 2026-09-24 preseed.cfg is BAKED INTO THE INITRD (see
# build/iso/patch-initrd-t2-kernel.py) and d-i's S30initrd-preseed loads it
# from there, so a preseed.cfg edited on partition 2 is simply not the one that
# runs. Instead the gate rewrites the rEFInd "Install" entry's `options` line
# on the ESP -- kernel-cmdline preseeding, which d-i honours for any
# question/value pair and which is the technique that was proven by hand
# earlier today. mtools reads and writes the FAT ESP in place via
# "image@@<byte offset>", so no loop mount and no root are needed for the patch.
#
# Usage: build/kvm-install-gate-gpt.sh IMAGE [WORKDIR]
#   DISK_GB, MEM, SMP, INSTALL_TIMEOUT, BOOT_TIMEOUT overridable by env.
#
# INSTALL OPTIONS. NCZ_GATE_COMPONENTS is the answer to the installer's
# optional-components dialog, passed through the same ncz_components= cmdline
# seam the dialog honours (preseed/component-selector.sh): a comma list of
# desktop, mgmt-container, rescue-partition, cuda, or `none` for every option
# off. Default: desktop,mgmt-container,rescue-partition. The gate then checks
# the result against that answer: the recorded selection on the target, the
# partition layout (no NCZRESCUE partition when it is off), the installed rEFInd
# menu (a Rescue Partition entry only with the partition, the Console entry as
# default without the desktop), the recovery console and container (only with
# mgmt-container), and what the first boot reaches (greeter with the desktop,
# a console login without it). NCZ_GATE_UI_CHECK=0 skips the installer UI check
# (it does not depend on the options; build/kvm-install-gate-matrix.sh runs it
# once, in the full-option run). build/kvm-install-gate-matrix.sh runs the
# standard option sets one after another.
#
# NCZ_GATE_FS=ext4|btrfs picks the root filesystem (default ext4). The target
# logs, the installed-target verifier and the first-boot report are read with
# debugfs, so a btrfs run checks the installed ESP, the GPT and the boot instead.
# NCZ_GATE_STALE_DISK=1 seeds the target disk before the install with an old
# GPT whose partitions start where the installer's will and carry old ext4
# filesystems (a reinstall over an earlier NCZ-OS install): the new root must
# still get a non-empty, correct root=PARTUUID= and the system must boot.
# NCZ_GATE_REINSTALL_FROM=DISK.qcow2 installs over a copy-on-write overlay of
# a disk an earlier gate run really installed, attached as NVMe like the
# machines people reinstall. Just before the erase is confirmed the gate makes
# udev's partition probe slow, so an erase that does not wait for udev fails
# every time instead of now and then (two test laptops, 2026-12-23).
#
# SERVER VARIANT (Magnetar, docs/MAGNETAR-SERVER-VARIANT.md). NCZ_GATE_SERVER=1
# runs the gate against a SERVER image (NCZ_VARIANT=server medium: it carries
# the installer substrate only and fetches base.squashfs + the pinned asset
# bundle from the network at install time). The gate then hosts those artifacts
# itself: an HTTP server under the work dir (python http.server), bound to the
# QEMU user-net gateway 10.0.2.2, with the payload and bundle served at
# /base.squashfs and /ncz-assets-<arch>.tar.gz. NCZ_GATE_SERVER_PAYLOAD and
# NCZ_GATE_SERVER_ASSETS point at the real bytes (defaults: the payload work
# dir of the same build, $WORK/.., i.e. <rundir>/../payload and
# <rundir>/../ncz-assets-<arch>.tar.gz); NCZ_GATE_SERVER_OFFLINE=1 runs the
# NEGATIVE half of the contract: the HTTP server is NOT started, so the guest's
# ncz-fetch-payload.sh must give up on the bounded deadline, the guest must
# still power off (the r159 stub exits, d-i aborts), and the installed disk
# must hold NO rootfs at all (no /target population, no /etc/os-release, no
# half-written extract).
set -euo pipefail

# Resolve the gate's own directory so we can locate sibling scripts
# (verify-installed-target-arm64.sh etc.) even when invoked via relative
# path or via `bash path/to/gate.sh` from another working directory.
SCRIPT_DIR="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"

IMG="${1:?usage: kvm-install-gate-gpt.sh IMAGE.img [WORKDIR]}"
ARCH="${ARCH:-}"
if [ -z "$ARCH" ]; then
    ARCH=$(python3 - "$IMG.receipt.json" <<'PY'
import json, pathlib, sys
p = pathlib.Path(sys.argv[1])
print(json.loads(p.read_text()).get("arch", "")) if p.is_file() else None
PY
)
fi
case "$ARCH" in amd64|arm64) ;; *) echo "GATE FAIL: set ARCH=amd64|arm64 or provide $IMG.receipt.json" >&2; exit 2 ;; esac
WORK="${2:-$SCRIPT_DIR/../.kvm-install-$ARCH-gpt}"
DISK_GB="${DISK_GB:-30}"
INSTALL_TIMEOUT="${INSTALL_TIMEOUT:-5400}"
BOOT_TIMEOUT="${BOOT_TIMEOUT:-600}"
MEM="${MEM:-4096}"
SMP="${SMP:-4}"

[ -f "$IMG" ] || { echo "GATE FAIL: no such image: $IMG" >&2; exit 2; }

# NCZ-GATE-SERVER-BEGIN
# --- Magnetar server variant (NCZ_GATE_SERVER=1) ------------------------------
# The server medium carries no payload: the debootstrap stub fetches
# base.squashfs + the pinned asset bundle over HTTP (preseed/ncz-fetch-
# payload.sh), verifying sha256 before use. This gate is what proves that path
# end to end against a real image (docs/MAGNETAR-SERVER-VARIANT.md "Not yet
# proven"). The gate hosts both artifacts on a local HTTP server bound to the
# QEMU user-net gateway (10.0.2.2, the guest's DHCP default gateway), so the
# guest needs no outside network:
#   NCZ_GATE_SERVER=1             run in server mode (implies desktop off:
#                                 NCZ_GATE_COMPONENTS=rescue-partition,
#                                 NCZ_GATE_UI_CHECK=0)
#   NCZ_GATE_SERVER_OFFLINE=1     negative run: do NOT start the HTTP server;
#                                 the install must fail loudly within the
#                                 deadline and must not leave a half-written
#                                 rootfs (see the end of this gate)
#   NCZ_GATE_SERVER_PAYLOAD       path to base.squashfs (default $SERVER_DEFAULTS)
#   NCZ_GATE_SERVER_ASSETS        path to ncz-assets-<arch>.tar.gz (default
#                                 $SERVER_DEFAULTS)
#   NCZ_GATE_SERVER_ONLINE        1 = force online mode (the medium pins a
#                                 published URL: preflight it at its own host
#                                 instead of shadow-serving), 0 = force the
#                                 legacy shadow server, unset = auto (see
#                                 build/kvm-gate-server-lib.sh)
# Both defaults are the build's payload work dir of the same run
# ($WORK/..: build-image.sh passes WORKDIR=$RUN_DIR/kvm-gate/<set> and keeps
# the layer payloads under $RUN_DIR).
NCZ_GATE_SERVER="${NCZ_GATE_SERVER:-0}"
case "$NCZ_GATE_SERVER" in 0|1) ;; *) echo "GATE FAIL: NCZ_GATE_SERVER must be 0 or 1" >&2; exit 2 ;; esac
NCZ_GATE_SERVER_OFFLINE="${NCZ_GATE_SERVER_OFFLINE:-0}"
case "$NCZ_GATE_SERVER_OFFLINE" in 0|1) ;; *) echo "GATE FAIL: NCZ_GATE_SERVER_OFFLINE must be 0 or 1" >&2; exit 2 ;; esac
# A SELF-CONTAINED server medium (server-medium set): the payload is on the
# medium, so NCZ_GATE_SERVER stays 0 (no HTTP payload server), but the medium
# and the installed system are still a Magnetar Server and must prove it (the
# operator found desktop options offered on such a medium, a T2 test laptop 2026-11-08).
NCZ_GATE_SERVER_MEDIUM="${NCZ_GATE_SERVER_MEDIUM:-0}"
case "$NCZ_GATE_SERVER_MEDIUM" in 0|1) ;; *) echo "GATE FAIL: NCZ_GATE_SERVER_MEDIUM must be 0 or 1" >&2; exit 2 ;; esac
NCZ_GATE_SERVER_ONLINE="${NCZ_GATE_SERVER_ONLINE:-}"
case "$NCZ_GATE_SERVER_ONLINE" in ''|0|1) ;; *) echo "GATE FAIL: NCZ_GATE_SERVER_ONLINE must be empty, 0 or 1" >&2; exit 2 ;; esac
# local shadow-serve vs online preflight decisions live in the sourced lib so
# build/test-kvm-gate-server.sh section 9 tests the exact code the gate runs.
. "$(dirname "${BASH_SOURCE[0]}")/kvm-gate-server-lib.sh"
# The install PROFILE expectations (the profile table, the dpkg status reader
# and the login-prompt matcher). Sourced here so the gate and the unit test
# run the same copy of the rules.
. "$(dirname "${BASH_SOURCE[0]}")/kvm-gate-profile-lib.sh"
if [ "$NCZ_GATE_SERVER" = 1 ]; then
    # Server install = console system: no desktop, no management container.
    # The rescue partition IS selected: the documented server menu is
    # Console default and recovery entries from the packaged ESP writer.
    NCZ_GATE_COMPONENTS="rescue-partition"
    export NCZ_GATE_COMPONENTS
    # The installer UI is NOT the desktop UI: a Magnetar Server medium names its
    # edition on every screen and shows no component dialog. The UI check runs
    # in its server mode at the end of a positive server run (NCZ_UI_CHECK_VARIANT).
    # The payload + bundle the gate serves (and the negative run points at
    # with its server off). Defaults: the build's layer work dir, one level
    # up from this gate's per-set work dir.
    _srv_parent="$(cd "$(dirname "$WORK")" 2>/dev/null && pwd || echo "$WORK")"
    NCZ_GATE_SERVER_PAYLOAD="${NCZ_GATE_SERVER_PAYLOAD:-$_srv_parent/payload/base.squashfs}"
    NCZ_GATE_SERVER_ASSETS="${NCZ_GATE_SERVER_ASSETS:-$_srv_parent/ncz-assets-$ARCH.tar.gz}"
    # Option B (operator 2026-10-26): the offline apt pool is the third artifact.
    NCZ_GATE_SERVER_POOL="${NCZ_GATE_SERVER_POOL:-$_srv_parent/ncz-pool-$ARCH.tar.gz}"
    [ -f "$IMG.receipt.json" ] || { echo "GATE FAIL: server mode needs $IMG.receipt.json to confirm the medium is a server image" >&2; exit 2; }
    _rv=$(python3 -c 'import json,sys;print(json.load(open(sys.argv[1])).get("variant","desktop"))' "$IMG.receipt.json")
    [ "$_rv" = server ] || { echo "GATE FAIL: $IMG.receipt.json records variant=$_rv; server gate needs a server image (build with NCZ_VARIANT=server)" >&2; exit 2; }
    if [ "$NCZ_GATE_SERVER_OFFLINE" != 1 ]; then
        [ -f "$NCZ_GATE_SERVER_PAYLOAD" ] || { echo "GATE FAIL: no base.squashfs to serve at $NCZ_GATE_SERVER_PAYLOAD (set NCZ_GATE_SERVER_PAYLOAD)" >&2; exit 2; }
        [ -f "$NCZ_GATE_SERVER_ASSETS" ] || { echo "GATE FAIL: no asset bundle to serve at $NCZ_GATE_SERVER_ASSETS (set NCZ_GATE_SERVER_ASSETS)" >&2; exit 2; }
        [ -f "$NCZ_GATE_SERVER_POOL" ] || { echo "GATE FAIL: no offline apt pool to serve at $NCZ_GATE_SERVER_POOL (set NCZ_GATE_SERVER_POOL)" >&2; exit 2; }
    fi
fi
# NCZ-GATE-SERVER-END

# NCZ-GATE-SERVER-BRAND-BEGIN
# ncz_gate_server_brand OS_RELEASE ISSUE REFIND_CONF -- the installed Magnetar
# Server names its edition, exactly "Magnetar Server", where a person reads it
# (os-release PRETTY_NAME and VARIANT, /etc/issue, every installed rEFInd menu
# title) and never the desktop codename (PRETTY_NAME, VERSION, VARIANT,
# /etc/issue, menu titles). The release identity keys (VERSION_ID,
# VERSION_CODENAME, NCZ_RELEASE_CODENAME, LOGO) are machine-readable and stay
# the release's. Prints one line per finding; returns 1 on any failure.
# build/test-server-branding.sh runs this block on fixtures.
ncz_gate_server_brand() {
    local osr="$1" iss="$2" rconf="$3" bad=0 k l n_all n_srv f
    # A file that was not extracted is reported as such, not as a branding mismatch.
    for f in "$osr" "$iss" "$rconf"; do
        [ -s "$f" ] || { echo "FAIL: $(basename "$f") was not extracted from the installed system (empty or missing: $f)"; bad=1; }
    done
    for k in PRETTY_NAME VARIANT; do
        l=$(grep -m1 "^$k=" "$osr" 2>/dev/null || true)
        case "$l" in
            *"Magnetar Server"*) echo "ok: os-release $k names Magnetar Server" ;;
            *) echo "FAIL: os-release $k does not name 'Magnetar Server' (got: ${l:-<missing>})"; bad=1 ;;
        esac
    done
    l=$(grep -E '^(PRETTY_NAME|VERSION|VARIANT)=' "$osr" 2>/dev/null | grep -i cygnus || true)
    [ -z "$l" ] || { echo "FAIL: os-release names the desktop codename: $(printf '%s' "$l" | tr '\n' ' ')"; bad=1; }
    # Since the console banner moved into ncz-boot-fixes (ncz-agetty + ncz-issue-refresh),
    # /etc/issue stays the stock Debian text and the banner is rendered at boot into
    # /run/ncz/issue from os-release (VARIANT_ID=magnetar-server). Accept either: the
    # edition named in /etc/issue (older layout), or the stock text with the variant id
    # set. The rendered banner itself is checked on the booted console (phase 2).
    if grep  'Magnetar Server' "$iss" 2>/dev/null >/dev/null; then echo "ok: /etc/issue names Magnetar Server"
    elif grep -qx 'VARIANT_ID=magnetar-server' "$osr" 2>/dev/null && ! grep -qiE 'ncz|cygnus' "$iss" 2>/dev/null; then
        echo "ok: /etc/issue is the stock text; the boot-time banner renders Magnetar Server from os-release VARIANT_ID"
    else echo "FAIL: /etc/issue does not name 'Magnetar Server' (got: $(head -1 "$iss" 2>/dev/null)) and os-release lacks VARIANT_ID=magnetar-server"; bad=1; fi
    l=$(grep -i cygnus "$iss" 2>/dev/null || true)
    [ -z "$l" ] || { echo "FAIL: /etc/issue names the desktop codename: $l"; bad=1; }
    n_all=$(grep -c '^menuentry ' "$rconf" 2>/dev/null || true)
    n_srv=$(grep '^menuentry ' "$rconf" 2>/dev/null | grep -c 'Magnetar Server' || true)
    if [ "${n_all:-0}" -ge 1 ] && [ "$n_all" = "$n_srv" ]; then echo "ok: all $n_all installed menu entries name Magnetar Server"
    else echo "FAIL: $n_srv of ${n_all:-0} installed menu entries name 'Magnetar Server': $(grep '^menuentry ' "$rconf" 2>/dev/null | tr '\n' ' ')"; bad=1; fi
    l=$(grep '^menuentry ' "$rconf" 2>/dev/null | grep -i cygnus || true)
    [ -z "$l" ] || { echo "FAIL: installed menu entries name the desktop codename: $l"; bad=1; }
    return $bad
}
# NCZ-GATE-SERVER-BRAND-END

# NCZ-GATE-COMPONENTS-BEGIN
# The options answer and the record the installer must write for it (same
# order and expansion as preseed/component-selector.sh: desktop brings browsers
# and wallpaper-rotator; nothing selected is recorded as `none`).
GATE_COMPONENTS="${NCZ_GATE_COMPONENTS:-desktop,mgmt-container,rescue-partition}"
if [ "${NCZ_GATE_PROFILE:-}" = server ]; then
    GATE_COMPONENTS="${NCZ_GATE_COMPONENTS:-rescue-partition}"
fi
GATE_COMPONENTS=$(printf '%s' "$GATE_COMPONENTS" | tr -d ' \t')
WANT_DESKTOP=0; WANT_MGMT=0; WANT_RESCUE=0; WANT_CUDA=0
_gc_old_ifs=$IFS; IFS=','
for _gc in $GATE_COMPONENTS; do
    case "$_gc" in
        desktop)          WANT_DESKTOP=1 ;;
        mgmt-container)   WANT_MGMT=1 ;;
        rescue-partition) WANT_RESCUE=1 ;;
        cuda)             WANT_CUDA=1 ;;
        none|"")          : ;;
        *) IFS=$_gc_old_ifs; echo "GATE FAIL: NCZ_GATE_COMPONENTS has an unknown option '$_gc' (use desktop, mgmt-container, rescue-partition, cuda or none)" >&2; exit 2 ;;
    esac
done
IFS=$_gc_old_ifs
EXPECT_RECORD=""
[ "$WANT_DESKTOP" = 1 ] && EXPECT_RECORD="desktop,browsers,wallpaper-rotator"
[ "$WANT_MGMT" = 1 ]    && EXPECT_RECORD="${EXPECT_RECORD:+$EXPECT_RECORD,}mgmt-container"
[ "$WANT_RESCUE" = 1 ]  && EXPECT_RECORD="${EXPECT_RECORD:+$EXPECT_RECORD,}rescue-partition"
[ "$WANT_CUDA" = 1 ]    && EXPECT_RECORD="${EXPECT_RECORD:+$EXPECT_RECORD,}cuda"
[ -n "$EXPECT_RECORD" ] || EXPECT_RECORD=none
# The value handed to ncz_components= (`none` when nothing is selected).
GATE_COMPONENTS_ARG="$EXPECT_RECORD"
case "$GATE_COMPONENTS_ARG" in
    none) : ;;
    *) GATE_COMPONENTS_ARG=$(printf '%s' "$GATE_COMPONENTS_ARG" | sed 's/,browsers//; s/,wallpaper-rotator//') ;;
esac
# NCZ-GATE-COMPONENTS-END
# NCZ-GATE-PROFILE-BEGIN
# The install PROFILE and the record the installer must write for it.
#
# A converged medium carries MEDIUM_VARIANT=converged and offers the operator
# a profile choice (desktop or server) before anything else. The choice is
# handed to the installer through the same kernel-cmdline seam the profile
# chooser honours (preseed/profile-chooser.sh reads `ncz_profile=` from
# /proc/cmdline): NCZ_GATE_PROFILE=desktop|server.
#
# The gate then checks the install against the profile it asked for:
#   desktop  the installed target records PROFILE=desktop, carries the greeter
#            and the desktop layer (/opt/singularity), and the first boot
#            reaches a graphical session
#   server   the installed target records PROFILE=server, carries NO greeter
#            and NO desktop layer, and the first boot reaches a console login
#
# NCZ_GATE_PROFILE unset = the legacy single-profile media: the profile is
# the medium's own variant and the gate asserts nothing about a profile record
# (the legacy media never wrote one). Set NCZ_GATE_PROFILE=desktop|server for
# a converged medium.
#
# The expectations are computed here (no VM, no image) so they can be unit
# tested on their own; the installed-target checks use the same values.
#
# The table is deliberately data-driven: one row per profile, each naming the
# profile's layer set, the first boot it must reach, and whether the greeter
# and the desktop layer must be ABSENT. The gate reads the table, it does not
# re-derive the rules per profile, so a new profile is one row.
GATE_PROFILE="${NCZ_GATE_PROFILE:-}"
case "$GATE_PROFILE" in
    ""|desktop|server) ;;
    *) echo "GATE FAIL: NCZ_GATE_PROFILE must be desktop or server, got '$GATE_PROFILE'" >&2; exit 2 ;;
esac
# The profile the install must record on the target.
EXPECT_PROFILE="$GATE_PROFILE"
# The profile's expectations: the layer set, the first boot it must reach,
# and whether the greeter, the desktop layer and the desktop packages must
# be ABSENT. The table lives in build/kvm-gate-profile-lib.sh, which the
# unit test (build/test-kvm-gate-profile.sh) asserts against -- one copy of
# the rules, not two.
PROFILE_LAYERS="$(ncz_gate_profile_layers "$GATE_PROFILE" "$ARCH" "${NCZ_GATE_PROFILE_PAYLOAD:-}")"
PROFILE_FIRST_BOOT="$(ncz_gate_profile_first_boot "$GATE_PROFILE")"
PROFILE_NO_GREETER="$(ncz_gate_profile_wants_greeter "$GATE_PROFILE")"
PROFILE_NO_DESKTOP_LAYER="$(ncz_gate_profile_wants_desktop_layer "$GATE_PROFILE")"
PROFILE_FORBIDS_DESKTOP_PKGS="$(ncz_gate_profile_forbids_desktop_packages "$GATE_PROFILE")"
# NCZ-GATE-PROFILE-END
if [ "$NCZ_GATE_SERVER" = 1 ]; then
    # Server mode fixes the options (rescue-partition only, chosen above)
    # regardless of what the caller passed: the matrix passes the same value
    # and a hand-run with a different answer would be a different install.
    GATE_COMPONENTS="$NCZ_GATE_COMPONENTS"
    WANT_DESKTOP=0; WANT_MGMT=0; WANT_RESCUE=1; WANT_CUDA=0
    EXPECT_RECORD="rescue-partition"
    GATE_COMPONENTS_ARG="rescue-partition"
fi
QEMU="qemu-system-x86_64"
MACHINE="q35"
CODE=/usr/share/OVMF/OVMF_CODE_4M.fd
SRCVARS=/usr/share/OVMF/OVMF_VARS_4M.fd
if [ "$ARCH" = arm64 ]; then
    QEMU="qemu-system-aarch64"
    MACHINE="virt,gic-version=3"
    CODE=/usr/share/AAVMF/AAVMF_CODE.fd
    SRCVARS=/usr/share/AAVMF/AAVMF_VARS.fd
fi
BOOT_VIDEO_ARGS=()
[ "$ARCH" = amd64 ] && BOOT_VIDEO_ARGS=(-vga std)
[ "$ARCH" = arm64 ] && BOOT_VIDEO_ARGS=(-device virtio-gpu-pci)
for t in "$QEMU" qemu-img mcopy mdir; do
    command -v "$t" >/dev/null 2>&1 || { echo "GATE FAIL: $t not installed" >&2; exit 2; }
done
SGDISK="$(command -v sgdisk || echo /sbin/sgdisk)"
[ -x "$SGDISK" ] || { echo "GATE FAIL: sgdisk not installed" >&2; exit 2; }
DEBUGFS="$(command -v debugfs || echo /sbin/debugfs)"
[ -x "$DEBUGFS" ] || { echo "GATE FAIL: debugfs not installed" >&2; exit 2; }
# shellcheck source=lib/guest-ext4.sh
. "$SCRIPT_DIR/lib/guest-ext4.sh" || { echo "GATE FAIL: build/lib/guest-ext4.sh missing" >&2; exit 2; }
. "$SCRIPT_DIR/lib/gate-boot-evidence.sh" || { echo "GATE FAIL: build/lib/gate-boot-evidence.sh missing" >&2; exit 2; }

# NEVER /tmp: it is a RAM-backed tmpfs on several build hosts and this
# copies a multi-GiB image. Same rule as write-usb-image.py's --work-dir.
mkdir -p "$WORK"
# This gate runs as root (build-image.sh invokes it via ncz_sudo). Everything it
# writes under $WORK (target-logs/, ui-check/, the qcow2, logs) would be root-
# owned, so the build user could not `rm -rf` a finished run dir
# (2026-10-11). Hand the whole tree back to the invoking user on EVERY exit path;
# cleanup only -- the trap preserves the gate's exit status.
. "$SCRIPT_DIR/lib/priv.sh" 2>/dev/null || true
if declare -F ncz_trap_chown_back >/dev/null 2>&1; then ncz_trap_chown_back "$WORK"; fi
DISK="$WORK/target.qcow2"
VARS="$WORK/OVMF_VARS.fd"
if [ "$ARCH" = amd64 ]; then
    [ -f "$CODE" ] || CODE=/usr/share/OVMF/OVMF_CODE.fd
    [ -f "$SRCVARS" ] || SRCVARS=/usr/share/OVMF/OVMF_VARS.fd
fi
[ -f "$CODE" ] && [ -f "$SRCVARS" ] || { echo "GATE FAIL: no UEFI firmware for $ARCH" >&2; exit 2; }
ACCEL="tcg"; CPU="qemu64"
[ "$ARCH" = arm64 ] && CPU="max"
HOSTM="$(uname -m)"
NEEDM=x86_64; [ "$ARCH" = arm64 ] && NEEDM=aarch64
if [ "$HOSTM" != "$NEEDM" ]; then
  # /dev/kvm on a foreign-arch host is real but WRONG for this guest
  # (arm64 host + amd64 guest: qemu rejects -accel kvm outright).
  # The gate still verifies install+boot correctness under TCG; a true
  # KVM run needs a host of the guest's own architecture.
  echo "[kvm-gate] host $HOSTM cannot KVM-run $ARCH guests -- using TCG" >&2
  echo "           (install/boot correctness gate; run this gate on a" >&2
  echo "           $NEEDM host for real KVM acceleration)" >&2
elif [ -r /dev/kvm ]; then
  ACCEL="kvm"; CPU="host"
elif [ -e /dev/kvm ]; then
  # /dev/kvm EXISTS but this user cannot read it. Falling through to TCG
  # silently is how a gate ends up 10-40x slower and then "fails" on the
  # phase-1 timeout with no functional defect at all -- measured on an amd64 build host
  # 2026-09-27, where /dev/kvm carried gid 987 (which resolves to the
  # unrelated group "crontab") while the real kvm group is gid 992. The
  # user was correctly in group kvm and still had no access, so every gate
  # run on that host had been quietly emulating.
  echo "WARNING: /dev/kvm exists but is not readable by $(id -un) -- falling back to TCG" >&2
  echo "         emulation, which is ROUGHLY 10-40x SLOWER. A phase-1 timeout from here" >&2
  echo "         is probably the timeout, NOT a broken image. Device is $(stat -c '%U:%G (gid %g)' /dev/kvm 2>/dev/null)," >&2
  echo "         your groups are: $(id -Gn). If the gid does not match the kvm group" >&2
  echo "         ($(getent group kvm 2>/dev/null || echo 'no kvm group')), that mismatch is the cause." >&2
  echo "         Re-run as root, or fix the device's group, to get real acceleration." >&2
  # A native-arch host that cannot use KVM must not quietly emulate: the run takes hours,
  # times out in phase 1, and the failure looks like a bad image. Fail now with the fix.
  # NCZ_ALLOW_TCG=1 accepts the emulated run on purpose (a host with no KVM at all).
  if [ "${NCZ_ALLOW_TCG:-0}" != 1 ]; then
    echo "GATE FAIL: /dev/kvm is present but unusable on a native $NEEDM host; refusing to emulate." >&2
    echo "           Fix: sudo chgrp kvm /dev/kvm && sudo chmod 0666 /dev/kvm   (or NCZ_ALLOW_TCG=1 to accept TCG)" >&2
    exit 2
  fi
fi

# ncz_extract_part RAW LBA END OUT -- carve one partition out of a whole-disk
# raw image by sector range. dd, NOT `qemu-img convert --image-opts offset=...`:
# qemu-img mis-reads the offset for the root partition here and writes an
# unrecognised "data" image where dd reads a valid ext4 superblock, so
# /etc/os-release and /etc/issue came back empty and the server gate reported
# them "not extracted" (measured 2026-11-08 on the arm64 server-medium cell,
# tip 9937de3c). dd reads the same sectors correctly; debugfs then reads the
# os-release/issue from the carved root without needing a journal recovery.
ncz_extract_part() {
    local raw="$1" lba="$2" end="$3" out="$4"
    [ -n "$lba" ] && [ -n "$end" ] && [ "$end" -ge "$lba" ] 2>/dev/null || return 1
    local bytes=$(((end - lba + 1) * 512))
    if ! dd if="$raw" of="$out" bs=1M iflag=skip_bytes,count_bytes skip=$((lba * 512)) \
            count="$bytes" conv=sparse status=none || [ "$(stat -c %s "$out")" != "$bytes" ]; then
        rm -f "$out"
        return 1
    fi
}

TEST_IMG="$WORK/$(basename "${IMG%.img}")-qemutest.img"

# --- self-contained server medium: it must SAY it is a server ---------------
# A server medium built with NCZ_SERVER_PAYLOAD=medium carries no fetch
# manifest, so the only variant signal is ncz-payload/MEDIUM_VARIANT. The
# operator's T2 test laptop run proved that without it the installer offers the desktop
# component dialog. Refuse the medium before booting it.
if [ "$NCZ_GATE_SERVER_MEDIUM" = 1 ]; then
    _mvd="$WORK/.medium-variant"
    rm -f "$_mvd"
    _dpart="$("$SGDISK" -p "$IMG" 2>/dev/null | awk '$1 ~ /^[0-9]+$/ && $2 ~ /^[0-9]+$/ && $3 ~ /^[0-9]+$/ && $NF == "NCZDATA" {print $1; exit}')"
    [ -n "$_dpart" ] || { echo "GATE FAIL: server-medium: no NCZDATA partition in $IMG" >&2; exit 2; }
    _dlba="$("$SGDISK" -i "$_dpart" "$IMG" | sed -n 's/^First sector:[[:space:]]*\([0-9]\+\).*/\1/p')"
    _dend="$("$SGDISK" -i "$_dpart" "$IMG" | sed -n 's/^Last sector:[[:space:]]*\([0-9]\+\).*/\1/p')"
    [ -n "$_dlba" ] && [ -n "$_dend" ] || { echo "GATE FAIL: server-medium: cannot read NCZDATA bounds" >&2; exit 2; }
    _dimg="$WORK/.server-medium-data.raw"
    qemu-img convert --image-opts -S 4k -O raw         "driver=raw,file.driver=file,file.filename=$IMG,offset=$((_dlba * 512)),size=$(( (_dend - _dlba + 1) * 512 ))" "$_dimg" >/dev/null 2>&1         || { echo "GATE FAIL: server-medium: cannot extract NCZDATA" >&2; exit 2; }
    "$DEBUGFS" -R "dump ncz-payload/MEDIUM_VARIANT $_mvd" "$_dimg" >/dev/null 2>&1 || true
    rm -f "$_dimg"
    if [ -s "$_mvd" ] && [ "$(tr -d ' \t\r\n' < "$_mvd")" = server ]; then
        echo "  server-medium gate: medium carries MEDIUM_VARIANT=server (installer takes the server path)"
    else
        echo "GATE FAIL: server-medium: ncz-payload/MEDIUM_VARIANT is missing or not 'server' (got: $(cat "$_mvd" 2>/dev/null | tr -d '\n' || echo missing)); the installer would offer the desktop component dialog" >&2
        exit 2
    fi
fi

echo "[1/6] copying $IMG -> $TEST_IMG (the shipped image is never modified)"
rm -f "$TEST_IMG"
cp --reflink=auto "$IMG" "$TEST_IMG"

echo "[2/6] locating the ESP in the GPT"
ESP_LBA="$("$SGDISK" -i 1 "$TEST_IMG" | sed -n 's/^First sector:[[:space:]]*\([0-9]\+\).*/\1/p')"
[ -n "$ESP_LBA" ] || { echo "GATE FAIL: could not read partition 1's start LBA" >&2; exit 2; }
ESP_OFF=$((ESP_LBA * 512))
echo "    ESP at LBA $ESP_LBA (byte offset $ESP_OFF)"
mdir -i "$TEST_IMG@@$ESP_OFF" ::/EFI/BOOT >/dev/null 2>&1 \
  || { echo "GATE FAIL: partition 1 is not a readable FAT ESP" >&2; exit 2; }

# --- regression gate: the INSTALLER boot kernel must be the pinned r2 build --
# Phase 1 boots the rEFInd "Install" entry, whose loader is /linux on this ESP
# (all four installer entries share it). That file is the kernel d-i runs, and
# it must be the SAME boot-GPU-fixed r2 build the installed system receives.
# Without this, a stale r1 kernel left on the ESP would silently reintroduce
# the Macmini5,1 i915 EPROBE_DEFER bug and the gate would still PASS: it only
# ever sees KVER, and the r1/r2 release strings are identical. Assert the
# installer kernel is byte-for-byte the pinned r2 vmlinuz whose manifest
# records the 2010 boot-GPU fix, then hand the same pin to the phase-2
# installed-target verifier so it asserts the INSTALLED kernel too.
if [ "$ARCH" = amd64 ]; then
  _amman="$SCRIPT_DIR/../assets/kernel/amd64-stable-manifest.json"
  [ -f "$_amman" ] \
    || { echo "GATE FAIL: $_amman missing; cannot assert the installer kernel is the pinned boot-GPU-fixed r2 build" >&2; exit 2; }
  _want_vmlinuz=$(python3 -c 'import json,sys;print(json.load(open(sys.argv[1]))["identity"]["vmlinuz_sha256"])' "$_amman")
  # The installer KVER is defined by the shared contract; the manifest only
  # supplies the pinned bytes for that release.
  # shellcheck source=lib/kernel-lines.sh
  . "$SCRIPT_DIR/lib/kernel-lines.sh"
  _want_kver=$(ncz_kl_installer_kver amd64) || { echo "GATE FAIL: cannot resolve installer KVER from kernel-lines contract" >&2; exit 2; }
  _cyclops=$(python3 -c 'import json,sys;print(json.load(open(sys.argv[1]))["required_source"]["t2_cyclops_patch"])' "$_amman")
  case "$_cyclops" in
    *2010-vga-switcheroo-keep-boot-gpu-guard-on-non-t2-apple.patch) : ;;
    *) echo "GATE FAIL: amd64-stable-manifest t2_cyclops_patch='$_cyclops' is not the 2010 boot-GPU fix" >&2; exit 2 ;;
  esac
  _esp_linux="$WORK/esp-linux.image"
  rm -f "$_esp_linux"
  mcopy -o -i "$TEST_IMG@@$ESP_OFF" ::/linux "$_esp_linux" \
    || { echo "GATE FAIL: no ::/linux (the installer kernel) on the ESP" >&2; exit 2; }
  _got_vmlinuz=$(sha256sum "$_esp_linux" | awk '{print $1}')
  rm -f "$_esp_linux"
  [ "$_got_vmlinuz" = "$_want_vmlinuz" ] || {
    echo "GATE FAIL: ESP installer kernel /linux sha256=$_got_vmlinuz != pinned r2 vmlinuz $_want_vmlinuz" >&2
    echo "           (the installer would boot a kernel WITHOUT the 2010 boot-GPU fix)" >&2
    exit 2; }
  echo "    installer kernel /linux is the pinned r2 build ($_want_kver, 2010 boot-GPU fix): $_want_vmlinuz"
  export VERIFY_EXPECT_KVER="${VERIFY_EXPECT_KVER:-$_want_kver}"
  export VERIFY_EXPECT_VMLINUZ_SHA256="${VERIFY_EXPECT_VMLINUZ_SHA256:-$_want_vmlinuz}"
else
  ( # Sky1 verification has its own cleanup, independent of the gate EXIT trap.
    sky=$(mktemp -d "$WORK/sky1.XXXXXXXX")
    trap 'rm -rf "$sky"' EXIT
    bash "$SCRIPT_DIR/sky1-installer-package.sh" "$sky" || exit 2
    mcopy -i "$TEST_IMG@@$ESP_OFF" ::/linux "$sky/linux" || exit 2
    mcopy -i "$TEST_IMG@@$ESP_OFF" ::/initrd.gz "$sky/initrd.gz" || exit 2
    cmp "$sky/linux" "$sky/boot/vmlinuz-$(cat "$sky/KVER")" || exit 2
    python3 -I "$SCRIPT_DIR/verify-sky1-initrd.py" "$sky" || exit 2
  )
fi

# Keep the release image read-only for converged Btrfs runs. Supply the
# automatic answers via a separate FAT boot volume containing only the
# installer ESP. The guest can only find NCZDATA on the release image.
install_media=(-drive "file=$TEST_IMG,if=none,id=usbstick,format=raw")
if [ -n "${NCZ_GATE_PROFILE_PAYLOAD:-}" ] && [ "${NCZ_GATE_FS:-ext4}" = btrfs ]; then
    esp_end=$("$SGDISK" -i 1 "$IMG" | awk '/^Last sector:/ {print $3}') || exit 2
    ncz_extract_part "$IMG" "$ESP_LBA" "$esp_end" "$TEST_IMG" || exit 2
    ESP_OFF=0
    install_media+=(-drive "file=$IMG,if=none,id=release,format=raw,readonly=on"
                    -device usb-storage,bus=xhci.0,drive=release,bootindex=2)
fi

echo "[3/6] patching the rEFInd Install entry for an unattended run"
CFG="$WORK/refind.conf"
rm -f "$CFG"
mcopy -i "$TEST_IMG@@$ESP_OFF" ::/EFI/BOOT/refind.conf "$CFG" \
  || { echo "GATE FAIL: no EFI/BOOT/refind.conf on the ESP" >&2; exit 2; }
grep  'NCZ-OS Installer -- Install' "$CFG" >/dev/null \
  || { echo "GATE FAIL: refind.conf has no Install menuentry" >&2; exit 2; }

# Answers d-i would otherwise stop for. The baked preseed deliberately leaves
# the username/password UNSEEN so real installs prompt; the gate supplies them
# on the cmdline, which does not change that interactive default.
# NCZ_GATE_USER_MODE: how the account is supplied (the installed-target verifier then checks the account, 2026-11-24):
#   dikey (default) d-i's own passwd/* cmdline keys, as before
#   chooser         the installer's own overrides ncz_username= / ncz_password= (user-chooser.sh seed path)
#   default         no username or password at all: the chooser's default account (nczos), locked
#   reserved        ncz_username=ncz (a name the image owns): refused, the default account nczos is installed
NCZ_GATE_USER_MODE="${NCZ_GATE_USER_MODE:-dikey}"
GATE_USER=nczuser; GATE_PASS=nczpassword123
case "$NCZ_GATE_USER_MODE" in
    dikey)   GATE_PARAMS="passwd/username=$GATE_USER passwd/user-fullname=NCZTestUser"
             GATE_PARAMS="$GATE_PARAMS passwd/user-password=$GATE_PASS passwd/user-password-again=$GATE_PASS" ;;
    chooser) GATE_PARAMS="ncz_username=$GATE_USER ncz_password=$GATE_PASS" ;;
    default) GATE_PARAMS="ncz_allow_locked=1"; GATE_PASS=""; GATE_USER=nczos ;;
    # the installer's override asks for the reserved name "ncz": the chooser must refuse it cleanly and install the
    # default account (nczos) with the given password, never a silent no-account install (2026-11-24)
    reserved) GATE_PARAMS="ncz_username=ncz ncz_password=$GATE_PASS"; GATE_USER=nczos ;;
    *) echo "GATE FAIL: NCZ_GATE_USER_MODE must be dikey, chooser, default or reserved" >&2; exit 2 ;;
esac
export NCZ_GATE_EXPECT_USER="$GATE_USER" NCZ_GATE_EXPECT_PASS="$GATE_PASS"
GATE_FS="${NCZ_GATE_FS:-ext4}"
case "$GATE_FS" in ext4|btrfs) ;; *) echo "GATE FAIL: NCZ_GATE_FS must be ext4 or btrfs" >&2; exit 2 ;; esac
TARGET_DEV=/dev/vda
TARGET_MODEL=virtio-blk-pci,romfile=
REINSTALL_FROM="${NCZ_GATE_REINSTALL_FROM:-}"
if [ -n "$REINSTALL_FROM" ]; then
    [ -f "$REINSTALL_FROM" ] || { echo "GATE FAIL: no installed disk to reinstall over: $REINSTALL_FROM" >&2; exit 2; }
    [ "${NCZ_GATE_STALE_DISK:-0}" = 0 ] || { echo "GATE FAIL: use NCZ_GATE_REINSTALL_FROM or NCZ_GATE_STALE_DISK, not both" >&2; exit 2; }
    [ -n "${NCZ_GATE_PROFILE_PAYLOAD:-}" ] || { echo "GATE FAIL: NCZ_GATE_REINSTALL_FROM needs a converged image (the erase review)" >&2; exit 2; }
    REINSTALL_FROM=$(readlink -f "$REINSTALL_FROM")
    TARGET_DEV=/dev/nvme0n1
    TARGET_MODEL=nvme,serial=NCZGATE
fi
GATE_PARAMS="$GATE_PARAMS ncz_disk=$TARGET_DEV ncz_fs=$GATE_FS ncz_unattended=1"
GATE_PARAMS="$GATE_PARAMS ncz_components=$GATE_COMPONENTS_ARG"
if [ "$GATE_PROFILE:$GATE_FS" = server:btrfs ]; then
    GATE_PARAMS="$GATE_PARAMS ncz_ssh=off ncz_telnet=off ncz_failsafe=off"
fi
# The install PROFILE, through the same kernel-cmdline seam the profile
# chooser honours (preseed/profile-chooser.sh reads `ncz_profile=`). Only
# added when a profile was asked for: the legacy single-profile media never
# showed the dialog and its variant is its own profile.
[ -n "$GATE_PROFILE" ] && GATE_PARAMS="$GATE_PARAMS ncz_profile=$GATE_PROFILE ncz_partition=guided"
# ORDER #27(2) (2026-11-14): force post-install/56-t2-dkms.sh's T2 DKMS
# build inside the VM (preseed/late.sh exports NCZ_T2_DKMS_FORCE=1 from
# this cmdline token) so build/check-t2-dkms-modules.sh can assert
# t2gmux.ko/t2smc.ko exist for the shipped kernel. amd64 only -- the
# hook's platform guard skips on arm64 before the DMI gate.
[ "$ARCH" = amd64 ] && GATE_PARAMS="$GATE_PARAMS ncz_t2_dkms_force=1"
GATE_PARAMS="$GATE_PARAMS debian-installer/locale=en_US.UTF-8 keyboard-configuration/xkb-keymap=us"
GATE_PARAMS="$GATE_PARAMS clock-setup/ntp=false time/zone=UTC"

python3 - "$CFG" "$GATE_PARAMS" "$ARCH" <<'PY'
import re, sys
path, params, arch = sys.argv[1], sys.argv[2], sys.argv[3]
text = open(path).read()

# Boot the Install entry immediately instead of waiting out the menu.
# Every edit here is anchored to a real directive line with (?m)^...$.
# refind.conf's own header comment contains the text "timeout 10", so a plain
# string replace of "timeout 1" rewrites THAT and drops default_selection into
# the middle of a comment, where rEFInd ignores it -- caught by reading the
# patched file back out of the ESP rather than trusting the edit.
text, n = re.subn(r'(?m)^timeout\s+\d+\s*$', 'timeout 1', text, count=1)
if n != 1:
    sys.exit('GATE FAIL: refind.conf has no top-level timeout directive')
if not re.search(r'(?m)^default_selection\b', text):
    text = re.sub(r'(?m)^timeout 1$',
                  'timeout 1\ndefault_selection "NCZ-OS Installer -- Install"',
                  text, count=1)

# Append the gate's answers to that ONE entry's options line. Splitting on the
# menuentry header keeps the expert and rescue entries untouched.
marker = 'menuentry "NCZ-OS Installer -- Install" {'
head, _, rest = text.partition(marker)
if not rest:
    sys.exit('GATE FAIL: Install menuentry not found while patching')
end = rest.index('\n}')
body, tail = rest[:end], rest[end:]
def fix_options(m):
    opts = m.group(2).split()
    # The LAST console= on the cmdline is the one /dev/console resolves to.
    # The shipped entry ends with console=tty0, so every "[ncz] ..." message
    # written to /dev/console by preseed.cfg, disk-fs-chooser.sh and late.sh
    # lands on the VGA screen and never reaches the serial log this gate
    # reads -- which makes a real failure look like an unexplained one.
    # Reorder so the serial console is last. (Measured: without this, a
    # partman/early_command failure showed the cdebconf error dialog with
    # zero NCZ diagnostics anywhere in serial0.log.)
    consoles = [o for o in opts if o.startswith('console=')]
    rest = [o for o in opts if not o.startswith('console=')]
    # the QEMU serial port: 16550 ttyS0 on amd64 (q35), PL011 ttyAMA0 on arm64
    # (virt). console=ttyS0 on arm64 names no device, so /dev/console stayed on
    # tty0 and nothing written to /dev/console reached serial0.log.
    serial = [c for c in consoles if c.startswith(('console=ttyS', 'console=ttyAMA'))]
    other = [c for c in consoles if not c.startswith(('console=ttyS', 'console=ttyAMA'))]
    # Reordering alone is a no-op here: the shipped entry carries only
    # console=tty0, so `serial` is empty and d-i keeps logging to the VGA
    # console that this headless gate cannot read. Add one when absent.
    if not serial:
        serial = ['console=ttyS0,115200'] if arch == 'amd64' else ['console=ttyAMA0,115200']
    return m.group(1) + ' '.join(rest + other + serial) + ' ' + params + m.group(3)

new_body, n = re.subn(r'(options\s+")([^"]*)(")', fix_options, body, count=1)
if n != 1:
    sys.exit('GATE FAIL: could not find the options line in the Install entry')
open(path, 'w').write(head + marker + new_body + tail)
print('    patched Install entry options + timeout/default_selection')
PY

mcopy -o -i "$TEST_IMG@@$ESP_OFF" "$CFG" ::/EFI/BOOT/refind.conf \
  || { echo "GATE FAIL: could not write the patched refind.conf back to the ESP" >&2; exit 2; }
# Read it back out of the image, not off our own scratch copy.
VERIFY="$WORK/refind.conf.readback"
rm -f "$VERIFY"
mcopy -i "$TEST_IMG@@$ESP_OFF" ::/EFI/BOOT/refind.conf "$VERIFY"
grep  'ncz_unattended=1' "$VERIFY" >/dev/null \
  || { echo "GATE FAIL: patched refind.conf did not make it onto the ESP" >&2; exit 2; }
grep -E '^default_selection "NCZ-OS Installer -- Install"$' "$VERIFY" >/dev/null \
  || { echo "GATE FAIL: default_selection is not a real directive on the ESP (landed in a comment?)" >&2; exit 2; }
grep -E '^timeout 1$' "$VERIFY" >/dev/null \
  || { echo "GATE FAIL: timeout was not reduced on the ESP" >&2; exit 2; }
echo "    ESP readback confirms options, default_selection and timeout"

echo "=== KVM INSTALL GATE ($ARCH raw GPT image) ==="
echo "  image  : $TEST_IMG"
echo "  options: $GATE_COMPONENTS (expected record: $EXPECT_RECORD), root fs $GATE_FS${NCZ_GATE_STALE_DISK:+, stale disk}"
[ -n "$GATE_PROFILE" ] && echo "  profile: $GATE_PROFILE (layers: $PROFILE_LAYERS; first boot: $PROFILE_FIRST_BOOT)"
echo "  accel  : $ACCEL cpu=$CPU mem=${MEM}M smp=$SMP"
echo "  target : $DISK (${DISK_GB}G)"
if [ "$NCZ_GATE_SERVER" = 1 ]; then
    echo "  variant: server (MAGNETAR online payload; payload server $([ "$NCZ_GATE_SERVER_OFFLINE" = 1 ] && echo OFF || echo "${SRV_URL_BASE:-starting}"))"
fi

rm -f "$DISK" "$VARS"
if [ -n "$REINSTALL_FROM" ]; then
    qemu-img create -f qcow2 -b "$REINSTALL_FROM" -F qcow2 "$DISK" >/dev/null || { echo "GATE FAIL: reinstall overlay" >&2; exit 2; }
    echo "  target disk already carries the install in $REINSTALL_FROM (NVMe)"
else
    qemu-img create -f qcow2 "$DISK" "${DISK_GB}G" >/dev/null || { echo "GATE FAIL: qemu-img" >&2; exit 2; }
fi
if [ "${NCZ_GATE_STALE_DISK:-0}" = 1 ]; then
    # An earlier install's layout: ESP, a 4 GB partition and a root, all at the
    # starts preseed/disk-fs-chooser.sh's recipes produce, with ext4 in the
    # second and third (the old rescue and root).
    _stale="$WORK/.stale-disk.raw"; rm -f "$_stale"
    truncate -s "${DISK_GB}G" "$_stale"
    "$SGDISK" -n 1:2048:3999743 -t 1:ef00 -n 2:3999744:11999231 -n 3:11999232:0 "$_stale" >/dev/null 2>&1 \
        || { echo "GATE FAIL: could not write the stale GPT" >&2; exit 2; }
    MKE2FS="$(command -v mke2fs || echo /sbin/mke2fs)"
    for _off in 3999744 11999232; do
        "$MKE2FS" -q -F -t ext4 -E offset=$((_off * 512)) "$_stale" 1048576 >/dev/null 2>&1 \
            || { echo "GATE FAIL: could not write a stale ext4 at sector $_off" >&2; exit 2; }
    done
    qemu-img convert -O qcow2 "$_stale" "$DISK" && rm -f "$_stale" || { echo "GATE FAIL: stale disk conversion" >&2; exit 2; }
    echo "  target disk seeded with an old GPT + ext4 at sectors 3999744 and 11999232"
fi
cp "$SRCVARS" "$VARS"

S0="$WORK/serial0.log"; ILOG="$WORK/install.log"; BLOG="$WORK/boot.log"
EVIDENCE="$WORK/target-logs"
rm -f "$S0" "$ILOG" "$BLOG" "$WORK/boot-serial0.log"
rm -rf "$EVIDENCE"
# Defined before the server block, which already fails through it.
fail() { echo; echo "GATE FAIL: $*" >&2; exit 1; }

# --- Magnetar server variant: host base.squashfs + the asset bundle ---------
# The guest's fetcher (preseed/ncz-fetch-payload.sh) reads the URLs from the
# medium's ncz-fetch-payload.manifest; this gate serves the SAME bytes it
# pinned at build time, bound to the QEMU user-net gateway 10.0.2.2 so the
# guest reaches it on its default network without any outside connectivity.
SRV_DIR=""
SRV_PID=""
SRV_URL_BASE=""
SRV_LOCAL_HOST=""
SRV_PREFIX=""
ncz_srv_cleanup() {
    [ -n "$SRV_PID" ] && kill "$SRV_PID" 2>/dev/null || true
    [ -n "$SRV_PID" ] && wait "$SRV_PID" 2>/dev/null || true
    SRV_PID=""
}
ncz_gate_srv_rebase_manifest() {
    # $1 = the run's qemutest image COPY, $2 = the base URL the rewritten
    # pins must carry (scheme://host[:port]). Rewrite the URL authority of
    # its NCZDATA ncz-payload/ncz-fetch-payload.manifest
    # (build/kvm-gate-dead-manifest.sh: names, hashes, modes and paths
    # preserved) so the guest follows THIS run's endpoint instead of the
    # pinned one. The shipped image is never modified -- only this run's
    # copy, same as the rEFInd entry patching in step [3/6]. Two callers:
    # (1) the negative control rebases to a refused endpoint
    # (ncz_gate_srv_dead_manifest below) so the fetch fails AT THE PINNED
    # SOURCE -- needed because in online mode the medium pins a LIVE
    # published URL and "the payload server is OFF" alone cannot make the
    # guest fail (measured 2026-11-09: the negative run fetched all three
    # artifacts from the live bucket); (2) the positive local mode rebases
    # to the QEMU user-net gateway so the guest's pin host resolves to the
    # gate's own server (lane A 2026-11-13T05:3xZ: bind a local address and
    # have the guest resolve the pin host to it).
    local img="$1" base="$2" _dpart _dlba _dend _db
    _dpart=$("$SGDISK" -p "$img" 2>/dev/null | awk '$1 ~ /^[0-9]+$/ && $2 ~ /^[0-9]+$/ && $3 ~ /^[0-9]+$/ && $NF == "NCZDATA" && !found {print $1; found=1}') || return 1
    [ -n "$_dpart" ] && [ "$_dpart" -ge 1 ] || return 1
    _dlba=$("$SGDISK" -i "$_dpart" "$img" | sed -n 's/^First sector:[[:space:]]*\([0-9]\+\).*/\1/p') || return 1
    _dend=$("$SGDISK" -i "$_dpart" "$img" | sed -n 's/^Last sector:[[:space:]]*\([0-9]\+\).*/\1/p') || return 1
    [ -n "$_dlba" ] && [ -n "$_dend" ] || return 1
    _db=$(mktemp "$WORK/.dead-data-XXXXXX.raw") || return 1
    if ! qemu-img convert --image-opts -S 4k -O raw \
        "driver=raw,file.driver=file,file.filename=$img,offset=$((_dlba * 512)),size=$(( ($_dend - _dlba + 1) * 512 ))" "$_db" >/dev/null 2>&1; then
        rm -f "$_db"; return 1
    fi
    if [ "${3:-}" = published ]; then
        local profile
        for profile in desktop server; do
            if ! rm -f "$WORK/profile-$profile.tsv" ||
               ! "$DEBUGFS" -R "dump ncz-payload/profile-$profile.tsv $WORK/profile-$profile.tsv" "$_db" ||
               [ ! -s "$WORK/profile-$profile.tsv" ]; then
                rm -f "$_db"
                return 1
            fi
        done
        rm -f "$_db"
        return 0
    fi
    if ! "$SCRIPT_DIR/kvm-gate-dead-manifest.sh" "$_db" "$base" "${3:-}" "$WORK"; then
        rm -f "$_db"; return 1
    fi
    if ! dd if="$_db" of="$img" bs=512 seek="$_dlba" conv=notrunc status=none; then
        rm -f "$_db"; return 1
    fi
    rm -f "$_db"
}
ncz_gate_srv_dead_manifest() {
    # Negative control: rebase to a refused endpoint (gateway port 1).
    ncz_gate_srv_rebase_manifest "$1" "http://10.0.2.2:1"
}
ncz_gate_srv_start() {
    # $1 = the BIND URL: the base URL the guest's manifest pins
    # (scheme://host[:port][/path-prefix]) -- by contract a URL, not a
    # filesystem path (callers pass the manifest's payload base).
    # Starts the server and proves it actually ANSWERS (a full HTTP request
    # returns 200) before the guest is allowed to start, so a silent bind
    # failure (port taken, python missing, slow bind) is a gate error, not a
    # 90-minute install timeout. The bind address is the host the MEDIUM'S
    # PIN NAMES (read back from the data partition's
    # ncz-fetch-payload.manifest by the caller -- the gate serves at the pin
    # the guest will follow, so the two cannot drift); on every standard
    # QEMU user-net setup that host is the guest's gateway 10.0.2.2.
    # NCZ_GATE_SERVER_HOST is a BUILD-TIME knob (write-usb-image.py): it
    # puts a non-standard serve host into the pins before the medium exists.
    local bind="$1" host port prefix _rest
    host=${bind#*://}; host=${host%%/*}; host=${host%%:*}
    [ -n "$host" ] || host=10.0.2.2
    # The pinned URLs carry the base's path prefix (e.g. /payload/<id>/);
    # the server must serve the EXACT paths the guest fetches. Derive it
    # from the URL PATH only (never the authority) and refuse anything that
    # could escape the serve root (review 882: traversal via ../,
    # authority/path conflation).
    _rest=${bind#*://}
    case "$_rest" in
        */*) prefix="/${_rest#*/}" ;;
        *)   prefix="" ;;
    esac
    prefix=${prefix%/}
    case "$prefix" in
        *..*|*[!A-Za-z0-9._~/%+-]*)
            echo "server gate: refused unsafe base path '$prefix' in $bind" >&2
            return 1 ;;
    esac
    SRV_PREFIX="$prefix"
    # The port comes from the authority only (scheme://host[:port]/path).
    port=${bind#*://}; port=${port%%/*}
    case "$port" in *:*) port=${port##*:} ;; *) port=80 ;; esac
    case "$port" in *[!0-9]*|'') port=80 ;; esac
    # 10.0.2.2 is the guest's view of the gate host under QEMU user-net:
    # slirp forwards it to the host's loopback, and the host itself has no
    # 10.0.2.2 address to bind. Any other pinned host must be an address of
    # this host (NCZ_GATE_SERVER_HOST at build time), reached through slirp's NAT.
    case "$host" in
        10.0.2.2) SRV_LOCAL_HOST=127.0.0.1 ;;
        *)
            # NEVER bind a remote pin name: `bind pub-...r2.dev:80` is
            # [Errno 99] Cannot assign requested address (measured 2026-11-09
            # and again 2026-11-13). A name/address configured on THIS host
            # binds directly (NCZ_GATE_SERVER_HOST at build time); anything
            # else binds the loopback -- slirp's gateway maps the guest's
            # 10.0.2.2 pins to it after the local-mode steering rebase.
            if { hostname -I 2>/dev/null || ip -o addr show 2>/dev/null | awk '{print $4}' | cut -d/ -f1; } \
                | tr ' \t' '\n' | grep >/dev/null -xF "$host"; then
                SRV_LOCAL_HOST="$host"
            else
                SRV_LOCAL_HOST=127.0.0.1
            fi ;;
    esac
    if [ -n "${2:-}" ]; then
        SRV_DIR="$2"
    else
        SRV_DIR="$WORK/srv"
        rm -rf "$SRV_DIR"; mkdir -p "$SRV_DIR$prefix"
        cp "$NCZ_GATE_SERVER_PAYLOAD" "$SRV_DIR$prefix/base.squashfs"
        cp "$NCZ_GATE_SERVER_ASSETS" "$SRV_DIR$prefix/$(basename "$NCZ_GATE_SERVER_ASSETS")"
        cp "$NCZ_GATE_SERVER_POOL" "$SRV_DIR$prefix/$(basename "$NCZ_GATE_SERVER_POOL")"
    fi
    # `python3 - arg1 arg2 <<'PY'` runs the heredoc as the script and passes
    # the args through sys.argv[1:] (argv[0] is '-'); a local run of exactly
    # this form is part of build/test-kvm-gate-server.sh, so the invocation
    # itself is a tested path, not an assumption.
    python3 - "$SRV_DIR" "$SRV_LOCAL_HOST" "$port" <<'PY' >"$WORK/srv.log" 2>&1 &
import http.server, os, socketserver, sys
os.chdir(sys.argv[1])
class H(http.server.SimpleHTTPRequestHandler):
    def log_message(self, *a): pass
socketserver.TCPServer.allow_reuse_address = True
# Bounded bind retry: on a loaded build host the socket can take a moment;
# a single failed bind would otherwise kill the server before it ever served.
for _ in range(20):
    try:
        srv = socketserver.TCPServer((sys.argv[2], int(sys.argv[3])), H)
        break
    except OSError as e:
        if _ == 19:
            raise SystemExit(f"bind {sys.argv[2]}:{sys.argv[3]} failed: {e}")
        import time; time.sleep(0.25)
print("serving", os.getcwd(), "on", sys.argv[2] + ":" + sys.argv[3], flush=True)
srv.serve_forever()
PY
    SRV_PID=$!
    # Prove liveness with a REAL HTTP request (a bare TCP connect would pass
    # while the server is still binding, and a fragment could cut the reply
    # short): GET the first byte of the payload until it answers 200.
    local i=0
    while [ $i -lt 40 ]; do
        if ! kill -0 "$SRV_PID" 2>/dev/null; then
            echo "GATE FAIL: the payload HTTP server died at startup: $(tail -3 "$WORK/srv.log" 2>/dev/null | tr '\n' '; ')" >&2
            exit 2
        fi
        if python3 - "$SRV_LOCAL_HOST" "$port" "${prefix}/base.squashfs" <<'PY' 2>/dev/null
import socket, sys
s = socket.create_connection((sys.argv[1], int(sys.argv[2])), timeout=2)
s.sendall(b"GET " + sys.argv[3].encode() + b" HTTP/1.0\r\nHost: " + sys.argv[1].encode() + b"\r\n\r\n")
buf = b""
s.settimeout(5)
while b"\r\n\r\n" not in buf:
    chunk = s.recv(65536)
    if not chunk: break
    buf += chunk
status = buf.split(b"\r\n", 1)[0].decode("utf-8", "replace")
s.close()
sys.exit(0 if status.endswith(" 200 OK") else 1)
PY
        then
            SRV_URL_BASE="$bind"
            return 0
        fi
        sleep 0.5; i=$((i + 1))
    done
    echo "GATE FAIL: the payload HTTP server on ${host}:${port} never answered 200; phase 1 would only fail on the deadline. Server log: $(tail -3 "$WORK/srv.log" 2>/dev/null | tr '\n' '; ')" >&2
    exit 2
}
if [ "$NCZ_GATE_SERVER" = 1 ] && [ "$NCZ_GATE_SERVER_OFFLINE" != 1 ]; then
    # The URL the guest sees: the medium's manifest pins whatever the build
    # recorded, and the build recorded it with the gate's own base, so the
    # gate MUST serve at exactly that path. Read it from the medium's data
    # partition (the authoritative pin) rather than re-deriving it.
    ncz_gate_srv_extract_manifest() {
        # $1 = image, $2 = out file. Reads the data partition's
        # ncz-payload/ncz-fetch-payload.manifest via sgdisk + debugfs (no
        # loop mount: the gate is rootless-safe on the target side).
        local img="$1" out="$2" _dpart _dlba _dend _db
        # The data partition is the one write-usb-image.py names NCZDATA
        # (partition 2 after NCZESP); find it by name, not by position.
        rm -f "$out" || return 1
        _dpart=$("$SGDISK" -p "$img" 2>/dev/null | awk '$1 ~ /^[0-9]+$/ && $2 ~ /^[0-9]+$/ && $3 ~ /^[0-9]+$/ && $NF == "NCZDATA" && !found {print $1; found=1}') || return 1
        [ -n "$_dpart" ] && [ "$_dpart" -ge 1 ] || return 1
        _dlba=$("$SGDISK" -i "$_dpart" "$img" | sed -n 's/^First sector:[[:space:]]*\([0-9]\+\).*/\1/p') || return 1
        _dend=$("$SGDISK" -i "$_dpart" "$img" | sed -n 's/^Last sector:[[:space:]]*\([0-9]\+\).*/\1/p') || return 1
        [ -n "$_dlba" ] && [ -n "$_dend" ] || return 1
        _db=$(mktemp "$WORK/.srv-data-XXXXXX.raw") || return 1
        if ! qemu-img convert --image-opts -S 4k -O raw \
            "driver=raw,file.driver=file,file.filename=$img,offset=$((_dlba * 512)),size=$(( ($_dend - _dlba + 1) * 512 ))" "$_db" >/dev/null 2>&1; then
            rm -f "$_db"; return 1
        fi
        if ! "$DEBUGFS" -R "dump ncz-payload/ncz-fetch-payload.manifest $out" "$_db" >/dev/null 2>&1; then
            rm -f "$_db"; return 1
        fi
        rm -f "$_db"
        [ -s "$out" ]
    }
    _srv_man="$WORK/srv-manifest.tsv"
    if ncz_gate_srv_extract_manifest "$TEST_IMG" "$_srv_man"; then
        _srv_purl=$(awk -F'\t' '$1=="base.squashfs" && $4=="file" {print $2}' "$_srv_man" | tail -1)
        # two untar rows since option B: the asset bundle and the offline apt pool
        _srv_aurl=$(awk -F'\t' '$4=="untar" && $1 ~ /^ncz-assets-/ {print $2}' "$_srv_man" | tail -1)
        _srv_lurl=$(awk -F'\t' '$4=="untar" && $1 ~ /^ncz-pool-/ {print $2}' "$_srv_man" | tail -1)
        [ -n "$_srv_purl" ] && [ -n "$_srv_aurl" ] && [ -n "$_srv_lurl" ] || _srv_purl=""
    fi
    if [ -z "${_srv_purl:-}" ]; then
        # Fail closed: serving a guessed default while the guest follows a pin
        # we could not read (QEMU user-net has outbound NAT) proves nothing.
        fail "server gate: could not read the base.squashfs, asset-bundle and offline-pool pins from ncz-fetch-payload.manifest on $TEST_IMG"
    fi
    _srv_base="${_srv_purl%/base.squashfs}"
    _srv_pinhost=${_srv_purl#*://}; _srv_pinhost=${_srv_pinhost%%/*}; _srv_pinhost=${_srv_pinhost%%:*}
    # SERVES AT THE PIN IT READS OFF THE MEDIUM: the 200 checks
    # below run against the guest's exact URLs, so a wrong pin is a gate
    # error before the guest starts. NCZ_GATE_SERVER_HOST (build time,
    # see write-usb-image.py) is how a non-standard serve host gets into
    # the pins in the first place. In LOCAL mode on a REMOTE pin the gate
    # rebases the RUN COPY's manifest to the slirp gateway (steering block
    # below) so the guest resolves its pin host to this host; the shipped
    # medium is never rewritten.
    echo "  server pins point at ${_srv_pinhost} (read from the medium's ncz-fetch-payload.manifest)"
    # The served file must match the manifest's URL path (usually
    # ncz-assets-<arch>.tar.gz; the pin is authoritative).
    _srv_name=$(basename "${_srv_aurl%%\?*}")
    _srv_pool_name=$(basename "${_srv_lurl%%\?*}")
    # LOCAL vs ONLINE. A pin naming a host of this machine (10.0.2.2 for the
    # QEMU user-net gateway, or NCZ_GATE_SERVER_HOST at build time) is served
    # by the gate's own shadow server AT the pin, so the two cannot drift. A
    # pin naming a REMOTE endpoint (the published release payload on the
    # public R2 bucket) cannot be bound -- `bind pub-…r2.dev:80` is
    # [Errno 99] Cannot assign requested address (measured 2026-11-09, run
    # server-online-amd64-20261109) -- and must not be shadow-served at all:
    # the "KVM after upload" run verifies the REAL endpoint the release
    # installs from, so the gate only preflights it and the guest fetches
    # through QEMU's NAT. Decided by ncz_gate_srv_mode (tested lib).
    SRV_MODE=$(ncz_gate_srv_mode "$_srv_pinhost")
    echo "  server mode: ${SRV_MODE} (pin host ${_srv_pinhost}, NCZ_GATE_SERVER_ONLINE=${NCZ_GATE_SERVER_ONLINE:-auto})"
    if [ "$SRV_MODE" = online ]; then
        SRV_URL_BASE="$_srv_base"
        for _srv_u in "$_srv_purl" "$_srv_aurl" "$_srv_lurl"; do
            _srv_c=$(ncz_gate_srv_preflight "$_srv_u") || fail "server gate (online): the published URL is not reachable at ${_srv_u} (got: ${_srv_c}) -- the guest would fail at install time"
        done
        echo "  all three artifacts answer 200 at the pinned host (online mode: the guest installs from the published URL; no shadow server)"
    else
    # LOCAL-MODE GUEST STEERING (lane A 2026-11-13T05:3xZ): the gate binds a
    # LOCAL address only and makes the guest resolve its pin host to it by
    # rebasing the RUN COPY's manifest to the QEMU user-net gateway
    # http://10.0.2.2:<port> (names, sha256s, fetch modes and paths
    # preserved; the shipped image is never modified). The guest then
    # follows the exact paths the 200-checks below prove, at the gateway
    # address slirp maps to this host's loopback.
    case "$_srv_pinhost" in
        10.0.2.2|localhost|127.0.0.1|::1) : ;; # pin already names the gateway
        *)
            _srv_port=${_srv_purl#*://}; _srv_port=${_srv_port%%/*}
            case "$_srv_port" in *:*) _srv_port=${_srv_port##*:} ;; *) _srv_port=80 ;; esac
            case "$_srv_port" in *[!0-9]*|'') _srv_port=80 ;; esac
            ncz_gate_srv_rebase_manifest "$TEST_IMG" "http://10.0.2.2:${_srv_port}" \
                || fail "server gate (local): could not rebase the manifest pins in $TEST_IMG to the slirp gateway"
            ncz_gate_srv_extract_manifest "$TEST_IMG" "$_srv_man" \
                || fail "server gate (local): manifest unreadable after the steering rebase"
            _srv_purl=$(awk -F'\t' '$1=="base.squashfs" && $4=="file" {print $2}' "$_srv_man" | tail -1 | tr -d '\r\n\t ')
            _srv_aurl=$(awk -F'\t' '$4=="untar" && $1 ~ /^ncz-assets-/ {print $2}' "$_srv_man" | tail -1 | tr -d '\r\n\t ')
            _srv_lurl=$(awk -F'\t' '$4=="untar" && $1 ~ /^ncz-pool-/ {print $2}' "$_srv_man" | tail -1 | tr -d '\r\n\t ')
            case "$_srv_purl" in
                */base.squashfs) ;;
                *) fail "server gate (local): steering rebase produced no clean base.squashfs pin ('$_srv_purl')" ;;
            esac
            _srv_base="${_srv_purl%/base.squashfs}"
            _srv_pinhost=${_srv_purl#*://}; _srv_pinhost=${_srv_pinhost%%/*}; _srv_pinhost=${_srv_pinhost%%:*}
            _srv_name=$(basename "${_srv_aurl%%\?*}")
            _srv_pool_name=$(basename "${_srv_lurl%%\?*}")
            echo "  guest steering: run-copy pins rebased to http://10.0.2.2:${_srv_port} (guest resolves its pin host to the slirp gateway; shipped image unmodified)"
            ;;
    esac
    # Armed before the start, which can exit while its server is still alive;
    # INT/TERM too, until the QEMU-phase traps replace these.
    trap 'ncz_srv_cleanup' EXIT
    trap 'ncz_srv_cleanup; exit 130' INT TERM
    ncz_gate_srv_start "$_srv_base"
    # Manifest-derived names are validated before any copy (review
    # 882: a URL-shaped name must never reach cp as a path component).
    case "$_srv_name$_srv_pool_name" in
        ""|*[!A-Za-z0-9._+-]*)
            fail "server gate: unsafe artifact name in the manifest pins ('$_srv_name' '$_srv_pool_name')" ;;
    esac
    if [ "$(basename "$NCZ_GATE_SERVER_ASSETS")" != "$_srv_name" ]; then
        cp "$NCZ_GATE_SERVER_ASSETS" "$SRV_DIR${SRV_PREFIX:-}/$_srv_name"
    fi
    if [ "$(basename "$NCZ_GATE_SERVER_POOL")" != "$_srv_pool_name" ]; then
        cp "$NCZ_GATE_SERVER_POOL" "$SRV_DIR${SRV_PREFIX:-}/$_srv_pool_name"
    fi
    echo "  server payload at $_srv_purl"
    echo "  server bundle  at ${_srv_base%/}/$_srv_name (served from $SRV_DIR)"
    echo "  server pool    at ${_srv_base%/}/$_srv_pool_name"
    # The guest's fetcher will follow the EXACT URLs the medium pins; if a
    # pinned path does not exist on THIS server, the guest fails at install
    # time. Prove both artifacts answer 200 NOW (a full HTTP GET read to the
    # end of the headers, which handles fragmented replies) so a wrong pin is
    # a gate error instead of a 90-minute install.
    _srv_check_url() {
        # $1 = pinned URL; requests its exact path from the gate's own server
        # (on SRV_LOCAL_HOST, which is where the guest's gateway lands) and
        # prints the HTTP status line or "NO-RESPONSE".
        python3 - "$1" "$SRV_LOCAL_HOST" <<'PY' 2>/dev/null || echo NO-RESPONSE
import socket, sys
from urllib.parse import urlsplit
u = urlsplit(sys.argv[1])
host, port = sys.argv[2], u.port or 80
rest = u.path or "/"
if u.query:
    rest += "?" + u.query
s = socket.create_connection((host, port), timeout=5)
s.sendall(b"GET " + rest.encode() + b" HTTP/1.0\r\nHost: " + (u.hostname or host).encode() + b"\r\n\r\n")
buf = b""
s.settimeout(10)
while b"\r\n\r\n" not in buf:
    chunk = s.recv(65536)
    if not chunk: break
    buf += chunk
status = buf.split(b"\r\n", 1)[0].decode("utf-8", "replace") if buf else "NO-RESPONSE"
s.close()
print(status)
PY
    }
    _srv_code_p=$(_srv_check_url "$_srv_purl")
    _srv_code_a=$(_srv_check_url "$_srv_aurl")
    _srv_code_l=$(_srv_check_url "$_srv_lurl")
    case "$_srv_code_p" in "HTTP/"*" 200 "*) : ;; *) fail "server gate: the payload is not being served at ${_srv_purl} (got: ${_srv_code_p}) -- the guest's fetcher would refuse it at install time" ;; esac
    case "$_srv_code_a" in "HTTP/"*" 200 "*) : ;; *) fail "server gate: the asset bundle is not being served at ${_srv_aurl} (got: ${_srv_code_a}) -- the guest's fetcher would refuse it at install time" ;; esac
    case "$_srv_code_l" in "HTTP/"*" 200 "*) : ;; *) fail "server gate: the offline apt pool is not being served at ${_srv_lurl} (got: ${_srv_code_l}) -- the guest's fetcher would refuse it at install time" ;; esac
    echo "  all three artifacts answer 200 on the gate's server"
    fi
elif [ "$NCZ_GATE_SERVER" = 1 ]; then
    # Negative run: the server is deliberately absent. The guest's fetcher
    # must fail loud and bounded; phase 2 and the finish checks below are
    # replaced by the no-rootfs assertions at the end of this gate.
    # The pinned source must be DEAD for that to be provable: an online-mode
    # medium pins a LIVE published URL, so dead-end the manifest on this run's
    # copy before boot (2026-11-09: without this the "offline" negative run
    # fetched every artifact from the live bucket and proved nothing).
    ncz_gate_srv_dead_manifest "$TEST_IMG" \
        || fail "negative server run: could not dead-end the manifest pins in $TEST_IMG"
    echo "  NEGATIVE run: the payload HTTP server is OFF and the manifest pins are dead-ended; the install must fail within the deadline and leave no rootfs"
fi


# Loopback ports for the guest forwards: free ones, so two gates on one build
# host (another session's build, or the option sets) never collide on a fixed
# port. Falls back to the historical numbers when python3 cannot pick one.
ncz_free_port() {
    python3 -c 'import socket; s = socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1])' 2>/dev/null || echo "$1"
}
FWD_SSH_INSTALL=$(ncz_free_port 2225)
FWD_HTTP_INSTALL=$(ncz_free_port 18080)
FWD_SSH_BOOT=$(ncz_free_port 2224)

if [ -n "${NCZ_GATE_PROFILE_PAYLOAD:-}" ]; then
    [ -n "$GATE_PROFILE" ] && [ "$NCZ_GATE_SERVER" = 0 ] || fail "profile payload requires a converged profile gate"
    # Keep both NCZDATA pin sets intact. Only the unattended EFI options
    # on the disposable test copy differ from the release image.
    ncz_gate_srv_rebase_manifest "$IMG" "" published || fail "cannot read release pins"
    # The guest downloads from the release URLs. Bind those pins to the
    # candidate supplied by the caller, including an optional desktop hotfix.
    profile_files=()
    while IFS=$'\t' read -r name hash size url; do
        case "$name" in ''|*/*|.|..) fail "invalid profile filename" ;; esac
        file="$NCZ_GATE_PROFILE_PAYLOAD/$name"
        digest=$(sha256sum "$file") || fail "cannot read profile file $name"
        [ "${digest%% *}" = "$hash" ] && [ "$(stat -c %s "$file")" = "$size" ] ||
            fail "profile file $name differs from release pin"
        profile_files+=("$name")
    done < "$WORK/profile-$GATE_PROFILE.tsv"
    [ "${profile_files[*]}" = "$PROFILE_LAYERS" ] || fail "profile files differ from release pins"
fi

# The installed root is the LAST partition: p3 after ESP + NCZRESCUE, p2 when
# the rescue partition was not selected (disk-fs-chooser.sh 2- or 3-stanza).
ncz_last_partnum() {
    local table
    table=$("$SGDISK" -p "$1") || return 2
    printf '%s\n' "$table" | awk '$1 ~ /^[0-9]+$/ && $2 ~ /^[0-9]+$/ && $3 ~ /^[0-9]+$/ {n=$1} END {if (!n) exit 2; print n}'
}

# A completely zero image needs no filesystem probe. cmp also returns 1
# for early EOF, so check the size on both sides of the read.
ncz_zero_image() {
    local rc=0
    [ "$(stat -c %s "$1")" = "$2" ] || return 2
    cmp -s -n "$2" "$1" /dev/zero || rc=$?
    [ "$(stat -c %s "$1")" = "$2" ] || return 2
    return "$rc"
}

# Fetch can fail after partman. Accept an unpopulated root, return 1 for
# installed content and 2 when we cannot establish what is on the disk.
ncz_blank_target() (
    local disk=$1 table sectors start end scratch root fs path result layout
    local -a markers=(/etc/os-release /usr/lib/os-release /.installed /target/.installed /var/lib/dpkg)
    ncz_zero_image "$disk" "$2" && exit 0
    [ "$?" = 1 ] || exit 2

    # The guided recipe puts the root last. Read its bounds from one
    # successful listing, never from partial output of a failed probe.
    table=$(LC_ALL=C "$SGDISK" -p "$disk") || exit 2
    # Account for all usable sectors. A truncated listing can otherwise
    # make the ESP look like the root, or make a populated GPT look empty.
    sectors=$(awk '
        /^First usable sector is [0-9]+, last usable sector is [0-9]+$/ {
            first=$5+0; final=$10+0
        }
        /^Total free space is [0-9]+ sectors? / {free=$5; summary=1}
        /^Number +Start/ {header=1; next}
        header && $1 ~ /^[0-9]+$/ {
            if ($2 !~ /^[0-9]+$/ || $3 !~ /^[0-9]+$/ ||
                $2 < first || $3 > final || $3 < $2) exit 2
            used += $3 - $2 + 1
            last="root " $2 " " $3
        }
        END {
            if (!header || !summary || !first || final < first ||
                used + free != final - first + 1) exit 2
            if (last) print last
            else print "empty", first, final
        }
    ' <<< "$table") || exit 2
    read -r layout start end <<< "$sectors"
    (( start > 0 && start <= end && end < $2 / 512 )) || exit 2
    local blkid
    blkid=$(command -v blkid || echo /sbin/blkid)
    if [ "$layout" = empty ]; then
        # sgdisk also prints an empty, synthetic table for unknown data.
        fs=$("$blkid" -p -s PTTYPE -o value "$disk") || exit 2
        [ "$fs" = gpt ] || exit 2
        # Clearing GPT entries leaves filesystem data intact. Without a
        # root to inspect, require the entire usable range to be blank.
        cmp -s -i "$((start * 512)):0" -n "$(((end - start + 1) * 512))" "$disk" /dev/zero || exit 2
        exit 0
    fi
    scratch=$(mktemp -d "$(dirname "$disk")/.negative.XXXXXXXX") || exit 2
    trap 'rm -rf "$scratch"' EXIT
    root=$scratch/root
    ncz_extract_part "$disk" "$start" "$end" "$root" || exit 2
    ncz_zero_image "$root" "$(((end - start + 1) * 512))" && exit 0
    [ "$?" = 1 ] || exit 2

    fs=$("$blkid" -p -s TYPE -o value "$root") || exit 2
    case "$fs" in
        ext[234])
            for path in "${markers[@]}"; do
                # debugfs can exit zero on errors. Require an explicit
                # negative lookup for every marker, including empty files.
                result=$(LC_ALL=C "$DEBUGFS" -R "stat $path" "$root" 2>&1) || exit 2
                case "$result" in
                    *Inode:*) exit 1 ;;
                    *"$path: File not found by ext2_lookup"*) ;;
                    *) exit 2 ;;
                esac
            done ;;
        btrfs)
            mkdir "$scratch/tree" || exit 2
            btrfs restore -S "$root" "$scratch/tree" || exit 2
            # Do not follow restored links into the host filesystem.
            for path in "${markers[@]}"; do
                result=$(cd "$scratch/tree" && find . \( -path ".$path" -o -path "./@rootfs$path" \) -print -quit) || exit 2
                [ -z "$result" ] || exit 1
            done ;;
        *) exit 2 ;;
    esac
)

# Read the actual Btrfs tree without mounting it. Serialize its files,
# directories and symlinks for debugfs. The reader checks contents and file
# types only. Restoring ownership and privileged xattrs requires root.
ncz_root_evidence() (
    if [ "$GATE_FS" != btrfs ]; then
        ncz_extract_part "$@" || exit 1
        exit 0
    fi
    # Keep both images outside the tree that mke2fs copies.
    local scratch root
    scratch=$(mktemp -d "$(dirname "$4")/.restore.XXXXXXXX") || exit 1
    trap 'rm -rf "$scratch"' EXIT
    ncz_extract_part "$1" "$2" "$3" "$scratch/root.btrfs" || exit 1
    root="$scratch/tree"
    mkdir "$root" || exit 1
    btrfs restore -S "$scratch/root.btrfs" "$root" || exit 1
    if [ -d "$root/@rootfs" ]; then root="$root/@rootfs"; fi
    [ -s "$root/var/lib/dpkg/status" ] && grep -Eq '[[:space:]]/[[:space:]]+btrfs' "$root/etc/fstab" || exit 1
    mke2fs -q -F -t ext4 -d "$root" "$scratch/root.ext4" "${DISK_GB}G" || exit 1
    mv "$scratch/root.ext4" "$4"
)

# ncz_carve_root DISK OUT -- carve the installed root partition of a target
# qcow2 out to OUT (rootless): convert to raw, take the LAST GPT partition
# (the installed root: p3 after ESP + NCZRESCUE, p2 without the rescue
# partition), dd its sector range. The shared evidence path deletes its big
# raw root after the installed-target verifier runs, so every later server
# assertion re-carves with this. Always re-extract: a failed earlier run in
# the same work dir leaves its root behind, and reading that would judge the
# wrong install.
ncz_carve_root() {
    local disk="$1" out="$2" evd part lba end
    [ -s "$disk" ] || return 1
    rm -f "$out" || return 1
    evd="$WORK/.carve-evidence.raw"
    rm -f "$evd"
    qemu-img convert -S 4k -O raw "$disk" "$evd" >/dev/null 2>&1 || { rm -f "$evd"; return 1; }
    part=$(ncz_last_partnum "$evd" || true)
    if [ -n "$part" ] && [ "$part" -ge 1 ] 2>/dev/null; then
        lba=$("$SGDISK" -i "$part" "$evd" | sed -n 's/^First sector:[[:space:]]*\([0-9]\+\).*/\1/p') || { rm -f "$evd"; return 1; }
        end=$("$SGDISK" -i "$part" "$evd" | sed -n 's/^Last sector:[[:space:]]*\([0-9]\+\).*/\1/p') || { rm -f "$evd"; return 1; }
        if [ -n "$lba" ] && [ -n "$end" ]; then
            ncz_root_evidence "$evd" "$lba" "$end" "$out" || { rm -f "$evd"; return 1; }
        fi
    fi
    rm -f "$evd"
    [ -s "$out" ]
}


echo
echo "[4/6] phase 1: install (timeout ${INSTALL_TIMEOUT}s)"
date -u +"  started %H:%M:%SZ"
_NEG_T0=$(date +%s)
# Sample the running installer over its diagnostics SSH (2225 -> guest 22) for
# the whole of phase 1: brltty must never run and tty1 must never be clamped
# (build/kvm-installer-probe.sh; judged in step 5).
install_serial=(-serial "file:$S0")
install_input=0
confirmed=0
if [ -n "${NCZ_GATE_PROFILE_PAYLOAD:-}" ]; then
    # The converged installer requires the erase review even with disk and
    # filesystem presets. Answer it on the serial port of this disposable VM.
    # Keep the serial log used by all the usual post-install checks.
    python="${NCZ_PYTE_PYTHON:-python3}"
    "$python" -c 'import pyte' || fail "pyte is required for the converged erase review"
    mkfifo "$WORK/.profile-keys.$$"
    exec {install_input}<>"$WORK/.profile-keys.$$"
    rm "$WORK/.profile-keys.$$"
    install_serial=(-monitor none -chardev "stdio,id=installuart,signal=off,logfile=$S0" -serial chardev:installuart)
fi
PROBE_LOG="$WORK/installer-probe.log"
rm -f "$PROBE_LOG"
"$SCRIPT_DIR/kvm-installer-probe.sh" sample "$FWD_SSH_INSTALL" "$PROBE_LOG" 15 &
PROBE_PID=$!
trap 'kill "$PROBE_PID" 2>/dev/null; wait "$PROBE_PID" 2>/dev/null; ncz_srv_cleanup' EXIT
set +e
timeout "$INSTALL_TIMEOUT" "$QEMU" \
  -M "$MACHINE" -accel "$ACCEL" -cpu "$CPU" -smp "$SMP" -m "$MEM" \
  -drive if=pflash,format=raw,unit=0,file="$CODE",readonly=on \
  -drive if=pflash,format=raw,unit=1,file="$VARS" \
  -drive file="$DISK",if=none,id=targetdisk,format=qcow2 \
  -device "$TARGET_MODEL,drive=targetdisk" \
  -device qemu-xhci,id=xhci \
  "${install_media[@]}" \
  -device usb-storage,bus=xhci.0,drive=usbstick,bootindex=1 \
  -usb -chardev null,id=usbser -chardev file,id=usbbrl,path=/dev/null \
  -device usb-serial,chardev=usbser,always-plugged=on \
  -device usb-braille,chardev=usbbrl -device usb-kbd -device usb-mouse \
  -netdev user,id=n0,hostfwd=tcp:127.0.0.1:$FWD_SSH_INSTALL-:22,hostfwd=tcp:127.0.0.1:$FWD_HTTP_INSTALL-:8080 -device virtio-net-pci,netdev=n0,romfile= \
  -object rng-random,filename=/dev/urandom,id=rng0 -device virtio-rng-pci,rng=rng0 \
  "${install_serial[@]}" \
  -display none -no-reboot \
  <&"$install_input" > "$ILOG" 2>&1 &
QEMU_PID=$!
# An interrupted gate must not leave the guest running.
trap 'kill "$QEMU_PID" "$PROBE_PID" 2>/dev/null; wait "$QEMU_PID" "$PROBE_PID" 2>/dev/null; ncz_srv_cleanup; exit 130' INT TERM
# A failed finish leaves d-i on its error dialog until the timeout (90 min).
# Stop the guest as soon as the serial console shows a terminal failure; the
# checks below then report it from the logs as usual.
while kill -0 "$QEMU_PID" 2>/dev/null; do
    if [ -n "${NCZ_GATE_PROFILE_PAYLOAD:-}" ] && [ "$confirmed" = 0 ] && [ -s "$S0" ]; then
        if "$python" - "$S0" "$TARGET_DEV" <<'PY'
import re
import sys
import pyte

screen = pyte.Screen(80, 25)
stream = pyte.ByteStream(screen)
with open(sys.argv[1], "rb") as serial:
    for chunk in iter(lambda: serial.read(65536), b""):
        stream.feed(chunk)
dialog = "\n".join(screen.display)
sys.exit(0 if "ERASE and install?" in dialog and "CONTINUING ERASES EVERYTHING ON" in dialog
         and set(re.findall(r"/dev/[a-z0-9]+", dialog)) == {sys.argv[2]}
         and "Yes" in dialog and "No" in dialog else 1)
PY
        then
            if [ -n "$REINSTALL_FROM" ] && ! "$SCRIPT_DIR/kvm-installer-probe.sh" slow-udev "$FWD_SSH_INSTALL" "$WORK/slow-udev.log" "$TARGET_DEV"; then
                echo "  could not slow the udev probe in the installer; stopping the guest"
                kill "$QEMU_PID" 2>/dev/null || true
                break
            fi
            printf '\033[D\r' >&"$install_input"
            confirmed=1
        fi
    fi
    if [ -s "$S0" ] && sed 's/\x1b\[[0-9;?]*[A-Za-z]//g' "$S0" 2>/dev/null | tr -s ' ' \
         | grep -aE 'Failed to run preseeded command|install is NOT bootable' >/dev/null; then
        echo "  terminal install failure on the serial console; stopping the guest"
        sleep 20
        kill "$QEMU_PID" 2>/dev/null || true
        break
    fi
    # NEGATIVE server run: the fetcher gives up on its own bounded deadline
    # (10 retries + backoff, overall 1800s), the r159 stub exits and d-i
    # aborts -- none of the desktop terminal markers above appear. The moment
    # the loud [FETCH] failure is on the serial console the guest is stopped:
    # the no-rootfs assertions below need no live guest.
    if [ "$NCZ_GATE_SERVER" = 1 ] && [ "$NCZ_GATE_SERVER_OFFLINE" = 1 ] \
        && [ -s "$S0" ] && sed 's/\x1b\[[0-9;?]*[A-Za-z]//g' "$S0" 2>/dev/null | tr -s ' ' \
        | grep -aE '\[FETCH\] (HARD FAIL|FATAL)' >/dev/null; then
        echo "  fetcher gave up (loud, bounded); stopping the guest"
        sleep 20
        kill "$QEMU_PID" 2>/dev/null || true
        break
    fi
    sleep 10
done
wait "$QEMU_PID"
irc=$?
trap - INT TERM
kill "$PROBE_PID" 2>/dev/null; wait "$PROBE_PID" 2>/dev/null
# Phase 1 is over: the guest fetched (or failed to fetch) its payload, and
# the installed system boots offline, so the payload server stops here.
ncz_srv_cleanup
trap - EXIT
set -e
if [ -n "${NCZ_GATE_PROFILE_PAYLOAD:-}" ]; then
    exec {install_input}>&-
    [ "$confirmed" = 1 ] || fail "never saw the converged erase review for the disposable $TARGET_DEV (or could not prepare the reinstall)"
    if [ -n "$REINSTALL_FROM" ]; then
        # Without these lines the run was not a reinstall over a used disk.
        for _want in "cleared signatures of ${TARGET_DEV#/dev/}p1 " "cleared signatures of ${TARGET_DEV#/dev/}p3 " "cleared stale GPT on $TARGET_DEV "; do
            grep -aF "$_want" "$PROBE_LOG" >/dev/null || fail "reinstall: the installer log never said '$_want'"
        done
        grep -a '^slow_probe ' "$PROBE_LOG" >/dev/null || fail "reinstall: the slow udev probe never ran"
        echo "  reinstall: old ESP, rescue and root cleared while udev was probing them"
    fi
else
    cat "$S0" >> "$ILOG" 2>/dev/null
fi
date -u +"  ended   %H:%M:%SZ  (qemu rc=$irc)"

# --- NEGATIVE server run (NCZ_GATE_SERVER_OFFLINE=1): assert loud, bounded,
# and nothing installed. The guest is off; everything below is read from the
# serial log and the target disk without re-powering it.
if [ "$NCZ_GATE_SERVER" = 1 ] && [ "$NCZ_GATE_SERVER_OFFLINE" = 1 ]; then
    _neg_dt=$(( $(date +%s) - _NEG_T0 ))
    [ "$_neg_dt" -le "$INSTALL_TIMEOUT" ] \
        || fail "negative server run: the install ran ${_neg_dt}s, past the ${INSTALL_TIMEOUT}s deadline -- the fetch failure was not bounded"
    echo "  negative run: phase 1 finished after ${_neg_dt}s (deadline ${INSTALL_TIMEOUT}s)"
    ncz_norm_log() {
        sed 's/\x1b\[[0-9;?]*[A-Za-z]//g; s/\x1b[()][A-Z0-9]//g' "$1" | tr '\r' '\n' | tr -s ' '
    }
    # No -q: an early grep exit would SIGPIPE the producer, and pipefail
    # would turn a found line into a failure (same for the server greps).
    ncz_norm_log "$ILOG" | grep -aE '\[FETCH\] (HARD FAIL|FATAL)' >/dev/null \
        || fail "negative server run: the guest failed WITHOUT a loud [FETCH] failure on the serial console -- a silent fetch failure would leave a headless box with no rootfs and no message"
    echo "  negative run: the fetch failure was loud on the serial console"
    EVIDENCE_DISK="$WORK/.target-evidence.raw"
    qemu-img convert -S 4k -O raw "$DISK" "$EVIDENCE_DISK" || {
        echo "GATE FAIL: cannot convert negative server target for verification" >&2
        exit 2
    }
    blank_rc=0
    ncz_blank_target "$EVIDENCE_DISK" "$((DISK_GB * 1024**3))" || blank_rc=$?
    case $blank_rc in
        0) rm -f "$EVIDENCE_DISK" ;;
        1) fail "negative server run left installed content on the target" ;;
        *) echo "GATE FAIL: unreadable target evidence" >&2; exit 2 ;;
    esac
    ncz_srv_cleanup
    trap - EXIT
    echo
    echo "GATE PASS (server-offline-negative): the fetch failure was loud and bounded and left no half-written rootfs"
    echo "WORK=$WORK DISK=$DISK VARS=$VARS CODE=$CODE"
    exit 0
fi

# The serial console is only progress/UI output.  The actionable failure record
# lives on the installed filesystem, and phase 1 has powered the guest off by
# this point.  Extract it before making any gate decision so a failing gate is
# self-diagnosing.  This is deliberately rootless: convert the qcow2 to sparse
# raw images and let debugfs read the ext4 root partition directly.
echo "  preserving target-side installer logs in $EVIDENCE"
mkdir -p "$EVIDENCE"
EVIDENCE_DISK="$WORK/.target-evidence.raw"
EVIDENCE_ROOT="$WORK/.target-root-evidence.raw"
# The entry rEFInd boots by default: the first menuentry whose title contains
# default_selection (rEFInd matches it as a substring). Its root= must be
# this install's root partition. A Magnetar server menu has no "(Default)"
# entry -- its default is the Console entry -- so the default is read from
# default_selection, not from the "(Default)" title.
ncz_default_entry_root() {
    local tok
    tok=$(sed -n 's/^default_selection "\(.*\)"[[:space:]]*$/\1/p' "$1" | head -1)
    [ -n "$tok" ] || tok="(Default)"
    awk -v t="$tok" 'index($0, "menuentry ") == 1 && index($0, t) {f=1} f && /options/ {print; exit}' "$1" \
        | sed -n 's/.*root=PARTUUID=\([^ "]*\).*/\1/p' | tr 'A-F' 'a-f'
}
rm -f "$EVIDENCE_DISK" "$EVIDENCE_ROOT"
target_verified=0
OPTION_FAIL=""
if qemu-img convert -S 4k -O raw "$DISK" "$EVIDENCE_DISK"; then
    ROOT_PART=$(ncz_last_partnum "$EVIDENCE_DISK")
    [ -n "$ROOT_PART" ] || { rm -f "$EVIDENCE_DISK"; fail "no partition table on the installed disk (sgdisk -p found no partitions)"; }
    ROOT_LBA=$("$SGDISK" -i "$ROOT_PART" "$EVIDENCE_DISK" | sed -n 's/^First sector:[[:space:]]*\([0-9]\+\).*/\1/p')
    ROOT_END_LBA=$("$SGDISK" -i "$ROOT_PART" "$EVIDENCE_DISK" | sed -n 's/^Last sector:[[:space:]]*\([0-9]\+\).*/\1/p')
    # Install options, part 1: the partition layout and the installed ESP.
    _want_parts=2; [ "$WANT_RESCUE" = 1 ] && _want_parts=3
    [ "$ROOT_PART" = "$_want_parts" ] || OPTION_FAIL="$OPTION_FAIL; the installed disk has $ROOT_PART partitions, expected $_want_parts for options '$GATE_COMPONENTS'"
    ESP1_LBA=$("$SGDISK" -i 1 "$EVIDENCE_DISK" | sed -n 's/^First sector:[[:space:]]*\([0-9]\+\).*/\1/p')
    if [ -n "$ESP1_LBA" ]; then
        _bootbin=BOOTX64.EFI; [ "$ARCH" = arm64 ] && _bootbin=BOOTAA64.EFI
        _esp_image="$EVIDENCE_DISK@@$((ESP1_LBA * 512))"
        _menu="$EVIDENCE/installed-refind.conf"
        _pointer="$EVIDENCE/installed-refind-pointer.conf"
        rm -f "$_menu" "$_pointer"
        mcopy -i "$_esp_image" ::/EFI/BOOT/refind.conf "$_menu" 2>/dev/null || true
        if grep -Fxq 'include ncz/a/menu.conf' "$_menu" 2>/dev/null &&
           grep -Fxq 'include ncz/b/menu.conf' "$_menu"; then
            mv "$_menu" "$_pointer"
            for _slot in b a; do
                if mcopy -i "$_esp_image" "::/EFI/BOOT/ncz/$_slot/menu.conf" "$_menu" 2>/dev/null &&
                   grep -qE '^[[:space:]]*menuentry[[:space:]]' "$_menu"; then
                    break
                fi
                rm -f "$_menu"
            done
        fi
        # File listing of the kernel payload dirs, so the verifier can prove a
        # menu entry's loader/initrd exist on the ESP (ncz-boot-refresh layout).
        # Also the graphics assets next to refind.conf (icons/, themes/): the verifier asserts them.
        mdir -/ -b -i "$_esp_image" :: 2>/dev/null | grep -iE '^::/(ncz|EFI/BOOT/(icons|themes))/' > "$EVIDENCE/installed-esp-ncz.list" || : > "$EVIDENCE/installed-esp-ncz.list"
        if mdir -i "$EVIDENCE_DISK@@$((ESP1_LBA * 512))" ::/EFI/BOOT/$_bootbin >/dev/null 2>&1; then
            echo "  installed ESP carries EFI/BOOT/$_bootbin"
        else
            OPTION_FAIL="$OPTION_FAIL; the installed ESP has no EFI/BOOT/$_bootbin"
        fi
        if [ -s "$EVIDENCE/installed-refind.conf" ]; then
            if grep  '^menuentry .*Rescue Partition' "$EVIDENCE/installed-refind.conf" >/dev/null; then _has_rp=1; else _has_rp=0; fi
            [ "$_has_rp" = "$WANT_RESCUE" ] || OPTION_FAIL="$OPTION_FAIL; installed rEFInd Rescue Partition entry present=$_has_rp, rescue-partition selected=$WANT_RESCUE"
            if [ "$WANT_DESKTOP" = 0 ]; then
                grep -qE '^default_selection ".*Console[^"]*"$' "$EVIDENCE/installed-refind.conf" \
                    || OPTION_FAIL="$OPTION_FAIL; desktop not selected but the installed rEFInd default is not the Console entry"
            fi
            echo "  installed rEFInd menu: $(grep -c '^menuentry ' "$EVIDENCE/installed-refind.conf") entries, Rescue Partition entry=$_has_rp, $(grep -m1 '^default_selection' "$EVIDENCE/installed-refind.conf")"
            # Every entry names its root, and the normal entries name THIS root partition.
            if grep -nE 'root=(PARTUUID=|UUID=)?([" ]|$)' "$EVIDENCE/installed-refind.conf" >/dev/null; then
                OPTION_FAIL="$OPTION_FAIL; an installed rEFInd entry has an empty root= ($(grep -cE 'root=(PARTUUID=|UUID=)?([" ]|$)' "$EVIDENCE/installed-refind.conf") lines)"
            fi
            _gpt_root=$("$SGDISK" -i "$ROOT_PART" "$EVIDENCE_DISK" | sed -n 's/^Partition unique GUID: //p' | tr 'A-F' 'a-f')
            _cfg_root=$(ncz_default_entry_root "$EVIDENCE/installed-refind.conf")
            if [ -n "$_gpt_root" ] && [ "$_cfg_root" = "$_gpt_root" ]; then
                echo "  default entry root=PARTUUID=$_cfg_root is the GPT GUID of partition $ROOT_PART"
            else
                OPTION_FAIL="$OPTION_FAIL; default entry root=PARTUUID='${_cfg_root}' is not the root partition's GPT GUID '${_gpt_root}'"
            fi
        else
            OPTION_FAIL="$OPTION_FAIL; the installed ESP has no readable rEFInd menu"
        fi
    fi
    if [ -n "$ROOT_LBA" ] && [ -n "$ROOT_END_LBA" ]; then
        if ncz_root_evidence "$EVIDENCE_DISK" "$ROOT_LBA" "$ROOT_END_LBA" "$EVIDENCE_ROOT"; then
            "$DEBUGFS" -R "dump /var/log/cix-installer-late.log $EVIDENCE/cix-installer-late.log" \
                "$EVIDENCE_ROOT" >/dev/null 2>&1 || true
            "$DEBUGFS" -R "rdump /var/log/cix-install $EVIDENCE" \
                "$EVIDENCE_ROOT" >/dev/null 2>&1 || true
            # The guest's [FETCH] transcript (ncz-fetch-payload.sh writes it
            # beside the fetched payload; late.sh preserves it into
            # /var/log/cix-install before the staging root is removed).
            # 2026-11-09: progress [FETCH] lines no longer reach the serial
            # console (they overprint the installer dialog), so this transcript
            # is the gate's fetch evidence. The rdump above already carries the
            # preserved copy; these dumps cover both locations explicitly.
            "$DEBUGFS" -R "dump /var/log/cix-install/ncz-fetch-transcript.log $EVIDENCE/ncz-fetch-transcript.log" \
                "$EVIDENCE_ROOT" >/dev/null 2>&1 || true
            "$DEBUGFS" -R "dump /ncz-online/ncz-payload/.ncz-fetch-transcript.log $EVIDENCE/ncz-fetch-transcript.log" \
                "$EVIDENCE_ROOT" >/dev/null 2>&1 || true
            # arm64 ONLY: before we throw away the raw root image, assert that
            # the installed target actually carries the Sky1/Cix/NPU userspace
            # the rest of the install chain claims it does. The companion
            # script (build/verify-installed-target-arm64.sh) is also arm64-
            # only by intent; the gate is the layer that gates it out on
            # amd64 (this `if` block). Failing here means the shipped image is
            # silently missing accelerator artifacts even though every other
            # gate passed -- which is exactly the regression mode the script
            # exists to catch.
            #
            # The verify script can be missing locally (developer workstation
            # that never wired it up); treat that as a fatal gate defect, not
            # a soft skip, because the gate would then be lying to CI about
            # accelerator coverage.
            if true; then   # both architectures: COMMON sections for all, Sky1 sections for arm64, leak checks for amd64
                VERIFIER="$SCRIPT_DIR/verify-installed-target.sh"
                if [ ! -x "$VERIFIER" ]; then
                    rm -f "$EVIDENCE_DISK" "$EVIDENCE_ROOT"
                    fail "$ARCH installed-target verifier not found/executable at $VERIFIER (refusing to ship an image with no accelerator coverage check)"
                fi
                echo "  arm64: verifying installed target accelerator artifacts"
                # The verifier cannot tell from the target alone whether this image was meant to ship
                # ncz-screensavers (the payload does not carry the seed manifest); ask the checkout.
                if [ -z "${VERIFY_EXPECT_SCREENSAVERS:-}" ]; then
                    if [ -s "$SCRIPT_DIR/../manifests/install-extra.pkgs" ] && sed 's/#.*//' "$SCRIPT_DIR/../manifests/install-extra.pkgs" | awk 'NF {print $1}' | grep >/dev/null -x ncz-screensavers; then
                        export VERIFY_EXPECT_SCREENSAVERS=1
                    else
                        export VERIFY_EXPECT_SCREENSAVERS=0
                    fi
                fi
                # Same for the Singularity screensaver settings plugin: the checkout's pin
                # (post-install/lib/ncz-screensavers-plugin.lock) means this image ships it.
                if [ -z "${VERIFY_EXPECT_SS_PLUGIN:-}" ]; then
                    if [ -s "$SCRIPT_DIR/../post-install/lib/ncz-screensavers-plugin.lock" ] && [ "${VERIFY_EXPECT_SCREENSAVERS:-0}" = 1 ]; then
                        export VERIFY_EXPECT_SS_PLUGIN=1
                    else
                        export VERIFY_EXPECT_SS_PLUGIN=0
                    fi
                fi
                rc_v=0
                VERIFY_EXPECT_USER="$NCZ_GATE_EXPECT_USER" VERIFY_EXPECT_PASSWORD="$NCZ_GATE_EXPECT_PASS" VERIFY_EXPECT_LOCKED="$([ -z "$NCZ_GATE_EXPECT_PASS" ] && echo 1 || echo 0)" VERIFY_REFIND_MENU="$EVIDENCE/installed-refind.conf" VERIFY_REFIND_POINTER="$EVIDENCE/installed-refind-pointer.conf" VERIFY_ESP_LISTING="$EVIDENCE/installed-esp-ncz.list" VERIFY_EXPECT_COMPONENTS="$EXPECT_RECORD" "$VERIFIER" "$EVIDENCE_ROOT" "$DEBUGFS" "$ARCH" || rc_v=$?
                if [ "$rc_v" -ne 0 ]; then
                    # The verifier prints its own GATE: lines on miss; preserve
                    # the raw image so the operator can re-run the verifier
                    # against it by hand after fixing the build.
                    mv "$EVIDENCE_ROOT" "$WORK/target-root-evidence.kept.raw" \
                        || cp "$EVIDENCE_ROOT" "$WORK/target-root-evidence.kept.raw" \
                        || true
                    rm -f "$EVIDENCE_DISK"
                    fail "$ARCH installed-target check failed (rc=$rc_v) -- raw image preserved at $WORK/target-root-evidence.kept.raw; see $EVIDENCE/cix-install/ for per-hook logs"
                fi
                echo "  $ARCH: installed-target artifacts verified"
                if [ "$WANT_RESCUE" = 1 ]; then
                    rescue_guid=$("$SGDISK" -i 2 "$EVIDENCE_DISK" | sed -n 's/^Partition unique GUID: //p' | tr A-F a-f)
                    [ -n "$rescue_guid" ] || fail "missing rescue GUID"
                    rm -f "$WORK/rescue.ready"
                    "$DEBUGFS" -R "dump /usr/local/lib/cix-installer/RESCUE_READY $WORK/rescue.ready" "$EVIDENCE_ROOT" || fail "rescue marker unreadable"
                    grep -Fxiq "PARTUUID=$rescue_guid" "$WORK/rescue.ready" || fail "rescue marker GUID mismatch"
                fi
                if [ "$GATE_PROFILE:$GATE_FS" = server:btrfs ]; then
                    access=$("$DEBUGFS" -R "cat /etc/ncz/remote-access.verified" "$EVIDENCE_ROOT" 2>/dev/null) || fail "missing access policy"
                    [ "$access" = "$(printf 'ssh=off\ntelnet=off\nfailsafe=off')" ] || fail "all-off server policy was not verified"
                fi
                target_verified=1
            fi
        fi
    fi
fi

[ "${target_verified:-0}" = 1 ] || fail "missing installed target evidence"
# NCZ-GATE-PROFILE-CHECK-BEGIN
# The install PROFILE, proven on the installed target.
#
# A converged medium answers the profile dialog (or takes ncz_profile= from
# the kernel cmdline) and records the choice on the target
# (preseed/extract-rootfs.sh writes /target/etc/cix-installer/PROFILE). The
# gate checks the record AND what the profile implies:
#
#   desktop  PROFILE=desktop, the greeter is installed and enabled, and the
#            desktop layer is on the root (/opt/singularity).
#   server   PROFILE=server, NO greeter and NO desktop layer on the root, and
#            the server layer set is there (the asset bundle's asset tree and
#            the offline package pool's repository).
#
# The layer set is checked through what the install leaves on the target, not
# through the medium's file names: the asset bundle unpacks into
# /usr/local/lib/cix-installer/assets/ and the offline pool into the target's
# apt repository, while the desktop layer lands in /opt/singularity.
#
# The block is skipped entirely when no profile was asked for (the legacy
# single-profile media wrote no PROFILE record and has no profile layers).
if [ -n "$GATE_PROFILE" ]; then
    if [ -n "${NCZ_GATE_PROFILE_PAYLOAD:-}" ]; then
        ncz_gate_profile_fetched "$WORK/profile-$GATE_PROFILE.tsv" "$EVIDENCE/cix-install/ncz-fetch-transcript.log" \
            || fail "verified files on disk differ from the $GATE_PROFILE pin set on the medium"
    fi
    # The installed root for THIS check. It is either the root image the
    # verifier already carved (reused, not carved twice) or a fresh carve of
    # the installed disk. The two are kept apart on purpose: the carved file
    # is this check's own, the reused one belongs to the caller.
    _PROF_ROOT="$WORK/.profile-root.raw"
    _PROF_ROOT_OWNED=1
    # Everything this block writes is removed on EVERY exit path, including a
    # fail() (which exits) and a signal: the carved root is big, so a failed
    # gate must not leave it behind where a later run would mistake it for
    # its own. The handler is installed BEFORE the carve, so a carve that
    # dies half way is still cleaned up.
    ncz_profile_cleanup() {
        rm -f "$WORK/.installed-profile" "$WORK/.profile-dpkg-status" \
              "$WORK/.server-assets.list"
        # Only a root this check carved is removed. A reused EVIDENCE_ROOT
        # belongs to the caller and stays.
        [ "$_PROF_ROOT_OWNED" = 1 ] && rm -f "$_PROF_ROOT"
        return 0
    }
    trap 'ncz_profile_cleanup' EXIT
    trap 'ncz_profile_cleanup; exit 130' INT TERM
    if [ -s "$EVIDENCE_ROOT" ]; then
        _PROF_ROOT="$EVIDENCE_ROOT"
        _PROF_ROOT_OWNED=0
    else
        ncz_carve_root "$DISK" "$_PROF_ROOT" \
            || fail "profile gate: could not extract the installed root partition from $DISK, so the $GATE_PROFILE profile cannot be verified"
    fi
    # 1. the recorded profile
    _prof_rec="$WORK/.installed-profile"; rm -f "$_prof_rec"
    "$DEBUGFS" -R "dump /etc/cix-installer/PROFILE $_prof_rec" "$_PROF_ROOT" >/dev/null 2>&1 || true
    if [ ! -s "$_prof_rec" ]; then
        "$DEBUGFS" -R "dump /usr/local/lib/cix-installer/PROFILE $_prof_rec" "$_PROF_ROOT" >/dev/null 2>&1 || true
    fi
    if [ -s "$_prof_rec" ]; then
        _prof_val=$(tr -d ' \t\r\n' < "$_prof_rec")
    else
        _prof_val=""
    fi
    [ "$_prof_val" = "$EXPECT_PROFILE" ] \
        || fail "profile gate: the installed target records PROFILE='${_prof_val:-missing}' but the gate installed the $EXPECT_PROFILE profile"
    echo "  profile gate: the installed target records PROFILE=$_prof_val"
    # 2. the greeter. The expectation comes from the PROFILE, not from an
    # inverted flag: desktop REQUIRES a greeter, server FORBIDS one. An
    # unknown profile can therefore never pass this check by accident.
    _greet_present=0
    for _gp in /etc/systemd/system/graphical.target.wants/greetd.service \
               /etc/systemd/system/multi-user.target.wants/greetd.service; do
        "$DEBUGFS" -R "stat $_gp" "$_PROF_ROOT" 2>/dev/null | grep >/dev/null 'Inode:' && _greet_present=1
    done
    # Debian's greetd package installs /usr/sbin/greetd and is enabled through the display-manager.service alias, not
    # a *.target.wants link, so probe the real layout as well (11-29 converged amd64 run: the installed Desktop root
    # carried all of these and the old probe found none of them).
    for _gp in /usr/sbin/greetd /usr/bin/greetd /etc/greetd/config.toml \
               /etc/systemd/system/display-manager.service; do
        "$DEBUGFS" -R "stat $_gp" "$_PROF_ROOT" 2>/dev/null | grep >/dev/null 'Inode:' && _greet_present=1
    done
    case "$EXPECT_PROFILE" in
        desktop)
            [ "$_greet_present" = 1 ] \
                || fail "profile gate: the $EXPECT_PROFILE profile has no greeter on the installed root"
            echo "  profile gate: the greeter is installed on the installed root" ;;
        server)
            [ "$_greet_present" = 0 ] \
                || fail "profile gate: the $EXPECT_PROFILE profile installed a greeter (the greeter belongs to the desktop profile)"
            echo "  profile gate: no greeter on the installed root" ;;
    esac
    # 3. the profile's layer set. The expectation comes from the PROFILE.
    case "$EXPECT_PROFILE" in
        desktop)
            # The desktop layer: the overlay the desktop profile extracts.
            _layer_ok=0
            "$DEBUGFS" -R "stat /opt/singularity" "$_PROF_ROOT" 2>/dev/null | grep >/dev/null 'Inode:' && _layer_ok=1
            [ "$_layer_ok" = 1 ] \
                || fail "profile gate: the $EXPECT_PROFILE profile has no desktop layer on the installed root (/opt/singularity is missing)"
            echo "  profile gate: the desktop layer is installed (/opt/singularity)" ;;
        server)
            # The desktop layer must be ABSENT: the server profile never
            # fetches or extracts it.
            _desk_leak=""
            "$DEBUGFS" -R "stat /opt/singularity" "$_PROF_ROOT" 2>/dev/null | grep >/dev/null 'Inode:' && _desk_leak="/opt/singularity"
            [ -z "$_desk_leak" ] \
                || fail "profile gate: the $EXPECT_PROFILE profile installed the desktop layer ($_desk_leak) -- the server profile never fetches or extracts it"
            echo "  profile gate: no desktop layer on the installed root"
            # No desktop PACKAGES either: the server profile never installs
            # the desktop set, so a desktop package on the root is a profile
            # leak (dpkg's status file, read the same way the server gate
            # reads it).
            _prof_dpkg="$WORK/.profile-dpkg-status"; rm -f "$_prof_dpkg"
            "$DEBUGFS" -R "dump /var/lib/dpkg/status $_prof_dpkg" "$_PROF_ROOT" >/dev/null 2>&1 || true
            if [ ! -s "$_prof_dpkg" ]; then
                fail "profile gate: could not read /var/lib/dpkg/status from the installed root -- the desktop-package absence is unproven"
            fi
            _prof_leak="$(ncz_desktop_pkg_leak "$_prof_dpkg" || true)"
            [ -z "$_prof_leak" ] \
                || fail "profile gate: desktop packages are installed on the $EXPECT_PROFILE root: $_prof_leak"
            rm -f "$_prof_dpkg"
            echo "  profile gate: no desktop packages on the installed root"
            # The server layer set: the asset bundle's asset tree and the
            # offline package pool.
            #
            # The asset bundle (ncz-assets-<arch>.tar.gz) unpacks into
            # assets/{rescue,firmware,kernel,branding}/ and is union-synced
            # into /usr/local/lib/cix-installer/assets/ on the target. Every
            # one of those four directories must be there: the hooks that
            # read them are fatal-on-missing by design.
            _srv_assets="$WORK/.server-assets.list"; rm -f "$_srv_assets"
            "$DEBUGFS" -R "ls -p /usr/local/lib/cix-installer/assets" "$_PROF_ROOT" > "$_srv_assets" 2>/dev/null || true
            _srv_asset_missing=""
            for _sa in rescue kernel firmware branding; do
                ncz_assets_present "$_srv_assets" "$_sa" || _srv_asset_missing="$_srv_asset_missing $_sa"
            done
            if [ -n "$_srv_asset_missing" ]; then
                fail "profile gate: the $EXPECT_PROFILE profile has no asset bundle on the installed root (assets/ is missing:$_srv_asset_missing)"
            fi
            rm -f "$_srv_assets"
            echo "  profile gate: the server asset bundle is installed (assets/{rescue,kernel,firmware,branding})"
            # The offline package pool (ncz-pool-<arch>.tar.gz): its
            # repository is the target's apt repository for the install and
            # is removed with the staging root when the install ends, so its
            # durable evidence is the preserved fetch transcript (late.sh
            # copies it to /var/log/cix-install/), which names the pool
            # artifact and its verified digest.
            _srv_pool=0
            for _pool_x in "$EVIDENCE/cix-install/ncz-fetch-transcript.log" "$EVIDENCE/ncz-fetch-transcript.log"; do
                [ -s "$_pool_x" ] || continue
                grep -aF "ncz-pool-$ARCH.tar.gz verified sha256=" "$_pool_x" >/dev/null 2>&1 && _srv_pool=1
            done
            [ "$_srv_pool" = 1 ] \
                || fail "profile gate: the $EXPECT_PROFILE profile has no offline package pool on the installed root (no verified ncz-pool-$ARCH.tar.gz in the preserved fetch transcript)"
            echo "  profile gate: the server offline package pool was fetched and verified" ;;
    esac
    rm -f "$_prof_rec"
    ncz_profile_cleanup
    trap - EXIT INT TERM
    EVIDENCE_ROOT=""
fi
# NCZ-GATE-PROFILE-CHECK-END
rm -f "$EVIDENCE_DISK" "$EVIDENCE_ROOT"
if [ -s "$EVIDENCE/cix-installer-late.log" ]; then
    echo "  preserved: $EVIDENCE/cix-installer-late.log"
else
    echo "  WARNING: target late log was unavailable (install may not have created the root filesystem)" >&2
fi
[ -d "$EVIDENCE/cix-install" ] && echo "  preserved: $EVIDENCE/cix-install/ (per-hook logs)"

echo
echo "[5/6] checking the install log"
grep -E "NCZ-OS INSTALLER|Debian installer|Starting system message bus|d-i |Linux version|Starting linux|Installing the base system|Starting NCZ-OS post-install plan" "$ILOG" >/dev/null \
  || fail "the installer never started (qemu rc=$irc) -- see $ILOG"

# No braille in the installer. Phase 1 attaches an emulated USB-serial adapter
# (FTDI 0403:6001, a generic id in brltty-udeb's rules) and an emulated USB
# braille display (usb-braille, Baum 0403:fe72, a non-generic id that started
# brltty with no question at all), next to an ordinary USB keyboard, mouse and
# the USB stick itself. The 2026-10-14 regression started brltty on ordinary
# hardware with no such device at all (a cmdline token containing "brltty" made
# brltty-udeb's S37brltty start it), which the probe catches on any boot. brltty-udeb is removed from the initrd at
# build time; if it ever comes back, brltty starts, `stty cols 80 < /dev/tty1`
# narrows the UI and the framebuffer frontend is turned off. The probe samples
# taken over the diagnostics SSH during phase 1 must show no brltty and an
# unclamped tty1 (build/kvm-installer-probe.sh judge).
#
# The USB devices must be on the DEFAULT `-usb` bus: measured on an amd64 build
# host 2026-10-12, `-device usb-serial,bus=xhci.0` (without -usb) is NOT
# enumerated by the d-i guest at all, which makes the check vacuous; the probe
# log lists the guest's USB ids so the devices' presence is on record.
if grep -ai "indeed a braille device" "$ILOG" >/dev/null; then
    grep -ai -B2 -A4 "braille device" "$ILOG" | head -20 >&2
    fail "the installer asked the brltty 'Is the USB serial device indeed a braille device?' question -- the installer must carry no brltty"
fi
probe_verdict="$("$SCRIPT_DIR/kvm-installer-probe.sh" judge "$PROBE_LOG")" \
  || fail "installer probe ($PROBE_LOG): $probe_verdict"
echo "  $probe_verdict"
grep  "usb .* 0403:fe72" "$PROBE_LOG" >/dev/null \
  || fail "installer probe: the emulated USB braille display (0403:fe72) was not seen by the guest -- the no-brltty check would be vacuous"
grep  "usb .* 0403:6001" "$PROBE_LOG" >/dev/null \
  || fail "installer probe: the emulated USB-serial adapter (0403:6001) was not seen by the guest -- the no-brltty check would be vacuous"

# The gaps this session fixed, each with its own message, so a failure names
# the finding rather than just "install failed".
# The installer diagnostics login (root / rescue, docs/RECOVERY-LOGINS.md) is in the
# boot banner on every console (preseed/ncz-ui.sh ncz_ui_diag_login); the serial
# console this gate reads is one of them. The value is the documented login, so
# the saved logs carry nothing that needs redacting.
grep -aqE "==== NCZ-OS INSTALLER [^ ]+ ==== diagnostics login: root / [^ ]{4,}" "$ILOG" \
  || fail "the installer boot banner does not show the diagnostics login line (preseed/ncz-ui.sh ncz_ui_diag_login)"
echo "  installer banner shows the diagnostics login line"
if grep  "is NOT the NCZ squashfs stub" "$ILOG" >/dev/null; then
    fail "the r159 debootstrap stub was not installed -- see /var/log/ncz-debootstrap-stub.log in the guest"
fi
if grep -E "no post-install/ on the install media AND none baked" "$ILOG" >/dev/null; then
    fail "late.sh found no post-install scripts on the medium or in the image"
fi
# AUTHORITATIVE FIRST: post-install writes one row per step to progress.tsv,
# already preserved under $EVIDENCE/cix-install/. Consult it BEFORE pattern-
# matching the serial log, because the serial log cannot distinguish a real
# failure from d-i quoting the text of a command that failed (see below).
PROGRESS_TSV="$EVIDENCE/cix-install/progress.tsv"
if [ -f "$PROGRESS_TSV" ] && grep  "^[0-9]*|[0-9]*|FAIL|" "$PROGRESS_TSV" >/dev/null; then
    echo "  post-install step record ($PROGRESS_TSV):" >&2
    grep -E "^[0-9]*\|[0-9]*\|(FAIL|SKIP)\|" "$PROGRESS_TSV" | sed 's/^/    /' >&2
    failed_step="$(grep -m1 "^[0-9]*|[0-9]*|FAIL|" "$PROGRESS_TSV" | cut -d'|' -f7)"
    fail "post-install step ${failed_step:-unknown} failed -- see $EVIDENCE/cix-install/"
fi

# Every step finished, but the installer still ended on its error dialog: the
# fault is after post-install (final checks, unmounting, the reboot request).
if [ -f "$PROGRESS_TSV" ] && grep "^[0-9]*|[0-9]*|COMPLETE|" "$PROGRESS_TSV" >/dev/null &&
   sed 's/\x1b\[[0-9;?]*[A-Za-z]//g' "$ILOG" | tr -s ' ' | grep -a 'Failed to run preseeded command' >/dev/null; then
    tail -n 25 "$EVIDENCE/cix-installer-late.log" 2>/dev/null | sed 's/^/    /' >&2
    fail "post-install completed, but the installer failed between the last step and the reboot -- see $EVIDENCE/cix-installer-late.log"
fi

# ONLY NOW the serial-log heuristic, and ONLY because progress.tsv did not
# already answer. That ORDERING is the whole fix; the pattern below cannot
# disambiguate on its own and should not be trusted to.
#
# Why: d-i's error dialog ECHOES BACK the full text of the preseeded command
# it ran, and that command literally contains
#     echo "[ncz] FATAL: late.sh not found on install media"
# as its own fallback branch. So the marker appears in the log whenever that
# command fails for ANY reason -- including a reason that has nothing to do
# with a missing payload. Adding the "[ncz] FATAL:" prefix does NOT help:
# tested 2026-09-28 against the real quoted text, it still matches.
#
# Measured 2026-09-28: a build whose real fault was 10-amd64-kernel.sh
# verifying against a stale KVER was reported by this check as "the data
# partition may be empty", while late.sh had in fact run and executed 76
# post-install steps.
#
# What makes the ordering sound: if a payload script really is missing,
# late.sh never runs, so no progress.tsv is produced and control reaches
# here legitimately. If late.sh did run, progress.tsv exists and the check
# above has already reported the real failing step.
if grep -E "\[ncz\] FATAL: (disk-fs-chooser|extract-rootfs|late)\.sh not found on install media" "$ILOG" >/dev/null; then
    fail "a payload script was not found on the medium -- the data partition may be empty"
fi
# Server runs too: the negative server run exits before this point
# (GATE PASS (server-offline-negative) above), so only a positive install
# reaches here, and a failed preseeded command must fail it as on desktop.
if grep -E "Failed to run preseeded command|failed with exit code|install aborts|70-bootloader\.sh FAILED rc=|Post-install failed: bootloader rc=|refusing to ship a broken install|refusing to boot" "$ILOG" >/dev/null; then
    grep -nE -B3 -A6 "Failed to run preseeded command|failed with exit code|install aborts|70-bootloader\.sh FAILED rc=|Post-install failed: bootloader rc=|refusing to ship a broken install|refusing to boot" "$ILOG" | head -50 >&2
    fail "a preseeded command failed"
fi
if grep -E "Kernel panic - not syncing" "$ILOG" >/dev/null; then
    grep -nE -A10 "Kernel panic" "$ILOG" | head -30 >&2
    fail "kernel panic during install"
fi
# The serial log is progress/UI output: ANSI sequences and progress-bar
# carriage returns pad and split phrases, so grep the log only after
# normalising it. Without this, "Ship-critical post-install hooks failed"
# is present but unmatchable.
ncz_norm_log() {
    sed 's/\x1b\[[0-9;?]*[A-Za-z]//g; s/\x1b[()][A-Z0-9]//g' "$1" | tr '\r' '\n' | tr -s ' '
}

# A ship-critical hook failure is a FAILED INSTALL, whatever else the log says.
# run-all.sh emits this immediately before late.sh prints its completion
# marker, and late.sh prints that marker unconditionally -- so checking the
# marker alone reports success on a broken install.
if ncz_norm_log "$ILOG" | grep >/dev/null -ai "Ship-critical post-install hooks failed"; then
    ncz_norm_log "$ILOG" | grep -ai -B2 -A2 "Ship-critical post-install hooks failed" | head -20 >&2
    fail "a ship-critical post-install hook failed -- the install is not shippable"
fi

grep -E "post-install hooks finished|finalizing apt sources|forcing clean reboot|NCZ post-install complete|Post-install completed successfully|Completed with optional-step warnings" "$ILOG" >/dev/null \
  || fail "install did not reach the finish stage -- qemu rc=${irc:-?} (rc=124 means the ${INSTALL_TIMEOUT}s timeout expired; any other rc means the run was terminated early, which is NOT a timeout) -- see $ILOG"
echo "  install reached the finish stage with no ship-critical hook failure"
# MAGNETAR(server): the payload came off the network; prove the fetcher
# fetched it and verified the sha256 BEFORE use. Evidence: the guest's own
# [FETCH] transcript beside the fetched payload (preserved above); the serial
# console only carries the loud terminal lines now (2026-11-09 -- progress
# chatter overprints the installer dialog), so $ILOG is the fallback when the
# transcript could not be extracted.
if [ "$NCZ_GATE_SERVER" = 1 ] && [ "$NCZ_GATE_SERVER_OFFLINE" != 1 ]; then
    # The fetcher logs per artifact ("[FETCH] base.squashfs verified sha256=...",
    # "[FETCH] ncz-assets-<arch>.tar.gz verified sha256=...") and a final
    # "all manifest artifacts fetched and verified" line. It runs once per
    # install (the debootstrap stub), so on a fresh gate install both
    # artifacts must have been downloaded: a "skip ...: already present"
    # line means they came from the medium or a stale root, not this server.
    if [ -s "$EVIDENCE/cix-install/ncz-fetch-transcript.log" ]; then
        _fetch_xcript="$EVIDENCE/cix-install/ncz-fetch-transcript.log"
    elif [ -s "$EVIDENCE/ncz-fetch-transcript.log" ]; then
        _fetch_xcript="$EVIDENCE/ncz-fetch-transcript.log"
    else
        _fetch_xcript="$ILOG"
    fi
    for _fa in base.squashfs "$_srv_name" "$_srv_pool_name"; do
        ncz_norm_log "$_fetch_xcript" | grep -aF "[FETCH] $_fa verified sha256=" >/dev/null \
            || fail "server gate: no '[FETCH] $_fa verified sha256=' line in the guest's fetch transcript ($_fetch_xcript) -- $_fa was not fetched from the pinned source and verified (it may have come from the medium or a stale staging root)"
    done
    ncz_norm_log "$_fetch_xcript" | grep -a 'all manifest artifacts fetched and verified' >/dev/null \
        || fail "server gate: the fetcher never reported 'all manifest artifacts fetched and verified'"
    echo "  server gate: payload fetched from ${SRV_URL_BASE} and sha256-verified by the guest before use"
    # The headless server contract on the installed root (debugfs reads,
    # rootless): sshd must be ENABLED (48-server-variant.sh belt-and-
    # suspenders + 35-ssh.sh), and the telnet tiers must not be: :23 is
    # 36-telemetry's telnetd (openbsd-inetd socket or busybox telnetd
    # socket unit), :2323 is 37-failsafe-access's static busybox telnetd
    # (ncz-failsafe.service). The server variant (BUILD_VARIANT=server) does
    # not install 37 (mgmt-container off), and 48 masks the recovery
    # surface; ssh is the only remote access the variant ships.
    _ssh_want="$WORK/.ssh-want"
    # The normal path deleted EVIDENCE_ROOT already; the server assertions
    # need it, so carve the root partition ourselves (rootless, same way
    # the negative run does; ncz_carve_root always re-extracts).
    _SRV_ROOT="$WORK/.server-root.raw"
    ncz_carve_root "$DISK" "$_SRV_ROOT" \
        || fail "server gate: could not extract the installed root partition from $DISK (qemu-img/sgdisk failed), so the installed-root assertions cannot run"
    EVIDENCE_ROOT="$_SRV_ROOT"
    "$DEBUGFS" -R "ls -p /etc/systemd/system/multi-user.target.wants" "$EVIDENCE_ROOT" > "$_ssh_want" 2>&1 || true
    if grep  'ssh.service' "$_ssh_want" >/dev/null; then
        echo "  server gate: ssh.service is enabled on the installed root (SSH listens on first boot)"
    else
        fail "server gate: ssh.service is not enabled under multi-user.target.wants -- a headless server that cannot be reached over SSH"
    fi
    _telnet_wants=""
    # inetd.service is the alias `systemctl enable inetd|openbsd-inetd` links
    # (36-telemetry); telnetd.socket is 36's busybox fallback unit;
    # ncz-failsafe.service is 37's unit. A mask (symlink to /dev/null) is off.
    for _u in /etc/systemd/system/openbsd-inetd.service /etc/systemd/system/inetd.service \
              /etc/systemd/system/telnetd.socket /etc/systemd/system/sockets.target.wants/telnetd.socket \
              /etc/systemd/system/busybox-telnetd.socket /etc/systemd/system/ncz-failsafe.service; do
        _st=$("$DEBUGFS" -R "stat $_u" "$EVIDENCE_ROOT" 2>&1)
        if printf '%s\n' "$_st" | grep  '^Inode:' >/dev/null \
           && ! printf '%s\n' "$_st" | grep -F 'link dest: "/dev/null"' >/dev/null; then
            _telnet_wants="$_telnet_wants ${_u##*/}"
        fi
    done
    if [ -n "$_telnet_wants" ]; then
        fail "server gate: telnet surface installed on a headless server variant (SSH is the only remote access the variant ships):$_telnet_wants"
    fi
    rm -f "$_ssh_want"
    echo "  server gate: no telnet surface on the installed root (:23/:2323 would not listen)"
fi
[ -z "$OPTION_FAIL" ] || fail "the install does not match the selected options '$GATE_COMPONENTS'${OPTION_FAIL}"
echo "  installed layout and boot menu match the options '$GATE_COMPONENTS'"
# The server defaults to Console and retains the recovery entries.
if [ "$NCZ_GATE_SERVER" = 1 ] && [ "$NCZ_GATE_SERVER_OFFLINE" != 1 ] && ! [ -s "$EVIDENCE/installed-refind.conf" ]; then
    fail "server gate: could not read the installed rEFInd config from the target ESP, so the Console + Rescue Partition menu is unproven"
fi
if [ "$NCZ_GATE_SERVER" = 1 ] && [ -s "$EVIDENCE/installed-refind.conf" ]; then
    _m_console=$(grep -c '^menuentry .*Console' "$EVIDENCE/installed-refind.conf")
    _m_rp=$(grep -c '^menuentry .*Rescue Partition' "$EVIDENCE/installed-refind.conf")
    [ "$_m_console" -ge 1 ] || fail "server gate: the installed rEFInd menu has no Console entry"
    [ "$_m_rp" -ge 1 ] || fail "server gate: the installed rEFInd menu has no Rescue Partition entry"
    grep -Eq '^menuentry "Previous kernel( \(Magnetar Server\))?"' "$EVIDENCE/installed-refind.conf" ||
        fail "server gate: the installed rEFInd menu has no Previous kernel entry"
    grep -Eq '^menuentry "NCZ-OS Rescue( \(Magnetar Server\))?"' "$EVIDENCE/installed-refind.conf" ||
        fail "server gate: the installed rEFInd menu has no Rescue entry"
    if grep -E '^menuentry .*(\(Default\)|[0-9]+\.[0-9]+ Mali|Panthor|Rescue / No Accelerators)' "$EVIDENCE/installed-refind.conf" >/dev/null; then
        fail "server gate: the installed rEFInd menu still carries a desktop/graphical entry: $(grep -E '^menuentry .*(\(Default\)|[0-9]+\.[0-9]+ Mali|Panthor|Rescue / No Accelerators)' "$EVIDENCE/installed-refind.conf" | head -3)"
    fi
    grep -qE '^default_selection ".*Console' "$EVIDENCE/installed-refind.conf" \
        || fail "server gate: the installed rEFInd default_selection is not a Console entry (got: $(grep '^default_selection' "$EVIDENCE/installed-refind.conf"))"
    echo "  server gate: installed boot menu defaults to Console and retains recovery entries"
fi
# MAGNETAR(server): the installed system names its edition (ncz_gate_server_brand above).
if { [ "$NCZ_GATE_SERVER" = 1 ] || [ "$NCZ_GATE_SERVER_MEDIUM" = 1 ]; } && [ "$NCZ_GATE_SERVER_OFFLINE" != 1 ]; then
    # The shared evidence path consumes its raw root after the verifier
    # (above) and the fetch block re-carves only for the online sets; a
    # SELF-CONTAINED server-medium run (NCZ_GATE_SERVER=0,
    # NCZ_GATE_SERVER_MEDIUM=1) reached this block with no root image at all,
    # and every debugfs read silently returned nothing -- os-release/issue
    # then read "not extracted" although the install was fine (measured
    # 2026-11-09, arm64 server-medium). Carve it here; the desktop-leak block
    # below cleans $_SRV_ROOT up as before.
    if [ ! -s "$EVIDENCE_ROOT" ]; then
        _SRV_ROOT="$WORK/.server-root.raw"
        ncz_carve_root "$DISK" "$_SRV_ROOT" \
            || fail "server gate: could not extract the installed root partition from $DISK, so the edition assertions cannot run"
        EVIDENCE_ROOT="$_SRV_ROOT"
    fi
    "$DEBUGFS" -R "dump /etc/os-release $EVIDENCE/installed-os-release" "$EVIDENCE_ROOT" >/dev/null 2>&1 || true
    # Debian-family systems make /etc/os-release a symlink to ../usr/lib/os-release,
    # and a debugfs dump of a symlink produces nothing - the server gate then
    # reported "installed-os-release was not extracted" although /etc/issue from
    # the same root read fine (measured 2026-10-28 on the first MAGNETAR amd64
    # build). Fall back to the real file.
    if [ ! -s "$EVIDENCE/installed-os-release" ]; then
        "$DEBUGFS" -R "dump /usr/lib/os-release $EVIDENCE/installed-os-release" "$EVIDENCE_ROOT" >/dev/null 2>&1 || true
    fi
    "$DEBUGFS" -R "dump /etc/issue $EVIDENCE/installed-issue" "$EVIDENCE_ROOT" >/dev/null 2>&1 || true
    if _brand_out=$(ncz_gate_server_brand "$EVIDENCE/installed-os-release" "$EVIDENCE/installed-issue" "$EVIDENCE/installed-refind.conf"); then
        printf '%s\n' "$_brand_out" | sed 's/^/  server gate: /'
    else
        printf '%s\n' "$_brand_out" | sed 's/^/  server gate: /'
        fail "server gate: the installed system does not name its edition 'Magnetar Server' everywhere (see above)"
    fi
fi
# MAGNETAR(server) time sync: the server image must have a time-sync daemon
# installed and enabled. a T2 test laptop booted the 2026-11-08 server build with
# "System clock synchronized: no" and no NTP client at all (Debian forky splits
# systemd-timesyncd out of systemd, and a medium-mode server has no offline apt
# pool for the hook's fallback). Assert the enabled unit, not just the package.
if { [ "$NCZ_GATE_SERVER" = 1 ] || [ "$NCZ_GATE_SERVER_MEDIUM" = 1 ]; } && [ "$NCZ_GATE_SERVER_OFFLINE" != 1 ]; then
    _ts_ok=0
    for _ts in \
        /etc/systemd/system/sysinit.target.wants/systemd-timesyncd.service \
        /etc/systemd/system/multi-user.target.wants/systemd-timesyncd.service \
        /etc/systemd/system/sysinit.target.wants/chrony.service \
        /etc/systemd/system/multi-user.target.wants/chrony.service \
        /etc/systemd/system/sysinit.target.wants/chronyd.service \
        /etc/systemd/system/multi-user.target.wants/chronyd.service \
        /etc/systemd/system/sysinit.target.wants/ntpsec.service; do
        if "$DEBUGFS" -R "stat $_ts" "$EVIDENCE_ROOT" 2>/dev/null | grep >/dev/null 'Inode:'; then
            _ts_ok=1; _ts_unit="$_ts"; break
        fi
    done
    if [ "$_ts_ok" = 1 ]; then
        echo "  server gate: time-sync unit enabled ($_ts_unit)"
    else
        fail "server gate: no time-sync unit is enabled in the installed root (systemd-timesyncd/chrony; a T2 test laptop defect 2026-11-08)"
    fi
    # Console burn-in protection (operator 2026-11-08): the installed server must
    # boot with consoleblank=300 and have the per-VT blanking unit enabled.
    if grep -q 'consoleblank=300' "$EVIDENCE/installed-refind.conf" 2>/dev/null; then
        echo "  server gate: installed boot entries carry consoleblank=300"
    else
        fail "server gate: no installed boot entry carries consoleblank=300 (console burn-in protection missing)"
    fi
    if "$DEBUGFS" -R "stat /etc/systemd/system/multi-user.target.wants/ncz-console-blank.service" "$EVIDENCE_ROOT" 2>/dev/null | grep >/dev/null 'Inode:'; then
        echo "  server gate: ncz-console-blank.service enabled"
    else
        fail "server gate: ncz-console-blank.service is not enabled in the installed root (console burn-in protection missing)"
    fi
fi

# MAGNETAR(server): the installed root must carry NO desktop layer. The
# server variant skips post-install/20-desktop.sh (BUILD_VARIANT=server), so
# none of the packages that hook installs may be present. dpkg's status file
# is read from the installed root with debugfs; a stray "install ok
# installed" stanza for any of them is a desktop leak that would have pulled
# the headless build back into a graphical one.
if { [ "$NCZ_GATE_SERVER" = 1 ] || [ "$NCZ_GATE_SERVER_MEDIUM" = 1 ]; } && [ "$NCZ_GATE_SERVER_OFFLINE" != 1 ]; then
    _dpkg_status="$WORK/.server-dpkg-status"; rm -f "$_dpkg_status"
    "$DEBUGFS" -R "dump /var/lib/dpkg/status $_dpkg_status" "$EVIDENCE_ROOT" >/dev/null 2>&1 || true
    if [ -s "$_dpkg_status" ]; then
        _desk_pkgs="greetd libgtk-4-1 xwayland swaybg fuzzel foot lightdm gdm3 google-chrome-stable ncz-singularity-desktop"
        _leak=""
        # Status: <want> <flag> <state>; any want (install, hold, deinstall)
        # with state "installed" is on the root.
        for _dp in $_desk_pkgs; do
            if awk -v p="$_dp" '/^Package:/ {pk=$2} /^Status:/ {st=$4} /^$/ {if (pk==p && st == "installed") f=1; pk=""; st=""} END {if (pk==p && st == "installed") f=1; exit !f}' "$_dpkg_status"; then
                _leak="$_leak $_dp"
            fi
        done
        if [ -n "$_leak" ]; then
            fail "server gate: desktop packages installed on the server root (the server variant must skip post-install/20-desktop.sh):$_leak"
        fi
        # The BUILD_VARIANT stamp the variant hooks read must say server.
        _bv="$WORK/.server-variant"; rm -f "$_bv"
        "$DEBUGFS" -R "dump /usr/local/lib/cix-installer/BUILD_VARIANT $_bv" "$EVIDENCE_ROOT" >/dev/null 2>&1 || true
        if [ -s "$_bv" ]; then
            _bv_val=$(tr -d ' \t\r\n' < "$_bv")
            case "$_bv_val" in
                server|headless) echo "  server gate: BUILD_VARIANT=$_bv_val on the installed root" ;;
                *) fail "server gate: BUILD_VARIANT on the installed root is '$_bv_val' (server install must record server/headless)" ;;
            esac
        else
            fail "server gate: /usr/local/lib/cix-installer/BUILD_VARIANT is missing from the installed root (late.sh never recorded the variant)"
        fi
    else
        fail "server gate: could not read /var/lib/dpkg/status from the installed root -- cannot prove the desktop layer is absent"
    fi
    rm -f "$_dpkg_status" "$WORK/.server-variant" "$_SRV_ROOT"
    EVIDENCE_ROOT=""  # the raw root image is consumed; nothing downstream re-reads it
fi
grep  "ORPHAN" "$ILOG" >/dev/null && { echo "  WARNING: orphaned hooks reported:" >&2; grep "ORPHAN" "$ILOG" | head -10 >&2; } || true

# Optional-hook failures do NOT fail the gate: run-all.sh runs Phase 2 in the
# fail-tolerant phase deliberately, so the bootloader always gets written. But
# they were INVISIBLE here -- the gate read only FAIL/SKIP rows, so an image
# passed clean while a hook was broken. O6N shipped and ran for two days with
# 53-chrome.sh failed (a stale desktop-mirror held no google-chrome-stable);
# progress.tsv recorded it as WARN, the gate printed nothing, and the missing
# browser was found by hand. Report them; do not fail on them.
if [ -f "$PROGRESS_TSV" ]; then
    OPTIONAL_WARNS="$(awk -F'|' '$3 == "WARN" && $7 != "" { print $7 }' "$PROGRESS_TSV" | sort -u)"
    if [ -n "$OPTIONAL_WARNS" ]; then
        echo "  WARNING: optional hooks reported failures (install still ships):" >&2
        printf '    %s\n' $OPTIONAL_WARNS >&2
    else
        echo "  no optional-hook warnings in progress.tsv"
    fi
fi

echo
echo "[6/6] phase 2: boot the installed disk (timeout ${BOOT_TIMEOUT}s)"
set +e
timeout "$BOOT_TIMEOUT" "$QEMU" \
  -M "$MACHINE" -accel "$ACCEL" -cpu "$CPU" -smp "$SMP" -m "$MEM" \
  -drive if=pflash,format=raw,unit=0,file="$CODE",readonly=on \
  -drive if=pflash,format=raw,unit=1,file="$VARS" \
  -drive file="$DISK",if=none,id=targetdisk,format=qcow2 \
  -device "$TARGET_MODEL,drive=targetdisk,bootindex=1" \
  "${BOOT_VIDEO_ARGS[@]}" \
  -netdev user,id=n0,hostfwd=tcp:127.0.0.1:$FWD_SSH_BOOT-:22 -device virtio-net-pci,netdev=n0,romfile= \
  -object rng-random,filename=/dev/urandom,id=rng0 -device virtio-rng-pci,rng=rng0 \
  -serial "file:$WORK/boot-serial0.log" \
  -display none -no-reboot \
  > "$BLOG" 2>&1
brc=$?
set -e
cat "$WORK/boot-serial0.log" >> "$BLOG" 2>/dev/null
echo "  qemu rc=$brc"

ncz_boot_has_kernel_evidence "$BLOG" \
  || fail "the installed system produced no kernel banner -- the bootloader did not hand off (see $BLOG)"
if grep -E "Kernel panic - not syncing" "$BLOG" >/dev/null; then
    grep -nE -A12 "Kernel panic" "$BLOG" | head -30 >&2
    fail "the installed system panicked on boot"
fi
grep -E "Welcome to|systemd\[1\]|Reached target|login:|Started .*getty" "$BLOG" >/dev/null \
  || fail "the installed system booted a kernel but never reached userspace (see $BLOG)"
echo "  installed system reached userspace"
# A login prompt, not just userspace: the serial getty prints "<host> login:".
grep -aqE "[A-Za-z0-9.-]+ login: *$|[A-Za-z0-9.-]+ login: " "$BLOG" \
  || fail "the installed system never offered a login prompt on the serial console (see $BLOG)"
echo "  installed system offered a login prompt"
if [ "$NCZ_GATE_SERVER" = 1 ]; then
    # The banner is rendered at boot (ncz-issue-refresh -> /run/ncz/issue, printed by ncz-agetty), so
    # the booted console is where the edition name is proven.
    grep -aqE 'Magnetar Server - .* - kernel [0-9]' "$BLOG" \
      || fail "the booted server console banner does not name 'Magnetar Server' (expected '<label> - <soc> - kernel <version>' before the login prompt, see $BLOG)"
    echo "  booted console banner names Magnetar Server"
fi

DEFAULT_KVER=$(ncz_boot_kernel_version "$BLOG")
echo "  default-boot kernel: ${DEFAULT_KVER:-<unknown>}"

# Report each installed line independently. The flavour default must be the
# kernel that booted; the other line must have a bootable rEFInd target.
. "$SCRIPT_DIR/lib/kernel-lines.sh"
. "$SCRIPT_DIR/lib/refind-entry.sh"
# Read the booted disk itself: the install-time evidence root (EVIDENCE_ROOT) is
# deleted once the installed-target verifier has run, so reading it here always
# reported the flavour as missing.
_gate_flavour=""
_P2_ROOT="$WORK/.phase2-root.raw"
_p2_ok=0
    ncz_carve_root "$DISK" "$_P2_ROOT" \
        || fail "could not extract the booted root partition from $DISK, so the installed kernel lines cannot be checked"
    _p2_ok=1
    "$DEBUGFS" -R "dump /etc/ncz/flavour $WORK/installed-flavour" "$_P2_ROOT" >/dev/null 2>&1 || true
    if [ -s "$WORK/installed-flavour" ]; then IFS= read -r _gate_flavour < "$WORK/installed-flavour" || true; fi
case "$_gate_flavour" in desktop|server) ;; *) fail "installed /etc/ncz/flavour missing or invalid (${_gate_flavour:-missing})" ;; esac
if [ -n "$GATE_PROFILE" ] && [ "$_gate_flavour" != "$GATE_PROFILE" ]; then
    fail "installed kernel flavour $_gate_flavour differs from selected profile $GATE_PROFILE"
fi
_gate_default=$(ncz_kl_default_kver "$_gate_flavour" "$ARCH") || fail "cannot resolve $ARCH $_gate_flavour default KVER"
_gate_other=$(ncz_kl_extra_kver "$_gate_flavour" "$ARCH") || fail "cannot resolve $ARCH $_gate_flavour extra KVER"
for _line_kver in "$_gate_default" "$_gate_other"; do
    _line_ok=1
    if [ "$_p2_ok" = 1 ]; then
        for _path in "/usr/lib/modules/$_line_kver/modules.dep" "/boot/vmlinuz-$_line_kver" "/boot/initrd.img-$_line_kver"; do
            "$DEBUGFS" -R "stat $_path" "$_P2_ROOT" 2>&1 | grep -q '^Inode:' || _line_ok=0
        done
    fi
    if [ -s "$EVIDENCE/installed-refind.conf" ] && ncz_refind_entry_ok "$EVIDENCE/installed-refind.conf" "$_line_kver" "$EVIDENCE/installed-esp-ncz.list"; then :; else _line_ok=0; fi
    if [ "$_line_ok" = 1 ]; then
        echo "  kernel-line $_line_kver: PASS (modules, vmlinuz, initramfs, rEFInd target)"
    else
        echo "  kernel-line $_line_kver: FAIL (missing modules, vmlinuz, initramfs, or rEFInd target)" >&2
        fail "installed kernel line incomplete: $_line_kver"
    fi
done
rm -f "$_P2_ROOT"
if [ "$DEFAULT_KVER" = "$_gate_default" ]; then
    echo "  flavour default $_gate_flavour: PASS ($DEFAULT_KVER booted)"
else
    echo "  flavour default $_gate_flavour: FAIL (booted ${DEFAULT_KVER:-unknown}, expected $_gate_default)" >&2
    fail "KVM boot did not select the flavour default"
fi

# Exercise the selected installed entry on an independent file copy.
ncz_entry_boot() (
    local label="$1" expected="$2" entry="$WORK/$1.conf" raw="$WORK/$1.raw"
    local log="$WORK/$label-boot.log" serial="$WORK/$label-serial.log" rc=0 _wo_start
    trap 'rm -f "$raw"' EXIT
    qemu-img convert -S 4k -O raw "$DISK" "$raw" || exit 1
    ncz_refind_entry_ok "$EVIDENCE/installed-refind.conf" "$expected" \
        "$EVIDENCE/installed-esp-ncz.list" "$label" > "$entry" || exit 1
    if [ "$label" = rescue ]; then
        grep -Fi "root=PARTUUID=$rescue_guid " "$entry" >/dev/null || exit 1
        "$SGDISK" -d "$ROOT_PART" "$raw" || exit 1
    fi
    # The booted release is read from the serial log. The rescue system has no NCZ console banner
    # and the console log level hides "Linux version", so raise it on this test copy of the entry.
    sed -i 's/^\([[:space:]]*options[[:space:]]*"[^"]*\)"/\1 ignore_loglevel"/' "$entry" || exit 1
    grep -q ' ignore_loglevel"' "$entry" || exit 1
    mcopy -o -i "$raw@@$((ESP1_LBA * 512))" "$entry" ::/EFI/BOOT/refind.conf || exit 1
    # Write the copy out to the host disk before the guest starts. qemu-img leaves the whole copy
    # (many GB) dirty in the host page cache, and the guest's first cache flush then waits until
    # the host has written all of it. A btrfs root sends that flush while systemd-remount-fs
    # remounts / (a synchronous commit), and udev starts only after the remount; on a slow work
    # disk the wait passes the 90 s device timeout, the console and ESP units fail, and the entry
    # never offers a login. Pay the write-out here, outside the guest's timeouts.
    _wo_start=$SECONDS
    sync "$raw" || exit 1
    echo "  $label-boot: test copy written out to the work disk in $((SECONDS - _wo_start))s"
    rm -f "$serial" || exit 1
    timeout "$BOOT_TIMEOUT" "$QEMU" \
  -M "$MACHINE" -accel "$ACCEL" -cpu "$CPU" -smp "$SMP" -m "$MEM" \
  -drive if=pflash,format=raw,unit=0,file="$CODE",readonly=on \
  -drive if=pflash,format=raw,unit=1,file="$VARS" \
  -drive file="$raw",if=none,id=targetdisk,format=raw \
  -device "$TARGET_MODEL,drive=targetdisk,bootindex=1" \
  "${BOOT_VIDEO_ARGS[@]}" \
  -netdev user,id=n0,hostfwd=tcp:127.0.0.1:$FWD_SSH_BOOT-:22 -device virtio-net-pci,netdev=n0,romfile= \
  -object rng-random,filename=/dev/urandom,id=rng0 -device virtio-rng-pci,rng=rng0 \
  -serial "file:$serial" \
  -display none -no-reboot \
  > "$log" 2>&1 || rc=$?
    [ "$rc" = 0 ] || [ "$rc" = 124 ] || exit 1
    cat "$serial" >> "$log" || exit 1
    [ "$(ncz_boot_kernel_version "$log")" = "$expected" ] &&
        grep -aqE '[A-Za-z0-9.-]+ login:' "$log" && ! grep -aq 'Kernel panic' "$log"
)
ncz_entry_boot alternate "$_gate_other" || fail "alternate kernel did not reach login"
echo "  alternate-boot kernel: $_gate_other"
if [ "$WANT_RESCUE" = 1 ]; then
    recovery=$(ncz_kl_recovery_kver "$ARCH") || fail "unknown rescue kernel"
    ncz_entry_boot rescue "$recovery" || fail "rescue entry failed without main root"
fi

# First-boot health: the installed system writes `systemctl --failed` to
# /var/log/ncz-first-boot-report.txt 30 s after multi-user.target (97-firstboot-report.sh; images
# before 2026-10-26 named it ncz-first-boot-failed.txt, which is still read as a fallback). Read it
# off the disk phase 2 just booted; any failed unit that is not on the allow-list fails the gate.
{
    echo "  first-boot failed-unit report"
    FBR="$WORK/first-boot-report.txt"; rm -f "$FBR"
    FB_DISK="$WORK/.fb-disk.raw"; FB_ROOT="$WORK/.fb-root.raw"; rm -f "$FB_DISK" "$FB_ROOT"
    if qemu-img convert -S 4k -O raw "$DISK" "$FB_DISK"; then
        FB_P=$(ncz_last_partnum "$FB_DISK"); FB_P="${FB_P:-0}"
        FB_S=$("$SGDISK" -i "$FB_P" "$FB_DISK" | sed -n 's/^First sector:[[:space:]]*\([0-9]\+\).*/\1/p')
        FB_E=$("$SGDISK" -i "$FB_P" "$FB_DISK" | sed -n 's/^Last sector:[[:space:]]*\([0-9]\+\).*/\1/p')
        if ncz_root_evidence "$FB_DISK" "$FB_S" "$FB_E" "$FB_ROOT"; then
            # The guest was stopped by timeout, so its root is usually needs_recovery and debugfs cannot open it
            # until the journal is replayed (lib/guest-ext4.sh). Only the scratch copy is touched.
            if ! ncz_guest_ext4_recover "$FB_ROOT" "$WORK/first-boot-e2fsck.log"; then
                rm -f "$FB_DISK" "$FB_ROOT"
                fail "e2fsck could not recover the installed root filesystem copy, so the first-boot report cannot be read (see $WORK/first-boot-e2fsck.log)"
            fi
            "$DEBUGFS" -R "dump /var/log/ncz-first-boot-report.txt $FBR" "$FB_ROOT" >/dev/null 2>&1 || true
            [ -s "$FBR" ] || "$DEBUGFS" -R "dump /var/log/ncz-first-boot-failed.txt $FBR" "$FB_ROOT" >/dev/null 2>&1 || true
            GHL="$WORK/gpu-health.log"; rm -f "$GHL"
            "$DEBUGFS" -R "dump /var/log/ncz-gpu-health.log $GHL" "$FB_ROOT" >/dev/null 2>&1 || true
            # Out-of-tree modules of the booted kernel, for the static ABI check below.
            MODS="$WORK/installed-modules/$DEFAULT_KVER"; rm -rf "$WORK/installed-modules"
            if [ -n "$DEFAULT_KVER" ]; then
                mkdir -p "$MODS"
                for _md in kernel updates extra; do
                    "$DEBUGFS" -R "rdump /usr/lib/modules/$DEFAULT_KVER/$_md $MODS" "$FB_ROOT" >/dev/null 2>&1 || true
                done
            fi
        fi
    fi
    rm -f "$FB_DISK" "$FB_ROOT"
    if [ ! -s "$FBR" ]; then
        fail "no first-boot report (/var/log/ncz-first-boot-report.txt) on the installed disk -- 97-firstboot-report did not run or the guest did not reach multi-user long enough (BOOT_TIMEOUT=${BOOT_TIMEOUT}s)"
    fi
    # never-software-render: 98-gpu-health ran on first boot. A KVM guest has no hardware GPU, so the expected line is
    # "OK no GPU: software allowed"; "FAIL" means a GPU is present and software rendering is in use.
    if [ ! -s "$GHL" ]; then
        fail "no GPU health log (/var/log/ncz-gpu-health.log) on the installed disk -- 98-gpu-health / ncz-gpu-health.service did not run"
    elif grep  ' FAIL ' "$GHL" >/dev/null; then
        cat "$GHL" >&2; fail "the GPU health check reports software rendering on a machine with a GPU"
    elif grep  'no GPU: software allowed' "$GHL" >/dev/null; then
        echo "    GPU health: no GPU: software allowed (KVM guest has no hardware GPU)"
    elif grep  ' OK hardware GPU' "$GHL" >/dev/null; then
        echo "    GPU health: hardware GPU, no software rendering"
    else
        cat "$GHL" >&2; fail "unrecognized GPU health log"
    fi
    # Out-of-tree module ABI (2026-10-26, O6N r292: three Mali modules with
    # struct module 0x4c0 vs the kernel's 0x500 were refused at load, no GPU,
    # no desktop, while every earlier gate passed).
    #   static:  every .ko under updates/ and extra/ of the booted kernel must
    #            have an in-tree module's this_module size and vermagic;
    #   runtime: the guest's ncz-module-abi-probe (97-firstboot-report.sh)
    #            modprobes each one and the in-tree T2 pair under the real kernel;
    #            any rejection fails.
    if [ -z "$DEFAULT_KVER" ] || [ ! -d "$WORK/installed-modules/$DEFAULT_KVER/kernel" ]; then
        fail "could not read /usr/lib/modules/${DEFAULT_KVER:-<unknown>}/kernel from the installed root -- cannot check the out-of-tree module ABI"
    fi
    # Compare the disk copy with the probe's out-of-tree count. Older probes
    # only counted updates/ and extra/ in their summary.
    _probe_n=$(sed -n 's/^# module-abi-probe-out-of-tree=\([0-9][0-9]*\)$/\1/p' "$FBR" | tail -1)
    if [ -z "$_probe_n" ]; then
        _probe_n=$(sed -n 's/^# module-abi-probe=modules:\([0-9]*\).*/\1/p' "$FBR" | tail -1)
    fi
    _abi_rc=0
    python3 "$SCRIPT_DIR/verify-module-abi.py" --allow-empty --min-count "${_probe_n:-0}" \
        "$WORK/installed-modules/$DEFAULT_KVER" > "$WORK/module-abi.txt" 2>&1 || _abi_rc=$?
    sed 's/^/    /' "$WORK/module-abi.txt"
    rm -rf "$WORK/installed-modules"
    [ "$_abi_rc" = 0 ] \
        || fail "out-of-tree modules on the installed root do not match the booted kernel $DEFAULT_KVER (struct module size or vermagic; see above)"
    # Line format: see verify-module-abi.py --probe-report (a skipped probe fails).
    _abi_rc=0
    python3 "$SCRIPT_DIR/verify-module-abi.py" --probe-report "$FBR" > "$WORK/module-abi-probe.txt" 2>&1 || _abi_rc=$?
    sed 's/^/    /' "$WORK/module-abi-probe.txt"
    [ "$_abi_rc" = 0 ] \
        || fail "the booted kernel refused modules on first boot, or the in-guest probe did not run (ncz-module-abi-probe; see above)"
    ALLOW="$SCRIPT_DIR/first-boot-failed-allowlist.txt"
    WP_RC="$(sed -n 's/^# wallpaper-bing-rc=//p' "$FBR" | tail -1)"
    if [ "$WANT_DESKTOP" = 1 ]; then
        case "$WP_RC" in
            0|75) echo "    wallpaper helper smoke: fetch --if-stale exit $WP_RC (0 = cache fresh/fetched, 75 = offline)" ;;
            "")   fail "the first-boot report has no wallpaper-bing result (ncz-wallpaper-bing missing or the report script did not run it)" ;;
            *)    fail "ncz-wallpaper-bing fetch --if-stale exited $WP_RC in the guest (expected 0 or 75); see the guest's /var/log/ncz-wallpaper-smoke.log" ;;
        esac
    else
        [ -z "$WP_RC" ] || fail "desktop not selected but the wallpaper helper ran on first boot (rc $WP_RC)"
        echo "    no wallpaper helper (desktop not selected)"
    fi
    # >>> pam-vendor-dir-warnings
    # libpam logs "/usr/lib/pam.d is not supported" per user-manager start while /etc/pam.d/systemd-user
    # is missing (post-install/lib/pam-systemd-user.sh). The guest report counts them; none are allowed.
    PAM_W="$(sed -n 's/^# pam-vendor-dir-warnings=//p' "$FBR" | tail -1)"
    case "$PAM_W" in
        0)  echo "    PAM: libpam logged no 'usr/lib/pam.d is not supported' warning on first boot" ;;
        "") fail "the first-boot report has no pam-vendor-dir-warnings count (stale ncz-boot-fixes package, or journalctl missing in the guest)" ;;
        *)  fail "libpam logged 'usr/lib/pam.d is not supported' $PAM_W time(s) on first boot: /etc/pam.d/systemd-user is missing (post-install/58-boot-hygiene.sh, lib/pam-systemd-user.sh)" ;;
    esac
    # <<< pam-vendor-dir-warnings
    # What the first boot reached, against the options (97-firstboot-report.sh).
    FB_TARGET="$(sed -n 's/^# default-target=//p' "$FBR" | tail -1)"
    FB_GREETD="$(sed -n 's/^# greetd=//p' "$FBR" | tail -1)"
    FB_GETTY1="$(sed -n 's/^# getty-tty1=//p' "$FBR" | tail -1)"
    if [ "$WANT_DESKTOP" = 1 ]; then
        [ "$FB_TARGET" = graphical.target ] || fail "desktop selected but the default target is '${FB_TARGET:-unreported}', not graphical.target"
        case "$ARCH:$FB_GREETD" in
            *:active) echo "    first boot: graphical.target, greeter (greetd) active" ;;
            # The arm64 guest has virtio-gpu and no Mali: the Singularity greeter
            # cannot start there and greetd keeps restarting it. Enabled and
            # retrying is what this guest can show; real Sky1 boards run it.
            arm64:activating) echo "    first boot: graphical.target, greetd enabled and restarting its greeter (arm64 guest: no Mali GPU)" ;;
            # 2026-10-27: with no Mali the arm64 guest can also end up with greetd
            # stopped outright (its DRM condition skips the unit). That is
            # acceptable ONLY when the scanout gate handed tty1 to a text login:
            # a desktop that boots to no console at all is not.
            arm64:inactive)
                # 2026-10-28: on this guest the reachable console is the SERIAL
                # one (kernel cmdline console=ttyAMA0,tty0), so a login prompt on
                # ttyAMA0 with getty@tty1 inactive is a reachable machine, not a
                # black screen - the earlier criterion failed two good builds.
                # Evidence, not assumption: the boot log must actually show a
                # login prompt from this boot.
                if [ "$FB_GETTY1" = active ]; then
                    echo "    first boot: graphical.target, greetd inactive (arm64 guest: no Mali GPU) and a text login on tty1"
                elif grep -aE '^[A-Za-z0-9._-]+ login: *$' "$BLOG" 2>/dev/null >/dev/null; then
                    echo "    first boot: graphical.target, greetd inactive (arm64 guest: no Mali GPU) and a serial login prompt on the console"
                else
                    fail "desktop selected, greetd inactive and no login prompt on any console (first boot is unreachable)"
                fi ;;
            *) fail "desktop selected but greetd is '${FB_GREETD:-unreported}' on first boot (no greeter)" ;;
        esac
    else
        [ "$FB_TARGET" = multi-user.target ] || fail "desktop not selected but the default target is '${FB_TARGET:-unreported}', not multi-user.target"
        [ "$FB_GREETD" != active ] || fail "desktop not selected but greetd is active"
        echo "    first boot: multi-user.target, console login"
    fi
    # The PROFILE's own first-boot expectation, on top of the component
    # expectation above. A converged install answers the profile dialog, so
    # the profile decides what the first boot must reach:
    #   desktop  a graphical session (the greeter)
    #   server   a console login on the default target
    if [ -n "$GATE_PROFILE" ]; then
        case "$GATE_PROFILE" in
            desktop)
                [ "$FB_TARGET" = "$PROFILE_FIRST_BOOT" ] \
                    || fail "profile gate: the $GATE_PROFILE profile booted to '${FB_TARGET:-unreported}', not $PROFILE_FIRST_BOOT"
                echo "    profile gate: the $GATE_PROFILE profile reached $PROFILE_FIRST_BOOT" ;;
            server)
                [ "$FB_TARGET" = "$PROFILE_FIRST_BOOT" ] \
                    || fail "profile gate: the $GATE_PROFILE profile booted to '${FB_TARGET:-unreported}', not $PROFILE_FIRST_BOOT"
                [ "$FB_GREETD" != active ] \
                    || fail "profile gate: the $GATE_PROFILE profile booted a greeter (the server profile has no greeter)"
                # A console login, not just a target: the boot log must show
                # the login prompt the serial console printed.
                ncz_boot_has_login_prompt "$BLOG" \
                    || fail "profile gate: the $GATE_PROFILE profile never offered a console login prompt (see $BLOG)"
                echo "    profile gate: the $GATE_PROFILE profile reached $PROFILE_FIRST_BOOT and a console login" ;;
        esac
    fi
    FAILED_UNITS="$(grep -vE '^#|^[[:space:]]*$' "$FBR" | awk '{print $1}' | sed 's/^[^A-Za-z0-9_@.-]*//' | sort -u || true)"  # grep exits 1 when NO unit failed; under pipefail+set -e that ended the gate silently on amd64
    BAD=""
    for u in $FAILED_UNITS; do
        if [ -f "$ALLOW" ] && grep -vE '^#|^[[:space:]]*$' "$ALLOW" | awk '{print $1}' | grep >/dev/null -xF "$u"; then
            echo "    failed (allowed): $u"
        else
            BAD="$BAD $u"
        fi
    done
    if [ -n "$BAD" ]; then
        cat "$FBR" >&2
        fail "units failed on the installed system's first boot:$BAD (fix them, or add to build/first-boot-failed-allowlist.txt with the reason)"
    fi
    echo "    no unexpected failed units on first boot ($(echo "$FAILED_UNITS" | grep -c . || true) allowed)"
}

# Installer console UI: the dialogs the operator reads must be branded and clean, and the screen must never go blank
# after the component dialog (build/kvm-installer-ui-check.sh; needs pyte). A regression here fails the image.
echo
echo "  installer console UI check ($ARCH)"
if [ "${NCZ_GATE_UI_CHECK:-1}" = 0 ]; then
    echo "    skipped for this option set (NCZ_GATE_UI_CHECK=0): the UI check does not depend on the options and runs in the full-option gate"
elif [ "${NCZ_SKIP_UI_CHECK:-0}" = 1 ]; then
    echo "    SKIPPED by NCZ_SKIP_UI_CHECK=1 (not for shipping images)"
elif [ -x "$SCRIPT_DIR/kvm-installer-ui-check.sh" ]; then
    # A server run judges the Magnetar Server screens (no component dialog, "Magnetar Server" in every title, no "Cygnus").
    _ui_variant=desktop; [ "$NCZ_GATE_SERVER${NCZ_GATE_SERVER_MEDIUM:-0}" = 00 ] || _ui_variant=server
    _ui_image="$IMG"
    NCZ_UI_CHECK_VARIANT=$_ui_variant bash "$SCRIPT_DIR/kvm-installer-ui-check.sh" "$_ui_image" "$ARCH" "$WORK/ui-check" 2>&1 | sed 's/^/    /'
    [ "${PIPESTATUS[0]}" = 0 ] || fail "the installer console UI check failed (see $WORK/ui-check): chatter over the dialogs, an unbranded dialog, or a blank screen after the component dialog"
else
    fail "build/kvm-installer-ui-check.sh is missing"
fi

echo
echo "GATE PASS (phase 1+2): $(basename "$IMG") installs and boots (options: $GATE_COMPONENTS)"
echo "WORK=$WORK DISK=$DISK VARS=$VARS CODE=$CODE"
