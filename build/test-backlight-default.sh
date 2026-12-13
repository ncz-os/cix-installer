#!/bin/sh
# Test the packaged first-boot laptop backlight default. On a laptop the first boot
# raises brightness to >= 40 % of max, once; a user-set value from a later
# boot is never clobbered (the marker in /var/lib makes it first-run only).
# Non-laptop platforms (desktop chassis / VM) are skipped.
#
# The real script runs in a sandbox: fake /sys/class/backlight, fake
# /sys/class/dmi/id/chassis_type, fake logger.
set -u
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PKG="$SCRIPT_DIR/../packaging/ncz-boot-fixes/root/usr/lib"
T="$(mktemp -d "${TMPDIR:-/tmp}/test-backlight.XXXXXX")"
trap 'rm -rf "$T"' EXIT
PASS=0; FAIL=0
ok() { echo "PASS: $1"; PASS=$((PASS + 1)); }
no() { echo "FAIL: $1"; FAIL=$((FAIL + 1)); }
cp "$PKG/ncz/ncz-backlight-default" "$T/bldef"
cp "$PKG/systemd/system/ncz-backlight-default.service" "$T/unit"

# --- the unit: oneshot, before greetd, wanted by graphical.target -----------
grep -qx 'Type=oneshot' "$T/unit" && ok "unit: Type=oneshot" || no "unit is not a oneshot"
grep -qx 'WantedBy=graphical.target' "$T/unit" && ok "unit: WantedBy=graphical.target" || no "unit not wanted by graphical.target"
grep -qx 'After=basic.target systemd-udev-trigger.service' "$T/unit" && ok "unit orders after basic and udev trigger" || no "unit has incorrect early ordering"
! grep -Eq '^After=.*(multi-user.target|systemd-udev-settle.service)' "$T/unit" && ok "unit avoids late ordering" || no "unit has late ordering"
grep -qx 'Before=greetd.service' "$T/unit" && ok "unit: Before=greetd.service (first frame at readable brightness)" || no "unit does not order before greetd"
grep -qx 'ExecStart=/usr/lib/ncz/ncz-backlight-default' "$T/unit" && ok "unit runs the backlight script" || no "unit does not run the script"

# --- sandbox ----------------------------------------------------------------
SYS="$T/sys"; SB="$T/bin"
mkdir -p "$SYS/class/backlight" "$SYS/class/dmi/id" "$SYS/devices/virtual/dmi/id" "$SB"
# The marker lands in $T/varlib-ncz (the sed-rewritten /var/lib/ncz). Create
# it up front: has_marker() must be able to see a marker even if the script's
# own install -d is unavailable, and each sub-test's rm -rf only removes the
# marker file's parent's contents, never the dir itself.
mkdir -p "$T/varlib-ncz"
# panel backlight: max 4882 (the Dell test laptop panel), low initial 342 (7 %)
mkdir -p "$SYS/class/backlight/intel_backlight"
echo 4882 > "$SYS/class/backlight/intel_backlight/max_brightness"
echo 342  > "$SYS/class/backlight/intel_backlight/brightness"
chmod 644 "$SYS/class/backlight/intel_backlight/brightness" "$SYS/class/backlight/intel_backlight/max_brightness"
# a small dummy (USB/ACPI) that must NOT be picked (max < 16)
mkdir -p "$SYS/class/backlight/usb-dummy"
echo 4 > "$SYS/class/backlight/usb-dummy/max_brightness"
echo 2 > "$SYS/class/backlight/usb-dummy/brightness"
cat > "$SB/logger" <<'LOGGERSTUB'
#!/bin/sh
[ -n "${FLOG:-}" ] && echo "$*" >> "${FLOG}"
exit 0
LOGGERSTUB
cat > "$SB/sleep" <<'SLEEPSTUB'
#!/bin/sh
echo "$*" >> "$PANEL_FIXTURE/polls"
[ "${REAL_SLEEP:-0}" = 1 ] && /bin/sleep "$@"
if [ -d "$PANEL_FIXTURE/late-panel" ]; then
    mv "$PANEL_FIXTURE/late-panel" "$PANEL_FIXTURE/sys/class/backlight/intel_backlight"
fi
SLEEPSTUB
chmod +x "$SB/"*

