#!/bin/bash
# 56-t2-dkms.sh — supply Apple T2 modules missing from the shipped kernels.
#
# WHY THIS EXISTS. We retired the in-tree applesmc driver in favor of t2smc
# (2026-09-28), and built t2smc/t2gmux/t2smp/t2thunderbolt as DKMS
# modules. t2thunderbolt is built for each shipped kernel but remains
# blacklisted by default because of its suspend/resume ordering quirk. The
# DKMS sources were committed to assets/kernel/<name>/ and the
# bulk asset copy in build-squashfs-layers.sh does carry them into
# base.squashfs -- but NOTHING EVER INSTALLED THEM, so every install shipped
# with no SMC driver at all.
#
# MEASURED on T2 Mac A (MacBookPro16,1, i9-9980HK) 2026-09-29, installed from
# 2026.09.29-a5eb3f3:
#
#     lsmod | grep -E 't2smc|applesmc'        -> nothing
#     dkms status                             -> empty
#     hwmon devices                           -> ADP1 BAT0 coretemp amdgpu
#     /sys/class/hwmon/hwmon5/fan1_input      -> 0 RPM   (amdgpu's own node)
#
# A MacBookPro16,1 has TWO chassis fans and the T2/SMC owns both. With no SMC
# driver Linux cannot see or drive either one, so they never spin no matter
# how hot the machine gets. The operator measured 100C (the coretemp crit
# threshold) playing YouTube; at idle it sat at 70C with the fans at 0 RPM.
#
# The same machine WITH these modules (T2 Mac B, identical MacBookPro16,1):
#     hwmon1 name=t2smc fans=2  ->  fan1 1885 RPM, fan2 1733 RPM
#
# So this is a thermal-safety hook, not a nicety.
#
# Gated on real Apple hardware: these modules poke Apple SMC/gmux registers
# and have no meaning anywhere else. dkms itself is already in the image
# (3.2.2-1, confirmed on T2 Mac A) and the matching linux-headers package
# ships in assets/kernel/amd64-stable, so the build has what it needs.
# NCZ-PLATFORM-GUARD: amd64 only (docs/PLATFORM-SPLIT-DESIGN.md). Arch order matches
# run-all.sh: NCZ_TARGET_ARCH, then the late.sh BUILD_ARCH stamp, then dpkg. An
# undetectable arch does NOT skip (legacy behavior).
_ncz_pg_arch="${NCZ_TARGET_ARCH:-}"
[ -n "$_ncz_pg_arch" ] || _ncz_pg_arch=$(cat /usr/local/lib/cix-installer/BUILD_ARCH 2>/dev/null | tr -d '[:space:]')
[ -n "$_ncz_pg_arch" ] || _ncz_pg_arch=$(dpkg --print-architecture 2>/dev/null || true)
case "$_ncz_pg_arch" in
    amd64|x86_64|"") ;;
    *) echo "[${0##*/}] platform guard: arch=$_ncz_pg_arch is not amd64; skipping"; exit 0 ;;
esac
unset _ncz_pg_arch
set -uo pipefail

ASSETS="${NCZ_ASSETS_KERNEL:-/usr/local/lib/cix-installer/assets/kernel}"
USRSRC="${NCZ_USRSRC:-/usr/src}"
MODPROBE_D="${NCZ_MODPROBE_D:-/etc/modprobe.d}"
LIBMODULES="${NCZ_LIB_MODULES:-/lib/modules}"
INSTALLER_META="${NCZ_INSTALLER_META:-/usr/local/lib/cix-installer}"
# Source the shared DMI helper. NCZ_T2_DETECT lets the test override the
# path without copying the file (2026-10-05: do not duplicate the
# model list).
T2_DETECT="${NCZ_T2_DETECT:-$INSTALLER_META/assets/refind/ncz-t2-detect.sh}"
if [ -r "$T2_DETECT" ]; then
    # shellcheck disable=SC1090
    . "$T2_DETECT"
else
    echo "[56] ERROR: T2 detection helper $T2_DETECT not readable" >&2
    exit 1
