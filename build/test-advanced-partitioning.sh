#!/bin/bash
set -euo pipefail
ROOT=$(CDPATH='' cd -P -- "$(dirname "$0")/.." && pwd)
W=$(mktemp -d "${NCZ_TEST_WORK:-${TMPDIR:-/tmp}}/advanced-partitioning.XXXXXXXX")
mkdir -p "$W/bin" "$W/target/boot/efi" "$W/sys/block/vda/vda1" "$W/sys/block/vda/vda2" "$W/sys/block/vda/vda3" "$W/sys/block/vda/vda4"
trap 'rm -rf "$W"' EXIT HUP INT TERM
# If an external cleanup removes $W between checks, recreate the skeleton so
# the remaining fixtures can be restored without a fatal "No such file" error.
ensure_w() { [ -d "$W" ] || mkdir -p "$W/bin" "$W/target/boot/efi" "$W/sys/block/vda/vda1" "$W/sys/block/vda/vda2" "$W/sys/block/vda/vda3" "$W/sys/block/vda/vda4" "$W/sys/block/vdb/vdb1" "$W/sys/class-block"; }
ln -s "$W/sys/block/vda/vda2" "$W/sys/class-vda2"
ln -s "$W/sys/block/vda/vda3" "$W/sys/class-vda3"
mkdir -p "$W/sys/class-block"
ln -s "$W/sys/block/vda/vda1" "$W/sys/class-block/vda1"
ln -s "$W/sys/block/vda/vda2" "$W/sys/class-block/vda2"
ln -s "$W/sys/block/vda/vda3" "$W/sys/class-block/vda3"
ln -s "$W/sys/block/vda/vda4" "$W/sys/class-block/vda4"
touch "$W/sys/block/vda/vda1/partition" "$W/sys/block/vda/vda2/partition" "$W/sys/block/vda/vda3/partition" "$W/sys/block/vda/vda4/partition"
mkdir -p "$W/sys/block/vdb/vdb1"
ln -s "$W/sys/block/vdb" "$W/sys/class-block/vdb"
ln -s "$W/sys/block/vdb/vdb1" "$W/sys/class-block/vdb1"
touch "$W/sys/block/vdb/vdb1/partition"
echo /dev/vda3 > "$W/ncz-rescue-device"
cat > "$W/bin/udevadm" <<'EOF'
#!/bin/sh
case "$1" in
    trigger) [ "$*" = "trigger --action=change --settle --sysname-match=vda3" ] || exit 1
        [ "${STALE:-no}" = no ] || exit 1
        touch "$NCZ_TMP/refreshed"; exit ;;
    info) [ -f "$NCZ_TMP/refreshed" ] || exit 1
        rm "$NCZ_TMP/refreshed" ;;
esac
[ "${RESCUE:-yes}" = yes ] || exit 1
case "$*" in
    *"/dev/vda3") echo "ID_FS_TYPE=${RESCUE_TYPE:-ext4}" ;;
    *"/dev/vda4") echo "ID_FS_TYPE=xfs" ;;
    *) exit 1 ;;
esac
echo "ID_FS_LABEL=${RESCUE_LABEL:-NCZRESCUE}"
EOF
cat > "$W/bin/blockdev" <<'EOF'
#!/bin/sh
case "${2:-}" in
  /dev/vda4) echo "${RESCUE_SIZE4:-4294967296}" ;;
  *) echo "${RESCUE_SIZE:-4294967296}" ;;