set_laptop() { echo "$1" > "$SYS/class/dmi/id/chassis_type"; }   # 9=laptop, 3=desktop
run_bl() {  # run_bl -> exit code; journal in $T/journal
    sed -e "s#/sys/class/backlight#$SYS/class/backlight#g" \
        -e "s#/sys/class/dmi#$SYS/class/dmi#g" \
        -e "s#/sys/class/power_supply#$SYS/class/power_supply#g" \
        -e "s#/sys/devices/virtual/dmi#$SYS/devices/virtual/dmi#g" \
        -e "s#/var/lib/ncz#$T/varlib-ncz#g" \
        "$T/bldef" > "$T/run-bl"
    PATH="$SB:/bin:/usr/bin" \
    FLOG="$T/journal" PANEL_FIXTURE="$T" \
    NCZ_BACKLIGHT_WAIT_S="${1:-20}" /bin/sh "$T/run-bl"
}
reset_panel() {  # reset the panel to a known low brightness
    echo 342 > "$SYS/class/backlight/intel_backlight/brightness"
}
has_marker() { [ -e "$T/varlib-ncz/backlight-default-applied" ]; }
# Portable millisecond clock: %N is GNU-only, so validate the digits and fall
# back to whole seconds rather than failing the arithmetic below. Length
# decides the scale: 10 digits is bare %s seconds (scaled *1000); 12+ digits
# (the ????????????* pattern) is %s%N nanoseconds (scaled /1000000). The only
# other shape -- exactly 11 digits -- is also treated as seconds.
now_ms() {
    t=$(date +%s%N 2>/dev/null) || t=""
    case "$t" in
        '' | *[!0-9]*) t=$(date +%s); t=$((t * 1000)) ;;
        *) case "$t" in
               ????????????*) t=$((t / 1000000)) ;;
               *) t=$((t * 1000)) ;;
           esac ;;
    esac
    printf '%s' "$t"
}
# Shell FUNCTION (not a variable): invoke as $(polls) to count how many 1s
# polls the last run_bl performed (the sleep stub logs each call). Reset with
# `: > "$T/polls"` before run_bl. This is race-free: run_bl executes the
# helper synchronously in the foreground and the stub appends synchronously,
# so by the time run_bl returns every stub write is visible. Deterministic
# proof a wait ran (or was skipped), unlike wall-clock lower bounds, which
# flake with host load and clock granularity.
polls() { wc -l < "$T/polls" 2>/dev/null | awk '{print $1}' || echo 0; }
# Fresh counter for a wait-loop scenario: remove the state file so the script
# starts at zero. Without it a leftover count from a previous block shifts
# every boot (e.g. boot 1 would record 2, not 1).
reset_counter() { rm -f "$COUNTER"; }

# (1) laptop + first boot (no marker) + low brightness -> raised to >= 40 %
set_laptop 9; rm -f "$T/varlib-ncz/backlight-default-applied"; reset_panel
run_bl; rc=$?
[ "$rc" = 0 ] && ok "(1) laptop first boot: script exits 0" || no "(1) rc=$rc"
new=$(cat "$SYS/class/backlight/intel_backlight/brightness")
max=$(cat "$SYS/class/backlight/intel_backlight/max_brightness")
[ "$new" -ge $((max * 40 / 100)) ] && ok "(1) brightness raised to $new >= 40% of $max" || no "(1) brightness $new < 40% of $max"
has_marker && ok "(1) marker created (first-run done)" || no "(1) no marker after first run"
grep -q 'first boot' "$T/journal" && ok "(1) diagnostic logged" || no "(1) no diagnostic"

# (2) laptop + marker present + user set a low value -> NOT clobbered
set_laptop 9; echo 100 > "$SYS/class/backlight/intel_backlight/brightness"
run_bl; rc=$?
[ "$rc" = 0 ] && ok "(2) marker present: script exits 0" || no "(2) rc=$rc"
[ "$(cat "$SYS/class/backlight/intel_backlight/brightness")" = 100 ] \
    && ok "(2) user value 100 preserved (not clobbered)" \
    || no "(2) user value clobbered to $(cat "$SYS/class/backlight/intel_backlight/brightness")"

