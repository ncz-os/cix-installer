#!/usr/bin/env bash
# test-gate-phase2-root.sh -- kvm-install-gate-gpt.sh phase 2 (after the boot) must
# read the booted disk, never EVIDENCE_ROOT: that raw root is deleted once the
# installed-target verifier has run, so reading it made every desktop/server run
# end in "installed /etc/ncz/flavour missing or invalid (missing)" after a
# healthy boot. Also: the kernel-line rEFInd check must use the shared helper
# (the hashed /ncz/<kver>-<hash>-<hash>/ layout), not a vmlinuz-<kver> grep.
set -u
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
GATE="$SCRIPT_DIR/kvm-install-gate-gpt.sh"
PASS=0; FAIL=0
ok() { echo "PASS: $1"; PASS=$((PASS + 1)); }
no() { echo "FAIL: $1"; FAIL=$((FAIL + 1)); }
P2="$(sed -n '/^DEFAULT_KVER=\$(ncz_boot_kernel_version/,/^# First-boot health:/p' "$GATE")"
[ -n "$P2" ] && ok "phase-2 kernel-line block extracted" || no "phase-2 block not found"
printf '%s\n' "$P2" | grep -v '^[[:space:]]*#' | grep -q 'EVIDENCE_ROOT' && no "phase 2 still reads the deleted EVIDENCE_ROOT" || ok "phase 2 does not read EVIDENCE_ROOT"
printf '%s\n' "$P2" | grep -q 'ncz_carve_root "\$DISK"' && ok "phase 2 carves the booted root from \$DISK" || no "phase 2 does not carve the booted disk"
printf '%s\n' "$P2" | grep -q 'ncz_refind_entry_ok' && ok "kernel-line check uses the shared rEFInd helper" || no "kernel-line check does not use ncz_refind_entry_ok"
printf '%s\n' "$P2" | grep -q "vmlinuz-'\"\$_line_kver\"" && no "legacy vmlinuz-<kver> grep is back in the gate" || ok "no legacy vmlinuz-<kver> grep"
# the root is deleted before phase 2 on the normal path (the reason for the carve)
awk '/^rm -f "\$EVIDENCE_DISK" "\$EVIDENCE_ROOT"$/{f=1} /^DEFAULT_KVER=/{if(f)ok=1} END{exit !ok}' "$GATE" && ok "EVIDENCE_ROOT is removed before phase 2 (carve is required)" || no "ordering assumption changed: re-check phase 2"
echo "test-gate-phase2-root: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