fi
# t2thunderbolt loading is opt-in (see header). t2smp is
# permanently DROPPED: in-kernel patch 9001 owns Apple T2 CPU-hotplug
# ordering on amd64 (2026-10-05; the vendored t2smp DKMS is a
# byte-for-byte duplicate of 9001 -- same notifier priority, same
# 106b:1801 gate, same uninitialised-mask defect under
# CONFIG_CPUMASK_OFFSTACK=y). The vendored source stays under assets/kernel/t2smp/
# for review but is never built here.
MODULES="t2smc t2gmux t2thunderbolt"
_optin=0
for _x in ${NCZ_T2_DKMS_EXTRA:-}; do
    case "$_x" in
        t2thunderbolt) _optin=1 ;;
        *) echo "[56] WARN: NCZ_T2_DKMS_EXTRA entry '$_x' is not a known optional module -- ignored" >&2 ;;
    esac
done

# T2 hardware gate (DMI: Apple vendor AND known T2 product_name). Non-T2
# Macs and every PC/VM exit 0 here -- the hook never builds, never writes
# a modprobe.d file, never touches dkms.
# KVM-gate escape hatch (operator ORDER #27(2), 2026-11-14): the gate passes
# ncz_t2_dkms_force=1 on the rEFInd Install entry options; preseed/late.sh
# exports NCZ_T2_DKMS_FORCE=1 into the chrooted hook chain (where /proc is
# not available) and the module checks run even on QEMU, so
# build/check-t2-dkms-modules.sh can assert t2gmux.ko/t2smc.ko exist for
# the shipped kernel (the module-abi probe then modprobes them under the
# real kernel). Hardware POLICY is unchanged under the force: the
# apple_gmux blacklist below is still written on real T2 hardware only.
# Never set NCZ_T2_DKMS_FORCE on a real install.
_ncz_t2_real=0
if ncz_is_t2_hardware; then
    _ncz_t2_real=1
elif [ "${NCZ_T2_DKMS_FORCE:-}" = 1 ]; then
    echo "[56] DMI: $(ncz_t2_detect_detail 2>/dev/null || echo 'not a T2 Mac'); NCZ_T2_DKMS_FORCE=1 -- forcing T2 DKMS build (KVM gate)"
else
    echo "[56] $(ncz_t2_detect_detail 2>/dev/null || echo 'not a T2 Mac'); skipping"
    exit 0
fi

PATH="$PATH:/usr/sbin"   # dkms lives in /usr/sbin and is absent from some PATHs

# Fan control daemon (ncz-t2-fancontrol), real T2 hardware only. It is installed
# FIRST and on its own result: it needs nothing from the module loop below (the
# unit runs `modprobe t2smc` itself at boot), and it is the thermal-safety part
# of this hook. Before 2026-12-23 it sat after the loop's fatal exit, so a build
# failure of any module, including t2thunderbolt, which is blacklisted and never
# loaded, left the machine with no fan daemon. Every step is attempted; a failed
# step is reported and makes the hook exit 1 at the end, after the modules.
_fan_fail=0
if [ "$_ncz_t2_real" = 1 ] && [ "$(dpkg --print-architecture)" = amd64 ]; then
    # The installer configures this source for the media pool before running hooks.
    # APT can read local files for the whole dependency closure through this source.
    if ! DEBIAN_FRONTEND=noninteractive apt-get \
        -o Dir::Etc::sourcelist=sources.list.d/cixmini-cdrom.list \
        -o Dir::Etc::sourceparts=- \
        install -y --no-install-recommends ncz-t2-fancontrol; then
        echo "[56] ERROR: failed to install ncz-t2-fancontrol from the install media" >&2
        _fan_fail=1
    else
        first_user=$(awk -F: '$3 >= 1000 && $3 < 65000 {print $1; exit}' "${NCZ_PASSWD_FILE:-/etc/passwd}")
        if [ -z "$first_user" ] || ! usermod -aG ncz-t2-fancontrol "$first_user"; then
            echo "[56] ERROR: could not grant the first local user access to ncz-t2-fancontrol" >&2
            _fan_fail=1
        fi
        # Enabled even when the group step failed: the daemon drives the fans
        # without the desktop app.
        if ! systemctl --root=/ enable t2-fancontrol.service; then
            echo "[56] ERROR: could not enable t2-fancontrol.service for first boot" >&2
            _fan_fail=1
        fi
        [ "$_fan_fail" = 1 ] || echo "[56] ncz-t2-fancontrol installed from media and enabled for first boot"
    fi