esac
EOF
# sfdisk -d for the target disk, as the installer's own tools would print it:
# three 1 MiB aligned partitions (vda1 ESP, vda2 root, vda3 rescue).
cat > "$W/bin/sfdisk" <<'EOF'
#!/bin/sh
case "$2" in
  /dev/vda|vda)
    echo 'label: gpt'
    echo 'device: /dev/vda'
    echo '/dev/vda1 : start=2048, size=1048576, type=C12A7328-F81F-11D2-BA4B-00A0C93EC93B'
    echo '/dev/vda2 : start=1050624, size=8192000, type=0FC63DAF-8483-4772-8E79-3D69D8477DE4'
    echo '/dev/vda3 : start=9242624, size=8388608, type=0FC63DAF-8483-4772-8E79-3D69D8477DE4' ;;
  /dev/vdb|vdb)
    echo 'label: gpt'
    echo 'device: /dev/vdb'
    echo '/dev/vdb1 : start=2048, size=4096, type=C12A7328-F81F-11D2-BA4B-00A0C93EC93B' ;;
esac
EOF
chmod +x "$W/bin/udevadm" "$W/bin/blockdev" "$W/bin/sfdisk"
cat > "$W/mounts" <<EOF
/dev/vda2 $W/target ext4 rw 0 0
/dev/vda1 $W/target/boot/efi vfat rw 0 0
EOF
echo 'desktop,rescue-partition' > "$W/ncz-components"
# The target disk's partition nodes, as the check script resolves them with
# lsblk. The alignment rule reads each node's first sector from the table.
printf '%s\n' /dev/vda1 /dev/vda2 /dev/vda3 > "$W/ncz-partitions"
touch "$W/target/boot/efi"
base_env=("PATH=$W/bin:$PATH" "NCZ_MOUNTS=$W/mounts" "NCZ_TMP=$W" "NCZ_ARCH=x86_64" "NCZ_CMDLINE=$W/cmdline" "NCZ_SYS_BLOCK=$W/sys/class-block" "NCZ_PARTITIONS=$W/ncz-partitions")
printf 'quiet efi=1\n' > "$W/cmdline"
run_gate() { env "${base_env[@]}" "$@" sh "$ROOT/preseed/partition-layout-gate.sh" "$W/target"; }
pass=0; fail=0
check() { name=$1; want=$2; shift 2; if run_gate "$@" >/dev/null 2>&1; then got=0; else got=1; fi; if [ "$got" = "$want" ]; then echo "ok $name"; pass=$((pass+1)); else echo "FAIL $name"; fail=$((fail+1)); fi; }
check 'missing medium record fails' 1
echo /dev/vdb > "$W/ncz-media-disk"
check 'valid layout passes' 0
echo "/dev/vdb1 /cdrom iso9660 ro 0 0" >> "$W/mounts"
check 'medium mount outside the target is ignored' 0
sed -i '$d' "$W/mounts"
echo "/dev/vdb1 $W/target/data ext4 rw 0 0" >> "$W/mounts"
check 'medium partition inside the target fails' 1
sed -i '$d' "$W/mounts"
echo "/dev/vdb $W/target/data2 ext4 rw 0 0" >> "$W/mounts"
check 'whole medium disk inside the target fails' 1
sed -i '$d' "$W/mounts"
echo "/dev/vdz9 $W/target/zz ext4 rw 0 0" >> "$W/mounts"
check 'unresolvable disk inside the target fails closed' 1
sed -i '$d' "$W/mounts"
sed -i "1s|/dev/vda2 $W/target ext4|/dev/vda2 $W/other ext4|" "$W/mounts"
check 'missing root fails' 1
sed -i "1s|/dev/vda2 $W/other ext4|/dev/vda2 $W/target ext4|" "$W/mounts"
sed -i "2d" "$W/mounts"
check 'missing ESP fails' 1
echo "/dev/vda1 $W/target/boot/efi vfat rw 0 0" >> "$W/mounts"
check 'failed rescue refresh fails' 1 STALE=yes
check 'missing rescue fails' 1 RESCUE=no
check 'size just under 4096 MB fails' 1 RESCUE_SIZE=4095999999
check 'rescue of the wrong type fails' 1 RESCUE_TYPE=xfs
check 'rescue of exactly 4096 MB passes' 0 RESCUE_SIZE=4096000000
check 'wrong rescue label fails' 1 RESCUE_LABEL=other
echo /dev/vda4 > "$W/ncz-rescue-device"
check 'wrong planned device fails even with a second suitable partition' 1
: > "$W/ncz-rescue-device"
check 'missing plan cannot use a matching filesystem label' 1
echo /dev/vda3 > "$W/ncz-rescue-device"
echo /dev/vda > "$W/ncz-media-disk"
check 'installer medium disk selected fails' 1
# A recorded medium disk whose /dev node is not present in sysfs proves the
# parent was never real, so the layout is refused rather than silently accepted.
echo /dev/vdq > "$W/ncz-media-disk"
check 'nonexistent recorded medium disk fails' 1
echo /dev/vdb > "$W/ncz-media-disk"

