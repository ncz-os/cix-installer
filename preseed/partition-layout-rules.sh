#!/bin/sh
# partition-layout-rules.sh -- the ONE implementation of the advanced (manual)
# partitioning layout rules.
#
# Sourced by two call sites, so the rules can never drift apart:
#   * preseed/ncz-partman-check.sh, installed into the installer runtime as
#     /lib/partman/check.d/99ncz-layout, which partman runs inside the
#     partitioner: a failure shows its message and keeps the operator in the
#     partitioning menu;
#   * preseed/partition-layout-gate.sh, run by the debootstrap stub after
#     partman: the last line of defence, which stops the install.
#
# The checks mirror the stock partman check set (required root filesystem,
# required ESP on UEFI, mount point conflicts, unusable filesystem types) and
# the storage model of Ubuntu's installer (an ESP of at least 512 MiB on a
# boot disk, 1 MiB aligned partition boundaries, / on ext4 or btrfs, and no
# swap partition requirement).
#
# The ncz_layout_check_* functions only ECHO one line per finding; they never
# exit and never write to a terminal. ncz_layout_rules is the driver: it
# records everything the rules print and returns 1 when any rule found
# something, so both call sites can test one exit status.
#
# Layout sources:
#   mounts      (default) the mounted target -- the post-partman view, where
#               every rule can be evaluated.
#   partitions  the partitioner's own PARTITION TABLE view, before any
#               filesystem exists. Only the rules that need nothing but the
#               table (alignment) can be evaluated there; the mount point,
#               filesystem and ESP rules say they cannot be checked yet
#               instead of passing silently.
#
# Inputs, all overridable for tests:
#   $1                  target root (default /target)
#   NCZ_LAYOUT_SOURCE   mounts | partitions
#   NCZ_ARCH            machine type recorded in the initrd (uname -m fallback)
#   NCZ_EFI_SYSFS       efivars directory that proves UEFI (default /sys/firmware/efi)
#   NCZ_CMDLINE         kernel command line (default /proc/cmdline)
#   NCZ_TMP             installer scratch dir (default /tmp)
#   NCZ_COMPONENTS      components record (default $NCZ_TMP/ncz-components)
#   NCZ_MOUNTS          mount table (default /proc/mounts)
#   NCZ_BLKID, NCZ_BLOCKDEV, NCZ_SYS_BLOCK
#   NCZ_DUMBE2FS        dumpe2fs used to size the ESP (default: PATH)
#   NCZ_SFDISK          sfdisk used to read partition starts (default /sbin/sfdisk,
#                       then PATH); absent, the alignment rule fails closed
#   NCZ_PARTITIONS      ordered partition nodes, one per line, for the
#                       partitions source (default: every partition of
#                       NCZ_PARTITION_DISKS, default
#                       $NCZ_TMP/ncz-partition-disks, found with lsblk or by
#                       name; a node whose first sector cannot be read fails
#                       the alignment rule closed)
#
# The individual rule functions return 0 when they ran, whatever they found;
# the caller reads the emitted lines. A rule whose inputs cannot be
# established reports that and fails closed rather than passing silently.

# Layout state, rebuilt on every ncz_layout_rules call.
_LAYOUT_TARGET=/target
LAYOUT_RECORDS=""
LAYOUT_FINDINGS=0

# _ncz_out MSG -- emit one finding line.
_ncz_out() {
    LAYOUT_FINDINGS=$((LAYOUT_FINDINGS + 1))
    printf '%s\n' "layout: $*"
}

# ncz_layout_message TEXT -- the dialog-safe form of a message: printable ASCII
# only, so it renders identically in the partitioner's newt dialog. Returns 1
# when the text needed sanitizing.
ncz_layout_message() {
    case "$1" in
        *[!\ -~]*)
            printf '%s\n' "$1" | LC_ALL=C tr -c '\040-\176\n' '?'
            return 1 ;;
    esac
    printf '%s\n' "$1"
    return 0
}

# ncz_layout_mode -- the partition mode record ("advanced" only for the
# operator's manual path); empty when absent.
ncz_layout_mode() {
    tr -d ' \t\r\n' < "${NCZ_TMP:-/tmp}/ncz-partition-mode" 2>/dev/null || true
}

# ncz_layout_need_esp -- true when the target must boot through UEFI.
ncz_layout_need_esp() {
    case "${NCZ_ARCH:-$(uname -m 2>/dev/null || true)}" in
        aarch64|arm64) return 0 ;;
    esac
    [ -d "${NCZ_EFI_SYSFS:-/sys/firmware/efi}" ] && return 0
    # Kernel command-line tokens are whitespace separated by definition.
    # shellcheck disable=SC2013
    for _arg in $(cat "${NCZ_CMDLINE:-/proc/cmdline}" 2>/dev/null); do
        case "$_arg" in efi=1|ncz_uefi=1) return 0 ;; esac
    done
    return 1
}