# (3) desktop chassis (3) -> skipped, no marker
set_laptop 3; rm -f "$T/varlib-ncz/backlight-default-applied"; reset_panel
run_bl; rc=$?
[ "$rc" = 0 ] && ok "(3) desktop: script exits 0" || no "(3) rc=$rc"
[ "$(cat "$SYS/class/backlight/intel_backlight/brightness")" = 342 ] \
    && ok "(3) desktop: brightness untouched (342)" \
    || no "(3) desktop: brightness changed"
! has_marker && ok "(3) desktop: no marker created (will re-check)" || no "(3) desktop: marker wrongly created"

# (4) no DMI chassis_type (VM) -> skipped
rm -f "$SYS/class/dmi/id/chassis_type"; rm -f "$T/varlib-ncz/backlight-default-applied"; reset_panel
run_bl; rc=$?
[ "$rc" = 0 ] && ok "(4) no DMI: script exits 0" || no "(4) rc=$rc"
[ "$(cat "$SYS/class/backlight/intel_backlight/brightness")" = 342 ] \
    && ok "(4) no DMI: brightness untouched" \
    || no "(4) no DMI: brightness changed"
! has_marker && ok "(4) no DMI: no marker" || no "(4) no DMI: marker wrongly created"

# (8) chassis 8 (Portable) IS a laptop - the DELL Inspiron 5521 case that
# booted at 7 % because 8 was missing from the accepted list.
set_laptop 8; rm -f "$T/varlib-ncz/backlight-default-applied"; reset_panel
run_bl; rc=$?
[ "$rc" = 0 ] && ok "(8) chassis 8: runs" || no "(8) rc=$rc"
got=$(cat "$SYS/class/backlight/intel_backlight/brightness")
[ "$got" = "1952" ] && ok "(8) chassis 8 (Portable) raised to 40 % ($got)" \
    || no "(8) chassis 8: brightness $got, want 1952"
has_marker && ok "(8) chassis 8: marker written" || no "(8) chassis 8: no marker"

# (9) a desktop chassis code with a battery and a panel is still portable
set_laptop 3; mkdir -p "$SYS/class/power_supply/BAT0"
rm -f "$T/varlib-ncz/backlight-default-applied"; reset_panel
: > "$T/polls"
start=$(now_ms)
REAL_SLEEP=1 run_bl 3; rc=$?
ms=$(( $(now_ms) - start ))
got=$(cat "$SYS/class/backlight/intel_backlight/brightness")
# polls is 0 here by design: the panel is present, so find_panel succeeds on
# the first check, the wait loop body never executes, and the sleep stub is
# never called. (polls counts stub sleep calls, not run_bl invocations.)
[ "$rc" = 0 ] && [ "$ms" -lt 2000 ] && [ "$(polls)" = 0 ] && has_marker && [ "$got" = "1952" ] && ok "(9) desktop chassis + battery: raised anyway ($got)" \
    || no "(9) chassis 3 with battery: $got, want 1952"
rm -rf "$SYS/class/power_supply/BAT0"

# (5) the dummy (max<16) is not the device chosen; only the panel is written
set_laptop 9; rm -f "$T/varlib-ncz/backlight-default-applied"; reset_panel
run_bl
[ "$(cat "$SYS/class/backlight/usb-dummy/brightness")" = 2 ] \
    && ok "(5) the USB/ACPI dummy (max<16) is not touched" \
    || no "(5) the dummy was written"

# Publish the panel from the sleep stub after the first unsuccessful poll.
rm -f "$T/varlib-ncz/backlight-default-applied"
echo 2 > "$T/varlib-ncz/backlight-default-timeouts"
reset_panel
mv "$SYS/class/backlight/intel_backlight" "$T/late-panel"
: > "$T/polls"
start=$(now_ms)
REAL_SLEEP=1 run_bl 3; rc=$?
ms=$(( $(now_ms) - start ))
if [ "$rc" = 0 ] && [ "$ms" -lt 3000 ] && [ "$(polls)" = 1 ] && has_marker &&
    [ "$(cat "$SYS/class/backlight/intel_backlight/brightness" 2>/dev/null)" = 1952 ] &&
    [ ! -e "$T/varlib-ncz/backlight-default-timeouts" ]; then
    ok "late panel raised to 40% and marker written"
