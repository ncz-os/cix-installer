#!/usr/bin/env bash
# test-gate-entry-boot-writeout.sh -- kvm-install-gate-gpt.sh boots the alternate and
# rescue entries on a fresh raw copy of the installed disk. The copy must be written
# out to the host disk (sync) after its last edit and before the guest starts:
# otherwise the guest's first cache flush waits for the host to write the whole copy,
# a btrfs root remount blocks on it past the device timeout, and the entry never
# offers a login although the installed system is healthy.
set -u
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
GATE="${1:-$SCRIPT_DIR/kvm-install-gate-gpt.sh}"
PASS=0; FAIL=0
ok() { echo "PASS: $1"; PASS=$((PASS + 1)); }
no() { echo "FAIL: $1"; FAIL=$((FAIL + 1)); }
FN="$(sed -n '/^ncz_entry_boot() (/,/^)/p' "$GATE" | grep -v '^[[:space:]]*#')"
[ -n "$FN" ] && ok "ncz_entry_boot extracted" || no "ncz_entry_boot not found"
line() { printf '%s\n' "$FN" | grep -n -- "$1" | tail -n 1 | cut -d: -f1; }
first() { printf '%s\n' "$FN" | grep -n -- "$1" | head -n 1 | cut -d: -f1; }
conv=$(line 'qemu-img convert .*"\$raw"')
edit_esp=$(line 'mcopy .*"\$raw@@')
edit_gpt=$(line '"\$SGDISK" -d .*"\$raw"')
wo=$(first '^[[:space:]]*sync "\$raw" || exit 1$')
boot=$(first '"\$QEMU"')
[ -n "$conv" ] && [ -n "$edit_esp" ] && [ -n "$edit_gpt" ] && [ -n "$boot" ] \
    && ok "copy, edits and boot located" || no "copy, edits or boot not located: re-check this test"
if [ -n "$wo" ]; then ok "the copy is written out with a checked sync"; else no "the copy is not written out before the boot"; wo=0; fi
[ "$wo" -gt "${conv:-0}" ] && [ "$wo" -gt "${edit_esp:-0}" ] && [ "$wo" -gt "${edit_gpt:-0}" ] \
    && ok "the write-out follows the last edit of the copy" || no "the write-out precedes an edit of the copy"
[ "$wo" -gt 0 ] && [ "$wo" -lt "${boot:-0}" ] \
    && ok "the write-out precedes the guest start" || no "the guest starts before the write-out"
printf '%s\n' "$FN" | grep -q 'file="\$raw",if=none,id=targetdisk,format=raw' \
    && ok "the guest boots the written-out copy" || no "the guest does not boot \$raw: re-check this test"
echo "test-gate-entry-boot-writeout: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
