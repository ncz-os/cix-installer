#!/bin/bash
# Verify the Sky1 CPU governor hook installs its exact tmpfiles rule on arm64
# and leaves amd64 untouched.
set -euo pipefail
REPO="$(cd "$(dirname "$0")/.." && pwd)"
HOOK="$REPO/post-install/90-ncz-cpu-performance.sh"
ROOT="$REPO/.cpu-governor-fixture"
trap 'rm -rf "$ROOT"' EXIT
rm -rf "$ROOT"

NCZ_TARGET_ARCH=arm64 NCZ_TARGET_ROOT="$ROOT/sky1" bash "$HOOK"
EXPECTED='# CPU frequency governs NPU job dispatch latency; this is a server image.
w /sys/devices/system/cpu/cpu[0-9]*/cpufreq/scaling_governor - - - - performance'
ACTUAL="$(cat "$ROOT/sky1/etc/tmpfiles.d/ncz-cpu-performance.conf")"
if [ "$ACTUAL" != "$EXPECTED" ]; then
    echo 'FAIL: Sky1 tmpfiles rule content mismatch'
    exit 1
fi
echo 'PASS: Sky1 arm64 installs the exact performance governor rule'

NCZ_TARGET_ARCH=amd64 NCZ_TARGET_ROOT="$ROOT/amd64" bash "$HOOK"
if [ -e "$ROOT/amd64/etc/tmpfiles.d/ncz-cpu-performance.conf" ]; then
    echo 'FAIL: amd64 received the Sky1 governor rule'
    exit 1
fi
echo 'PASS: amd64 does not receive the Sky1 governor rule'

mkdir -p "$ROOT/empty-bin"
printf '#!/bin/sh\nexit 0\n' > "$ROOT/empty-bin/dpkg"
chmod +x "$ROOT/empty-bin/dpkg"
PATH="$ROOT/empty-bin:$PATH" NCZ_TARGET_ARCH= NCZ_TARGET_ROOT="$ROOT/unknown" bash "$HOOK"
if [ "$(cat "$ROOT/unknown/etc/tmpfiles.d/ncz-cpu-performance.conf")" != "$EXPECTED" ]; then
    echo 'FAIL: unknown architecture did not follow the documented guard convention'
    exit 1
fi
echo 'PASS: empty architecture follows the documented guard convention'