else
    no "late panel default was not applied"
fi

rm -rf "$SYS/class/backlight/intel_backlight" "$SYS/class/backlight/usb-dummy" "$T/late-panel"
rm -f "$T/varlib-ncz/backlight-default-applied"
: > "$T/journal"
: > "$T/polls"
run_bl 2; rc=$?
if [ "$rc" = 0 ] && ! has_marker &&
    [ "$(cat "$T/polls")" = "$(printf '1\n1')" ] &&
    grep -q 'no usable panel backlight after 2s; timeout 1 of 3' "$T/journal"; then
    ok "absent panel exits after two retries, logs the wait, and leaves no marker"
else
    no "absent panel did not exit and log as expected"
fi

# Exercise real elapsed time for cases where an unintended wait blocks greetd.
COUNTER="$T/varlib-ncz/backlight-default-timeouts"
rm -f "$COUNTER" "$T/varlib-ncz/backlight-default-applied"
set_laptop 3
mkdir -p "$SYS/class/power_supply/BAT0"
: > "$T/polls"
start=$(now_ms)
REAL_SLEEP=1 run_bl 3; rc=$?
ms=$(( $(now_ms) - start ))
if [ "$rc" = 0 ] && [ "$ms" -lt 2000 ] && [ "$(polls)" = 0 ] && ! has_marker && [ ! -e "$COUNTER" ]; then
    ok "battery without panel exits immediately without state (${ms}ms)"
else
    no "battery without panel: rc=$rc elapsed=${ms}ms or unexpected state"
fi
rm -rf "$SYS/class/power_supply/BAT0"
set_laptop 9
: > "$T/journal"
# The per-boot loop below must start from a clean counter: reset_counter
# removes any leftover state so boot 1 genuinely records count 1.
reset_counter
for boot in 1 2 3; do
    : > "$T/polls"
    start=$(now_ms)
    REAL_SLEEP=1 run_bl 3; rc=$?
    ms=$(( $(now_ms) - start ))
    if [ "$rc" = 0 ] && [ "$(polls)" = 3 ] && [ "$ms" -ge 2800 ] && [ "$(cat "$COUNTER")" = "$boot" ] && ! has_marker &&
        grep -q "timeout $boot of 3" "$T/journal" &&
        { [ "$boot" -lt 3 ] || grep -q 'stopping waits after three timeouts' "$T/journal"; }; then
        ok "missing panel boot $boot times out and records count (${ms}ms)"
    else
        no "missing panel boot $boot: rc=$rc elapsed=${ms}ms or incorrect state"
    fi
done
: > "$T/polls"
: > "$T/journal"
start=$(now_ms)
REAL_SLEEP=1 run_bl 3; rc=$?
ms=$(( $(now_ms) - start ))
if [ "$rc" = 0 ] && [ "$ms" -lt 2000 ] && [ "$(polls)" = 0 ] && [ "$(cat "$COUNTER")" = 3 ] && [ ! -s "$T/journal" ]; then
    ok "fourth boot skips wait (${ms}ms)"
else
    no "fourth boot: rc=$rc elapsed=${ms}ms or incorrect state"
fi
# (e) garbage in the counter file after the loop (state was 3): record_timeout
# treats the corrupt value as zero, so it writes 1 -- it does not continue
# from a bogus count, crash, or skip the wait.
# Both signals are asserted: polls==3 proves the wait loop ran all three
# iterations, ms>=2800 proves real waiting happened (three `sleep 1`
# calls take >=3s; 2800 leaves headroom for scheduling jitter).
echo garbage > "$COUNTER"
: > "$T/polls"
: > "$T/journal"
start=$(now_ms)
REAL_SLEEP=1 run_bl 3; rc=$?
ms=$(( $(now_ms) - start ))
if [ "$rc" = 0 ] && [ "$(polls)" = 3 ] && [ "$ms" -ge 2800 ] && [ "$(cat "$COUNTER")" = 1 ] &&
    grep -q 'timeout 1 of 3' "$T/journal"; then
    ok "garbage counter starts at zero (${ms}ms)"
else
    no "garbage counter: rc=$rc elapsed=${ms}ms or incorrect count"
fi

echo "test-backlight-default: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
