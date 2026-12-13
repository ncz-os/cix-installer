#!/bin/bash

# ----------------------------------------------------------------------
# efi=noruntime is an MS-R1 firmware workaround, NOT a Sky1-wide one.
#
# Gate it on the actual board. MS-R1's EFI runtime services are buggy, but
# every other Sky1 target (Radxa Orion O6/O6N, Orange Pi 6 / 6 Plus) needs
# EFI runtime ENABLED or it boots with no RTC at all: those boards' RTCs are
# firmware-owned and reachable only through UEFI GetTime/SetTime. On O6N the
# clock sits behind ACPI Device (ERTC), _HID "ERTC0000", _STA = Zero (so Linux
# never enumerates it), bit-banging a Cadence I2C at 0x04040000 that is not
# among the buses exposed to Linux. CONFIG_RTC_DRV_EFI=y is built in, but
# drivers/firmware/efi/efi.c registers the "rtc-efi" platform device only when
# efi_rt_services_supported(EFI_RT_SUPPORTED_TIME_SERVICES) is true -- which
# efi=noruntime makes false. Metal-verified on O6N (7.2.0-rc6 and 7.0.12 at
# the time): /dev/rtc0 appears, driver rtc-efi, hctosys=1, clean boot.
#
# Gate on the board, not the kernel version: the board firmware, not the
# kernel, decides whether EFI runtime is safe.
#
# Fail-safe: if DMI is unreadable we cannot prove we are NOT on an MS-R1, so
# emit the workaround and favour a bootable system over a working clock.
# ----------------------------------------------------------------------
# NOTE: duplicated verbatim in build/70-bootloader.sh and
# build/build-kernel-debs.sh. KEEP BOTH COPIES IN SYNC.
#
# Why not a sourced library: both copies execute ON THE TARGET, detached from
# this repo -- the build-kernel-debs.sh copy is emitted inside a quoted heredoc
# into the standalone /usr/lib/cixmini/cixmini-update-bootloader. A shared
# library would therefore need its own packaging and delivery path, and a
# stale-or-missing copy of THAT is exactly the failure mode that already bit us
# once with the rEFInd generator. Self-contained duplication trades DRY for a
# delivery path that cannot silently go stale.
ncz_efi_rt_workaround() {
    local pn vendor
    pn=$(cat /sys/class/dmi/id/product_name 2>/dev/null || true)
    vendor=$(cat /sys/class/dmi/id/sys_vendor 2>/dev/null || true)
    if [ -z "$pn" ] && [ -z "$vendor" ]; then
        # No DMI: a chroot or build context with /sys unmounted. We cannot prove
        # we are not on an MS-R1, so fail safe -- but say so, because on an O6/O6N
        # this costs the RTC until the on-target run corrects it.
        echo "ncz_efi_rt_workaround: DMI unreadable (/sys not mounted?); assuming MS-R1" >&2
        echo "efi=noruntime"; return
    fi
    # Known-good boards first: these need EFI runtime for their RTC, and the
    # allow-list must win over the vendor fallback below so an odd/shared
    # vendor string can never take the RTC away from them.
    case "$pn" in
        *"Orion O6"*|*"Orange Pi 6"*|*"OrangePi 6"*) echo ""; return ;;
    esac
    case "$vendor" in
        *Radxa*|*Xunlong*) echo ""; return ;;
    esac
    case "$pn" in
        MS-R1*) echo "efi=noruntime"; return ;;
    esac
    case "$vendor" in
        *"Micro Computer (HK)"*) echo "efi=noruntime"; return ;;
    esac
    echo ""
}
EFI_RT_WORKAROUND="$(ncz_efi_rt_workaround)"
# 70-bootloader.sh — legacy Sky1 systemd-boot install + loader entries (the
# shipped installer uses rEFInd via post-install/70-bootloader.sh; this copy is
# kept in sync for its MS-R1 efi=noruntime gating).
#
# TWO kernel lines on every image (assets/kernel/KERNEL-LINES, read through
# build/lib/kernel-lines.sh — no KVER or flavour default is encoded here):
#   * the flavour default (Desktop = the 7.4 line, Server = the 7.3.5 line),
#   * the other line as an extra entry labelled from the contract
#     ("Stable" on desktop, "Edge" on server — a boot-menu label only, never
#     an apt channel),
#   * rescue and the recovery-partition entry pinned to RECOVERY_LINE
#     (7.3.5), independent of the installed defaults.
#
# Flavour comes from /etc/ncz/flavour (one line: desktop|server, written by
# post-install/48-server-variant.sh); absent or unreadable -> desktop.
#
# Loader entries:
#   1. cixmini-default.conf   (flavour default kernel)
#   2. cixmini-stable.conf / cixmini-edge.conf  (the other line, per flavour)
#   3. cixmini-safe.conf      (secondary kernel, accelerators blacklisted)
#   4. cixmini-console.conf   (default kernel, multi-user.target)
#   5. cixmini-rescue.conf    (RECOVERY kernel, rescue.target)
#   6. cixmini-recovery.conf  (RECOVERY kernel, NCZRESCUE partition; only
#                              when 72-rescue-partition.sh left RESCUE_READY)
#
# Refresh independence: an existing cixmini-rescue.conf / cixmini-recovery.conf
# and every kernel they reference are preserved BYTE-FOR-BYTE across a re-run
# (the systemd-boot analogue of the rEFInd refresh's rescue carry-forward).
# They are written fresh only when absent. The recovery kernel on the ESP is
# never overwritten while a preserved rescue/recovery entry pins it; with no
# preserved entry (a fresh install, even onto a reused ESP) it is wiped and
# re-staged from /boot like any other kernel.
#
# CRITICAL: systemd-boot's loader entry parser does NOT support
# backslash line-continuation — every line MUST be standalone. Earlier
# version tried multi-line `options \` and bootctl silently dropped
# half the cmdline.
set -euo pipefail

