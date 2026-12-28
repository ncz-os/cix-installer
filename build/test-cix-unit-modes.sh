#!/bin/bash
# test-cix-unit-modes.sh -- 25-cix-proprietary.sh drops the execute bits that
# CIX packages set on udev rules and systemd units, and touches nothing else.
set -u
HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/.." && pwd)"
HOOK="${NCZ_HOOK_UNDER_TEST:-$ROOT/post-install/25-cix-proprietary.sh}"
T="$(mktemp -d "${TMPDIR:-/tmp}/cix-unit-modes.XXXXXX")" || exit 2
trap 'rm -rf "$T"' EXIT
pass=0; fail=0
ok()  { echo "  PASS  $1"; pass=$((pass + 1)); }
bad() { echo "  FAIL  $1"; fail=$((fail + 1)); }
sed -n '/^# --- ncz:cix-unit-modes begin ---$/,/^# --- ncz:cix-unit-modes end ---$/p' "$HOOK" > "$T/modes.sh"
[ -s "$T/modes.sh" ] || { bad "cix-unit-modes markers missing in the hook"; echo "--- $pass passed, $fail failed"; exit 1; }
R="$T/root"
mk() { mkdir -p "$R$(dirname "$1")"; echo x > "$R$1"; chmod 0755 "$R$1"; }
mode() { ls -l "$R$1" | cut -c1-10; }
fixed="/usr/lib/udev/rules.d/99-cix-pulseaudio.rules /usr/lib/udev/rules.d/99-cma-device.rules
/lib/udev/rules.d/99-rpmsg.rules /usr/lib/systemd/system/bluetooth-autoconnect.service
/usr/lib/systemd/user/pulseaudio-bluetooth-autoconnect.service"
kept="/usr/bin/cix-tool /usr/lib/systemd/system-sleep/cix-sleep /usr/share/cix/run.service"
foreign="/usr/lib/systemd/system/other.service"
for f in $fixed $kept $foreign; do mk "$f"; done
mkdir -p "$R/var/lib/dpkg/info"
# shellcheck disable=SC2086
printf '%s\n' /usr/lib/udev/rules.d $fixed $kept /usr/lib/systemd/system/gone.service > "$R/var/lib/dpkg/info/cix-debian-misc.list"
printf '%s\n' $foreign > "$R/var/lib/dpkg/info/other.list"
ln -s /usr/bin/cix-tool "$R/usr/lib/systemd/system/link.service"
echo /usr/lib/systemd/system/link.service >> "$R/var/lib/dpkg/info/cix-debian-misc.list"
NCZ_CIX_MODES_ROOT="$R" bash -u "$T/modes.sh" >"$T/out" 2>&1; rc=$?
[ "$rc" = 0 ] && ok "block exits 0" || bad "block rc=$rc: $(cat "$T/out")"
for f in $fixed; do [ "$(mode "$f")" = "-rw-r--r--" ] && ok "0644: $f" || bad "$(mode "$f") $f"; done
for f in $kept $foreign; do [ "$(mode "$f")" = "-rwxr-xr-x" ] && ok "unchanged: $f" || bad "$(mode "$f") $f"; done
[ -d "$R/usr/lib/udev/rules.d" ] && [ -x "$R/usr/lib/udev/rules.d" ] && ok "directories untouched" || bad "directory mode changed"
NCZ_CIX_MODES_ROOT="$T/empty" bash -u "$T/modes.sh" >/dev/null 2>&1 && ok "no CIX packages: no-op" || bad "no CIX packages: nonzero exit"
echo "--- $pass passed, $fail failed"
[ "$fail" = 0 ]
