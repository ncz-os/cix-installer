#!/bin/bash
# test-t2-trackpad-rebind.sh -- the Apple T2 trackpad driver hand-over
# (post-install/lib/t2-trackpad-rebind.sh + lib/ncz-t2-trackpad-rebind) on a
# fake /sys tree. No hardware, no root.
#
# Pins: the rule only matches the boot-mouse interface of a T2
# keyboard/trackpad device that hid-apple has bound; the helper moves that
# interface to hid-magicmouse, never touches the keyboard interface, another
# product or an interface hid-magicmouse already has, goes back to hid-apple
# when hid-magicmouse refuses, and tries once per device instance (no loop).
set -u
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
LIB="$ROOT/post-install/lib/t2-trackpad-rebind.sh"
HELPER="$ROOT/post-install/lib/ncz-t2-trackpad-rebind"
HOOK="$ROOT/post-install/55-t2-firmware.sh"
W="$(mktemp -d "${TMPDIR:-/tmp}/t2tp.XXXXXX")"
trap 'rm -rf "$W"' EXIT
pass=0; fail=0
ok() { echo "ok   $1"; pass=$((pass+1)); }
no() { echo "FAIL $1"; fail=$((fail+1)); }

T2DEV="0003:05AC:0340.0008"

# mk_sys DIR -- fake /sys with the hid-apple and hid-magicmouse drivers.
mk_sys() {
    mkdir -p "$1/bus/hid/devices" "$1/bus/hid/drivers/apple" "$1/bus/hid/drivers/magicmouse"
    : > "$1/bus/hid/drivers/apple/bind";      : > "$1/bus/hid/drivers/apple/unbind"
    : > "$1/bus/hid/drivers/magicmouse/bind"; : > "$1/bus/hid/drivers/magicmouse/unbind"
}
# mk_dev SYS NAME DRIVER SUBCLASS PROTOCOL -- one HID device below a USB
# interface, linked from bus/hid/devices as the kernel does.
mk_dev() {
    local sys="$1" name="$2" drv="$3" sub="$4" proto="$5"
    local iface="$sys/devices/usb9/9-5/9-5:1.$proto.$name"
    mkdir -p "$iface/$name"
    printf '03\n' > "$iface/bInterfaceClass"
    printf '%s\n' "$sub" > "$iface/bInterfaceSubClass"
    printf '%s\n' "$proto" > "$iface/bInterfaceProtocol"
    ln -s "../../../devices/usb9/9-5/9-5:1.$proto.$name/$name" "$sys/bus/hid/devices/$name"
    [ -z "$drv" ] || ln -s "../../../../../bus/hid/drivers/$drv" "$iface/$name/driver"
}
# run_helper SYS DEV [MODPROBE] -- the helper against the fake tree.
run_helper() {
    NCZ_SYSFS_ROOT="$1" NCZ_T2_TRACKPAD_RUN_DIR="$1/run" \
    NCZ_T2_TRACKPAD_MODPROBE="${3:-false}" sh "$HELPER" "$2"
}
wrote() { [ "$(cat "$1" 2>/dev/null)" = "$2" ]; }
empty() { [ -f "$1" ] && [ ! -s "$1" ]; }

echo "S syntax"
bash -n "$LIB" && ok "lib parses" || no "lib syntax"
sh -n "$HELPER" && ok "helper parses (sh)" || no "helper syntax"
bash -n "$HOOK" && ok "55-t2-firmware.sh parses" || no "55-t2-firmware.sh syntax"

echo "I1 install writes the helper and the rule"
C="$W/i1"; mkdir -p "$C"
out=$( NCZ_T2_TRACKPAD_ROOT="$C" bash -c '. "$1"; ncz_t2_trackpad_rebind_install' _ "$LIB" ); rc=$?
H="$C/usr/local/sbin/ncz-t2-trackpad-rebind"; R="$C/etc/udev/rules.d/74-ncz-t2-trackpad.rules"
[ "$rc" -eq 0 ] && ok "install returns 0" || no "install rc=$rc ($out)"
[ -x "$H" ] && cmp -s "$H" "$HELPER" && ok "helper installed, executable, same bytes" || no "helper not installed"
[ -f "$R" ] && ok "rule file written" || no "rule file missing"
rule=$(grep -v '^#' "$R" 2>/dev/null)
[ "$(printf '%s\n' "$rule" | grep -c .)" = "1" ] && ok "exactly one rule line" || no "rule line count"
case "$rule" in *'SUBSYSTEM=="hid"'*'DRIVER=="apple"'*) ok "rule: only HID devices hid-apple has bound" ;; *) no "rule: driver match missing" ;; esac
case "$rule" in *'ACTION=="add|bind"'*) ok "rule: bind event and coldplug add" ;; *) no "rule: action match" ;; esac
case "$rule" in *'ATTRS{bInterfaceSubClass}=="01"'*'ATTRS{bInterfaceProtocol}=="02"'*) ok "rule: boot-mouse interface only" ;; *) no "rule: interface match missing" ;; esac
case "$rule" in *'0003:000005AC:00000340'*) ok "rule: MacBookPro16,1 product id" ;; *) no "rule: 0340 missing" ;; esac
case "$rule" in *'RUN+="/usr/local/sbin/ncz-t2-trackpad-rebind %k"') ok "rule: runs the helper with the device name" ;; *) no "rule: RUN" ;; esac
case "$rule" in *'DRIVER=="magicmouse"'*|*'hid-generic'*) no "rule touches other drivers" ;; *) ok "rule names no other driver" ;; esac