echo "[70] systemd-boot bootloader (NCZ two-line kernel menu)"

INSTALLER_META=/usr/local/lib/cix-installer

BUILD_VERSION="(unknown)"
[ -f "$INSTALLER_META/BUILD_VERSION" ] && BUILD_VERSION=$(cat "$INSTALLER_META/BUILD_VERSION" 2>/dev/null || true)

echo "  BUILD_VERSION=$BUILD_VERSION"

# ----------------------------------------------------------------------
# Install systemd-boot + efibootmgr
# ----------------------------------------------------------------------
# M9 audit (2026-11-06): this installs from the chroot's own apt sources, which the build
# pins to the substrate snapshot - it is not a live fetch. What it DID do was swallow its
# own failure with `|| true` and then only check bootctl, while efibootmgr is used ~280
# lines later to write the boot entries; a partial install therefore surfaced as a confusing
# failure at the end of the hook instead of here. apt-get install of an already-installed
# package exits 0, so the `|| true` was never needed for idempotence.
DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
    systemd-boot efibootmgr \
    || { echo "ERROR: cannot install systemd-boot/efibootmgr from the pinned sources; refusing to continue to the ESP step" >&2; exit 1; }

command -v bootctl >/dev/null || { echo "ERROR: bootctl not installed"; exit 1; }
command -v efibootmgr >/dev/null \
    || { echo "ERROR: efibootmgr not installed, but the boot entries are written with it later in this hook"; exit 1; }

# Validate /boot/efi is actually mounted as the ESP — without this, a
# missing ESP mount (e.g. preseed partman edge case) would let
# `bootctl install` write loader files into a plain directory on the
# rootfs, then we'd write entries that go nowhere, and the disk would
# boot to nothing. Fail fast with clear diagnostics.
if ! findmnt -no FSTYPE /boot/efi >/dev/null 2>&1; then
    echo "ERROR: /boot/efi is not mounted — cannot install systemd-boot."
    echo "  findmnt /boot/efi → not found"
    echo "  block devices:"
    lsblk 2>&1 | head -10 || true
    echo "  fstab entry for /boot/efi:"
    grep -E "/boot/efi" /etc/fstab 2>&1 || echo "  (no /boot/efi entry)"
    exit 1
fi
ESP_FSTYPE=$(findmnt -no FSTYPE /boot/efi)
if [ "$ESP_FSTYPE" != "vfat" ]; then
    echo "ERROR: /boot/efi is mounted as $ESP_FSTYPE, expected vfat (FAT32 ESP)."
    exit 1
fi
echo "  /boot/efi is mounted (vfat) — proceeding with systemd-boot install"

# Two-stage install — first try without efivar registration (works in
# chroot / QEMU without RW efivarfs), fall back to default if that
# rejects. If BOTH fail, that's a hard error; without bootctl install,
# /boot/efi/EFI/systemd/systemd-bootaa64.efi won't be on the ESP and
# anything we write under loader/ goes nowhere.
if ! bootctl install --esp-path=/boot/efi --no-variables 2>&1; then
    echo "  --no-variables install failed; retrying with efivar reg"
    if ! bootctl install --esp-path=/boot/efi 2>&1; then
        echo "ERROR: both bootctl install attempts failed."
        echo "  Check /boot/efi mount + writability + /sys/firmware/efi/efivars."
        exit 1
    fi
fi
# Verify the systemd-boot binary actually landed on the ESP
if [ ! -f /boot/efi/EFI/systemd/systemd-bootaa64.efi ]; then
    echo "ERROR: bootctl install reported success but"
    echo "       /boot/efi/EFI/systemd/systemd-bootaa64.efi is missing."
    ls -la /boot/efi/EFI/ 2>&1 | head -10 || true
    exit 1
fi
echo "  systemd-bootaa64.efi present on ESP"

