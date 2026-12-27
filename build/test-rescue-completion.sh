#!/bin/bash
set -eu
cd "$(dirname "$0")/.."
w=$(mktemp -d)
trap 'rm -rf "$w"' EXIT
sed -n '/^# --- finish: sync/,/^echo .*wrote marker/p' post-install/72-rescue-partition.sh > "$w/finish"
MARKER=$w/ready MNT=$w RP_PARTUUID=guid KVER_RESCUE=kernel RESCUE_SRC=fixture
sync() { :; }
umount() { "$idle"; }
idle=false
if (source "$w/finish") 2>"$w/error"; then exit 1; fi
grep -q 'ERROR:.*unmount' "$w/error"
test ! -e "$MARKER"
idle=true
if (mv() { return 1; }; source "$w/finish") 2>"$w/error"; then exit 1; fi
grep -q 'ERROR:.*marker' "$w/error"
test ! -e "$MARKER"
sed -n '/^RP_PARTUUID=/,/^fi$/p' post-install/72-rescue-partition.sh > "$w/id"
blkid() { echo different; }
PLANNED=expected
if (source "$w/id") 2>"$w/error"; then exit 1; fi
grep -q 'different.*expected' "$w/error"
source "$w/finish"
grep -qx PARTUUID=guid "$MARKER"
grep -q 'ncz_entry_boot rescue' build/kvm-install-gate-gpt.sh
grep -q 'pins != {sha256_file(rescue_src)}' build/iso/write-usb-image.py