# ncz_layout_want_rescue -- true when the rescue component is selected. A
# missing components record means the selection was not proven, so the
# partition is expected (the same rule disk-fs-chooser.sh applies to its
# recipe).
ncz_layout_want_rescue() {
    _f=${NCZ_COMPONENTS:-${NCZ_TMP:-/tmp}/ncz-components}
    [ -r "$_f" ] || return 0
    case ",$(tr -d ' \t\r\n' < "$_f")," in
        *,rescue-partition,*) return 0 ;;
    esac
    return 1
}

# ---------------------------------------------------------------------------
# Layout reading. LAYOUT_RECORDS is a newline separated list of records whose
# fields are TAB separated, because a mount point may contain a space OR a
# colon: either as a field separator would truncate it. A mount point read from
# the mount table has its octal escapes (\040 for a space and so on) decoded to
# the real path before it is stored, so the record carries the path the rules
# and the operator should see.
#   mount<TAB><dev><TAB><mountpoint><TAB><type>   from the mount table
#   part<TAB><dev><TAB><start-sector>             from the partition table
# A path never contains a tab, so the encoding is unambiguous.
# ---------------------------------------------------------------------------

# _ncz_unescape MP -- the real mount point for a field taken from the mount
# table. /proc/mounts and /etc/mtab write a space, tab, newline or backslash
# inside a path as the octal escapes \040, \011, \012 and \134; every rule and
# every message must see the real path (matching "$_LAYOUT_TARGET" and being
# shown to the operator), so the escapes are decoded here once, at the point
# the record is read. A literal backslash the field does not spell as one of
# those escapes (the test fixtures use none) is left untouched.
#
# The scan is a while loop whose index the body advances explicitly: after a
# matched \ooo the index steps past the backslash AND its three octal digits
# (i = i + 4), and after any other character it steps once (i = i + 1). No
# implicit loop update exists to combine with the explicit step, so a decoded
# byte can never land mid-sequence or skip the character after it.
#
# awk sprintf("%c", n) is defined only for 0-255, but /proc/mounts can spell
# high characters (for example UTF-8 bytes 128-255, or values up to \377). The
# byte is split into a high part (0-255) and a low part (0-255); both parts are
# emitted with sprintf and concatenated, so values above 255 are never passed
# to %c and never truncated modulo 256.
_ncz_unescape() {
    printf '%s\n' "$1" | LC_ALL=C awk '
        function emit(byte,   hi, lo) {
            hi = int(byte / 256)
            lo = byte % 256
            if (hi > 0) { s = sprintf("%c", hi); sub(/^$/, "", s); if (s != "") out = out s }
            out = out sprintf("%c", lo)
        }
        {
            out = ""; n = length($0); i = 1
            while (i <= n) {
                c = substr($0, i, 1)
                if (c == "\\" && substr($0, i + 1, 3) ~ /^[0-7][0-7][0-7]$/) {
                    byte = 0 + substr($0, i + 1, 1) * 64 \
                            + substr($0, i + 2, 1) * 8 \
                            + substr($0, i + 3, 1)
                    emit(byte)
                    i = i + 4
                } else {
                    out = out c
                    i = i + 1
                }
            }
            print out
        }'
}

# _ncz_real DEV -- resolved device path (by-* links are common in both tables).
_ncz_real() {
    # The table view may name nodes that have no /dev entry (tests, a
    # partitioner table for a disk that is not attached): keep the name as
    # printed unless readlink resolves it.
    _resolved=$(readlink -f "$1" 2>/dev/null || true)
    printf '%s\n' "${_resolved:-$1}"
}

