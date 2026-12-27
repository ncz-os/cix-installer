#!/bin/bash
set -eu
cd "$(dirname "$0")/.."
w=$(mktemp -d)
trap 'rm -rf "$w"' EXIT
mkdir -p "$w/x/device"
echo 1 > "$w/x/diskseq"
echo 1:1 > "$w/x/dev"
echo 999 > "$w/x/size"
echo ABC > "$w/x/device/serial"
f=preseed/disk-fs-chooser.sh
source <(sed -n '/^disk_identity() {/,/^}/p; /^check_identity() {/,/^}/p' "$f" | sed "s|/sys/block|$w|")
CHOSEN_DISK=/dev/x
abort() { exit 1; }
authorized=$(disk_identity "$CHOSEN_DISK")
check_identity
echo 2 > "$w/x/diskseq"
if (check_identity); then exit 1; fi
echo 1 > "$w/x/diskseq"
echo DEF > "$w/x/device/serial"
if (check_identity); then exit 1; fi
grep -Fq '[ -n "$MEDIA_PART" ] || abort' "$f"

# Parent on x1, child on x2 and a nested bind of x1. Keep the unrelated mount.
mkdir "$w/x/x1" "$w/x/x2"
touch "$w/x/"{x1,x2}/dev "$w/swaps"
cat > "$w/mounts" <<'MOUNTS'
/dev/x1 /parent ext4 rw
/dev/x2 /parent/a\040b ext4 rw
/dev/x1 /parent/a\040b/bind ext4 rw
/dev/y1 /unrelated ext4 rw
MOUNTS
sed -n '/^printf .*ncz-authorized/,/^ncz_step 1 /p' "$f" |
    sed "s|/sys/block|$w|g; s|/proc/mounts|$w/mounts|g; s|/proc/swaps|$w/swaps|g; /^ncz_step/d" > "$w/unmount"
NCZ_TMP=$w base=x
echo ABC > "$w/x/device/serial"
sleep() { :; }
umount() {
    printf '%s\n' "$1" >> "$w/calls"
    [ "$busy" != always ] && [ "$(wc -l < "$w/calls")" -gt 1 ]
}
busy=once
(source "$w/unmount")
printf '%s\n' '/parent/a b/bind' '/parent/a b/bind' '/parent/a b' /parent > "$w/expected"
cmp "$w/expected" "$w/calls"
busy=always
if (source "$w/unmount"); then exit 1; fi
