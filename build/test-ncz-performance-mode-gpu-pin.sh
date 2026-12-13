#!/bin/bash
# test-ncz-performance-mode-gpu-pin.sh -- the GPU pin in ncz-performance-mode must wait for the
# mali devfreq/power nodes, write, read back, and fail loud (2026-12-12, O6N: the service ran at
# ~2 s, mali_kbase was (re)probed at ~5 s by ncz-gpu-switcher, the old write-if-writable skipped
# silently and the GPU sat on simple_ondemand at 72 MHz).
#
# Runs the real script against a fake sysfs tree (NCZ_PERF_SYSFS) with a logger stub.
#   bash build/test-ncz-performance-mode-gpu-pin.sh            test the packaged script
#   NCZ_PM_SCRIPT=<path> bash build/test-ncz-performance-mode-gpu-pin.sh
#   NCZ_PM_SCRIPT=<path> NCZ_PM_UNIT=<path> ...
#       run the same cases against another script/unit, e.g. the old ones (expected to FAIL: control)
set -uo pipefail
ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
PKG=$ROOT/packaging/ncz-boot-fixes/root/usr/lib
SCRIPT=${NCZ_PM_SCRIPT:-$PKG/ncz/ncz-performance-mode}
UNIT=${NCZ_PM_UNIT:-$PKG/systemd/system/ncz-performance-mode.service}
W=$(mktemp -d "$ROOT/build/pm-gpu-pin.XXXXXX")
trap 'rm -rf -- "$W"' EXIT
PASS=0; FAILS=0
ok()  { echo "ok   $1"; PASS=$((PASS+1)); }
bad() { echo "FAIL $1"; FAILS=$((FAILS+1)); }
check() { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1: got '$2' want '$3'"; fi; }

mkdir -p "$W/bin"
cat > "$W/bin/logger" <<'STUB'
#!/bin/sh
printf '%s\n' "$*" >> "$LOGFILE"
STUB
chmod +x "$W/bin/logger"

# fake_gpu DIR [driver]: the CIXH5000 nodes as they look after mali_kbase binds
fake_gpu() {
    local s=$1
    mkdir -p "$s/bus/platform/devices/CIXH5000:00" "$s/class/devfreq/CIXH5000:00" \
        "$s/devices/genpd:0:CIXH5000:00/power" "$s/devices/platform/CIXH5000:00/power"
    mkdir -p "$s/bus/platform/drivers/mali"
    [ "${2:-driver}" = nodriver ] || ln -sfn "$s/bus/platform/drivers/mali" "$s/bus/platform/devices/CIXH5000:00/driver"
    echo simple_ondemand > "$s/class/devfreq/CIXH5000:00/governor"
    echo auto > "$s/devices/genpd:0:CIXH5000:00/power/control"
    echo auto > "$s/devices/platform/CIXH5000:00/power/control"
}
fake_npu() {
    mkdir -p "$1/class/devfreq/CIXH4000:00"
    echo simple_ondemand > "$1/class/devfreq/CIXH4000:00/governor"
}
# run NAME ACTION [env...]: sets RC, ELAPSED, LOG
run() {
    local name=$1 action=$2; shift 2
    LOGFILE=$W/$name.log; : > "$LOGFILE"
    local t0=$SECONDS
    env LOGFILE="$LOGFILE" PATH="$W/bin:$PATH" NCZ_PERF_SYSFS="$W/$name" "$@" bash "$SCRIPT" "$action" > "$W/$name.out" 2>&1
    RC=$?; ELAPSED=$((SECONDS - t0)); LOG=$(cat "$LOGFILE")
}
gov()   { cat "$W/$1/class/devfreq/CIXH5000:00/governor" 2>/dev/null; }
genpd() { cat "$W/$1/devices/genpd:0:CIXH5000:00/power/control" 2>/dev/null; }
pctl()  { cat "$W/$1/devices/platform/CIXH5000:00/power/control" 2>/dev/null; }

echo "== script under test: $SCRIPT"

echo "== 1. nodes already present: pinned and verified"
fake_gpu "$W/present"; fake_npu "$W/present"
run present on NCZ_GPU_PIN_WAIT_SEC=3 NCZ_GPU_PIN_POLL_SEC=0.1
check "present: exit 0" "$RC" 0
check "present: governor performance" "$(gov present)" performance
check "present: genpd on" "$(genpd present)" on
check "present: platform power/control on" "$(pctl present)" on
check "present: NPU governor untouched" "$(cat "$W/present/class/devfreq/CIXH4000:00/governor")" simple_ondemand
case $LOG in *"GPU pinned and verified"*) ok "present: journal line says verified";; *) bad "present: no verified line: $LOG";; esac

