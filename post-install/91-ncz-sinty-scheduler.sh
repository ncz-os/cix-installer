#!/bin/bash
# NCZ-PLATFORM-GUARD: amd64+arm64 only (docs/platform-inventory.tsv).
# NCZ-MIXED-HOOK: identical on amd64 and arm64 by design -- the 7.4 kernel line ships the
# Sinty modules on both arches (CONFIG_SINTY_COMPUTE=m, CONFIG_SINTY_SCHEDULER=m), the Desktop-only
# and 7.4-only gates below are shared, and the OFF default does not vary by platform
# (docs/platform-inventory.tsv; runs on every platform, listed in both hooks.list files).
#
# 91-ncz-sinty-scheduler.sh -- wire the Sinty scheduler service the way Sinty OS does
# (singularityos-lab/os package/sinty-scheduler, sinty-scheduler f94210b3d2f0):
#   * the daemon /usr/libexec/sinty-schedd, its unit, its D-Bus activation file and bus
#     policy, the polkit action dev.sinty.scheduler.manage and the fsync-heavy list, at
#     the paths the daemon and the Singularity shell use;
#   * the unit wanted by graphical.target, as upstream; the scheduler itself stays OFF
#     until it is switched on (Settings > Performance, or ncz-performance scheduler on).
#     Nothing here loads the kernel module: the daemon runs modprobe when it is switched
#     on and removes the module when it is switched off (no modules-load.d, no udev rule).
# NO-OP unless ALL of these hold: Desktop variant, the kernel the system boots by default
# is a 7.4 line, and that kernel carries sinty_scheduler (7.3.x never does).
# /etc/ncz/performance.conf (docs/PERFORMANCE-SCHEDULER.md):
#   scheduler_service=enabled|disabled   wire the service (default enabled, as upstream)
#   scheduler=off|on                     first-boot state when none is stored yet (default off)
# A second run keeps every key already in the file, a removed wants link, and the stored
# state in /var/lib/sinty-scheduler/state.
set -euo pipefail
_ncz_pg_arch="${NCZ_TARGET_ARCH:-}"
[ -n "$_ncz_pg_arch" ] || _ncz_pg_arch=$(dpkg --print-architecture 2>/dev/null || true)
case "$_ncz_pg_arch" in
    amd64|arm64) ;;
    *) echo "[91] amd64+arm64-only scheduler setup; skipping"; exit 0 ;;
esac
_ncz_arch="$_ncz_pg_arch"
unset _ncz_pg_arch
_root="${NCZ_TARGET_ROOT:-${NCZ_ROOT:-}}"
_variant="${BUILD_VARIANT:-desktop}"
if [ -r "$_root/usr/local/lib/cix-installer/BUILD_VARIANT" ]; then
    _variant=$(tr -d ' \t\r\n' < "$_root/usr/local/lib/cix-installer/BUILD_VARIANT")
fi
[ "$_variant" = desktop ] || { echo "[91] desktop-only scheduler setup; skipping"; exit 0; }
# The kernel the installed system BOOTS BY DEFAULT decides this, not the installer kernel: a Desktop install
# boots the 'next' line (7.4) while the installer and the recovery kernel stay on the stable 7.3.x line, so
# KVER names the wrong one and the hook skipped on every Desktop install (2026-12-01, fresh installs of the
# converged image: "no 7.4 target kernel identified"). assets/kernel/KERNEL-LINES, the contract the boot
# refresh uses, names the default line per flavour; KVER stays the fallback when it is not there.
_kver=""
for _kl in "$_root/usr/local/lib/cix-installer/assets/kernel/KERNEL-LINES" \
           "$_root/usr/share/ncz-boot-refresh/KERNEL-LINES"; do
    [ -r "$_kl" ] || continue
    _line=$(sed -n "s/^DEFAULT_LINE_${_variant}=//p" "$_kl" | head -1 | tr -d ' \t\r\n')
    [ -n "$_line" ] || continue
    _kver=$(sed -n "s/^KVER_${_line}_${_ncz_arch}=//p" "$_kl" | head -1 | tr -d ' \t\r\n')
    [ -z "$_kver" ] || break
done
if [ -z "$_kver" ]; then
    _kver="${NCZ_TARGET_KERNEL_VERSION:-}"
    if [ -z "$_kver" ] && [ -r "$_root/usr/local/lib/cix-installer/KVER" ]; then
        _kver=$(tr -d ' \t\r\n' < "$_root/usr/local/lib/cix-installer/KVER")
    fi
fi
case "$_kver" in 7.4.*) ;; *) echo "[91] no 7.4 target kernel identified; skipping"; exit 0 ;; esac

# The module must really be in that kernel's tree: a 7.4 kernel built without the Sinty
# patches gets no service, no unit and no configuration.
_moddir="$_root/lib/modules/$_kver"
_has_module=0
if [ -r "$_moddir/modules.dep" ] \
   && grep -Eq '(^|/)sinty_scheduler\.ko(\.[a-z0-9]+)?:' "$_moddir/modules.dep"; then
    _has_module=1
elif [ -d "$_moddir" ] \
   && find "$_moddir" -name 'sinty_scheduler.ko*' -print -quit 2>/dev/null | grep -q .; then
    _has_module=1
fi
[ "$_has_module" = 1 ] || { echo "[91] kernel $_kver carries no sinty_scheduler module; skipping"; exit 0; }