# A medium whose disk name does not end in a partition digit before the suffix
# (nvme0n1p1) is still recognised as that disk: the parent comes from sysfs.
mkdir -p "$W/sys/block/nvme0n1/nvme0n1p1"
ln -s "$W/sys/block/nvme0n1" "$W/sys/class-block/nvme0n1"
ln -s "$W/sys/block/nvme0n1/nvme0n1p1" "$W/sys/class-block/nvme0n1p1"
touch "$W/sys/block/nvme0n1/nvme0n1p1/partition"
echo /dev/nvme0n1 > "$W/ncz-media-disk"
echo "/dev/nvme0n1p1 $W/target/data ext4 rw 0 0" >> "$W/mounts"
check 'nvme medium partition inside the target fails' 1
sed -i '$d' "$W/mounts"
check 'nvme medium not selected passes' 0
echo /dev/vdb > "$W/ncz-media-disk"

# The alignment rule reads the target disk's own table, so it fires on the
# table rather than on what is mounted. Table swaps below are the fixture's
# own sfdisk; NCZ_SFDISK pins it so the host's sfdisk is never consulted.
check 'aligned target table passes' 0
sed -i 's|/dev/vda1 : start=2048|/dev/vda1 : start=3100|' "$W/bin/sfdisk"
check 'misaligned ESP start fails' 1
check 'misaligned table names the offending partition' 1
sed -i 's|/dev/vda1 : start=3100|/dev/vda1 : start=2048|' "$W/bin/sfdisk"
sed -i 's|/dev/vda3 : start=9242624|/dev/vda3 : start=9242623|' "$W/bin/sfdisk"
check 'misaligned entry late in the table fails' 1
sed -i 's|/dev/vda3 : start=9242623|/dev/vda3 : start=9242624|' "$W/bin/sfdisk"
check 'restored table passes again' 0

# / must be ext4 or btrfs.
sed -i "1s| ext4 | xfs |" "$W/mounts"
check 'root on xfs fails' 1
sed -i "1s| xfs | ext4 |" "$W/mounts"
check 'root on ext4 passes' 0

# The ESP must be vfat and at least 512 MiB.
sed -i "2s| vfat | ext4 |" "$W/mounts"
check 'ESP that is not vfat fails' 1
sed -i "2s| ext4 | vfat |" "$W/mounts"
cat > "$W/bin/blockdev" <<'EOF'
#!/bin/sh
case "$2" in
  /dev/vda1) echo "${ESP_SIZE:-536870912}" ;;
  *) echo "${RESCUE_SIZE:-4294967296}" ;;
esac
EOF
chmod +x "$W/bin/blockdev"
check 'ESP of exactly 512 MiB passes' 0 ESP_SIZE=536870912
check 'ESP under 512 MiB fails' 1 ESP_SIZE=536870911
check 'ESP of exactly 512 MiB passes again' 0 ESP_SIZE=536870912
check 'ESP over 512 MiB passes' 0 ESP_SIZE=1073741824

