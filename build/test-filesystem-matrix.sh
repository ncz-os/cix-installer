#!/bin/bash
set -eu
cd "$(dirname "$0")/.."
w=$(mktemp -d)
trap 'rm -rf "$w"' EXIT
WORK=$w GATE_FS=btrfs DISK_GB=1
g=build/kvm-install-gate-gpt.sh
source <(sed -n '/^ncz_root_evidence() (/,/^)/p' "$g")
ncz_extract_part() { :; }
btrfs() {
    # The evidence reader needs content and symlinks. Restoring foreign owners
    # or security xattrs is unavailable to an unprivileged caller.
    [ "$2" = -S ] || return 1
    mkdir -p "$4/@rootfs/var/lib/dpkg" "$4/@rootfs/etc"
    echo pkg > "$4/@rootfs/var/lib/dpkg/status"
    echo "dev / $type rw" > "$4/@rootfs/etc/fstab"
}
mke2fs() { cp "$6/var/lib/dpkg/status" "$7"; }
type=btrfs
ncz_root_evidence raw 0 1 "$w/img"
grep -qx pkg "$w/img"
type=ext4
if ncz_root_evidence raw 0 1 "$w/img"; then exit 1; fi
grep -q 'for fs in ext4 btrfs' build/build-image.sh
grep -Fq 'DISK_GB=${DISK_GB:-64}' build/build-image.sh
grep -q '^ncz_entry_boot alternate' "$g"

# A partial serialization or failed publication must leave no scratch image.
type=btrfs
mke2fs() {
    [[ "$7" != "$6"/* ]] || return 2
    echo partial > "$7"
    [ "$failure" != create ]
}
mv() { [ "$failure" != move ] && command mv "$@"; }
for failure in create move; do
    if ncz_root_evidence raw 0 1 "$w/img"; then exit 1; fi
    if compgen -G "$WORK/.restore.*"; then exit 1; fi
done
unset -f mv

# A failed profile dump must also release the temporary NCZDATA partition.
source <(sed -n '/^ncz_gate_srv_rebase_manifest() {/,/^}/p' "$g")
SGDISK=table DEBUGFS=false
table() { printf '1 1 10 NCZDATA\nFirst sector: 1\nLast sector: 10\n'; }
qemu-img() { :; }
if ncz_gate_srv_rebase_manifest raw '' published; then exit 1; fi
if compgen -G "$WORK/.dead-data-*"; then exit 1; fi

# A failed partition probe may still have printed usable-looking sectors.
table() { printf '1 1 10 NCZDATA\nFirst sector: 1\nLast sector: 10\n'; return 3; }
DEBUGFS=dump
dump() { echo pin > "${2##* }"; }
set -o pipefail
if ncz_gate_srv_rebase_manifest raw '' published; then exit 1; fi

sed -n '/^    qemu-img convert .*"\$EVIDENCE_DISK"/,/^    blank_rc=0/p' "$g" > "$w/convert"
DISK=fixture EVIDENCE_DISK=$w/raw
qemu-img() { return 5; }
rc=0
(source "$w/convert") 2>"$w/error" || rc=$?
[ "$rc" = 2 ]
grep -q 'GATE FAIL:.*convert' "$w/error"

# An unsuccessful debugfs lookup may return zero and leave no output.
source <(sed -n '/^    ncz_gate_srv_extract_manifest() {/,/^    }/p' "$g")
table() { printf '1 1 10 NCZDATA\nFirst sector: 1\nLast sector: 10\n'; }
qemu-img() { :; }
DEBUGFS=true
echo stale > "$w/manifest"
if ncz_gate_srv_extract_manifest raw "$w/manifest"; then exit 1; fi
