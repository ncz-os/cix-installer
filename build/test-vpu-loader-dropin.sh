#!/usr/bin/env bash
# test-vpu-loader-dropin.sh -- post-install/81-vpu.sh must point load-modules.service at the
# ncz-boot-fixes loader (decode + encode nodes by driver name), and fail loudly when that
# loader is missing. Since 850c4cbe nothing else replaced the vendor /usr/bin/load-modules.sh,
# so /dev/video-cixenc0 was never created and the installed-target verifier's encode-node
# check could not pass whatever the bootloader did.
set -u
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
HOOK="$SCRIPT_DIR/../post-install/81-vpu.sh"
T="$(mktemp -d "${TMPDIR:-$SCRIPT_DIR}/.test-vpu-loader.XXXXXX")"
trap 'rm -rf "$T"' EXIT
PASS=0; FAIL=0
ok() { echo "PASS: $1"; PASS=$((PASS + 1)); }
no() { echo "FAIL: $1"; FAIL=$((FAIL + 1)); }

sed -n '/^NCZ_LOADER=/,/^exit 0$/p' "$HOOK" > "$T/blk.sh"
grep -q 'ExecStart=\$NCZ_LOADER' "$T/blk.sh" && ok "drop-in step extracted from 81-vpu.sh" || no "no drop-in step in 81-vpu.sh"
# point the absolute paths at the sandbox
mkdir -p "$T/root/usr/lib/ncz" "$T/root/etc/systemd/system"
sed "s#/usr/lib/ncz/#$T/root/usr/lib/ncz/#g; s#/etc/systemd/system/#$T/root/etc/systemd/system/#g" "$T/blk.sh" > "$T/run.sh"

bash "$T/run.sh" > "$T/missing.out" 2>&1; rc=$?
[ "$rc" = 1 ] && grep -q 'ncz-boot-fixes) is missing' "$T/missing.out" && ok "loader missing -> ERROR, exit 1" || { no "missing loader not reported (rc=$rc)"; cat "$T/missing.out"; }

printf '#!/bin/sh\n' > "$T/root/usr/lib/ncz/load-modules.sh"; chmod 0755 "$T/root/usr/lib/ncz/load-modules.sh"
bash "$T/run.sh" > "$T/ok.out" 2>&1; rc=$?
D="$T/root/etc/systemd/system/load-modules.service.d/10-ncz-loader.conf"
[ "$rc" = 0 ] && [ -f "$D" ] && ok "loader present -> drop-in written, exit 0" || { no "drop-in not written (rc=$rc)"; cat "$T/ok.out"; }
# a reset ExecStart= then ours, as systemd requires for a oneshot unit's replacement command
awk '/^\[Service\]$/{s=1} s&&/^ExecStart=$/{r=1} r&&/^ExecStart=\/.*\/usr\/lib\/ncz\/load-modules.sh$/{ok=1} END{exit !ok}' "$D" \
    && ok "drop-in resets ExecStart= and runs the ncz loader" || { no "drop-in content wrong"; cat "$D"; }
echo "test-vpu-loader-dropin: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
