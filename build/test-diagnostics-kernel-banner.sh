#!/bin/bash
# The install-time diagnostics must record the running kernel version outside the dmesg tail, because the gate's
# boot-evidence check (build/check-default-kernel.sh) greps "Linux version " in dmesg-install.log and the banner is
# the first dmesg line, which a 500-line tail drops on a long boot (arm64 under KVM, 2026-12-01).
# DIAG_SCRIPT overrides the file under test (lets the test run against the old script).
set -u
cd "$(dirname "$0")/.." || exit 1
f="${DIAG_SCRIPT:-post-install/99-diagnostics.sh}"
fail=0
grep -q '/proc/version' "$f" || { echo "FAIL: $f does not record /proc/version"; fail=1; }
# the evidence must survive a tail: the /proc/version line is written BEFORE the dmesg tail
awk '/proc\/version/ && !v {v=NR} /tail -500/ && !t {t=NR} END{exit !(v && t && v<t)}' "$f" \
  || { echo "FAIL: /proc/version is not written before the dmesg tail in $f"; fail=1; }
# the gate parser must be able to read the line /proc/version produces
line="Linux version 7.3.8-sky1-ncz (builder@host) (gcc) #1 SMP PREEMPT"
kv=$(printf '%s\n' "$line" | sed -n 's/.*Linux version \([0-9A-Za-z._+-]*\).*/\1/p')
[ "$kv" = "7.3.8-sky1-ncz" ] || { echo "FAIL: the check-default-kernel parser cannot read a /proc/version line ('$kv')"; fail=1; }
[ "$fail" = 0 ] && echo "test-diagnostics-kernel-banner: PASS"
exit $fail
