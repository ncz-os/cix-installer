#!/bin/bash
set -eu
cd "$(dirname "$0")/.."
w=$(mktemp -d)
trap 'rm -rf "$w"' EXIT
sed -n '/^ncz_default_ready() {/,/^}/p' preseed/late.sh | sed "s|/target|$w|g;s|/proc/mounts|$w/mounts|" > "$w/check"
source "$w/check"
udevadm() { echo ID_PART_ENTRY_UUID=deadbeef; }
echo "dev $w ext4" > "$w/mounts"
tag=ncz/test-a-b
mkdir -p "$w/boot/efi/EFI/BOOT" "$w/boot/efi/$tag"
for k in initrd vmlinuz; do echo data > "$w/boot/efi/$tag/$k"; done
echo data > "$w/boot/vmlinuz-test"
echo data > "$w/boot/initrd.img-test"
cat > "$w/boot/efi/EFI/BOOT/refind.conf" <<E
default_selection "a"
menuentry "a" {
    loader /$tag/vmlinuz
    initrd /$tag/initrd
    options "root=PARTUUID=deadbeef"
}
E
ncz_default_ready
echo bad > "$w/boot/vmlinuz-test"
if ncz_default_ready; then exit 1; fi
echo data > "$w/boot/vmlinuz-test"
udevadm() { echo ID_PART_ENTRY_UUID=deadbeef; return 3; }
if ncz_default_ready; then exit 1; fi
udevadm() { echo ID_PART_ENTRY_UUID=deadbeef; }
dir=$w/boot/efi/EFI/BOOT
mkdir -p "$dir/ncz/"{a,b}
cp "$dir/refind.conf" "$dir/ncz/b/menu.conf"
echo 'menuentry "stale" {' > "$dir/ncz/a/menu.conf"
echo 'include ncz/a/menu.conf' > "$dir/refind.conf"
if ncz_default_ready; then exit 1; fi
echo 'include ncz/b/menu.conf' >> "$dir/refind.conf"
ncz_default_ready

# Run the real failure path with only workspace mounts and logs.
sed -n '/^FINALIZE_OK=0$/,/^# r130 fix: the INSTALLED/p' preseed/late.sh |
    sed "s|/target|$w|g;s|/proc/mounts|$w/mounts|g" > "$w/finalize"
chmod 755 "$w"
db_try() { :; }
ttymsg() { echo "$*" >> "$w/tty"; }
ncz_preserve_di_logs() { touch "$w/preserved"; }
ncz_bootable() { return 0; }
ncz_final_access() { return 1; }
umount() { echo "$1" >> "$w/unmounted"; }
CDROM_BIND_MOUNTED=1 NCZ_REPO_ROOT=$w/ncz-online/ncz-payload/repo
for RUNALL_RET in 7 0; do
    mkdir -p "$w/cdrom" "$w/ncz-online/ncz-payload"
    echo "fixture $w/cdrom ro" > "$w/mounts"
    echo "$RUNALL_RET" > "$w/ncz-online/ncz-payload/.ncz-fetch-transcript.log"
    : > "$w/unmounted"
    rc=0
    (source "$w/finalize") || rc=$?
    if [ "$RUNALL_RET" = 0 ]; then test "$rc" = 1; else test "$rc" = 7; fi
    grep -Fq "rc=$RUNALL_RET" "$w/tty"
    grep -Fxq "$w/cdrom" "$w/unmounted"
    grep -qx "$RUNALL_RET" "$w/var/log/cix-install/ncz-fetch-transcript.log"
    test ! -e "$w/ncz-online"
    test -e "$w/preserved"
done

# A returning reboot request must exit successfully without falling through.
source <(sed -n '/^ncz_mount_users() {/,/^}/p;/^ncz_unmount_retry() {/,/^}/p;/^ncz_unmount_target() {/,/^}/p;/^ncz_force_reboot() {/,/^}/p' \
    preseed/late.sh | sed "s|/target|$w|g;s|/proc/mounts|$w/mounts|g")
late_cleanup() { :; }
sync() { :; }
reboot() { return "$result"; }
NCZ_RELEASE_LABEL=fixture
result=0
(ncz_force_reboot unattended ""; exit 9)
result=1
if (ncz_force_reboot unattended ""); then exit 1; fi

# A mount that is busy for a moment must not fail a finished install. The stub
# refuses the first $busy unmounts of $stuck, and drops a mount it releases.
result=0
sleep() { :; }
umount() {
    echo "umount $1" >> "$w/calls"
    if [ "$1" = "$stuck" ] && [ "$(grep -cx "umount $1" "$w/calls")" -le "$busy" ]; then
        echo "umount: can't unmount $1: Device or resource busy" >&2; return 1
    fi
    grep -v " $1 " "$w/mounts" > "$w/mounts.new"; mv "$w/mounts.new" "$w/mounts"
}
mount() { echo "mount $*" >> "$w/calls"; return "$ro_rc"; }
reboot() { echo reboot >> "$w/calls"; }
unmount_case() { # stuck busy ro_rc -> exit status of ncz_force_reboot
    stuck=$1 busy=$2 ro_rc=$3
    printf 'd %s/dev devtmpfs rw 0 0\ne %s/boot/efi vfat rw 0 0\n' "$w" "$w" > "$w/mounts"
    : > "$w/calls"
    (ncz_force_reboot unattended "") > "$w/out" 2>&1
}
unmount_case none 0 1
[ "$(grep -c '^umount' "$w/calls")" = 2 ]
grep -qx reboot "$w/calls"
[ ! -s "$w/mounts" ]
for stuck_mount in dev boot/efi; do
    unmount_case "$w/$stuck_mount" 3 1
    grep -qx reboot "$w/calls"
    [ ! -s "$w/mounts" ]
    grep -q "cannot unmount $w/$stuck_mount (try 3 of 10).*busy" "$w/out"
done
# Still busy at the end: a helper mount is left behind, the boot partition is not.
unmount_case "$w/dev" 99 1
grep -qx reboot "$w/calls"
if grep -q 'boot/efi' "$w/mounts"; then exit 1; fi
unmount_case "$w/boot/efi" 99 0
grep -qx reboot "$w/calls"
grep -q '^mount -o remount,ro' "$w/calls"
if unmount_case "$w/boot/efi" 99 1; then echo "FAIL: rebooted with a writable busy boot partition"; exit 1; fi
if grep -qx reboot "$w/calls"; then exit 1; fi
unset -f sleep umount mount
