#!/bin/bash
# check-sinty-scheduler-image.sh -- gate: the Sinty scheduler service is in the image
# exactly when it should be, and complete when it is.
#
# Reads an unpacked image or installed root (a directory). The rule is the one
# post-install/91-ncz-sinty-scheduler.sh applies:
#
#   wired     Desktop variant AND the default kernel line is 7.4.x AND that kernel's
#             module tree carries sinty_scheduler
#             -> the daemon (right architecture, 0755), unit, D-Bus activation file,
#                bus policy, polkit action, fsync-heavy list and ncz-performance are
#                all present with their modes; /etc/ncz/performance.conf has both
#                keys; the unit is wanted by graphical.target (scheduler_service=
#                enabled) or masked (disabled); no stored state unless scheduler=on.
#   not wired anything else (server, a 7.3.x default kernel, a 7.4 kernel without
#             the module) -> no daemon, no unit, no wants link.
#   always    no 7.3.x module tree carries a sinty module, and nothing loads a Sinty
#             module at boot (the daemon loads it on demand; no modules-load.d entry).
#
# Usage: build/check-sinty-scheduler-image.sh --root DIR [--arch amd64|arm64]
#                                             [--variant desktop|server]
#        --require-wired   fail when the image is "not wired" (use for a Desktop image
#                          whose 7.4 kernel is expected to carry the module)
# Exit 0 = rule holds, 1 = violation (each printed), 2 = usage.
set -uo pipefail

ROOT_DIR=""; ARCH=""; VARIANT=""; REQUIRE_WIRED=0
while [ "$#" -gt 0 ]; do
    case "$1" in
        --root)    ROOT_DIR="${2:-}"; shift 2 ;;
        --arch)    ARCH="${2:-}"; shift 2 ;;
        --variant) VARIANT="${2:-}"; shift 2 ;;
        --require-wired) REQUIRE_WIRED=1; shift ;;
        -h|--help) sed -n '2,24p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
        *) echo "check-sinty-scheduler-image: unknown argument '$1'" >&2; exit 2 ;;
    esac
done
[ -n "$ROOT_DIR" ] && [ -d "$ROOT_DIR" ] || { echo "check-sinty-scheduler-image: --root DIR is required" >&2; exit 2; }
R="${ROOT_DIR%/}"
[ -n "$ARCH" ] || ARCH="$(dpkg --print-architecture 2>/dev/null || uname -m | sed 's/aarch64/arm64/;s/x86_64/amd64/')"
case "$ARCH" in amd64|arm64) ;; *) echo "check-sinty-scheduler-image: unsupported arch '$ARCH'" >&2; exit 2 ;; esac
if [ -z "$VARIANT" ]; then
    VARIANT=desktop
    [ -r "$R/usr/local/lib/cix-installer/BUILD_VARIANT" ] \
        && VARIANT="$(tr -d ' \t\r\n' < "$R/usr/local/lib/cix-installer/BUILD_VARIANT")"
fi

FAIL=0
say()  { echo "check-sinty-scheduler-image: $*"; }
miss() { echo "check-sinty-scheduler-image: FAIL $*" >&2; FAIL=1; }

# --- always: no Sinty module on a 7.3.x tree, no boot-time module load -------------------
for d in "$R"/lib/modules/7.3.*; do
    [ -d "$d" ] || continue
    if find "$d" -name 'sinty_*.ko*' -print -quit 2>/dev/null | grep -q .; then
        miss "$(basename "$d") carries a Sinty module (7.3.x never does)"
    fi
done
for d in "$R/etc/modules-load.d" "$R/usr/lib/modules-load.d" "$R/etc/modules"; do
    [ -e "$d" ] || continue
    if grep -rqsE '^[[:space:]]*sinty_(scheduler|compute)' "$d"; then
        miss "$d loads a Sinty module at boot (sinty-schedd loads it when switched on)"
    fi
done

# --- which case is this image ----------------------------------------------------------
KVER=""
for kl in "$R/usr/local/lib/cix-installer/assets/kernel/KERNEL-LINES" \
          "$R/usr/share/ncz-boot-refresh/KERNEL-LINES"; do
    [ -r "$kl" ] || continue
    line="$(sed -n "s/^DEFAULT_LINE_${VARIANT}=//p" "$kl" | head -1 | tr -d ' \t\r\n')"
    [ -n "$line" ] || continue
    KVER="$(sed -n "s/^KVER_${line}_${ARCH}=//p" "$kl" | head -1 | tr -d ' \t\r\n')"
    [ -z "$KVER" ] || break
done
if [ -z "$KVER" ] && [ -r "$R/usr/local/lib/cix-installer/KVER" ]; then
    KVER="$(tr -d ' \t\r\n' < "$R/usr/local/lib/cix-installer/KVER")"
fi
HAS_MODULE=0
if [ -n "$KVER" ]; then
    md="$R/lib/modules/$KVER"
    if [ -r "$md/modules.dep" ] && grep -Eq '(^|/)sinty_scheduler\.ko(\.[a-z0-9]+)?:' "$md/modules.dep"; then
        HAS_MODULE=1
    elif [ -d "$md" ] && find "$md" -name 'sinty_scheduler.ko*' -print -quit 2>/dev/null | grep -q .; then
        HAS_MODULE=1
    fi
