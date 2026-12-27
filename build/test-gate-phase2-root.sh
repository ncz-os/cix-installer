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
[ "$FAIL" -eq 0 ] || { echo "test-gate-phase2-root: $FAIL static checks failed"; exit 1; }

# Capture the menu passed to mcopy without touching firmware or starting QEMU.
set -eu
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
EVIDENCE=$WORK DISK=fixture ESP1_LBA=1
source "$SCRIPT_DIR/lib/refind-entry.sh"
source <(sed -n '/^ncz_entry_boot() (/,/^)/p' "$GATE")
qemu-img() { :; }
mcopy() { cp "$4" "$WORK/selected"; return 1; }
k=7.4.0-test
hash=$(printf '%064d' 0)
dir=/ncz/$k-$hash-$hash
menu=$WORK/installed-refind.conf
list=$WORK/installed-esp-ncz.list
printf '::%s/vmlinuz\n::%s/initrd\n' "$dir" "$dir" > "$list"
cat > "$menu" <<EOF_MENU
menuentry "Default 7.5 and $k" {
    loader /boot/vmlinuz-7.5
}
menuentry "Previous kernel" {
    loader /boot/vmlinuz-$k
}
menuentry "NCZ-OS Rescue Partition" {
    loader $dir/vmlinuz
    initrd $dir/initrd
    options "root=PARTUUID=abcd rw"
}
menuentry "Disabled" {
    loader $dir/vmlinuz
    initrd $dir/initrd
    disabled
}
menuentry "Stable" {
    loader $dir/vmlinuz
    initrd $dir/initrd
    options "root=PARTUUID=abcd rw"
}
EOF_MENU
ncz_entry_boot alternate "$k" || :
grep -Fxq 'menuentry "Stable" {' "$WORK/selected"
grep -q ' ignore_loglevel"$' "$WORK/selected"
test "$(grep -c '^menuentry' "$WORK/selected")" = 1
SGDISK=true ROOT_PART=3 rescue_guid=abcd
ncz_entry_boot rescue "$k" || :
grep -Fxq 'menuentry "NCZ-OS Rescue Partition" {' "$WORK/selected"
printf 'menuentry "Extra" {\n loader /boot/vmlinuz-%s\n options "root=PARTUUID=abcd rw"\n}\n' "$k" > "$menu"
ncz_entry_boot alternate "$k" || :
grep -Fxq 'menuentry "Extra" {' "$WORK/selected"

# Loader and initrd must belong to the same entry.
printf 'menuentry "A" {\n loader %s/vmlinuz\n}\nmenuentry "B" {\n initrd %s/initrd\n}\n' "$dir" "$dir" > "$menu"
if ncz_refind_entry_ok "$menu" "$k" "$list"; then exit 1; fi

# Submenu directives must stay inside the emitted entry without overriding
# the loader or initrd of the parent.
cat > "$menu" <<EOF_MENU
menuentry "Stable" {
    loader $dir/vmlinuz
    submenuentry "Other" {
        loader /boot/vmlinuz-other
    }
    initrd $dir/initrd
}
EOF_MENU
ncz_refind_entry_ok "$menu" "$k" "$list" alternate > "$WORK/nested"
tail -n +3 "$WORK/nested" > "$WORK/body"
cmp "$menu" "$WORK/body"
echo "test-gate-phase2-root: $PASS static checks and menu fixtures passed"