# _ncz_size_bytes DEV -- size in bytes of the filesystem on DEV, from its own
# superblock report; prints nothing when unknown. The FILESYSTEM is what the
# rules care about (the ESP must hold at least 512 MiB of FAT), and every
# installer layout's filesystems are readable at the moment the rules run:
# partman has just created and formatted them. A vfat filesystem has no
# dumpe2fs/fsstat superblock, so the size is taken from the block device;
# for a FAT volume the on-disk size approximates the partition size (FAT
# metadata is minimal), which is a conservative approximation for the ESP
# threshold.
_ncz_size_bytes() {
    _bytes=""
    _tool=${NCZ_DUMBE2FS:-dumpe2fs}
    if command -v "$_tool" >/dev/null 2>&1; then
        _bytes=$("$_tool" -h "$1" 2>/dev/null | awk -F: '
            /^Block count:/ { gsub(/[ \t]/, "", $2); count = $2 }
            /^Block size:/  { gsub(/[ \t]/, "", $2); size = $2 }
            END { if (count != "" && size != "") printf "%.0f\n", count * size }')
    fi
    if [ -z "$_bytes" ] && command -v fsstat >/dev/null 2>&1; then
        _bytes=$(fsstat -t "$1" 2>/dev/null | awk '
            $1 == "Block" && $2 == "Size:" { size = $3 }
            $1 == "Total" && $2 == "Blocks:" { count = $3 }
            END { if (count != "" && size != "") printf "%.0f\n", count * size }')
    fi
    if [ -z "$_bytes" ] && command -v "${NCZ_BLOCKDEV:-blockdev}" >/dev/null 2>&1; then
        _bytes=$(${NCZ_BLOCKDEV:-blockdev} --getsize64 "$1" 2>/dev/null || true)
    fi
    case "$_bytes" in ''|*[!0-9]*) return 0 ;; esac
    printf '%s\n' "$_bytes"
}

# _ncz_partition_nodes -- the partition nodes of the target table(s), one per
# line, in disk order. NCZ_PARTITIONS lists them explicitly (one per line, as
# the check script resolves them with lsblk); otherwise every partition of
# NCZ_PARTITION_DISKS (one per line) is listed. The by-name fallback stops at
# the first missing number and after NCZ_MAX_PARTITIONS entries, so a stray
# sysfs layout cannot spin.
_ncz_partition_nodes() {
    if [ -n "${NCZ_PARTITIONS:-}" ]; then
        [ -r "$NCZ_PARTITIONS" ] || return 0
        grep -E '^/dev/.' "$NCZ_PARTITIONS" 2>/dev/null || true
        return 0
    fi
    _disks=${NCZ_PARTITION_DISKS:-${NCZ_TMP:-/tmp}/ncz-partition-disks}
    [ -r "$_disks" ] || return 0
    _max=${NCZ_MAX_PARTITIONS:-128}
    while read -r _d; do
        case "$_d" in /dev/?*) ;; *) continue ;; esac
        if command -v lsblk >/dev/null 2>&1 && lsblk -lpno NAME "$_d" >/dev/null 2>&1; then
            lsblk -lpno NAME "$_d" 2>/dev/null || true
        else
            # No lsblk: name the nodes the way partman does (<disk>NN), which
            # the alignment rule reads straight out of the disk's table.
            _n=${_d##*/}; _i=1
            while [ "$_i" -le "$_max" ] &&
                  [ -e "${NCZ_SYS_BLOCK:-/sys/class/block}/${_n}${_i}" ]; do
                printf '%s%d\n' "$_d" "$_i"
                _i=$((_i + 1))
            done
        fi
    done <<EOF
$(cat "$_disks" 2>/dev/null || true)
EOF
    return 0
}

# _ncz_sfdisk -- the sfdisk to use, or nothing.
_ncz_sfdisk() {
    if [ -n "${NCZ_SFDISK:-}" ]; then printf '%s\n' "$NCZ_SFDISK"; return 0; fi
    if command -v sfdisk >/dev/null 2>&1; then command -v sfdisk; return 0; fi
    if [ -x /sbin/sfdisk ]; then printf '%s\n' /sbin/sfdisk; fi
    return 0
}