# No two partitions on one mount point.
echo "/dev/vda3 $W/target/boot/efi ext4 rw 0 0" >> "$W/mounts"
check 'duplicate mount point fails' 1
sed -i '$d' "$W/mounts"
# A mount point that contains a shell pattern character is a different mount
# point, not a conflict with the one it happens to look like.
echo "/dev/vda3 $W/target/data/* ext4 rw 0 0" >> "$W/mounts"
echo "/dev/vda3 $W/target/data/x ext4 rw 0 0" >> "$W/mounts"
check 'distinct mount points with pattern characters pass' 0
sed -i '$d' "$W/mounts"
sed -i '$d' "$W/mounts"
# The same pattern-bearing mount point twice is still a conflict.
echo "/dev/vda3 $W/target/data/* ext4 rw 0 0" >> "$W/mounts"
echo "/dev/vda3 $W/target/data/* ext4 rw 0 0" >> "$W/mounts"
check 'same pattern-bearing mount point twice fails' 1
sed -i '$d' "$W/mounts"
sed -i '$d' "$W/mounts"
check 'one partition per mount point passes' 0

# A mount point that contains whitespace is one mount point. It must neither be
# split into two "distinct" ones (which would hide a duplicate) nor be taken
# for a conflict with itself (which would reject a legal layout).
echo "/dev/vda3 $W/target/media/My Disk ext4 rw 0 0" >> "$W/mounts"
check 'mount point containing a space passes' 0
echo "/dev/vda4 $W/target/media/My Disk ext4 rw 0 0" >> "$W/mounts"
check 'same spaced mount point twice fails' 1
sed -i '$d' "$W/mounts"
sed -i '$d' "$W/mounts"
check 'spaced mount point removed passes again' 0

# The reported conflict must name the whole mount point and both devices: a
# report that has been cut at the first space is how a real conflict went
# unnoticed before.
echo "/dev/vda3 $W/target/media/My Disk ext4 rw 0 0" >> "$W/mounts"
echo "/dev/vda4 $W/target/media/My Disk ext4 rw 0 0" >> "$W/mounts"
_msg=$(run_gate 2>&1 || true)
case "$_msg" in
    *"$W/target/media/My Disk"*"/dev/vda3"*"/dev/vda4"*|*"$W/target/media/My Disk"*"/dev/vda4"*"/dev/vda3"*)
        echo 'ok conflict report names the whole mount point and both devices'; pass=$((pass+1)) ;;
    *) echo 'FAIL conflict report names the whole mount point and both devices'
       echo "  got: $_msg"; fail=$((fail+1)) ;;
esac
sed -i '$d' "$W/mounts"
sed -i '$d' "$W/mounts"
# A mount point that merely starts like a spaced one is a different mount point.
echo "/dev/vda3 $W/target/My Disk ext4 rw 0 0" >> "$W/mounts"
echo "/dev/vda4 $W/target/My ext4 rw 0 0" >> "$W/mounts"
check 'spaced and unspaced mount points are distinct' 0
sed -i '$d' "$W/mounts"
sed -i '$d' "$W/mounts"

# A mount point that contains a colon is one mount point: the record encoding
# must never use ':' as a field separator, or the path is truncated at the
# colon. A duplicate on a colon-bearing path is a conflict, and the report must
# name the WHOLE path (devices and the colon both intact).
echo "/dev/vda3 $W/target/data:1 ext4 rw 0 0" >> "$W/mounts"
echo "/dev/vda4 $W/target/data:1 ext4 rw 0 0" >> "$W/mounts"
check 'same colon-bearing mount point twice fails' 1
_colon_msg=$(run_gate 2>&1 || true)
case "$_colon_msg" in
    *"$W/target/data:1"*"/dev/vda3"*"/dev/vda4"*|*"$W/target/data:1"*"/dev/vda4"*"/dev/vda3"*)
        echo 'ok colon conflict report names the whole mount point and both devices'; pass=$((pass+1)) ;;
    *) echo 'FAIL colon conflict report names the whole mount point and both devices'
       echo "  got: $_colon_msg"; fail=$((fail+1)) ;;
esac
sed -i '$d' "$W/mounts"
sed -i '$d' "$W/mounts"