echo "== 2. nodes appear late (mali probed after the unit started): applied"
mkdir -p "$W/late/bus/platform/devices/CIXH5000:00"
( sleep 1; fake_gpu "$W/late" ) &
BG=$!
run late on NCZ_GPU_PIN_WAIT_SEC=10 NCZ_GPU_PIN_POLL_SEC=0.1
wait "$BG" 2>/dev/null
check "late: exit 0" "$RC" 0
check "late: governor performance" "$(gov late)" performance
check "late: genpd on" "$(genpd late)" on
check "late: platform power/control on" "$(pctl late)" on
[ "$ELAPSED" -ge 1 ] && ok "late: it waited for the nodes (${ELAPSED}s)" || bad "late: did not wait (${ELAPSED}s)"

echo "== 3. nodes never appear: bounded, non-zero, err log"
mkdir -p "$W/never/bus/platform/devices/CIXH5000:00"
run never on NCZ_GPU_PIN_WAIT_SEC=2 NCZ_GPU_PIN_POLL_SEC=0.1
[ "$RC" -ne 0 ] && ok "never: exit non-zero ($RC)" || bad "never: exited 0 (silent skip)"
[ "$ELAPSED" -le 5 ] && ok "never: bounded (${ELAPSED}s)" || bad "never: took ${ELAPSED}s"
case $LOG in *"-p daemon.err"*"GPU pin FAILED"*) ok "never: err-priority log";; *) bad "never: no err log: $LOG";; esac

echo "== 4. driver bound but readback mismatch: fail loud"
fake_gpu "$W/mismatch"
rm "$W/mismatch/class/devfreq/CIXH5000:00/governor"; ln -s /dev/null "$W/mismatch/class/devfreq/CIXH5000:00/governor"
run mismatch on NCZ_GPU_PIN_WAIT_SEC=3 NCZ_GPU_PIN_POLL_SEC=0.1
[ "$RC" -ne 0 ] && ok "mismatch: exit non-zero ($RC)" || bad "mismatch: exited 0"
case $LOG in *"-p daemon.err"*"readback mismatch"*"governor"*) ok "mismatch: err log names the governor";; *) bad "mismatch: no err log: $LOG";; esac

echo "== 5. no GPU platform device (generic arm64): skipped, exit 0, no wait"
mkdir -p "$W/nogpu"
run nogpu on NCZ_GPU_PIN_WAIT_SEC=5 NCZ_GPU_PIN_POLL_SEC=0.1
check "nogpu: exit 0" "$RC" 0
[ "$ELAPSED" -le 1 ] && ok "nogpu: no wait" || bad "nogpu: waited ${ELAPSED}s"

echo "== 6. off leaves the GPU alone and never writes simple_ondemand"
fake_gpu "$W/off"; fake_npu "$W/off"
echo performance > "$W/off/class/devfreq/CIXH5000:00/governor"; echo on > "$W/off/devices/genpd:0:CIXH5000:00/power/control"
run off off
check "off: exit 0" "$RC" 0
check "off: GPU governor untouched" "$(gov off)" performance
check "off: genpd untouched" "$(genpd off)" on
check "off: NPU governor untouched" "$(cat "$W/off/class/devfreq/CIXH4000:00/governor")" simple_ondemand
if grep -nE '(printf|echo)[^#]*simple_ondemand|CIXH4000[^#]*>' "$SCRIPT" | grep -v '^[0-9]*:[[:space:]]*#' >/dev/null; then
    bad "script writes simple_ondemand or CIXH4000"; else ok "script never writes simple_ondemand or CIXH4000"; fi

echo "== 7. unit ordering and constraints"
grep -E '^After=.*ncz-gpu-switcher\.service' "$UNIT" >/dev/null && ok "unit: After=ncz-gpu-switcher.service" || bad "unit: not ordered after the switcher"
grep -qx 'Before=greetd.service' "$UNIT" && ok "unit: Before=greetd.service kept" || bad "unit: Before=greetd lost"
for c in ConditionPathExists=/etc/ncz/enable-fixes ConditionPathExists=!/etc/ncz/no-auto-fixes ConditionPathExists=/usr/lib/ncz/ncz-performance-mode ConditionArchitecture=arm64; do
    grep -qx "$c" "$UNIT" && ok "unit: $c kept" || bad "unit: $c lost"
done
grep -qE '^TimeoutStartSec=[0-9]+$' "$UNIT" && ok "unit: TimeoutStartSec bounds the unit" || bad "unit: no TimeoutStartSec"

echo "-- $PASS passed, $FAILS failed"
[ "$FAILS" -eq 0 ]