# The glob must match the kernel's HID_ID spelling (4+8+8 hex digits) for every
# T2 product id and nothing else; bash [[ == ]] uses the same glob rules as
# udev for one alternative.
hid_glob=$(printf '%s\n' "$rule" | sed -n 's/.*ENV{HID_ID}=="\([^"]*\)".*/\1/p')
# shellcheck disable=SC2053  # unquoted on purpose: the right side is the glob
rule_takes() { local alt IFS='|'; for alt in $hid_glob; do [[ "$1" == $alt ]] && return 0; done; return 1; }
miss=""; for pid in 0278 027A 027B 027C 027D 027E 027F 0280 0340; do rule_takes "0003:000005AC:0000$pid" || miss="$miss $pid"; done
[ -n "$hid_glob" ] && [ -z "$miss" ] && ok "rule: HID_ID glob takes all nine T2 product ids" || no "rule: HID_ID glob misses:$miss"
extra=""; for id in 0003:000005AC:0000024F 0003:000005AC:00000279 0003:000005AC:00000281 0005:000005AC:00000340 0003:0000046D:00000340 0003:05AC:0340; do rule_takes "$id" && extra="$extra $id"; done
[ -z "$extra" ] && ok "rule: HID_ID glob takes no other device" || no "rule: HID_ID glob also takes:$extra"
# udev's own parser, where this host has it (systemd 254 or newer).
if command -v udevadm >/dev/null 2>&1 && udevadm verify --help >/dev/null 2>&1; then
    v=$(udevadm verify --no-summary "$R" 2>&1) && ok "rule: udevadm verify accepts the file" || no "rule: udevadm verify: $v"
else
    echo "skip rule: udevadm verify not available on this host"
fi

echo "I2 idempotent, no temp files"
h1=$(cksum < "$R")
out=$( NCZ_T2_TRACKPAD_ROOT="$C" bash -c '. "$1"; ncz_t2_trackpad_rebind_install' _ "$LIB" )
[ "$h1" = "$(cksum < "$R")" ] && ok "rule unchanged on re-run" || no "rule changed on re-run"
[ -z "$(find "$C" -name '*.tmp.*')" ] && ok "no temp file left" || no "temp file left"

echo "I3 helper source missing -> no rule (a rule must not name a missing program)"
C="$W/i3"; mkdir -p "$C/lib" "$C/root"; cp "$LIB" "$C/lib/"
out=$( NCZ_T2_TRACKPAD_ROOT="$C/root" bash -c '. "$1"; ncz_t2_trackpad_rebind_install' _ "$C/lib/t2-trackpad-rebind.sh" ); rc=$?
[ "$rc" -ne 0 ] && [ ! -e "$C/root/etc/udev/rules.d/74-ncz-t2-trackpad.rules" ] && ok "nothing installed, non-zero" || no "rule written without helper"

echo "H1 trackpad interface on hid-apple -> moved to hid-magicmouse"
S="$W/h1"; mk_sys "$S"; mk_dev "$S" "$T2DEV" apple 01 02
out=$(run_helper "$S" "$T2DEV"); rc=$?
[ "$rc" -eq 0 ] && ok "helper exits 0" || no "helper rc=$rc"
wrote "$S/bus/hid/drivers/apple/unbind" "$T2DEV" && ok "released from hid-apple" || no "no unbind ($out)"
wrote "$S/bus/hid/drivers/magicmouse/bind" "$T2DEV" && ok "bound to hid-magicmouse" || no "no magicmouse bind ($out)"
empty "$S/bus/hid/drivers/apple/bind" && ok "no bind back to hid-apple" || no "unexpected hid-apple bind"
[ -e "$S/run/$T2DEV" ] && ok "attempt stamp written" || no "no stamp"

echo "H2 keyboard interface (protocol 01) is never touched"
S="$W/h2"; mk_sys "$S"; mk_dev "$S" "0003:05AC:0340.0007" apple 01 01
run_helper "$S" "0003:05AC:0340.0007" >/dev/null
empty "$S/bus/hid/drivers/apple/unbind" && empty "$S/bus/hid/drivers/magicmouse/bind" && ok "keyboard untouched" || no "keyboard interface was rebound"

echo "H3 vendor interface (subclass 00) is never touched"
S="$W/h3"; mk_sys "$S"; mk_dev "$S" "0003:05AC:0340.0006" apple 00 00
run_helper "$S" "0003:05AC:0340.0006" >/dev/null
empty "$S/bus/hid/drivers/apple/unbind" && ok "vendor interface untouched" || no "vendor interface was rebound"