fi

# KVER selection: read KVER_LIST_AMD64 (the kernels the image actually
# shipped via post-install/10-amd64-kernel.sh). Never read /lib/modules
# (could include a Debian default kernel) and never exclude an -rc KVER
# (the 7.3.0-rc6-1-t2-edge-aerfix amd64 edge is the canonical example).
# Missing or empty KVER_LIST on T2 hardware is fatal (exit 1): no
# fallback to uname -r or to /lib/modules scan.
KVER_LIST="${NCZ_KVER_LIST:-/usr/local/lib/cix-installer/KVER_LIST_AMD64}"
TARGET_KVERS=()
_hook_dir=$(cd "$(dirname "$(readlink -f "$0")")" && pwd)
_kl="${NCZ_KERNEL_LINES_LIB:-}"
[ -n "$_kl" ] || _kl="$_hook_dir/lib/kernel-lines.sh"
[ -r "$_kl" ] || _kl="$_hook_dir/../build/lib/kernel-lines.sh"
[ -r "$_kl" ] || _kl=/usr/local/lib/cix-installer/build/lib/kernel-lines.sh
[ -r "$_kl" ] || _kl=/usr/local/lib/cix-installer/lib/kernel-lines.sh
[ -r "$_kl" ] || { echo "[56] ERROR: kernel-lines helper unavailable (tried $_hook_dir/lib, $_hook_dir/../build/lib, /usr/local/lib/cix-installer/build/lib)" >&2; exit 1; }
# shellcheck disable=SC1090,SC1091
. "$_kl"
_stable=$(ncz_kl_kver stable amd64)
_next=$(ncz_kl_kver next amd64)
if [ -s "$KVER_LIST" ]; then
    while IFS= read -r kver; do
        case "$kver" in
            ""|\#*) continue ;;
        esac
        if [ -d "$LIBMODULES/$kver" ]; then
            TARGET_KVERS+=("$kver")
        else
            echo "[56] WARN: KVER $kver from $KVER_LIST has no $LIBMODULES/$kver; skipping" >&2
        fi
    done < "$KVER_LIST"
fi
if [ "${#TARGET_KVERS[@]}" -eq 0 ]; then
    echo "[56] ERROR: T2 hardware detected but no usable KVER found in $KVER_LIST (each entry must have $LIBMODULES/<kver>). Refusing to fall back to /lib/modules or uname -r (policy 2026-10-05)." >&2
    exit 1
fi
for _required_kver in "$_stable" "$_next"; do
    _found_required=0
    for _target_kver in "${TARGET_KVERS[@]}"; do
        [ "$_target_kver" = "$_required_kver" ] && _found_required=1
    done
    if [ "$_found_required" -ne 1 ]; then
        echo "[56] ERROR: required kernel $_required_kver is absent from $KVER_LIST or has no module tree" >&2
        exit 1
    fi
done
echo "[56] checking T2 modules for ${#TARGET_KVERS[@]} KVER(s) from $KVER_LIST"