# A single colon-bearing mount point is a record in its own right: it must
# still reach the medium rule (it is NOT dropped by the parser). With the
# medium disk recorded as vda (the target disk), a partition mounted on a
# colon-bearing path under the target must be reported.
echo /dev/vda > "$W/ncz-media-disk"
echo "/dev/vda3 $W/target/data:1 ext4 rw 0 0" >> "$W/mounts"
check 'colon-bearing path is still subject to the medium rule' 1
sed -i '$d' "$W/mounts"
echo /dev/vdb > "$W/ncz-media-disk"
check 'colon-bearing path with medium outside the target passes' 0

# The record itself must preserve the colon end to end: two distinct full
# colon paths must not collapse into one once their shared prefix is reached.
# '/target/data:1' and '/target/data:2' are different mount points; a ':' field
# separator would truncate both to '/target/data' and report a false conflict.
echo "/dev/vda3 $W/target/data:1 ext4 rw 0 0" >> "$W/mounts"
echo "/dev/vda4 $W/target/data:2 ext4 rw 0 0" >> "$W/mounts"
check 'distinct colon-bearing paths are not a conflict' 0
sed -i '$d' "$W/mounts"
sed -i '$d' "$W/mounts"
check 'colon paths removed passes again' 0

# /proc/mounts encodes a space inside a mount point as \040 (and a tab as
# \011). The rule library must decode it, or a path with a space is truncated
# at the escape and never matches the target: the root is reported missing, the
# ESP is reported missing, and a real conflict on such a path goes unseen. A
# layout whose root is the escaped form of "$W/target" must pass unchanged.
_esc_target=$(printf '%s' "$W/target" | sed 's| |\\040|g')
printf '%s\n' \
    "/dev/vda2 $_esc_target ext4 rw 0 0" \
    "/dev/vda1 ${_esc_target}/boot/efi vfat rw 0 0" > "$W/ncz-mounts-escaped"
check 'octal-escaped root and ESP are decoded and pass' 0 NCZ_MOUNTS="$W/ncz-mounts-escaped"
# The escaped root must be seen as a root: with no ext4 root the layout fails.
printf '%s\n' \
    "/dev/vda2 /elsewhere ext4 rw 0 0" \
    "/dev/vda1 ${_esc_target}/boot/efi vfat rw 0 0" > "$W/ncz-mounts-escaped2"
check 'octal-escaped ESP with root elsewhere fails' 1 NCZ_MOUNTS="$W/ncz-mounts-escaped2"
# A duplicate on an octal-escaped path with a space is a real conflict.
printf '%s\n' \
    "/dev/vda2 ${_esc_target} ext4 rw 0 0" \
    "/dev/vda1 ${_esc_target}/boot/efi vfat rw 0 0" \
    "/dev/vda3 ${_esc_target}/media/My\\040Disk ext4 rw 0 0" \
    "/dev/vda4 ${_esc_target}/media/My\\040Disk ext4 rw 0 0" > "$W/ncz-mounts-escaped3"
check 'duplicate octal-escaped spaced mount point fails' 1 NCZ_MOUNTS="$W/ncz-mounts-escaped3"

# The decoder itself: each \ooo sequence must consume exactly the backslash and
# its three octal digits, so bytes after an escape are never skipped and two
# escapes back to back both decode. A unit test pins the scan so an off-by-one
# in the index cannot hide behind an end-to-end case that only has one escape.
# shellcheck source=preseed/partition-layout-rules.sh
. "$ROOT/preseed/partition-layout-rules.sh"
_unesc_case() {
    name=$1; want=$2; in=$3
    got=$(_ncz_unescape "$in")
    if [ "$got" = "$want" ]; then echo "ok $name"; pass=$((pass+1))
    else echo "FAIL $name (got [$got] want [$want])"; fail=$((fail + 1)); fi
}
_unesc_case 'unescape: single space escape'        '/a b'    '/a\040b'
_unesc_case 'unescape: two adjacent space escapes' '/a b c'  '/a\040b\040c'
_unesc_case 'unescape: adjacent escapes at start'  '  x'     '\040\040x'
_unesc_case 'unescape: tab escape'                 '/a	b'     '/a\011b'
_unesc_case 'unescape: escape at end of string'    '/a '     '/a\040'
_unesc_case 'unescape: colon and escape together'  '/a b:1'  '/a\040b:1'
_unesc_case 'unescape: incomplete escape is literal' 'a\04'  'a\04'
_unesc_case 'unescape: plain path unchanged'       '/plain/path' '/plain/path'