echo "H4 interface hid-magicmouse already has (fixed kernel) -> nothing"
S="$W/h4"; mk_sys "$S"; mk_dev "$S" "$T2DEV" magicmouse 01 02
run_helper "$S" "$T2DEV" >/dev/null
empty "$S/bus/hid/drivers/apple/unbind" && empty "$S/bus/hid/drivers/magicmouse/bind" && [ ! -e "$S/run/$T2DEV" ] \
  && ok "already on hid-magicmouse: no write, no stamp" || no "touched a correctly bound trackpad"

echo "H5 another Apple product / malformed names -> nothing"
S="$W/h5"; mk_sys "$S"; mk_dev "$S" "0003:05AC:024F.0002" apple 01 02
run_helper "$S" "0003:05AC:024F.0002" >/dev/null
run_helper "$S" "../../etc" >/dev/null
run_helper "$S" "" >/dev/null
run_helper "$S" "0005:05AC:0340.0008" >/dev/null
empty "$S/bus/hid/drivers/apple/unbind" && ok "non-T2 product and bad names ignored" || no "rebound a device outside the T2 list"

echo "H6 every T2 keyboard/trackpad product id is accepted"
for pid in 0278 027A 027B 027C 027D 027E 027F 0280 0340; do
    S="$W/h6-$pid"; mk_sys "$S"; mk_dev "$S" "0003:05AC:$pid.0003" apple 01 02
    run_helper "$S" "0003:05AC:$pid.0003" >/dev/null
    wrote "$S/bus/hid/drivers/magicmouse/bind" "0003:05AC:$pid.0003" && ok "product $pid moved" || no "product $pid not moved"
done

echo "H7 hid-magicmouse refuses -> back on hid-apple, and only one attempt"
S="$W/h7"; mk_sys "$S"; mk_dev "$S" "$T2DEV" apple 01 02
rm -f "$S/bus/hid/drivers/magicmouse/bind"; mkdir "$S/bus/hid/drivers/magicmouse/bind"   # a write fails
out=$(run_helper "$S" "$T2DEV"); rc=$?
[ "$rc" -eq 0 ] && ok "helper still exits 0" || no "helper rc=$rc"
wrote "$S/bus/hid/drivers/apple/bind" "$T2DEV" && ok "bound back to hid-apple" || no "no fallback bind ($out)"
: > "$S/bus/hid/drivers/apple/unbind"; : > "$S/bus/hid/drivers/apple/bind"
run_helper "$S" "$T2DEV" >/dev/null
empty "$S/bus/hid/drivers/apple/unbind" && ok "second event for the same device does nothing (no loop)" || no "retried after a failed attempt"

echo "H8 hid-magicmouse not loaded and not loadable -> stays on hid-apple"
S="$W/h8"; mk_sys "$S"; mk_dev "$S" "$T2DEV" apple 01 02; rm -rf "$S/bus/hid/drivers/magicmouse"
out=$(run_helper "$S" "$T2DEV" false)
empty "$S/bus/hid/drivers/apple/unbind" && ok "not released without a driver to take it" || no "released with no hid-magicmouse ($out)"

echo "H9 hid-magicmouse not loaded but loadable -> loaded, then moved"
S="$W/h9"; mk_sys "$S"; mk_dev "$S" "$T2DEV" apple 01 02; rm -rf "$S/bus/hid/drivers/magicmouse"
cat > "$W/modprobe-stub" <<STUB
#!/bin/sh
[ "\$2" = "hid_magicmouse" ] || exit 1
mkdir -p "$S/bus/hid/drivers/magicmouse" && : > "$S/bus/hid/drivers/magicmouse/bind"
STUB
chmod +x "$W/modprobe-stub"
run_helper "$S" "$T2DEV" "$W/modprobe-stub" >/dev/null
wrote "$S/bus/hid/drivers/magicmouse/bind" "$T2DEV" && ok "module loaded and trackpad moved" || no "not moved after modprobe"

echo "H10 a later device instance (new id after re-enumeration) gets its own attempt"
S="$W/h1"; mk_dev "$S" "0003:05AC:0340.0011" apple 01 02
: > "$S/bus/hid/drivers/magicmouse/bind"
run_helper "$S" "0003:05AC:0340.0011" >/dev/null
wrote "$S/bus/hid/drivers/magicmouse/bind" "0003:05AC:0340.0011" && ok "new instance moved" || no "new instance skipped"

echo "W wiring"
awk '/is_t2_hardware; then/ && /!/ {gate=NR} /ncz_t2_trackpad_rebind_install/ {call=NR} END {exit !(gate && call && call > gate)}' "$HOOK" \
  && ok "55 installs it after the T2 hardware gate" || no "55 does not call the install after the T2 gate"
grep -q 'test-t2-trackpad-rebind.sh' "$ROOT/Makefile" && ok "registered in the Makefile verify list" || no "not registered in the Makefile"

echo "---"
echo "test-t2-trackpad-rebind: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