# t2smp: ALWAYS blacklisted. In-kernel patch 9001 is the canonical owner.
# Run BEFORE the t2thunderbolt block so a single hook pass cleans both stale
# registrations. /usr/src/t2smp-* is also cleared so a future kernel does
# not see a stale dkms.conf.
mkdir -p "$MODPROBE_D"
cat > "$MODPROBE_D/ncz-t2smp.conf" <<'EOC'
# NCZ-OS: t2smp is not loaded. In-kernel patch 9001 (CPU offline) is the
# canonical owner of Apple T2 CPU-hotplug ordering on amd64 (since
# 2026-10-05). The vendored t2smp DKMS duplicates 9001 (same notifier
# priority, same 106b:1801 gate, uninitialised-cpumask bug under
# CONFIG_CPUMASK_OFFSTACK=y). To re-enable t2smp (NOT supported), remove
# this file, revert 9001 in the running kernel, and re-run this hook
# without the implicit blacklist.
blacklist t2smp
install t2smp /bin/false
EOC
if dkms status 2>/dev/null | grep -q '^t2smp'; then
    dkms remove -m t2smp --all >/dev/null 2>&1 || true
    echo "[56] removed stale DKMS registration of t2smp"
fi
rm -rf "$USRSRC"/t2smp-* 2>/dev/null || true

# t2thunderbolt: never loaded unless explicitly opted in. Keep a modprobe.d file so it cannot
# autoload even if some earlier install or a manual dkms build left the module on disk, and
# drop a stale DKMS registration so new kernels do not rebuild it.
if [ "$_optin" = 1 ]; then
    rm -f "$MODPROBE_D/ncz-t2thunderbolt.conf"
else
    cat > "$MODPROBE_D/ncz-t2thunderbolt.conf" <<'EOC'
# NCZ-OS: t2thunderbolt is not loaded by default (suspend/resume ordering quirk for Thunderbolt
# controllers on T2 Macs; the T2 community treats Thunderbolt on T2 as unsafe for now).
# To opt in: remove this file and install with NCZ_T2_DKMS_EXTRA=t2thunderbolt (post-install/56).
blacklist t2thunderbolt
install t2thunderbolt /bin/false
EOC
    if dkms status 2>/dev/null | grep -q '^t2thunderbolt'; then
        dkms remove -m t2thunderbolt --all >/dev/null 2>&1 || true
        echo "[56] removed stale DKMS registration of t2thunderbolt"
    fi
    rm -rf "$USRSRC"/t2thunderbolt-* 2>/dev/null || true
fi

# t2gmux owns APP000B on T2 hardware (since 2026-10-05). Blacklist the
# in-kernel apple_gmux so the DKMS t2gmux is the sole owner. This file is
# only ever written on REAL T2 hardware (NCZ_T2_DKMS_FORCE does NOT count:
# the KVM gate's forced build must not leak hardware policy onto non-T2
# machines); non-T2 Macs and PCs are NEVER touched.
if [ "$_ncz_t2_real" = 1 ]; then
    cat > "$MODPROBE_D/ncz-t2-gmux.conf" <<'EOC'
# NCZ-OS: apple_gmux (in-kernel) is not loaded on Apple T2 hardware.
# t2gmux (DKMS) is the canonical owner of APP000B on T2 Macs (since
# 2026-10-05). The in-kernel driver does not handle the T2 gmux. This
# file is written by post-install/56-t2-dkms.sh on T2 hardware only --
# it is NEVER installed on non-T2 Macs or non-Apple machines.
blacklist apple_gmux
install apple_gmux /bin/false
EOC
fi

has_module() {
    local file
    for file in "$LIBMODULES/$KVER/$1/$2.ko"*; do
        if [ -f "$file" ]; then return 0; fi
    done
    return 1
}

