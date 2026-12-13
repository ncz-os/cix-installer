#!/bin/sh
# Select the interactive partman path while keeping the guided path unchanged.
set -eu
# shellcheck disable=SC1090
. "${NCZ_CONFMODULE:-/usr/share/debconf/confmodule}"

PARTITION_MODE=guided
if db_get ncz/partition; then PARTITION_MODE=${RET:-guided}; fi
# Kernel command-line tokens are whitespace separated by definition.
# shellcheck disable=SC2013
for _arg in $(cat "${NCZ_CMDLINE:-/proc/cmdline}" 2>/dev/null); do
    case "$_arg" in ncz_partition=*) PARTITION_MODE=${_arg#ncz_partition=} ;; esac
done
case "$PARTITION_MODE" in
    guided) exit 0 ;;
    advanced) ;;
    *) echo "Invalid partitioning mode; stopping before partitioning." >/dev/console; exit 1 ;;
esac

# Resolve the installer medium to a whole disk. Refuse to expose manual
# partitioning if its physical parent cannot be proven.
# The payload lives under whichever medium mount the boot path used: /cdrom
# for an ISO, /hd-media for the disk image, plus the live and media paths the
# installer stub also searches. NCZ_MEDIA_DIR forces a single directory.
NCZ_TMP=${NCZ_TMP:-/tmp}
mkdir -p "$NCZ_TMP"
_media_part=""
for _dir in ${NCZ_MEDIA_DIR:-/cdrom/ncz-payload /hd-media/ncz-payload /media/cdrom/ncz-payload /run/live/medium/ncz-payload}; do
    [ -d "$_dir" ] || continue
    while read -r _dev _mp _fs _rest; do
        case "$_dir/" in "$_mp"/*) _media_part=$_dev ;; esac
    done < "${NCZ_PROC_MOUNTS:-/proc/mounts}"
    [ -n "$_media_part" ] && break
done
[ -n "$_media_part" ] || { echo "Advanced partitioning cannot locate the install medium; stopping." >/dev/console; exit 1; }
case "$_media_part" in /dev/?*) ;; *) echo "Advanced partitioning cannot resolve the install medium disk; stopping." >/dev/console; exit 1 ;; esac
_real=$(readlink -f "$_media_part" 2>/dev/null || true)
_base=${_real##*/}
[ -n "$_base" ] || { echo "Advanced partitioning cannot resolve the install medium disk; stopping." >/dev/console; exit 1; }
_sys=$(readlink -f "/sys/class/block/$_base" 2>/dev/null || true)
[ -n "$_sys" ] || { echo "Advanced partitioning cannot resolve the install medium disk; stopping." >/dev/console; exit 1; }
if [ -f "/sys/class/block/$_base/partition" ]; then _parent=$(basename "$(dirname "$_sys")"); else _parent=$_base; fi
printf '/dev/%s\n' "$_parent" > "$NCZ_TMP/ncz-media-disk"

# Partman manual mode asks the operator to choose and review a layout. Raising
# priority is limited to that phase; the debootstrap stub restores critical.
db_set partman-auto/method manual
db_fset partman-auto/method seen true
db_set debconf/priority high
db_fset debconf/priority seen true
db_set partman/confirm true
db_fset partman/confirm seen false
db_set partman/confirm_nooverwrite true
db_fset partman/confirm_nooverwrite seen false
db_set partman/confirm_write_new_label true
db_fset partman/confirm_write_new_label seen false
db_set partman-partitioning/confirm_write_new_label true
db_fset partman-partitioning/confirm_write_new_label seen false
echo advanced > "$NCZ_TMP/ncz-partition-mode"
exit 0