fi
DAEMON="$R/usr/libexec/sinty-schedd"
WIRED=0
case "$KVER" in 7.4.*) [ "$VARIANT" = desktop ] && [ "$HAS_MODULE" = 1 ] && [ -e "$DAEMON" ] && WIRED=1 ;; esac
UNIT="$R/usr/lib/systemd/system/sinty-schedd.service"
WANT="$R/etc/systemd/system/graphical.target.wants/sinty-schedd.service"
MASK="$R/etc/systemd/system/sinty-schedd.service"
CONF="$R/etc/ncz/performance.conf"
STATE="$R/var/lib/sinty-scheduler/state"

if [ "$WIRED" = 0 ]; then
    say "not wired: variant=$VARIANT default kernel=${KVER:-unknown} sinty_scheduler module=$HAS_MODULE"
    [ ! -e "$DAEMON" ] || miss "/usr/libexec/sinty-schedd is installed on an image that must not carry it"
    [ ! -e "$UNIT" ]   || miss "sinty-schedd.service is installed on an image that must not carry it"
    [ ! -L "$WANT" ] && [ ! -e "$WANT" ] || miss "graphical.target wants sinty-schedd.service on an image that must not carry it"
    [ "$REQUIRE_WIRED" = 0 ] || miss "--require-wired: the scheduler service is not wired on this image"
    [ "$FAIL" = 0 ] && say "OK" || exit 1
    exit 0
fi

say "wired: variant=$VARIANT default kernel=$KVER"
need() {  # need PATH MODE
    local p="$R$1" mode
    if [ ! -f "$p" ]; then miss "$1 is missing"; return; fi
    mode="$(stat -c %a "$p")"
    [ "$mode" = "$2" ] || miss "$1 has mode $mode, expected $2"
}
need /usr/libexec/sinty-schedd 755
need /usr/lib/systemd/system/sinty-schedd.service 644
need /usr/share/dbus-1/system-services/dev.sinty.Scheduler.service 644
need /usr/share/dbus-1/system.d/dev.sinty.Scheduler.conf 644
need /usr/share/polkit-1/actions/dev.sinty.scheduler.policy 644
need /usr/share/sinty-scheduler/fsync-heavy.conf 644
need /usr/sbin/ncz-performance 755
need /etc/ncz/performance.conf 644
# The one writer for the shared preference file. The wrapper sources it, so a
# wired image without it would leave ncz-performance unable to record a choice.
need /usr/lib/ncz/ncz-performance-conf.sh 644

if [ -f "$DAEMON" ]; then
    machine="$(od -An -tx1 -j18 -N1 "$DAEMON" 2>/dev/null | tr -d ' \n')"
    case "$ARCH:$machine" in
        amd64:3e|arm64:b7) ;;
        *) miss "/usr/libexec/sinty-schedd is not an $ARCH binary (e_machine ${machine:-unreadable})" ;;
    esac
fi
[ ! -f "$UNIT" ] || grep -qx 'ExecStart=/usr/libexec/sinty-schedd' "$UNIT" \
    || miss "sinty-schedd.service does not start /usr/libexec/sinty-schedd"
f="$R/usr/share/dbus-1/system-services/dev.sinty.Scheduler.service"
[ ! -f "$f" ] || grep -qx 'Exec=/usr/libexec/sinty-schedd' "$f" \
    || miss "the D-Bus activation file does not start /usr/libexec/sinty-schedd"
f="$R/usr/share/polkit-1/actions/dev.sinty.scheduler.policy"
[ ! -f "$f" ] || grep -q 'action id="dev.sinty.scheduler.manage"' "$f" \
    || miss "the polkit file does not define dev.sinty.scheduler.manage"

service=""; sched=""
if [ -f "$CONF" ]; then
    service="$(sed -n 's/^scheduler_service=//p' "$CONF" | tail -1 | tr -d ' \t\r\n')"
    sched="$(sed -n 's/^scheduler=//p' "$CONF" | tail -1 | tr -d ' \t\r\n')"
fi
masked=0
[ -L "$MASK" ] && [ "$(readlink "$MASK")" = /dev/null ] && masked=1
case "$service" in
    enabled)
        [ -L "$WANT" ] || miss "scheduler_service=enabled but graphical.target does not want sinty-schedd.service"
        [ "$masked" = 0 ] || miss "scheduler_service=enabled but sinty-schedd.service is masked"
        ;;
    disabled)
        [ ! -L "$WANT" ] || miss "scheduler_service=disabled but graphical.target still wants sinty-schedd.service"
        [ "$masked" = 1 ] || miss "scheduler_service=disabled but sinty-schedd.service is not masked"
        ;;
    *) miss "performance.conf scheduler_service is '${service:-missing}', expected enabled or disabled" ;;
esac
case "$sched" in
    off) [ ! -e "$STATE" ] || miss "scheduler=off but the image already stores a scheduler state ($STATE)" ;;
    on)  [ "$(cat "$STATE" 2>/dev/null)" = enabled=1 ] || miss "scheduler=on but the stored state is not enabled=1" ;;
    *)   miss "performance.conf scheduler is '${sched:-missing}', expected off or on" ;;
esac

[ "$FAIL" = 0 ] || exit 1
say "OK"
