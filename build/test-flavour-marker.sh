#!/usr/bin/env bash
# Jason Perlow <jperlow@gmail.com>
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/.." && pwd)
SCRATCH="$ROOT/.flavour-marker-test.$$"
mkdir -p "$SCRATCH"
trap 'rm -rf "$SCRATCH"' EXIT
HOOK="$ROOT/post-install/49-flavour-marker.sh"
run_case() {
    local variant="$1" expected="$2" name="$3" rc=0
    rm -rf "$SCRATCH/root"
    if BUILD_VARIANT="$variant" NCZ_ROOT="$SCRATCH/root" bash "$HOOK" >"$SCRATCH/out" 2>&1; then rc=0; else rc=$?; fi
    if [ "$expected" = reject ]; then
        [ "$rc" -ne 0 ] && [ ! -e "$SCRATCH/root/etc/ncz/flavour" ] || { echo "FAIL $name"; return 1; }
    else
        [ "$rc" -eq 0 ] && [ "$(cat "$SCRATCH/root/etc/ncz/flavour")" = "$expected" ] || { echo "FAIL $name"; return 1; }
    fi
    echo "PASS $name"
}
run_case desktop desktop desktop
run_case server server server
run_case headless server headless-alias
run_case invalid reject invalid-value
echo "flavour marker: 4 cases passed"