# The alignment rule reads a partition's first sector from sysfs when sfdisk is
# absent: every kernel exports it at /sys/class/block/<node>/start, so a minimal
# installer without sfdisk still aligns instead of failing every partition
# closed on a missing tool. A full class-block-style sysfs tree (every node the
# other rules resolve) carries only "partition" markers and "start" files, and
# no sfdisk is available; a table of aligned starts must pass, an unaligned one
# must fail.
mkdir -p "$W/sys2"
for _n in vda vdb vda1 vda2 vda3 vda4 vdb1; do mkdir -p "$W/sys2/$_n"; done
for _n in vda1 vda2 vda3 vda4 vdb1; do touch "$W/sys2/$_n/partition"; done
printf '2048\n'    > "$W/sys2/vda1/start"
printf '1050624\n' > "$W/sys2/vda2/start"
printf '9242624\n' > "$W/sys2/vda3/start"
check 'aligned sysfs starts pass without sfdisk' 0 NCZ_SYS_BLOCK="$W/sys2" NCZ_SFDISK=/nonexistent-sfdisk
printf '3100\n' > "$W/sys2/vda1/start"
check 'misaligned sysfs start fails without sfdisk' 1 NCZ_SYS_BLOCK="$W/sys2" NCZ_SFDISK=/nonexistent-sfdisk
printf '2048\n' > "$W/sys2/vda1/start"
check 'restored sysfs start passes without sfdisk' 0 NCZ_SYS_BLOCK="$W/sys2" NCZ_SFDISK=/nonexistent-sfdisk
# A partition whose start is neither in sysfs nor readable from sfdisk is an
# inability to check, not a misaligned partition: warn on stderr, do not fail
# the layout.
rm -f "$W/sys2/vda3/start"
check 'unreadable start warns but does not fail' 0 NCZ_SYS_BLOCK="$W/sys2" NCZ_SFDISK=/nonexistent-sfdisk
printf '9242624\n' > "$W/sys2/vda3/start"

# The gate's verdict is the rule library's exit status, not just its stdout:
# with POSIX sh `var=$(cmd) || rc=$?` never fires (the assignment succeeds),
# so a silent failure (rc != 0, no finding printed) is lost and the layout is
# accepted. Pin the correct `var=$(cmd); rc=$?` capture with a library whose
# ncz_layout_rules emits nothing and exits 1: the gate must fail with the
# no-finding error, never silently pass.
mkdir -p "$W/ncz-fail-rules" "$W/gate-dir"
cat > "$W/ncz-fail-rules/partition-layout-rules.sh" <<'EOF'
ncz_layout_rules() {
    return 1
}
EOF
cp "$ROOT/preseed/partition-layout-gate.sh" "$W/gate-dir/partition-layout-gate.sh"
_out=$(env "${base_env[@]}" NCZ_RULES_DIR="$W/ncz-fail-rules" \
    sh "$W/gate-dir/partition-layout-gate.sh" "$W/target" 2>&1 || true)
case "$_out" in
    *"the layout rules reported a failure without a finding"*)
        echo 'ok silent rule failure (empty output, rc nonzero) is not accepted'; pass=$((pass+1)) ;;
    *) echo 'FAIL silent rule failure was silently accepted (rc lost): got: $_out'; fail=$((fail+1)) ;;
esac

printf '%s\n' "$pass passed, $fail failed"
[ "$fail" -eq 0 ]