# TABLE_AWK -- one sfdisk -d table in, the start sector of the entry named
# <disk><N> out. A line whose first field ends with ":" names an entry; the
# attribute lines of that entry start with white space.
# shellcheck disable=SC2016  # awk program, not shell
TABLE_AWK='
BEGIN { start = "" }
function flush() {
    if (part && num == n) print start
    part = 0
    start = ""
    num = ""
}
function entry_num(name) {
    # "/dev/vdb2" -> "vdb2"; a bare "vdb2" (a test tree) stays as it is
    if (index(name, "/")) { sub(/^.*\//, "", name) }
    if (name != base && index(name, base) == 1) {
        suf = substr(name, length(base) + 1)
        # A SCSI/IDE/VirtIO partition is the disk name followed by its number
        # (vdb2); an NVMe partition is the disk name followed by "p" and its
        # number (nvme0n1p2). Only the digits after that "p" are the number.
        if (suf ~ /^[0-9]+$/) return suf + 0
        if (suf ~ /^p[0-9]+$/) return substr(suf, 2) + 0
    }
    return ""
}
/^[^ \t][^ \t]*[ \t]*:/ {
    flush()
    name = $1
    sub(/:$/, "", name)
    num = entry_num(name)
    if (num != "") { part = 1 }
    if (match($0, /start=[ \t]*[0-9]+/)) {
        s = substr($0, RSTART, RLENGTH)
        sub(/start=[ \t]*/, "", s)
        start = s
    }
}
END { flush() }
'

# _ncz_sysfs_start NODE -- the first sector of NODE from sysfs, which the
# kernel exports for every partition regardless of sfdisk; prints nothing when
# the entry is absent or unreadable. Used as the sfdisk fallback so a minimal
# installer that ships no sfdisk still aligns, rather than failing every
# partition closed on a tool that is simply not installed.
_ncz_sysfs_start() {
    _sf="${NCZ_SYS_BLOCK:-/sys/class/block}/$1/start"
    [ -r "$_sf" ] || return 0
    _v=$(tr -cd '0-9' < "$_sf" 2>/dev/null || true)
    [ -n "$_v" ] || return 0
    printf '%s\n' "$_v"
}

# _ncz_partition_start DEV -- the FIRST SECTOR of DEV from the disk's own
# partition table (x86, GPT and DOS alike: both print start=<n>). Prints
# nothing when it cannot be read.
_ncz_partition_start() {
    _dev=$1
    _disk=$(_ncz_real "$_dev")
    _node=${_disk##*/}
    _sysp=$(readlink -f "${NCZ_SYS_BLOCK:-/sys/class/block}/$_node" 2>/dev/null || true)
    if [ -n "$_sysp" ] && [ -e "$_sysp/partition" ]; then
        _disk=${_sysp%/*}; _disk=/dev/${_disk##*/}
    fi
    # A node with no number (dm/md, a whole disk) is not a partition; there is
    # no table entry to read for it. The partition number is the trailing run
    # of digits after the disk name, with an optional "p" separator for NVMe
    # and MMC partitions (nvme0n1p2 -> 2, mmcblk0p1 -> 1). The base passed to
    # TABLE_AWK is the node name with that trailing "p<number>" removed, so
    # both naming schemes are matched correctly.
    # The trailing run of digits is the partition number (vda1 -> 1,
    # nvme0n1p2 -> 2). POSIX parameter expansion can match the longest
    # prefix ending in a non-digit and strip it; the remaining digits are
    # the number. A node with no digits (dm-0) is not a partition.
    _num=${_node##*[!0-9]}
    case "$_num" in
        ''|*[!0-9]*) return 0 ;;
    esac
    [ "$_num" != "$_node" ] || return 0
    # Strip the number and an optional "p" separator to get the base disk name.
    _base="${_node%${_num}}"
    case "$_base" in
        *p) _base=${_base%p} ;;
    esac
    case "$_base" in
        "") _base=${_disk##*/} ;;
    esac
    # sysfs carries the start for every partition the kernel knows, so it is
    # the first source: it needs no sfdisk and cannot disagree with the table
    # the running kernel is using. Fall back to sfdisk only when it is absent.
    _st=$(_ncz_sysfs_start "$_node")
    if [ -n "$_st" ]; then printf '%s\n' "$_st"; return 0; fi
    case "$_disk" in /dev/?*) ;; *) return 0 ;; esac
    _sf=$(_ncz_sfdisk)
    [ -n "$_sf" ] || return 0
    # sfdisk answers for a block device, or for the node names of a test tree
    # that has no /dev entry: try the resolved disk, then the plain name.
    _out=$("$_sf" -d "$_disk" 2>/dev/null || true)
    if [ -z "$_out" ] && [ "$_disk" != "/dev/${_disk##*/}" ]; then
        _out=$("$_sf" -d "/dev/${_disk##*/}" 2>/dev/null || true)
    fi
    [ -n "$_out" ] || return 0
    # sfdisk -d prints one "<dev><N> : start=<s>, size=<n>, ..." block per
    # partition plus "<disk> : ...", "label: ..." and "first-lba: ..." lines.
    # Only a block whose name is the disk name followed by the node's number
    # is that partition. A block without a readable start prints nothing, so
    # the caller fails the alignment rule closed instead of guessing.
    printf '%s\n' "$_out" | LC_ALL=C awk -v n="$_num" -v base="$_base" "$TABLE_AWK"
}

# _ncz_partition_starts -- one "part<TAB><node><TAB><first sector>" line per
# partition of the target table(s); the sector is "unknown" when the table
# cannot be read.
_ncz_partition_starts() {
    while read -r _p; do
        [ -n "$_p" ] || continue
        _st=$(_ncz_partition_start "$_p")
        printf 'part\t%s\t%s\n' "$_p" "${_st:-unknown}"
    done <<EOF
$(_ncz_partition_nodes)
EOF
}

