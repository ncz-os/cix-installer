#!/bin/bash
set -eu
cd "$(dirname "$0")/.."
INSTALLER_META=$(mktemp -d)
trap 'rm -rf "$INSTALLER_META"' EXIT
MNT=/fixture
source <(sed -n '/^verify_rescue() {/,/^}/p' post-install/72-rescue-partition.sh)
uuid=12345678-1234-1234-1234-123456789abc
echo "/dev/vda /dev/vda2 $uuid" > "$INSTALLER_META/RESCUE_PLAN"
findmnt() { case "${*: -1}" in /) echo /dev/vda3 ;; /boot/efi) echo /dev/vda1 ;; *) return 1 ;; esac; }
lsblk() { case "$*" in *PKNAME*) echo "${parent:-vda}" ;; *) echo "${state_fake:-part}" ;; esac; }
blkid() { case "$*" in *PARTUUID*) echo "${id:-$uuid}" ;; *TYPE*) echo "${fs:-ext4}" ;; *) echo NCZRESCUE ;; esac; }
blockdev() { echo "${bytes:-4096000000}"; }
verify_rescue
for bad in parent=vdb fs=xfs id=wrong bytes=100 state_fake=mounted; do
    if (export "$bad"; verify_rescue); then exit 1; fi
done
grep -q 'RESCUE_READY' packaging/ncz-boot-refresh/refresh
blkid() { case "$*" in *PARTUUID*) echo "$uuid" ;; *TYPE*) echo ext4 ;; *) echo NCZRESCUE ;; esac; return 4; }
if verify_rescue; then exit 1; fi
