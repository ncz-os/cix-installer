#!/bin/bash
set -eu
cd "$(dirname "$0")/.."
w=$(mktemp -d)
trap 'rm -rf "$w"' EXIT
cp build/kvm-install-gate-matrix.sh "$w"
touch "$w/img"
cat >"$w/kvm-install-gate-gpt.sh" <<'GATE'
echo "UI CHECK PASS (stub)"
if [ "$NCZ_GATE_SERVER_OFFLINE" = 1 ] || [ "${wrong:-0}" = 1 ]; then
    echo 'GATE PASS (server-offline-negative): stub'
else
    echo 'GATE PASS (phase 1+2): stub'
fi
exit "${gate_rc:-0}"
GATE
matrix() { bash "$w/kvm-install-gate-matrix.sh" "$w/img" "$w/work" "$@" >/dev/null 2>&1; }
matrix '   ' && exit 1
matrix server-offline-negative && exit 1
wrong=1 matrix server server-offline-negative && exit 1
matrix server server-offline-negative
if gate_rc=17 matrix server; then exit 1; fi
grep -Fq "FAIL(rc=17)" "$w/work/matrix.tsv"
gate=build/kvm-install-gate-gpt.sh
source <(sed -n '/^ncz_extract_part() {/,/^}/p; /^ncz_last_partnum()/,/^# Read the actual Btrfs tree/p' "$gate")
PATH=$PATH:/usr/sbin
SGDISK=sgdisk DEBUGFS=debugfs
truncate -s 512 "$w/img"
ncz_blank_target "$w/img" 512
rc=0; ncz_blank_target "$w/img" 513 || rc=$?
[ "$rc" = 2 ]

# cmp also returns 1 on EOF if the evidence shrinks after the size check.
cmp() {
    truncate -s 256 "$w/img"
    command cmp "$@"
}
rc=0; ncz_blank_target "$w/img" 512 2>"$w/error" || rc=$?
[ "$rc" = 2 ]
unset -f cmp

# partman can have written a GPT and formatted a root before the fetch fails.
# All images here are regular files. No loop device or mount is needed.
disk=$w/gpt
size=$((32*1024*1024))
check_target() {
    local rc=0
    ncz_blank_target "$disk" "$size" || rc=$?
    [ "$rc" = "$1" ] || { echo "$2: expected $1, got $rc" >&2; exit 1; }
}
truncate -s "$size" "$disk"
sgdisk -o "$disk" >/dev/null
check_target 0 empty-gpt
sgdisk -n 1:2048:4095 -t 1:ef00 -n 2:4096:0 "$disk" >/dev/null
check_target 0 partitioned
bad_table() { sgdisk "$@"; return 3; }
SGDISK=bad_table check_target 2 failed-probe
( ncz_extract_part() { return 1; }; check_target 2 failed-read )
printf stale | dd of="$disk" bs=1 seek=1048576 conv=notrunc status=none
check_target 0 stale-esp
dd if=/dev/zero of="$disk" bs=1M seek=1 count=1 conv=notrunc status=none
write_root() { dd if="$w/root" of="$disk" bs=1M seek=2 conv=notrunc status=none; }
printf unknown > "$w/root"
write_root
check_target 2 unreadable-root
truncate -s 24M "$w/root"
mke2fs -q -F -t ext4 "$w/root"
write_root
check_target 0 empty-ext4
DEBUGFS=false check_target 2 debugfs-error
DEBUGFS=true check_target 2 no-lookup-result
edit_root() { debugfs -w -R "$1" "$w/root" >/dev/null 2>&1; }
for dir in etc usr usr/lib target var var/lib; do edit_root "mkdir /$dir"; done
for path in /etc/os-release /usr/lib/os-release /.installed /target/.installed /var/lib/dpkg; do
    if [ "$path" = /var/lib/dpkg ]; then edit_root "mkdir $path"
    else edit_root "write /dev/null $path"; fi
    write_root
    check_target 1 "$path"
    if [ "$path" != /var/lib/dpkg ]; then edit_root "rm $path"; fi
done

# The root still contains /var/lib/dpkg. A successful but incomplete
# listing must not turn the installed disk into an empty GPT or ESP only.
truncated_table() { sgdisk "$@" | sed '/^Number /q'; }
esp_only() { sgdisk "$@" | sed '/^ *2  /d'; }
SGDISK=truncated_table check_target 2 missing-rows
SGDISK=esp_only check_target 2 missing-last-row
# Clearing the entries leaves the same bytes behind. Verify the fixture.
sgdisk -o "$disk" >/dev/null
cmp -s -n "$(stat -c %s "$w/root")" -i 2097152:0 "$disk" "$w/root"
check_target 2 cleared-gpt

if command -v mkfs.btrfs >/dev/null && command -v btrfs >/dev/null; then
    size=$((160*1024*1024))
    disk=$w/btrfs-gpt
    truncate -s "$size" "$disk"
    sgdisk -n 1:2048:4095 -t 1:ef00 -n 2:4096:0 "$disk" >/dev/null
    mkdir -p "$w/tree/@rootfs/etc"
    for rc in 0 1; do
        truncate -s 128M "$w/root"
        mkfs.btrfs -q -f -r "$w/tree" "$w/root"
        write_root
        check_target "$rc" btrfs
        touch "$w/tree/@rootfs/etc/os-release"
    done
fi

# The phase-two static assertions must affect the exit code even when the
# subsequent boot-menu fixtures pass.
cp build/test-gate-phase2-root.sh "$w/"
mkdir "$w/lib"
cp build/lib/refind-entry.sh "$w/lib/"
sed '/^DEFAULT_KVER=$(ncz_boot_kernel_version/a echo EVIDENCE_ROOT' build/kvm-install-gate-gpt.sh > "$w/kvm-install-gate-gpt.sh"
if bash "$w/test-gate-phase2-root.sh" > "$w/phase2"; then exit 1; fi
grep -q '^FAIL: phase 2 still reads' "$w/phase2"