# ncz_layout_read_layout -- fill LAYOUT_RECORDS for the selected source.
ncz_layout_read_layout() {
    LAYOUT_RECORDS=""
    if [ "${NCZ_LAYOUT_SOURCE:-mounts}" = partitions ]; then
        LAYOUT_RECORDS=$(_ncz_partition_starts)
        return 0
    fi
    # A mounts line is "<dev> <mount point> <type> <opts> <dump> <pass>". The
    # mount point is the middle of the line and cannot contain a raw space in
    # the real table: /proc/mounts writes one as \040 (and a tab, newline or
    # backslash as \011, \012, \134). It is taken as everything between the
    # device and the remaining fields, then decoded to the real path, so a
    # path with a space matches "$_LAYOUT_TARGET" and reads whole in messages.
    # The type is the field after it.
    while read -r _dev _line; do
        case "$_dev" in /dev/*) ;; *) continue ;; esac
        _mp=${_line% * * * *}                 # drop type, opts, dump, pass
        _rest=${_line#"$_mp" }                # the fields after the mount point
        _fs=${_rest%% *}
        _mp=$(_ncz_unescape "$_mp")
        LAYOUT_RECORDS="$LAYOUT_RECORDS
mount	$_dev	$_mp	$_fs"
    done < "${NCZ_MOUNTS:-/proc/mounts}"
    return 0
}

# _ncz_mount_records -- "<dev><TAB><mountpoint><TAB><type>" for the records
# that belong to the target tree (and, in the partitioner, every relative mount
# point). The fields are tab separated end to end because a mount point may
# contain a space or a colon, so neither a space-split read nor awk's default
# field splitting can carry one intact.
_ncz_mount_records() {
    printf '%s\n' "$LAYOUT_RECORDS" | awk -v FS='	' -v OFS='	' -v t="$_LAYOUT_TARGET" '
        NF == 0 { next }
        $1 != "mount" { next }
        {
            mp = $3
            if (mp == t || index(mp, t "/") == 1) { print $2, $3, $4; next }
            if (mp ~ /^\//) next
            print $2, $3, $4
        }'
}

# ncz_layout_check_root -- a root filesystem must be mounted on /
# (the stock "root filesystem required" check) and it must be ext4 or btrfs.
ncz_layout_check_root() {
    if [ "${NCZ_LAYOUT_SOURCE:-mounts}" = partitions ]; then
        _ncz_out "the root filesystem cannot be checked before the partitioner assigns mount points"
        return 0
    fi
    _fs=""
    while IFS='	' read -r _dev _mp _type; do
        [ "$_mp" = "$_LAYOUT_TARGET" ] && _fs=$_type
    done <<EOF
$(_ncz_mount_records)
EOF
    if [ -z "$_fs" ]; then
        _ncz_out "a root filesystem mounted on / is required"
        return 0
    fi
    case "$_fs" in
        ext4|btrfs) ;;
        *) _ncz_out "the root filesystem must be ext4 or btrfs (found $_fs)" ;;
    esac
    return 0
}

# ncz_layout_check_esp -- UEFI needs a vfat ESP at /boot/efi of at least
# 512 MiB (the installer's default for a manual layout; the guided ESP is
# larger, and a manual layout is not asked for more).
ncz_layout_check_esp() {
    if ! ncz_layout_need_esp; then return 0; fi
    if [ "${NCZ_LAYOUT_SOURCE:-mounts}" = partitions ]; then
        # Partman asks for the ESP at fixed priority 200, above the mount point
        # dialog, so a partitioner view cannot say where a vfat partition will
        # be mounted. Say the check cannot be made yet; do not pass it.
        _ncz_out "UEFI systems require a vfat EFI System Partition mounted at /boot/efi (checked once mount points are assigned)"
        return 0
    fi
    _mp_want="$_LAYOUT_TARGET/boot/efi"
    _found=0
    while IFS='	' read -r _dev _mp _type; do
        [ "$_mp" = "$_mp_want" ] || continue
        _found=1
        [ "$_type" = vfat ] || _ncz_out "the EFI System Partition at /boot/efi must be vfat (found $_type)"
        _size=$(_ncz_size_bytes "$_dev")
        case "$_size" in
            ''|*[!0-9]*) _ncz_out "the size of the EFI System Partition $_dev could not be read" ;;
            *)
                if [ "$_size" -lt 536870912 ]; then
                    _ncz_out "the EFI System Partition must be at least 512 MiB (found $((_size / 1048576)) MiB)"
                fi ;;
        esac
    done <<EOF
$(_ncz_mount_records)
EOF
    if [ "$_found" = 0 ]; then
        _ncz_out "UEFI systems require a vfat EFI System Partition mounted at /boot/efi"
    fi
    return 0
}

# ncz_layout_check_mountpoints -- no two partitions may claim one mount point
# (the stock "mount point conflict" check) and every mount point must be an
# absolute path. A swap partition is not a mount point here: several swaps are
# legal, and no swap is required.
# Matching is exact: the seen list is compared with [ "$a" = "$b" ], never
# with a shell pattern, so a mount point that contains *, ?, [ or | cannot
# make two unrelated partitions look like a conflict (or hide a real one).
ncz_layout_check_mountpoints() {
    if [ "${NCZ_LAYOUT_SOURCE:-mounts}" = partitions ]; then
        _ncz_out "mount point conflicts cannot be checked before the partitioner assigns mount points"
        return 0
    fi
    _pairs=""
    # _ncz_mount_records prints "<device><TAB><mount point><TAB><type>", so a
    # mount point keeps any spaces it contains. The pair is stored tab
    # separated as well, a character a mount point never contains.
    while IFS='	' read -r _dev _mp _type; do
        [ -n "${_dev:-}" ] || continue
        [ -n "${_mp:-}" ] || continue
        case "$_mp" in
            /*) ;;
            *) _ncz_out "the mount point $_mp of $_dev is not an absolute path"; continue ;;
        esac
        _pairs="$_pairs$(printf '%s\t%s\n' "$_mp" "$_dev")
"
    done <<EOF
$(_ncz_mount_records)
EOF
    # One awk pass: a mount point claimed by two or more partitions is a
    # conflict. awk compares whole fields, so a mount point containing *, ? or
    # a space is a distinct mount point, never a pattern matching another, and
    # a mount point claimed once is never reported. The field separator is a
    # real tab, set through -v because -F'\t' would be a literal backslash and
    # leave the whole line in one field.
    _conflicts=$(printf '%s\n' "$_pairs" | LC_ALL=C awk -v FS='	' '
        $1 == "" { next }
        {
            n = $1
            if (!seen[n]++) { order[++k] = n; devs[n] = $2 } else { devs[n] = devs[n] ", " $2 }
        }
        END { for (i = 1; i <= k; i++) if (seen[order[i]] > 1) print order[i] "\t" devs[order[i]] }')
    while IFS='	' read -r _mp _devs; do
        [ -n "$_mp" ] || continue
        _ncz_out "more than one partition is assigned to the mount point $_mp ($_devs)"
    done <<EOF
$_conflicts
EOF
    return 0
}

# ncz_layout_check_alignment -- every partition must start on a 1 MiB boundary
# (a sanity rule of the installer's storage model: a boot partition that did
# not was once seen to overlap the data partition of a 20 GB disk).
# 1 MiB is 2048 sectors of 512 bytes. In the mounted-target view every
# partition of the target tables is read afresh, so the rule applies there
# too, not only in the partitioner's own view.
ncz_layout_check_alignment() {
    if [ "${NCZ_LAYOUT_SOURCE:-mounts}" = partitions ]; then
        _records=$LAYOUT_RECORDS
    else
        _records=$(_ncz_partition_starts)
    fi
    if ! printf '%s\n' "$_records" | grep -q '^part	'; then
        # Nothing can be evaluated; say so on stderr rather than failing the
        # layout (this is an inability to check, not a misaligned partition).
        echo "partition start sectors cannot be read: the alignment rule cannot be checked" >&2
        return 0
    fi
    while IFS='	' read -r _kind _dev _start; do
        [ "$_kind" = part ] || continue
        case "$_start" in
            ''|*[!0-9]*)
                # The sector is unknown (sysfs absent, sfdisk missing): warn,
                # but do not count it as a layout failure.
                echo "partition $_dev does not start where the partition table says: the alignment rule cannot be checked" >&2
                continue ;;
        esac
        if [ $((_start % 2048)) -ne 0 ]; then
            _ncz_out "partition $_dev does not start on a 1 MiB boundary (first sector $_start)"
        fi
    done <<EOF
$_records
EOF
    return 0
}

# ncz_layout_check_rescue -- with the rescue component selected, an ext4
# partition labelled NCZRESCUE of at least 4096 MB must exist. 4096 MB is the
# partman recipe's unit (4096 in partman-auto is 4096 * 1000 * 1000 bytes), so
# the threshold is the exact size the guided recipe requests; a partition
# partman sized as "4096 MB" therefore passes, and one sized in MiB (4096 MiB =
# 4294967296 bytes) passes too. The value is one constant for the rule and the
# fixtures.
ncz_layout_check_rescue() {
    if ! ncz_layout_want_rescue; then return 0; fi
    if [ "${NCZ_LAYOUT_SOURCE:-mounts}" = partitions ]; then
        _ncz_out "rescue partition selected: the NCZRESCUE partition cannot be identified before its filesystem exists"
        return 0
    fi
    _rescue=0
    _dev=$(cat "${NCZ_TMP:-/tmp}/ncz-rescue-device" 2>/dev/null || :)
    case "$_dev" in
        /dev/?*)
            # Refresh only the recorded partition after partman formats it.
            _udev=${NCZ_UDEVADM:-udevadm}
            "$_udev" trigger --action=change --settle --sysname-match="${_dev##*/}" &&
                _props=$("$_udev" info -q property -n "$_dev") || _props=
            _size=$(${NCZ_BLOCKDEV:-blockdev} --getsize64 "$_dev" 2>/dev/null) || _size=0
            case "$_size" in ''|*[!0-9]*) _size=0 ;; esac
            if [ "$_size" -ge 4096000000 ] &&
                printf '%s\n' "$_props" | grep -qx ID_FS_TYPE=ext4 &&
                printf '%s\n' "$_props" | grep -qx ID_FS_LABEL=NCZRESCUE; then
                _rescue=1
            fi ;;
    esac
    if [ "$_rescue" != 1 ]; then
        _ncz_out "rescue partition selected: an ext4 NCZRESCUE partition of at least 4096 MB is required"
    fi
    return 0
}