# --- BEGIN sky1 loader entries (two kernel lines) ---
# Everything between the BEGIN/END markers is the entry generator. It is
# extracted verbatim by build/test-sky1-boot-entries.sh and run against a
# sandbox ESP (no apt/bootctl/efibootmgr in here), so keep it self-contained:
# it may use INSTALLER_META, BUILD_VERSION and EFI_RT_WORKAROUND from above
# plus the contract accessors it sources itself.

# ----------------------------------------------------------------------
# The two-line contract. Versions, flavour defaults, extra-entry labels and
# the recovery pin come ONLY from assets/kernel/KERNEL-LINES via the
# ncz_kl_* accessors. In the repo the library sits next to this script; on
# the target the payload stages it under the installer meta directory.
# ----------------------------------------------------------------------
KL_LIB="${NCZ_KERNEL_LINES_LIB:-}"
if [ -z "$KL_LIB" ]; then
    for _c in "$(dirname "$0")/lib/kernel-lines.sh" "$INSTALLER_META/build/lib/kernel-lines.sh"; do
        if [ -r "$_c" ]; then KL_LIB="$_c"; break; fi
    done
fi
[ -n "$KL_LIB" ] || { echo "ERROR: build/lib/kernel-lines.sh not found (repo or $INSTALLER_META/build/lib)" >&2; exit 1; }
# shellcheck source=/dev/null
. "$KL_LIB"
# The library resolves the contract relative to its own location; when only
# the staged target copy exists, point it there explicitly.
if [ -z "${NCZ_KERNEL_LINES_FILE:-}" ] && [ ! -r "$(dirname "$0")/../assets/kernel/KERNEL-LINES" ] \
    && [ -r "$INSTALLER_META/assets/kernel/KERNEL-LINES" ]; then
    export NCZ_KERNEL_LINES_FILE="$INSTALLER_META/assets/kernel/KERNEL-LINES"
fi
ncz_kl_validate || { echo "ERROR: KERNEL-LINES contract failed validation — refusing to write a boot menu" >&2; exit 1; }

# ----------------------------------------------------------------------
# Flavour: /etc/ncz/flavour (one line: desktop|server). Absent -> desktop.
# NCZ_FLAVOUR_FILE is the test seam for the path.
# ----------------------------------------------------------------------
FLAVOUR_FILE="${NCZ_FLAVOUR_FILE:-/etc/ncz/flavour}"
FLAVOUR=desktop
if [ -r "$FLAVOUR_FILE" ]; then
    _f=$(tr -d ' \t\r\n' < "$FLAVOUR_FILE" 2>/dev/null || true)
    case "$_f" in
        desktop|server) FLAVOUR="$_f" ;;
        *) echo "  WARN: $FLAVOUR_FILE says '$_f' (want desktop|server) — falling back to desktop" >&2 ;;
    esac
else
    echo "  no $FLAVOUR_FILE — flavour defaults to desktop"
fi

DEFAULT_KVER=$(ncz_kl_default_kver "$FLAVOUR" arm64) || exit 1
EXTRA_LINE=$(ncz_kl_extra_line "$FLAVOUR") || exit 1
EXTRA_KVER=$(ncz_kl_extra_kver "$FLAVOUR" arm64) || exit 1
EXTRA_LABEL=$(ncz_kl_extra_label "$FLAVOUR") || exit 1
RECOVERY_KVER=$(ncz_kl_recovery_kver arm64) || exit 1
# The extra entry id is keyed by the contract's EXTRA_LINE (not by flavour):
# cixmini-stable when the extra line is stable, cixmini-edge when it is next.
# "edge" here is only a menu id; the human-readable label comes from the
# contract's EXTRA_LABEL (used in the entry titles below), never an apt channel.
# This single case is exhaustive: it produces ONLY the two known-safe ids —
# which are disjoint from every reserved id (cixmini-default, -safe, -console,
# -rescue, -recovery), so the extra entry can never overwrite a static entry —
# and refuses any other line before any write happens.
case "$EXTRA_LINE" in
    stable) EXTRA_ENTRY=cixmini-stable ;;
    next)   EXTRA_ENTRY=cixmini-edge ;;
    *) echo "ERROR: unknown extra line '$EXTRA_LINE' (want stable|next)" >&2; exit 1 ;;
esac
echo "  flavour=$FLAVOUR default=$DEFAULT_KVER extra=$EXTRA_KVER ($EXTRA_LABEL) recovery=$RECOVERY_KVER"

