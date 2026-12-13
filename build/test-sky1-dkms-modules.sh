#!/bin/bash
set -u
ROOT=$(cd "$(dirname "$0")/.." && pwd)
T="$ROOT/.sky1-dkms-fixtures.$$"
trap 'rm -rf "$T"' EXIT
CHECK="$ROOT/build/check-sky1-dkms-modules.sh"
pass=0 fail=0
ok() { pass=$((pass+1)); echo "PASS: $1"; }
bad() { fail=$((fail+1)); echo "FAIL: $1"; }
make_root() {
    mkdir -p "$1/usr/lib/modules/7.3.5-sky1-ncz/updates/dkms" \
        "$1/usr/lib/modules/7.4.0-rc3-sky1-ncz/updates/dkms"
    touch "$1/usr/lib/modules/7.3.5-sky1-ncz/updates/dkms/aipu.ko" \
        "$1/usr/lib/modules/7.4.0-rc3-sky1-ncz/updates/dkms/aipu.ko"
}
make_root "$T/good"
if "$CHECK" --root "$T/good"; then ok 'aipu present for both shipped kernels'; else bad 'complete two-kernel root rejected'; fi
cp -a "$T/good" "$T/missing-one"
rm "$T/missing-one/usr/lib/modules/7.4.0-rc3-sky1-ncz/updates/dkms/aipu.ko"
if "$CHECK" --root "$T/missing-one" >/dev/null 2>&1; then bad 'missing aipu for one kernel accepted'; else ok 'missing aipu for one kernel rejected'; fi
cp -a "$T/good" "$T/empty"
rm -rf "$T/empty/usr/lib/modules/7.3.5-sky1-ncz/updates/dkms" "$T/empty/usr/lib/modules/7.4.0-rc3-sky1-ncz/updates/dkms"
mkdir -p "$T/empty/usr/lib/modules/7.3.5-sky1-ncz/updates/dkms" "$T/empty/usr/lib/modules/7.4.0-rc3-sky1-ncz/updates/dkms"
if "$CHECK" --root "$T/empty" >/dev/null 2>&1; then bad 'empty module directories accepted'; else ok 'empty module directories rejected'; fi
echo "sky1-dkms-modules tests: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
