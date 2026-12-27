#!/bin/bash
set -eu
cd "$(dirname "$0")/.."
w=$(mktemp -d)
trap 'rm -rf "$w"' EXIT
stub=build/iso/patch-debootstrap-stub.py
if grep -Fq -- '--purge --force-all' "$stub"; then exit 1; fi
sed -n '/^_fbg=/,/^\[ -s \/etc\/machine-id \]/p' "$stub" | sed "\$d;s|/var/lib|$w|;s|/usr/local|$w|" > "$w/pkg"
dpkg() { case "$1" in --audit) echo "$audit_text" ;; --configure) return "$result" ;; esac; }
audit_text= result=4
source "$w/pkg"
test "$pkg_rc" = 4
result=0 audit_text=broken
source "$w/pkg"
test ! -e "$w/ncz-firstboot-packages"
audit_text=
source "$w/pkg"
test -e "$w/ncz-firstboot-packages"

# Run both package setup paths. Skip the independent media setup in the
# generated stub, leaving the proc/sys/dev binds and dpkg checks intact.
mount() { :; }
msg() { :; }
umount() { echo "${1##*/}" >> "$w/unmounts"; }
chroot() {
    case "$2:$3" in
        dpkg-query:*) [ "$failure" != query ] || return 3
            if [ "$failure" = pending ]; then echo "other iU"; fi ;;
        dpkg:--configure) [ "$failure" != configure ] ;;
        dpkg:--audit) if [ "$failure" = audit ]; then echo broken; fi ;;
    esac
}
TARGET=$w/target
printf '%s\n' pts dev sys proc > "$w/expected"
for src in preseed/extract-rootfs.sh "$stub"; do
    sed -n '/^    # r159: finish deferred dpkg/,/^    # r159: disable needrestart/p' "$src" |
        sed '/# The raw-GPT data partition/,/# Falkon may require/{ /# Falkon may require/!d; }' > "$w/setup"
    for failure in query pending configure audit none; do
        : > "$w/unmounts"
        rc=0
        (source "$w/setup") || rc=$?
        if [ "$failure" = none ]; then test "$rc" = 0; else test "$rc" = 1; fi
        cmp "$w/expected" "$w/unmounts"
    done
done