# ----------------------------------------------------------------------
# WIPE STALE ESP STATE before writing fresh entries — EXCEPT the pinned
# rescue/recovery state.
#
# Every prior install accumulated loader entry .conf files and vmlinuz
# copies on the ESP. systemd-boot reads ALL *.conf files in
# /boot/efi/loader/entries/ — leftover entries from older installs show up
# alongside the new ones and confuse default selection. Wipe everything we
# own, but carry the rescue/recovery entries and every kernel they reference
# forward byte-for-byte: recovery is pinned to RECOVERY_LINE and a normal
# refresh must never move it (same rule as the rEFInd ESP refresh).
# ----------------------------------------------------------------------
mkdir -p /boot/efi/loader/entries
RESCUE_CONF=/boot/efi/loader/entries/cixmini-rescue.conf
RECOVERY_CONF=/boot/efi/loader/entries/cixmini-recovery.conf
RESCUE_KEPT=0
RECOVERY_KEPT=0
[ -f "$RESCUE_CONF" ] && RESCUE_KEPT=1
[ -f "$RECOVERY_CONF" ] && RECOVERY_KEPT=1
# Kernels AND initrds referenced by preserved entries survive the wipe
# alongside the recovery pin itself. Seed the list with the recovery kernel AND
# its initrd ONLY while a rescue/recovery entry is actually preserved: that pin
# is what makes them immutable. With no preserved entry (a fresh install, even
# onto a reused ESP) nothing pins the recovery kernel, so an orphaned stale ESP
# copy must be wiped and re-staged from /boot like any other kernel — keeping it
# would boot the previous image's kernel, and on server (DEFAULT_KVER ==
# RECOVERY_KVER) a stale ESP copy would even mask a missing /boot default
# kernel and skip the fatal DEFAULT_AVAILABLE guard below. Then read the
# linux/initrd paths out of the preserved entries' CONTENT. Both the recorded
# names and the wipe candidates are reduced to their BASENAME (everything after
# the last '/'), so absolute (/boot/efi/...), root-relative (/vmlinuz-...) and
# bare names all compare identically. Names are stored one per line and matched
# with grep -Fxq (fixed-string, WHOLE-line), so a name that is a prefix/suffix
# of another can never be confused.
KEPT_FILES=""
if [ "$RESCUE_KEPT" = "1" ] || [ "$RECOVERY_KEPT" = "1" ]; then
    KEPT_FILES="vmlinuz-$RECOVERY_KVER
initrd.img-$RECOVERY_KVER"
fi
for _e in "$RESCUE_CONF" "$RECOVERY_CONF"; do
    [ -f "$_e" ] || continue
    while IFS= read -r _p; do
        _p="${_p//$'\r'/}"            # tolerate CRLF line endings
        [ -n "$_p" ] || continue
        _b="${_p##*/}"                # basename: same identifier the wipe uses
        # Only a plain kernel/initrd file name is preservable; reject empty,
        # dot/dot-dot and any character outside the safe set (no path tricks).
        case "$_b" in
            ''|.|..|*[!A-Za-z0-9._+-]*) continue ;;
        esac
        case "$_b" in
            vmlinuz-*|initrd*) ;;
            *) continue ;;
        esac
        KEPT_FILES="$KEPT_FILES
$_b"
    done < <(awk '$1=="linux" || $1=="initrd" {print $2}' "$_e")
done
echo "  wiping stale ESP entries + kernel/initrd images (rescue/recovery preserved)..."
for _e in /boot/efi/loader/entries/*.conf; do
    [ -f "$_e" ] || continue
    case "${_e##*/}" in
        cixmini-rescue.conf|cixmini-recovery.conf) continue ;;
    esac
    rm -f -- "$_e"
done
# A non-matching glob stays literal; the -f test drops it (no nullglob needed).
# An empty preservation list is EXPECTED when no rescue/recovery entry is
# preserved (fresh install): nothing is pinned, so wipe everything we own and
# re-stage from /boot. Fail safe only when an entry IS preserved but no kernel
# name could be read from it — then we cannot identify what it needs, so skip
# the wipe instead.
if [ -z "$KEPT_FILES" ] && { [ "$RESCUE_KEPT" = "1" ] || [ "$RECOVERY_KEPT" = "1" ]; }; then
    echo "  WARN: preserved entry references no kernel — skipping kernel/initrd wipe" >&2
else
    for _k in /boot/efi/vmlinuz-* /boot/efi/initrd*; do
        [ -f "$_k" ] || continue
        _b="${_k##*/}"
        if printf '%s\n' "$KEPT_FILES" | grep -Fxq -- "$_b"; then
            continue
        fi
        rm -f -- "$_k"
    done