# Staged files: assets/sinty-scheduler (tracked data files + the pinned daemon build,
# manifests/build-inputs.tsv). Without the daemon nothing is installed.
_ad=""
for _c in "$_root/usr/local/lib/cix-installer/assets/sinty-scheduler" \
          /cdrom/assets/sinty-scheduler \
          /run/ncz-payload/assets/sinty-scheduler; do
    [ -f "$_c/sinty-schedd" ] && { _ad="$_c"; break; }
done
if [ -z "$_ad" ]; then
    echo "[91] WARN: assets/sinty-scheduler/sinty-schedd not staged; scheduler service not installed" >&2
    exit 0
fi
for _f in sinty-schedd.service dev.sinty.Scheduler.service dev.sinty.Scheduler.conf \
          dev.sinty.scheduler.policy fsync-heavy.conf ncz-performance; do
    [ -f "$_ad/$_f" ] || { echo "[91] WARN: $_ad/$_f missing; scheduler service not installed" >&2; exit 0; }
done
# The daemon must be a build for this architecture (ELF e_machine: 3e = x86-64, b7 = aarch64).
_machine=$(od -An -tx1 -j18 -N1 "$_ad/sinty-schedd" 2>/dev/null | tr -d ' \n')
case "$_ncz_arch:$_machine" in
    amd64:3e|arm64:b7) ;;
    *) echo "[91] WARN: staged sinty-schedd is not an $_ncz_arch build; scheduler service not installed" >&2; exit 0 ;;
esac

install -D -m 0755 "$_ad/sinty-schedd" "$_root/usr/libexec/sinty-schedd"
install -D -m 0644 "$_ad/sinty-schedd.service" "$_root/usr/lib/systemd/system/sinty-schedd.service"
install -D -m 0644 "$_ad/dev.sinty.Scheduler.service" "$_root/usr/share/dbus-1/system-services/dev.sinty.Scheduler.service"
install -D -m 0644 "$_ad/dev.sinty.Scheduler.conf" "$_root/usr/share/dbus-1/system.d/dev.sinty.Scheduler.conf"
install -D -m 0644 "$_ad/dev.sinty.scheduler.policy" "$_root/usr/share/polkit-1/actions/dev.sinty.scheduler.policy"
install -D -m 0644 "$_ad/fsync-heavy.conf" "$_root/usr/share/sinty-scheduler/fsync-heavy.conf"
install -D -m 0755 "$_ad/ncz-performance" "$_root/usr/sbin/ncz-performance"

# The one writer for the shared preference file. The wrapper sources it from
# /usr/lib/ncz/; this hook sources the same file from post-install/lib/, so
# both sides of the package boundary write /etc/ncz/performance.conf the same
# way (one key, never a truncate).
_here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
_perf_lib="$_here/lib/ncz-performance-conf.sh"
if [ ! -r "$_perf_lib" ]; then
    echo "[91] ERROR: $_perf_lib is missing; cannot write the scheduler preferences" >&2
    exit 1
fi
install -D -m 0644 "$_perf_lib" "$_root/usr/lib/ncz/ncz-performance-conf.sh"
# shellcheck source=post-install/lib/ncz-performance-conf.sh
. "$_perf_lib"

_conf="$_root/etc/ncz/performance.conf"
install -d -m 0755 "$_root/etc/ncz"
[ -e "$_conf" ] || : > "$_conf"
chmod 0644 "$_conf"
_conf_get() { sed -n "s/^$1=//p" "$_conf" | tail -1 | tr -d ' \t\r\n'; }
# /etc/ncz/performance.conf is SHARED: other NCZ components add their own keys
# to it, so a writer changes only its OWN key and leaves every other row and
# every comment in place. ncz-performance-conf.sh is the one writer, and the
# ncz-performance wrapper the image installs sources the same implementation
# from /usr/lib/ncz/, so both sides of the package boundary write the file the
# same way and neither truncates it.
_first_run=0
if ! grep -q '^scheduler_service=' "$_conf"; then
    ncz_perf_conf_set "$_conf" scheduler_service enabled
    _first_run=1
fi
grep -q '^scheduler=' "$_conf" || ncz_perf_conf_set "$_conf" scheduler off

_units="$_root/etc/systemd/system"
_want="$_units/graphical.target.wants/sinty-schedd.service"
_mask="$_units/sinty-schedd.service"
_service=$(_conf_get scheduler_service)
case "$_service" in
    enabled)
        # Wire it once. On a later run the link is left as the administrator has it.
        if [ "$_first_run" = 1 ]; then
            if [ -L "$_mask" ] && [ "$(readlink "$_mask")" = /dev/null ]; then rm -f "$_mask"; fi
            install -d -m 0755 "$_units/graphical.target.wants"
            ln -sfn /usr/lib/systemd/system/sinty-schedd.service "$_want"
        fi
        ;;
    *)
        [ "$_service" = disabled ] || echo "[91] WARN: scheduler_service='$_service' is not enabled|disabled; treating it as disabled" >&2
        rm -f "$_want"
        install -d -m 0755 "$_units"
        ln -sfn /dev/null "$_mask"
        ;;
esac

# First-boot state: only when the daemon has stored none yet.
_state="$_root/var/lib/sinty-scheduler/state"
if [ "$(_conf_get scheduler)" = on ] && [ ! -e "$_state" ]; then
    install -d -m 0755 "$_root/var/lib/sinty-scheduler"
    printf '%s\n' 'enabled=1' > "$_state"
    chmod 0644 "$_state"
fi
echo "[91] sinty-schedd installed for kernel $_kver: service $(_conf_get scheduler_service), scheduler $(_conf_get scheduler) by default"