_ok=""; _fail=""
for KVER in "${TARGET_KVERS[@]}"; do
    echo "[56] checking T2 modules for $KVER"
    _in_tree=()
    _dkms=()
    for m in $MODULES; do
        if has_module kernel/drivers/staging/t2-apple "$m"; then
            _in_tree+=("$m")
        else
            _dkms+=("$m")
        fi
    done
    if [ "${#_dkms[@]}" -gt 0 ]; then
        if ! command -v dkms >/dev/null 2>&1; then
            echo "[56] ERROR: dkms not present -- cannot install T2 modules for $KVER" >&2
            _fail="$_fail [$KVER: dkms missing]"
            continue
        fi
        if ! dpkg-query -W -f='${Status}' "linux-headers-$KVER" 2>/dev/null | grep -qx 'install ok installed'; then
            echo "[56] ERROR: linux-headers-$KVER is not installed for $KVER" >&2
            _fail="$_fail [$KVER: headers missing]"
            continue
        fi
    fi
    _okk=""
    _failk=""
    for m in "${_dkms[@]}"; do
        src="$ASSETS/$m"
        if [ ! -f "$src/dkms.conf" ]; then
            echo "[56]   $m: no dkms.conf in $src -- skipping"; _failk="$_failk $m"; continue
        fi
        ver=$(sed -n 's/^PACKAGE_VERSION="\(.*\)"/\1/p' "$src/dkms.conf" | head -1)
        [ -n "$ver" ] || ver=0
        rm -rf "$USRSRC/$m-$ver"
        mkdir -p "$USRSRC/$m-$ver"
        cp -a "$src/dkms.conf" "$USRSRC/$m-$ver/"
        [ -d "$src/src" ] && cp -a "$src/src/." "$USRSRC/$m-$ver/"
        # dkms applies PATCH[0] relative to the source root; carry the patches dir.
        if [ -d "$src/patches" ]; then
            mkdir -p "$USRSRC/$m-$ver/patches"
            cp -a "$src/patches/." "$USRSRC/$m-$ver/patches/"
        fi
        dkms add -m "$m" -v "$ver" >/dev/null 2>&1 || true
        build_rc=0
        dkms build -m "$m" -v "$ver" -k "$KVER" >/dev/null 2>&1 || build_rc=$?
        if [ "$build_rc" -eq 77 ]; then
            if has_module kernel/drivers/staging/t2-apple "$m"; then
                _in_tree+=("$m")
            else
                echo "[56]   $m/$ver excluded from DKMS build for $KVER and no module is present" >&2
                _failk="$_failk $m"
            fi
        elif [ "$build_rc" -eq 0 ] &&
             dkms install -m "$m" -v "$ver" -k "$KVER" --force >/dev/null 2>&1 &&
             has_module updates/dkms "$m"; then
            _okk="$_okk $m/$ver"
        else
            echo "[56]   $m/$ver FAILED to build against $KVER" >&2
            _failk="$_failk $m"
        fi
    done
    if [ -n "$_failk" ]; then
        _fail="$_fail [$KVER: $_failk]"
        echo "[56] WARN: NOT installed for $KVER:$_failk" >&2
        case " $_failk " in
            *" t2smc "*)
                echo "[56] WARN: t2smc is MISSING for $KVER -- the two chassis fans cannot be driven" >&2
                echo "[56]       and the machine will heat until it thermal-throttles." >&2 ;;
        esac
        continue
    fi
    if ! command -v update-initramfs >/dev/null 2>&1; then
        echo "[56] ERROR: update-initramfs unavailable; cannot refresh initramfs for $KVER" >&2
        _fail="$_fail [$KVER: initramfs refresh unavailable]"
        continue
    fi
    if ! update-initramfs -u -k "$KVER" >/dev/null 2>&1 || [ ! -s "${NCZ_BOOT:-/boot}/initrd.img-$KVER" ]; then
        echo "[56] ERROR: DKMS initramfs refresh failed for $KVER" >&2
        _fail="$_fail [$KVER: initramfs refresh failed]"
        continue
    fi
    _ok="$_ok [$KVER:${_okk}${_in_tree[*]:+ ${_in_tree[*]} (in-tree)}]"
    for m in "${_in_tree[@]}"; do
        echo "[56] provided in-tree for $KVER: $m"
    done
    [ -n "$_okk" ]   && echo "[56] installed for $KVER:$_okk"
done

[ -n "$_ok" ]   && echo "[56] installed total:$_ok"
[ -n "$_fail" ] && echo "[56] WARN: NOT installed total:$_fail" >&2
if [ -n "$_fail" ] || [ "$_fan_fail" = 1 ]; then
    exit 1
fi
echo "[56] DONE"
exit 0