fi
# Some installs put kernels in /boot/efi/EFI/Linux/ via systemd-boot's
# automatic discovery. Wipe those too.
rm -f /boot/efi/EFI/Linux/*.efi 2>/dev/null
echo "  ESP wiped — about to write fresh kernel entries"

# ----------------------------------------------------------------------
# loader.conf (rewritten below once the component answer is known)
# ----------------------------------------------------------------------
cat > /boot/efi/loader/loader.conf <<'EOF'
default cixmini-default
timeout 5
console-mode auto
editor yes
EOF

# ----------------------------------------------------------------------
# Discover root partition by PARTUUID
# ----------------------------------------------------------------------
ROOT_PARTUUID=$(blkid -s PARTUUID -o value "$(findmnt -no SOURCE /)")
echo "  root PARTUUID=$ROOT_PARTUUID"

# ----------------------------------------------------------------------
# Cmdline (MartJohnson 2026-04-30 working set for MS-R1)
#
#   loglevel=4                          — visible kernel msgs through boot
#   console=tty0 console=ttyAMA2,115200 — HDMI primary + serial mirror
#   $EFI_RT_WORKAROUND                  — efi=noruntime on MS-R1 only (see helper at top)
#   acpi=force                          — bypass DSDT preference checks
#   arm-smmu-v3.disable_bypass=0        — SMMUv3 IORT compatibility
#   audit_backlog_limit=8192            — early-boot audit subsystem doesn't drop msgs
#   clk_ignore_unused                   — Cix Sky1 SCMI requires this
#   keep_bootcon                        — early console persists through handoff
#   panic=30                            — 30s grace before reboot on panic
#
# NPU is config-disabled in MartJohnson configs (CONFIG_ARMCHINA_NPU=n)
# so cmdline module_blacklist=armchina_npu is unnecessary. We don't
# add module blacklists here — the configs already disable everything
# that would cause boot trouble on MS-R1.
# ----------------------------------------------------------------------
MARTJOHNSON_CMDLINE="loglevel=4 console=tty0 console=ttyAMA2,115200 $EFI_RT_WORKAROUND acpi=force arm-smmu-v3.disable_bypass=0 audit_backlog_limit=8192 clk_ignore_unused keep_bootcon panic=30 module_blacklist=typec_rts5453,rts5453 video=DP-4:1920x1080@60e"

# Optional splash cmdline flags (legacy; native singularity-boot-splash is a
# systemd/KMS service, not cmdline-driven — this stays empty unless a file exists)
SPLASH=""
[ -f /etc/kernel/cmdline.d/10-splash.conf ] && SPLASH=$(cat /etc/kernel/cmdline.d/10-splash.conf)

ROOT_OPTS="root=PARTUUID=$ROOT_PARTUUID rootwait rootfstype=ext4 rw"

# ----------------------------------------------------------------------
# Stage kernels onto ESP — systemd-boot reads /boot/efi by default.
#
# An ESP copy that survived the wipe (the recovery pin, or a kernel a
# preserved rescue/recovery entry references) is kept byte-for-byte and
# never overwritten. Otherwise the kernel is staged from /boot. The
# flavour default MUST be present; a missing extra or recovery kernel
# skips only its own entry (loud warning), it does not fail the hook.
# ----------------------------------------------------------------------
ncz_stage_sky1_kernel() { # KVER -> 0 available on ESP, 1 missing everywhere
    local kver="$1"
    # A NON-EMPTY ESP kernel is kept byte-for-byte: that is what makes the
    # rescue/recovery pin independent of a normal refresh. A zero-byte stub
    # (left behind by an interrupted copy) is not a valid kernel — -s fails, so
    # we fall through and re-stage it from /boot rather than leave an entry
    # pointing at an empty file.
    if [ -s "/boot/efi/vmlinuz-$kver" ]; then
        echo "  vmlinuz-$kver already on ESP — kept byte-for-byte"
        return 0
    fi
    if [ -f "/boot/vmlinuz-$kver" ]; then
        local tmp="/boot/efi/.vmlinuz-$kver.$$"
        if ! install -m 0644 "/boot/vmlinuz-$kver" "$tmp"; then
            rm -f -- "$tmp" || true
            echo "ERROR: failed to stage /boot/vmlinuz-$kver on the ESP" >&2
            return 2
        fi
        if ! mv -f -- "$tmp" "/boot/efi/vmlinuz-$kver"; then
            rm -f -- "$tmp" || true
            echo "ERROR: failed to publish vmlinuz-$kver on the ESP" >&2
            return 2
        fi
        echo "  staged /boot/efi/vmlinuz-$kver"
        return 0
    fi
    return 1
}

RECOVERY_AVAILABLE=0
DEFAULT_AVAILABLE=0
EXTRA_AVAILABLE=0
if ncz_stage_sky1_kernel "$RECOVERY_KVER"; then
    RECOVERY_AVAILABLE=1
else
    _stage_rc=$?
    [ "$_stage_rc" -eq 1 ] || exit "$_stage_rc"
fi
if ncz_stage_sky1_kernel "$DEFAULT_KVER"; then
    DEFAULT_AVAILABLE=1
else
    _stage_rc=$?
    [ "$_stage_rc" -eq 1 ] || exit "$_stage_rc"
fi
if ncz_stage_sky1_kernel "$EXTRA_KVER"; then
    EXTRA_AVAILABLE=1
else
    _stage_rc=$?
    [ "$_stage_rc" -eq 1 ] || exit "$_stage_rc"
fi

if [ "$DEFAULT_AVAILABLE" != "1" ]; then
    echo "ERROR: default NCZ kernel $DEFAULT_KVER not installed — system is unbootable."
    echo "       Check the kernel install hook log for failures."
    exit 1
fi
if [ "$EXTRA_AVAILABLE" != "1" ]; then
    echo "  WARN: /boot/vmlinuz-$EXTRA_KVER missing — the $EXTRA_LABEL entry will be SKIPPED"
fi
if [ "$RECOVERY_AVAILABLE" != "1" ]; then
    echo "  WARN: recovery kernel $RECOVERY_KVER missing — rescue/recovery entries will be SKIPPED"
fi

# ----------------------------------------------------------------------
# Entry — cixmini-default.conf (the flavour default kernel)
# ----------------------------------------------------------------------
DEFAULT_OPTIONS="$ROOT_OPTS $MARTJOHNSON_CMDLINE"
[ -n "$SPLASH" ] && DEFAULT_OPTIONS="$DEFAULT_OPTIONS $SPLASH"

# sort-key 0-default keeps the flavour default at the top of the menu.
cat > /boot/efi/loader/entries/cixmini-default.conf <<EOF
title   NCZ-OS (Sky1) — kernel $DEFAULT_KVER [default] — $BUILD_VERSION
sort-key 0-default
version $DEFAULT_KVER
linux   /vmlinuz-$DEFAULT_KVER
options $DEFAULT_OPTIONS
EOF
echo "  wrote cixmini-default.conf (default, sort-key 0-default)"

# ----------------------------------------------------------------------
# Entry — the other line (Stable on desktop, Edge on server). The label and
# the kernel both come from the contract; this is a boot-menu label only.
# ----------------------------------------------------------------------
if [ "$EXTRA_AVAILABLE" = "1" ]; then
    EXTRA_OPTIONS="$ROOT_OPTS $MARTJOHNSON_CMDLINE"
    [ -n "$SPLASH" ] && EXTRA_OPTIONS="$EXTRA_OPTIONS $SPLASH"

    cat > "/boot/efi/loader/entries/$EXTRA_ENTRY.conf" <<EOF
title   NCZ-OS (Sky1) — kernel $EXTRA_KVER [$EXTRA_LABEL] — $BUILD_VERSION
sort-key 1-$EXTRA_LINE
version $EXTRA_KVER
linux   /vmlinuz-$EXTRA_KVER
options $EXTRA_OPTIONS
EOF
    echo "  wrote $EXTRA_ENTRY.conf ($EXTRA_LABEL, sort-key 1-$EXTRA_LINE)"
fi

# ----------------------------------------------------------------------
# Entry — cixmini-safe.conf (secondary line, accelerators blacklisted)
#
# A known-good FALLBACK that is deliberately a DIFFERENT kernel from the
# flavour default: it boots the secondary/extra line (the former "next/edge"
# kernel — Stable on desktop, Edge on server) with the heavy Sky1 accelerator /
# display / audio / codec drivers module_blacklisted (the usual culprits for
# boot hangs: NPU, GPU, the Sky1 DPU/DP, VPUs, DSP, HDA/SOF audio). With no KMS
# driver bound, video falls back to the UEFI framebuffer (efifb/simplefb via
# SYSFB); networking, storage and filesystem drivers load normally. Because it
# is the OTHER line, a wedged default kernel does not take the safe path down
# with it. The kernel already lives on the ESP for the extra entry, so this
# costs no extra space. Written only when that secondary kernel is available;
# if it is missing the entry is skipped (never point a fallback at a missing
# kernel). The flavour-default kernel's own graphics-safe variant is covered by
# the pinned rescue/recovery entries below.
# ----------------------------------------------------------------------
if [ "$EXTRA_AVAILABLE" = "1" ]; then
    # Module names normalize '-' to '_'. Keep networking/fb/fs OUT of this list.
    SAFE_BLACKLIST="armchina_npu,amphion_vpu,hantro_vpu,wave5,panthor,panfrost,mali_dp,sky1_drm,trilin_dpsub,cix_dsp,cix_dsp_rproc,snd_hda_cix_ipbloq,snd_sof_cix_common,snd_sof_cix_sky1"
    # The base cmdline already carries a module_blacklist= (typec). The kernel
    # honors only ONE module_blacklist= (last wins), so MERGE our list into the
    # existing param rather than appending a second one.
    if [[ "$MARTJOHNSON_CMDLINE" == *module_blacklist=* ]]; then
        SAFE_CMDLINE="${MARTJOHNSON_CMDLINE/module_blacklist=/module_blacklist=$SAFE_BLACKLIST,}"
    else
        SAFE_CMDLINE="$MARTJOHNSON_CMDLINE module_blacklist=$SAFE_BLACKLIST"
    fi
    SAFE_OPTIONS="$ROOT_OPTS $SAFE_CMDLINE nomodeset"

    cat > /boot/efi/loader/entries/cixmini-safe.conf <<EOF
title   SAFE graphics (Sky1) — kernel $EXTRA_KVER [$EXTRA_LABEL, accelerators disabled] — $BUILD_VERSION
sort-key 2-safe
version $EXTRA_KVER
linux   /vmlinuz-$EXTRA_KVER
options $SAFE_OPTIONS
EOF
    echo "  wrote cixmini-safe.conf (sort-key 2-safe, $EXTRA_LABEL kernel, blacklist=$SAFE_BLACKLIST)"
else
    echo "  WARN: secondary kernel $EXTRA_KVER missing — cixmini-safe.conf SKIPPED"
fi

# ----------------------------------------------------------------------
# Entry — cixmini-console.conf (flavour-default image, no GUI)
#
# multi-user.target (not rescue.target): full multi-user boot with networking
# and all services, just no display manager. rescue.target below is a different
# thing -- single-user recovery with services down. Boots the flavour-default
# kernel (guaranteed present: a missing default is fatal above).
# ----------------------------------------------------------------------
if [ "$DEFAULT_AVAILABLE" = "1" ]; then
    CONSOLE_OPTIONS="$ROOT_OPTS $MARTJOHNSON_CMDLINE systemd.unit=multi-user.target"

    cat > /boot/efi/loader/entries/cixmini-console.conf <<EOF
title   NCZ-OS console (Sky1) — kernel $DEFAULT_KVER, no desktop — $BUILD_VERSION
sort-key 3-console
version $DEFAULT_KVER
linux   /vmlinuz-$DEFAULT_KVER
options $CONSOLE_OPTIONS
EOF
    echo "  wrote cixmini-console.conf (sort-key 3-console, multi-user.target)"
fi

# ----------------------------------------------------------------------
# Entry — cixmini-rescue.conf (rescue shell on the RECOVERY kernel)
#
# rescue.target boots multi-user services down (no graphical, no
# auto-mount of network FS) but leaves the system bootable + login-able
# for recovery. Pinned to RECOVERY_LINE, NOT to the flavour default: a
# wedged default kernel must not take the rescue path down with it.
# A preserved entry is carried forward untouched (refresh independence).
# ----------------------------------------------------------------------
if [ "$RESCUE_KEPT" = "1" ]; then
    echo "  cixmini-rescue.conf preserved byte-for-byte (recovery pin)"
elif [ "$RECOVERY_AVAILABLE" = "1" ]; then
    RESCUE_OPTIONS="$ROOT_OPTS $MARTJOHNSON_CMDLINE systemd.unit=rescue.target"

    cat > "$RESCUE_CONF" <<EOF
title   rescue (Sky1) — kernel $RECOVERY_KVER rescue.target — $BUILD_VERSION
sort-key 4-rescue
version $RECOVERY_KVER
linux   /vmlinuz-$RECOVERY_KVER
options $RESCUE_OPTIONS
EOF
    echo "  wrote cixmini-rescue.conf (sort-key 4-rescue, recovery kernel)"
fi

# ----------------------------------------------------------------------
# Entry — cixmini-recovery.conf (the NCZRESCUE partition, RECOVERY kernel)
#
# 72-rescue-partition.sh fills the partition and leaves RESCUE_READY; only
# then is the entry written. Boots the partition with the NORMAL cmdline
# (display drivers kept) so the local console is usable. Same preservation
# rule as the rescue entry: an existing one is never rewritten here.
# ----------------------------------------------------------------------
if [ "$RECOVERY_KEPT" = "1" ]; then
    echo "  cixmini-recovery.conf preserved byte-for-byte (recovery pin)"
elif [ "$RECOVERY_AVAILABLE" = "1" ] && [ -f "$INSTALLER_META/RESCUE_READY" ]; then
    RECOVERY_PART_UUID=""
    # Same two-step discovery as 72-rescue-partition.sh: filesystem label
    # first, PARTLABEL fallback for a freshly formatted/unlabelled partition.
    # The partition may not be fully registered yet despite RESCUE_READY, so
    # retry the discovery itself (not just the PARTUUID read) a few times.
    _rec_dev=""
    _try=0
    while [ "$_try" -lt 3 ]; do
        _rec_dev=$(blkid -L NCZRESCUE 2>/dev/null || true)
        if [ -z "$_rec_dev" ]; then
            _rec_dev=$(lsblk -rno NAME,PARTLABEL 2>/dev/null | awk '$2=="NCZRESCUE"{print "/dev/"$1; exit}' || true)
        fi
        [ -n "$_rec_dev" ] && break
        _try=$((_try + 1))
        sleep 1
    done
    # Only accept a device-node path; empty/garbage output is ignored.
    case "$_rec_dev" in
        /dev/*) ;;
        *) _rec_dev="" ;;
    esac
    # blkid/lsblk only enumerate block devices. As a guard against pathological
    # output, reject a node that EXISTS but is not a block device (e.g. a
    # character device). A path not present on this host is left to the blkid
    # PARTUUID probe below, which returns empty for anything it cannot read.
    if [ -n "$_rec_dev" ] && [ -e "$_rec_dev" ] && [ ! -b "$_rec_dev" ]; then
        _rec_dev=""
    fi
    if [ -n "$_rec_dev" ]; then
        # blkid can transiently fail while the partition is busy being
        # formatted/probed; retry a few times before giving up.
        _try=0
        while [ "$_try" -lt 3 ]; do
            RECOVERY_PART_UUID=$(blkid -s PARTUUID -o value "$_rec_dev" 2>/dev/null || true)
            [ -n "$RECOVERY_PART_UUID" ] && break
            _try=$((_try + 1))
            sleep 1
        done
    fi
    # Accept only a well-formed PARTUUID (8-4-4-4-12 hex); a malformed value
    # would yield an unbootable root= and is treated as "not found". Validate
    # the WHOLE value with a bash regex: grep matches line-by-line, so a
    # multi-line value with one valid UUID line would pass and embed a newline
    # in the options line (which systemd-boot does not accept).
    if [ -n "$RECOVERY_PART_UUID" ] \
       && [[ ! "$RECOVERY_PART_UUID" =~ ^[0-9a-fA-F]{8}-([0-9a-fA-F]{4}-){3}[0-9a-fA-F]{12}$ ]]; then
        RECOVERY_PART_UUID=""
    fi
    if [ -n "$RECOVERY_PART_UUID" ]; then
        RECOVERY_OPTIONS="root=PARTUUID=$RECOVERY_PART_UUID rootwait rootfstype=ext4 rw $MARTJOHNSON_CMDLINE"
        cat > "$RECOVERY_CONF" <<EOF
title   NCZ-OS recovery partition (Sky1) — kernel $RECOVERY_KVER — $BUILD_VERSION
sort-key 5-recovery
version $RECOVERY_KVER
linux   /vmlinuz-$RECOVERY_KVER
options $RECOVERY_OPTIONS
EOF
        echo "  wrote cixmini-recovery.conf (sort-key 5-recovery, NCZRESCUE partition)"
    else
        echo "  WARN: RESCUE_READY present but no NCZRESCUE partition found — recovery entry SKIPPED"
    fi
fi

# Default to the flavour-default kernel entry (cixmini-default). Re-write
# loader.conf to match what's actually installed.
#
# r303: install-time component toggle (see preseed/component-selector.sh). When
# the operator opted OUT of the desktop, retarget the default entry at
# cixmini-console (systemd.unit=multi-user.target). The cixmini-default entry is
# still written (operator can pick it manually from the menu for recovery), but
# the freshly-installed box boots straight to console on first power-on.
DEFAULT_ENTRY="cixmini-default"
# Read the component record from $INSTALLER_META first, like every other
# metadata lookup in this block (and the rEFInd refresh's rescue preflight);
# the hardcoded paths below are legacy fallbacks only.
COMP_FILE="$INSTALLER_META/COMPONENTS"
[ -r "$COMP_FILE" ] || COMP_FILE=/etc/cix-installer/COMPONENTS
[ -r "$COMP_FILE" ] || COMP_FILE=/var/lib/cix-components/COMPONENTS
if [ -r "$COMP_FILE" ]; then
    _ck=$(tr -d ' \t\r\n' < "$COMP_FILE" 2>/dev/null || true)
    case ",$_ck," in
        *",desktop,"*) : ;;
        *)
            if [ "$DEFAULT_AVAILABLE" = "1" ]; then
                DEFAULT_ENTRY="cixmini-console"
                echo "  component-selector: desktop OFF — default boot entry -> cixmini-console"
            fi
            ;;
    esac
else
    # See run-all.sh: a missing COMPONENTS record means the selection was lost
    # in the pipeline, not that the operator wanted everything. Say so.
    echo "  WARNING: no COMPONENTS record found -- defaulting to the DESKTOP entry."
    echo "           A deselected desktop would be silently ignored here."
fi
cat > /boot/efi/loader/loader.conf <<EOF
default $DEFAULT_ENTRY
timeout 5
console-mode auto
editor yes
EOF
echo "  loader.conf default = $DEFAULT_ENTRY"
# --- END sky1 loader entries ---

# ----------------------------------------------------------------------
# Add a UEFI boot entry pointing at systemd-boot.
# Strip the trailing partition number off the source path
# (/dev/nvme0n1p2 → 2) — portable across the chroot's util-linux ver.
# ----------------------------------------------------------------------
EFI_DEV=$(findmnt -no SOURCE /boot/efi)
EFI_DISK=$(lsblk -no PKNAME "$EFI_DEV")
EFI_PART="${EFI_DEV##*[!0-9]}"
efibootmgr -c -d "/dev/$EFI_DISK" -p "$EFI_PART" \
    -L "NCZ-OS" -l '\EFI\systemd\systemd-bootaa64.efi' || true

echo ""
echo "===== systemd-boot loader entries written ====="
ls -la /boot/efi/loader/entries/
echo ""
for entry in /boot/efi/loader/entries/cixmini-*.conf; do
    echo "--- $entry ---"
    cat "$entry"
    echo ""
done
echo ""
echo "bootctl status — Unknown-line warnings should be EMPTY:"
bootctl status 2>&1 | grep -E "Unknown line|without value" | head -5 || true
echo ""
echo "Final EFI boot entries:"
efibootmgr -v 2>&1 | head -10 || true