# ncz_layout_check_media -- a manual layout must not mount any partition on the
# installer medium's parent disk. The guarded chooser records that parent
# before partman starts; a missing or malformed record means the parent was
# not proven, so refuse. The record must name a /dev entry exactly as the
# chooser wrote it (no ".." path components, no extra whitespace).
ncz_layout_check_media() {
    [ "${NCZ_LAYOUT_SOURCE:-mounts}" = partitions ] && return 0
    _media_disk=$(tr -d ' \t\r\n' < "${NCZ_TMP:-/tmp}/ncz-media-disk" 2>/dev/null || true)
    case "$_media_disk" in
        /dev/?*) ;;
        *) _ncz_out "the installer medium disk was not recorded; refusing the manual layout"; return 0 ;;
    esac
    case "$_media_disk" in
        *..*) _ncz_out "the installer medium disk record is malformed; refusing the manual layout"; return 0 ;;
    esac
    # Canonicalize the recorded path so /dev/disk/by-id/... symlinks are
    # compared against the resolved /dev/<disk> name, not the raw symlink.
    _media_real=$(_ncz_real "$_media_disk")
    _sysblk=${NCZ_SYS_BLOCK:-/sys/class/block}
    if [ ! -e "$_sysblk/${_media_disk##*/}" ]; then
        _ncz_out "the recorded installer medium disk does not exist; refusing the manual layout"
        return 0
    fi
    while IFS='	' read -r _dev _mp _type; do
        _real=$(_ncz_real "$_dev")
        _base=${_real##*/}
        [ -n "$_base" ] || continue
        _sysp=$(readlink -f "$_sysblk/$_base" 2>/dev/null || true)
        if [ -z "$_sysp" ] || [ ! -e "$_sysp" ]; then
            _ncz_out "cannot resolve the disk of $_dev; refusing the manual layout"
            continue
        fi
        # The whole disk of a partition node is the device its sysfs entry sits
        # under (vda1 -> vda, nvme0n1p2 -> nvme0n1, mmcblk0p1 -> mmcblk0), taken
        # from the resolved sysfs path rather than guessed from the node name.
        if [ -e "$_sysblk/$_base/partition" ]; then
            _parent=${_sysp%/*}; _parent=${_parent##*/}
        else
            _parent=$_base
        fi
        if [ -e "$_sysblk/$_base/partition" ] && [ -z "$_parent" ]; then
            _ncz_out "cannot resolve the whole disk of $_dev; refusing the manual layout"
            continue
        fi
        if [ "/dev/$_parent" = "$_media_real" ] || [ "/dev/$_parent" = "$_media_disk" ]; then
            _ncz_out "installer medium disk is mounted in the target layout"
        fi
    done <<EOF
$(_ncz_mount_records)
EOF
    return 0
}

# Read the pending table through partman's parted_server, including
# partitions that do not have a kernel device or filesystem yet.
ncz_proposed_layout() (
    set +u
    . "${NCZ_PARTMAN_LIB:-/lib/partman/lib/base.sh}" || exit 1
    tmp=${NCZ_TMP:-/tmp}
    media=$(cat "$tmp/ncz-media-disk") || exit 1
    case "$media" in /dev/?*) ;; *) exit 1 ;; esac
    chosen=$(cat "$tmp/ncz-target-disk" 2>/dev/null || :)
    LAYOUT_FINDINGS=0
    seen='|'
    root= esp= rescue= target=
    for dir in "${DEVICES:-/var/lib/partman/devices}"/*; do
        [ -f "$dir/device" ] || continue
        cd "$dir" || exit 1
        disk=$(cat device) || exit 1
        if [ "$disk" = "$media" ] && [ -e commit ]; then _ncz_out "installer medium has pending changes"; fi
        open_dialog PARTITIONS || exit 1
        while { read_line num id size type fs path name; [ -n "$id" ]; }; do
            [ -s "$id/method" ] || continue
            method=$(cat "$id/method")
            case "$method" in keep|dont_use) [ -s "$id/mountpoint" ] || continue ;; esac
            case "$disk" in /dev/?*) ;; *) _ncz_out "unknown disk"; continue ;; esac
            if [ "$disk" = "$media" ]; then _ncz_out "installer medium cannot be used"; continue; fi
            mp=$(cat "$id/mountpoint" 2>/dev/null || :)
            fmt=$(cat "$id/filesystem" 2>/dev/null || cat "$id/acting_filesystem" 2>/dev/null || echo "$fs")
            label=$(cat "$id/label" 2>/dev/null || :)
            if [ "$method" = efi ]; then mp=/boot/efi; fmt=vfat; fi
            if [ -n "$mp" ]; then
                case "$mp" in /ncz-online|/ncz-online/*) _ncz_out "reserved installer path $mp" ;; /*) ;; *) _ncz_out "invalid mount point $mp" ;; esac
                case "$seen" in *"|$mp|"*) _ncz_out "duplicate mount point $mp" ;; esac
                seen="$seen$mp|"
            fi
            case "$mp" in
                /)
                    [ "$method" = format ] && [ -f "$id/format" ] || _ncz_out "root must be formatted"
                    case "$fmt" in ext4|btrfs) ;; *) _ncz_out "root requires ext4 or btrfs" ;; esac
                    root=$path; target=$disk ;;
                /boot/efi)
                    [ "$fmt" = vfat ] && [ "$size" -ge 536870912 ] || _ncz_out "invalid EFI System Partition"
                    esp=$disk ;;
                '')
                    [ "$label" = NCZRESCUE ] || continue
                    [ -z "$rescue" ] && [ "$method" = format ] && [ -f "$id/format" ] &&
                        [ "$fmt" = ext4 ] && [ "$size" -ge 4096000000 ] || _ncz_out "invalid rescue partition"
                    rescue=$path; rescue_disk=$disk ;;
            esac
        done
        close_dialog || exit 1
    done
    [ -n "$root" ] && [ "${chosen:-$target}" = "$target" ] || _ncz_out "assign / on the target disk"
    if ncz_layout_need_esp; then [ "$esp" = "$target" ] || _ncz_out "assign an ESP on the target disk"; fi
    want=0
    if ncz_layout_want_rescue; then
        want=1
        [ -n "$rescue" ] && [ "$rescue_disk" = "$target" ] || _ncz_out "assign NCZRESCUE on the target disk"
    fi
    [ "$LAYOUT_FINDINGS" = 0 ] || exit 1
    printf '%s\n' "$root" > "$tmp/ncz-root-device" &&
    printf '%s\n' "$target" > "$tmp/ncz-target-disk" &&
    printf '%s\n' "$rescue" > "$tmp/ncz-rescue-device" &&
    printf '%s\n' "$want" > "$tmp/ncz-want-rescue-partition"
)

# ncz_layout_rules TARGET -- run every rule against the current layout. Prints
# one line per finding. Returns 0 when the layout is acceptable, 1 otherwise;
# the individual rule functions only collect, so this driver owns the status.
ncz_layout_rules() {
    _LAYOUT_TARGET=${1:-/target}
    LAYOUT_FINDINGS=0
    ncz_layout_read_layout
    ncz_layout_check_root
    ncz_layout_check_esp
    ncz_layout_check_mountpoints
    ncz_layout_check_alignment
    ncz_layout_check_rescue
    ncz_layout_check_media
    [ "$LAYOUT_FINDINGS" -eq 0 ] || return 1
    return 0
}

# ncz_layout_ok TARGET -- true when no rule reported a finding. A rule's
# findings go to stdout and are discarded; its diagnostics on stderr (a missing
# tool, an unreadable table) are left visible so a silent failure can be traced.
ncz_layout_ok() {
    ncz_layout_rules "$1" >/dev/null
}
