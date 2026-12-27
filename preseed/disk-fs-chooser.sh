#!/bin/sh
# disk-fs-chooser.sh — NCZ installer interactive TARGET-DISK + ROOT-FILESYSTEM
# selection. Invoked from partman/early_command (see preseed.cfg).
#
# WHY a cdebconf menu (NOT whiptail): the install medium boots d-i at `priority=critical`
# so finish-install auto-reboots cleanly (priority=high would drop back to the
# d-i main menu at the end — the "Debian menu at the end" bug). At critical
# priority d-i AUTO-answers its own disk-selection question (picks the first
# disk) and the root filesystem is hard-coded in the expert_recipe — so
# multi-disk systems get no choice and there is no ext4/btrfs choice.
#
# whiptail is NOT shipped in the d-i initrd (verified: only cdebconf-newt is),
# so we register our OWN templates and db_input them at CRITICAL priority. A
# critical-priority question is shown regardless of the global threshold, so the
# operator gets a real disk + fs choice while keeping the clean critical finish.
#
# SAFETY DOCTRINE (this is a DISK-ERASING path): err toward ABORT. Any failure —
# missing template, cancelled/backed-out prompt, empty answer, an override that
# is not a whole disk in the enumerated candidate set, or a partman debconf pin
# that will not verify — makes this script exit NONZERO and wipe NOTHING. The
# disk is zeroed ONLY after (a) it is proven to be a valid, non-media whole-disk
# target AND (b) partman-auto/disk + expert_recipe + choose_recipe are pinned
# AND verified to it. We never auto-pick a disk to "recover" from a failed
# prompt, and partman/early_command turns our nonzero exit into a hard stop.
#
# TEST/UNATTENDED override: if the kernel cmdline carries `ncz_disk=<dev>` and
# optionally `ncz_fs=<ext4|btrfs>`, the disk prompt is skipped — but the override
# MUST canonicalize to one of the `list-devices disk` whole-disk candidates
# (partitions / arbitrary nodes / the install medium are rejected).
#
# ONCE PER BOOT: a completed run leaves $NCZ_TMP/.ncz-disk-done next to
# /tmp/ncz-target-disk + /tmp/ncz-root-fs. A later run (partman restarted,
# partman/early_command replayed) treats the saved, already-confirmed answers
# exactly like ncz_disk=/ncz_fs= presets: no dialog, but the same candidate
# validation, pin verification and wipe of that same disk. An aborted run
# leaves no marker, so backing out of the disk dialog still asks again.
set +e
NCZ_TMP="${NCZ_TMP:-/tmp}"
DONE="$NCZ_TMP/.ncz-disk-done"

. "${NCZ_CONFMODULE:-/usr/share/debconf/confmodule}" 2>/dev/null || true
# shared NCZ dialog look (brand in the frame title, arch + build on the last body line); optional, never fatal
for _ncz_u in "${NCZ_UI_SH:-}" /ncz/ncz-ui.sh /cdrom/ncz-payload/ncz-ui.sh "$(dirname "$0")/ncz-ui.sh"; do
    [ -n "$_ncz_u" ] && [ -r "$_ncz_u" ] && . "$_ncz_u" && break
done
command -v ncz_ui_brand >/dev/null 2>&1 || { ncz_ui_brand() { echo "NCZ-OS"; }; ncz_ui_id() { echo ""; }; ncz_ui_step() { echo "[${1}/8] "; }; }
command -v ncz_ui_title >/dev/null 2>&1 || ncz_ui_title() { if [ -n "$1" ]; then echo "$(ncz_ui_step "$1")$(ncz_ui_brand) - $2"; else echo "$(ncz_ui_brand) - $2"; fi; }
# ncz_disk_label (preseed/ncz-ui.sh): the one consistent disk identity shown on
# every page. The sourcing loop above already loaded it; if the shared file is
# missing, fall back to the bare device path rather than crashing.
command -v ncz_disk_label >/dev/null 2>&1 || ncz_disk_label() { printf '%s\n' "$1"; }

log() {
    echo "[ncz chooser] $*"
    # Progress chatter goes to VT3 (and the serial diag console); VT1/console is the
    # newt UI and raw lines written over it corrupt the screen. Failures stay visible.
    case "$*" in
        ABORT*|FATAL*|ERROR*) _vs="/dev/console /dev/tty1 /dev/tty3" ;;
        *) _vs="/dev/tty3" ;;
    esac
    for _v in $_vs; do
        echo "[ncz chooser] $*" > "$_v" 2>/dev/null || true
    done
}
abort() { log "ABORT: $* — wiping NOTHING, stopping install."; exit 1; }

# ----------------------------------------------------------------------------
# parent_disk_of_dev <path> -> echoes the whole-disk /dev node backing <path>
# Canonicalizes symlinks (/dev/disk/by-*, /dev/mapper/*), resolves loop backing
# files, dm/mapper/mdraid slaves, and partition -> parent-disk via sysfs.
# Best-effort; echoes nothing if it cannot resolve.
# ----------------------------------------------------------------------------
parent_disk_of_dev() {
    _d=$(readlink -f "$1" 2>/dev/null); [ -n "$_d" ] || _d="$1"
    _n=${_d##*/}; [ -n "$_n" ] || return 0
    # loop device -> resolve the backing file's disk
    if [ -f "/sys/class/block/$_n/loop/backing_file" ]; then
        _bf=$(cat "/sys/class/block/$_n/loop/backing_file" 2>/dev/null)
        if [ -n "$_bf" ]; then
            _src=$(df "$_bf" 2>/dev/null | awk 'NR>1{print $1; exit}')
            if [ -n "$_src" ] && [ "$_src" != "$_d" ]; then parent_disk_of_dev "$_src"; return 0; fi
        fi
    fi
    # device-mapper / mdraid -> first backing slave
    if [ -d "/sys/class/block/$_n/slaves" ]; then
        _sl=$(ls "/sys/class/block/$_n/slaves" 2>/dev/null | head -1)
        if [ -n "$_sl" ]; then parent_disk_of_dev "/dev/$_sl"; return 0; fi
    fi
    # partition -> parent disk is the sysfs dir that holds it
    if [ -f "/sys/class/block/$_n/partition" ]; then
        _pp=$(readlink -f "/sys/class/block/$_n" 2>/dev/null)
        _parent=$(basename "$(dirname "$_pp")" 2>/dev/null)
        if [ -n "$_parent" ] && [ "$_parent" != "block" ]; then echo "/dev/$_parent"; return 0; fi
    fi
    echo "/dev/$_n"
}

# ----------------------------------------------------------------------------
# boot_disk_of_system -> echoes the whole-disk /dev node the machine BOOTED from,
# or nothing when it cannot be proven. Best-effort and DELIBERATELY silent on
# doubt: the disk chooser marks the boot disk so the operator does not erase the
# running disk by accident, so a WRONG marker is worse than no marker.
#
# Two simple, robust signals, in order (no firmware-byte parsing: EFI device
# paths vary too much across vendors to decode safely in POSIX sh, and a bad
# decode would mislabel a disk on a destructive screen):
#   1. the EFI System Partition currently mounted (vfat/msdos in /proc/mounts),
#      resolved to its parent whole disk;
#   2. the kernel command line's root= / BOOT_IMAGE= target, same resolution.
# Sky1 METAL has no efivars/mounted ESP (see late.sh), so signal 2 matters there.
# Anything unresolved returns nothing and the marker is simply omitted.
# ----------------------------------------------------------------------------
boot_disk_of_system() {
    # --- signal 1: the mounted EFI System Partition's disk ---
    while read -r _dev _mp _fs _rest; do
        case "$_fs" in vfat|msdos|fat) ;; *) continue ;; esac
        [ "$_dev" = "/dev/root" ] && continue
        case "$_dev" in /dev/*) parent_disk_of_dev "$_dev"; return 0 ;; esac
    done < /proc/mounts
    # --- signal 2: the root= / BOOT_IMAGE= disk from the kernel command line ---
    for _t in $(cat "${NCZ_CMDLINE:-/proc/cmdline}" 2>/dev/null) ; do
        case "$_t" in
            root=/dev/*|BOOT_IMAGE=/dev/*)
                case "${_t#*=}" in /dev/*) parent_disk_of_dev "${_t#*=}"; return 0 ;; esac
                ;;
            root=UUID=*)
                for _l in /dev/disk/by-uuid/"${_t#root=UUID=}" ; do
                    [ -e "$_l" ] && { parent_disk_of_dev "$_l"; return 0; }
                done
                ;;
            root=PARTUUID=*)
                for _l in /dev/disk/by-partuuid/"${_t#root=PARTUUID=}" ; do
                    [ -e "$_l" ] && { parent_disk_of_dev "$_l"; return 0; }
                done
                ;;
        esac
    done
    return 0
}

# --- read cmdline overrides -------------------------------------------------
CMD=$(cat "${NCZ_CMDLINE:-/proc/cmdline}" 2>/dev/null)
OVR_DISK=""; OVR_FS=""
for tok in $CMD; do
    case "$tok" in
        ncz_disk=*) OVR_DISK="${tok#ncz_disk=}" ;;
        ncz_fs=*)   OVR_FS="${tok#ncz_fs=}" ;;
    esac
done
REAPPLY=0
if [ -e "$DONE" ] && [ -s "$NCZ_TMP/ncz-target-disk" ] && [ -s "$NCZ_TMP/ncz-root-fs" ]; then
    OVR_DISK=$(cat "$NCZ_TMP/ncz-target-disk"); OVR_FS=$(cat "$NCZ_TMP/ncz-root-fs"); REAPPLY=1
    log "already answered this boot: re-applying disk=$OVR_DISK root-fs=$OVR_FS (no dialog)"
fi

# --- enumerate candidate disks ---------------------------------------------
# list-devices disk yields whole disks only: /dev/nvme0n1, /dev/sda, ...
DISK_LIST=$(list-devices disk 2>/dev/null | sort -u)
[ -z "$DISK_LIST" ] && abort "no disks found by list-devices"

# The disk that holds the install media must never be a target. Resolve the
# media mount source robustly back to its parent whole disk (handles by-*,
# mapper, loop/Ventoy, plain partitions).
#
# 2026-09-24: this used to take the FIRST of four conventional mountpoints
# that appeared in /proc/mounts, which is not the same question as "where is
# the payload". partman/early_command's own device search mounts candidate
# devices at /cdrom while hunting for this script, so /cdrom can easily be
# something unrelated while the real payload lives under /hd-media -- and then
# the disk protected from wiping is the wrong one, and the real install medium
# is offered as a target. Use the directory this script was actually FOUND in
# (NCZ_MEDIA_DIR, exported by partman/early_command; $0's own directory as a
# fallback) and resolve THAT to its mountpoint by longest-prefix match.
NCZ_MEDIA_DIR="${NCZ_MEDIA_DIR:-}"
if [ -z "$NCZ_MEDIA_DIR" ]; then
    case "$0" in
        */*) NCZ_MEDIA_DIR=$(dirname "$0") ;;
    esac
fi

MEDIA_PART=""
if [ -n "$NCZ_MEDIA_DIR" ] && [ -d "$NCZ_MEDIA_DIR" ]; then
    _mdir=$(readlink -f "$NCZ_MEDIA_DIR" 2>/dev/null); [ -n "$_mdir" ] || _mdir="$NCZ_MEDIA_DIR"
    _best=""; _bestlen=0
    while read -r _mdev _mmp _mrest; do
        [ "$_mmp" = "/" ] && continue
        case "$_mdir/" in
            "$_mmp"/*)
                _l=${#_mmp}
                if [ "$_l" -gt "$_bestlen" ]; then _bestlen=$_l; _best=$_mdev; fi
                ;;
        esac
    done < /proc/mounts
    MEDIA_PART="$_best"
    [ -n "$MEDIA_PART" ] && \
        log "install media resolved from the payload dir actually in use: $_mdir -> $MEDIA_PART"
fi
[ -n "$MEDIA_PART" ] || abort "cannot identify the installation medium"
MEDIA_DISK=""
if [ -n "$MEDIA_PART" ]; then
    MEDIA_DISK=$(parent_disk_of_dev "$MEDIA_PART")
    # FAIL-CLOSED: the install-media parent MUST resolve to one of the enumerated
    # whole-disk candidates (DISK_LIST). Anything else — empty, a loop/dm/md node
    # with no physical backing (Ventoy), /dev/root, or any pseudo/non-sysfs
    # source — means we cannot prove WHICH physical disk holds the medium, so we
    # refuse to offer ANY disk rather than risk offering the install/backing disk
    # as a wipe target. parent_disk_of_dev is best-effort; this DISK_LIST gate is
    # the authoritative fail-closed check.
    _mok=0
    for d in $DISK_LIST; do [ "$d" = "$MEDIA_DISK" ] && _mok=1 && break; done
    [ "$_mok" = 1 ] || abort "install media ($MEDIA_PART -> '${MEDIA_DISK:-unresolved}') did not resolve to an enumerated whole disk (fail-closed: refusing to offer any disk)"
    log "install media parent disk: $MEDIA_DISK (never a target)"
fi

disk_size_h() {
    b=$(cat "/sys/block/${1##*/}/size" 2>/dev/null)
    [ -n "$b" ] && awk -v s="$b" 'BEGIN{printf "%.0fGB", s*512/1e9}' || echo "?"
}
disk_model() { cat "/sys/block/${1##*/}/device/model" 2>/dev/null | tr -d '\t\r\n' | sed 's/  */ /g; s/^ //; s/ $//; s/,/ /g' ; }

# Disks holding an NCZ-OS image on a non-USB device (written by
# media-usb-only.sh when no USB installation drive was found). Such a disk is
# the disk the board may have booted from; it is never offered and never wiped.
NONUSB_MEDIA_FILE="${NCZ_NONUSB_MEDIA:-/tmp/ncz-nonusb-media}"
NONUSB_MEDIA_DISKS=""
[ -s "$NONUSB_MEDIA_FILE" ] && NONUSB_MEDIA_DISKS=$(cat "$NONUSB_MEDIA_FILE" 2>/dev/null)
is_nonusb_media_disk() {
    for _nm in $NONUSB_MEDIA_DISKS; do [ "$_nm" = "$1" ] && return 0; done
    return 1
}
[ -n "$NONUSB_MEDIA_DISKS" ] && log "disks holding an NCZ-OS image on a non-USB device (never a target): $NONUSB_MEDIA_DISKS"

# The disk the machine booted from (best-effort; empty when it cannot be proven).
# Used only to LABEL the chooser so the operator can avoid wiping the running
# disk; it changes no candidate, no default and no guard.
BOOT_DISK=$(boot_disk_of_system)
[ -n "$BOOT_DISK" ] && log "boot disk detected: $BOOT_DISK (labelled in the disk selector)"

# diskseq distinguishes successive attachments, including virtual disks
# without serial numbers. Also bind to hardware identifiers when available.
disk_identity() {
    sys=/sys/block/${1##*/}
    seq=$(cat "$sys/diskseq") && devno=$(cat "$sys/dev") && sectors=$(cat "$sys/size") || return 1
    case "$seq" in ''|*[!0-9]*) return 1 ;; esac
    printf '%s %s %s %s\n' "$1" "$seq" "$devno" "$sectors"
    for id in "$sys/wwid" "$sys/device/wwid" "$sys/device/serial" "$sys/device/cid"; do
        if [ -r "$id" ]; then cat "$id" || return 1; fi
    done
}
check_identity() {
    now=$(disk_identity "$CHOSEN_DISK") && [ -n "$now" ] && [ "$now" = "$authorized" ] ||
        abort "target device changed"
}

# Build the candidate list (whole disks, excluding the install medium).
CANDIDATES=""
NDISK=0
for d in $DISK_LIST; do
    [ -n "$MEDIA_DISK" ] && [ "$d" = "$MEDIA_DISK" ] && continue
    is_nonusb_media_disk "$d" && continue
    disk_identity "$d" > "$NCZ_TMP/ncz-offer-${d##*/}" || continue
    CANDIDATES="$CANDIDATES $d"
    NDISK=$((NDISK+1))
done
[ "$NDISK" -eq 0 ] && abort "no installable disk (only the install medium is present)"
NCZ_UI_DISK_COUNT=$NDISK
export NCZ_UI_DISK_COUNT
CONVERGED=0
command -v ncz_ui_converged >/dev/null 2>&1 && ncz_ui_converged && CONVERGED=1

# --- choose the target disk -------------------------------------------------
CHOSEN_DISK=""
if [ -n "$OVR_DISK" ]; then
    # Override MUST canonicalize to one of the enumerated whole-disk candidates.
    # This rejects partitions (/dev/sda1), arbitrary nodes, symlinks that don't
    # resolve to a candidate, and the install medium (excluded from CANDIDATES).
    _ov=$(readlink -f "$OVR_DISK" 2>/dev/null); [ -n "$_ov" ] || _ov="$OVR_DISK"
    _match=""
    for d in $CANDIDATES; do [ "$d" = "$_ov" ] && _match="$d" && break; done
    [ -n "$_match" ] || abort "ncz_disk=$OVR_DISK ($_ov) is not one of the whole-disk candidates:$CANDIDATES"
    CHOSEN_DISK="$_match"
    log "cmdline override: target disk = $CHOSEN_DISK (validated against candidate list)"
elif [ "$CONVERGED" = 1 ] && [ "$NDISK" -eq 1 ]; then
    CHOSEN_DISK=$(echo "$CANDIDATES" | awk '{print $1}')
    log "single eligible disk selected for review: $CHOSEN_DISK"
else
    # Legacy media retain the existing disk-selection screen. Converged media
    # show it only when the operator has more than one eligible target.
    # even with a SINGLE installable disk, show the target-disk chooser so the
    # operator sees + confirms the disk that will be ERASED *before* the fs
    # chooser. The old `elif NDISK==1` branch silently auto-picked the one disk
    # and skipped this db_input, so on metal (single nvme) only the root-fs
    # screen appeared and the operator never saw which disk was targeted. The
    # one disk is preselected as the default (so Enter accepts it); with several
    # disks the first is preselected and the operator must still confirm/pick.
    #
    # Register a cdebconf select with the candidate /dev nodes as Choices, then
    # db_input at CRITICAL so it shows even under priority=critical. A cancel /
    # go-back / template failure ABORTS — we never auto-pick a disk to erase.
    # S2-5: the newt select must not show bare /dev nodes. Choices-C: keeps the raw
    # device (cdebconf returns the Choices-C entry from db_get; partman/our override
    # logic consumes it), Choices: carries the human label the operator actually reads: model + size, plus "BOOT DISK"
    # when the running disk is known. Both lists stay in the SAME order, one entry
    # per candidate, so they map one-to-one.
    CHOICES=""
    LABELS=""
    LONG=""
    for d in $CANDIDATES; do
        # ncz_disk_label: the SAME identification text (model, size, device,
        # serial) that the erase confirmation page and progress bar show, so
        # the list the operator picks from is the list they see again.
        desc=$(ncz_disk_label "$d")
        [ -n "$BOOT_DISK" ] && [ "$d" = "$BOOT_DISK" ] && desc="$desc - BOOT DISK"
        [ -z "$CHOICES" ] && CHOICES="$d" || CHOICES="$CHOICES, $d"
        LABELS="${LABELS:+$LABELS, }$(printf '%s' "$desc" | sed 's/,/ /g')"   # a comma would split the cdebconf Choices-C list
        LONG="${LONG:+$LONG
  }  $d - $desc"   # continuation lines need their leading space; no trailing newline (a blank line ends a template stanza)
    done
    _first=$(echo $CANDIDATES | awk '{print $1}')
    # With several disks the operator is told that the same identification
    # text is repeated on the confirmation page (they must match).
    if [ "$NDISK" -gt 1 ]; then
        _disk_note=" ${NDISK} disks found. That same description appears on the erase confirmation page."
    else
        _disk_note=""
    fi
    cat > /tmp/ncz-disk.templates <<TPL
Template: ncz/target-disk
Type: select
Choices-C: ${CHOICES}
Choices: ${LABELS}
Description: $(ncz_ui_title 6 "select the TARGET DISK (it will be ERASED)" "Choose the disk to ERASE")
 Choose the disk to completely erase and install NCZ-OS on.
 ${_disk_note}
 .
 Detected disks:
 ${LONG}
 .
 $(ncz_ui_id)
TPL
    debconf-loadtemplate ncz /tmp/ncz-disk.templates 2>/dev/null \
        || abort "could not load disk-selection template (no auto-pick on a destructive choice)"
    # Every db_* on the pre-wipe path is checked; any failure ABORTS. In
    # particular db_input!=0 means the prompt would NOT be displayed (skipped) —
    # a destructive choice must never proceed on a prompt the operator never saw.
    db_subst ncz/target-disk CHOICES "$CHOICES" || abort "db_subst target-disk failed"
    # Preselect the first candidate as the current value so the select opens on
    # it (the ONLY choice when NDISK==1; the top choice when NDISK>1). db_set
    # does NOT flip `seen`, so the question is still SHOWN.
    db_set   ncz/target-disk "$_first" 2>/dev/null || true
    db_fset  ncz/target-disk seen false        || abort "db_fset target-disk seen failed"
    db_settitle ncz/target-disk 2>/dev/null
    db_input critical ncz/target-disk          || abort "disk-selection prompt could not be displayed (db_input rc=$?)"
    db_go || abort "disk selection cancelled / backed out"
    db_get ncz/target-disk || abort "db_get target-disk failed"
    CHOSEN_DISK="$RET"
    [ -n "$CHOSEN_DISK" ] || abort "empty disk selection"
    # Defence in depth: the answer must still be one of the offered candidates.
    _ok=0; for d in $CANDIDATES; do [ "$d" = "$CHOSEN_DISK" ] && _ok=1 && break; done
    [ "$_ok" = 1 ] || abort "selected disk $CHOSEN_DISK is not in the candidate set"
fi
# CHOSEN_DISK stays the bare device path for all programmatic use (partman-auto/disk,
# block-device and partition checks, the wipe itself). CHOSEN_DISK_LABEL carries
# the operator-facing identity (model, size, device, serial) shown on every page.
# The BOOT DISK marker is added here too: the running disk is never a candidate,
# but the label must match what the selector showed.
CHOSEN_DISK_LABEL=$(ncz_disk_label "$CHOSEN_DISK")
[ -n "$BOOT_DISK" ] && [ "$CHOSEN_DISK" = "$BOOT_DISK" ] && CHOSEN_DISK_LABEL="$CHOSEN_DISK_LABEL - BOOT DISK"
[ -b "$CHOSEN_DISK" ] || abort "chosen disk $CHOSEN_DISK is not a block device"
# It must be a WHOLE disk, not a partition (defence in depth vs override/answer).
[ -f "/sys/class/block/${CHOSEN_DISK##*/}/partition" ] && abort "chosen $CHOSEN_DISK is a partition, not a whole disk"
# Hard safety: refuse if the install media lives on the chosen disk.
if [ -n "$MEDIA_DISK" ] && [ "$MEDIA_DISK" = "$CHOSEN_DISK" ]; then
    abort "install media is on the target disk $CHOSEN_DISK"
fi
if is_nonusb_media_disk "$CHOSEN_DISK"; then
    abort "the target disk $CHOSEN_DISK holds the NCZ-OS installer image; install from a USB drive instead"
fi

authorized=$(cat "$NCZ_TMP/ncz-offer-${CHOSEN_DISK##*/}") || abort "missing disk identity"
if [ "$REAPPLY" = 1 ]; then
    [ "$authorized" = "$(cat "$NCZ_TMP/ncz-authorized")" ] || abort "target changed since confirmation"
fi
check_identity

# Exercise the selected published endpoints while the disk is still intact.
payload_available() {
    if [ "$CONVERGED" = 1 ]; then
        pins="$NCZ_MEDIA_DIR/profile-$(cat "$NCZ_TMP/ncz-profile").tsv"
        column=4
    else
        pins="$NCZ_MEDIA_DIR/ncz-fetch-payload.manifest"
        [ -s "$pins" ] || return 0
        column=2
    fi
    urls=$(awk -F '\t' -v col="$column" '!/^#/ && $col!="" {print $col}' "$pins") || return 1
    for url in $urls; do
        case "$url" in http://*|https://*) ;; *) return 1 ;; esac
        wget -T 30 --spider "$url" >/dev/null 2>&1 || return 1
    done
}
payload_available || abort "[FETCH] FATAL: published payload unavailable before partitioning"

# --- choose the partitioning method and root filesystem --------------------
CHOSEN_FS=""
PARTITION_MODE=guided
if [ "$CONVERGED" = 1 ]; then
    _preset=""
    for _tok in $CMD; do case "$_tok" in ncz_partition=*) _preset=${_tok#ncz_partition=} ;; esac; done
    case "$_preset" in
        guided) PARTITION_MODE=guided ;;
        advanced) PARTITION_MODE=advanced ;;
        "")
            # The target-disk screen, shown only when there is a choice, takes step 6; this one follows it.
            _method_step=6; [ "$NDISK" -gt 1 ] && [ -z "$OVR_DISK" ] && _method_step=7
            cat > /tmp/ncz-method.templates <<TPL
Template: ncz/partition-method
Type: select
Choices-C: guided-btrfs, guided-ext4, advanced
Choices: Guided whole-disk btrfs (recommended), Guided whole-disk ext4, Advanced manual partitioning
Default: guided-btrfs
Description: $(ncz_ui_title "$_method_step" "partitioning method" "Choose a partitioning method")
 Select how NCZ-OS should use the target disk.
 .
 Guided choices erase the whole target disk. Advanced lets you create the layout manually.
 .
 $(ncz_ui_id)
TPL
            debconf-loadtemplate ncz /tmp/ncz-method.templates 2>/dev/null || abort "could not load partitioning-method template"
            db_set ncz/partition-method guided-btrfs 2>/dev/null || true
            db_fset ncz/partition-method seen false || abort "db_fset partitioning-method seen failed"
            db_settitle ncz/partition-method 2>/dev/null
            db_input critical ncz/partition-method || abort "partitioning-method prompt could not be displayed"
            db_go || abort "partitioning-method selection cancelled / backed out"
            db_get ncz/partition-method || abort "db_get partitioning-method failed"
            case "$RET" in guided-btrfs) CHOSEN_FS=btrfs ;; guided-ext4) CHOSEN_FS=ext4 ;; advanced) PARTITION_MODE=advanced ;; *) abort "invalid partitioning method" ;; esac
            ;;
        *) abort "ncz_partition must be guided or advanced" ;;
    esac
    if [ "$PARTITION_MODE" = advanced ]; then
        db_set ncz/partition advanced >/dev/null 2>&1 || abort "could not save advanced partitioning choice"
        echo advanced > "$NCZ_TMP/ncz-partition-mode" || abort "could not save advanced partitioning choice"
        echo "$CHOSEN_DISK" > "$NCZ_TMP/ncz-target-disk" || abort "cannot save target"
        exit 0
    fi
fi
case "$OVR_FS" in
    ext4|btrfs) CHOSEN_FS="$OVR_FS"; log "cmdline override: root fs = $CHOSEN_FS" ;;
    "") : ;;
    *) abort "ncz_fs=$OVR_FS is not ext4 or btrfs" ;;
esac
if [ "$CONVERGED" = 1 ] && [ "$PARTITION_MODE" = guided ] && [ -z "$CHOSEN_FS" ]; then
    CHOSEN_FS=btrfs
fi
if [ -z "$CHOSEN_FS" ]; then
    cat > /tmp/ncz-fs.templates <<TPL
Template: ncz/root-fs
Type: select
Choices-C: btrfs, ext4
Choices: btrfs (snapshots + compression), ext4 (simple, robust)
Default: btrfs
Description: $(ncz_ui_title 7 "root (/) filesystem" "Choose the file system")
 Choose the filesystem for the root (/) partition.
 .
 btrfs - snapshots + transparent compression (NCZ default).
 ext4  - simple, maximally robust.
 .
 $(ncz_ui_id)
TPL
    debconf-loadtemplate ncz /tmp/ncz-fs.templates 2>/dev/null \
        || abort "could not load root-fs template"
    db_fset  ncz/root-fs seen false || abort "db_fset root-fs seen failed"
    db_settitle ncz/root-fs 2>/dev/null
    db_input critical ncz/root-fs   || abort "root-fs prompt could not be displayed (db_input rc=$?)"
    db_go || abort "root-fs selection cancelled / backed out"
    db_get ncz/root-fs || abort "db_get root-fs failed"
    CHOSEN_FS="$RET"
fi
case "$CHOSEN_FS" in ext4|btrfs) : ;; *) abort "invalid root fs '$CHOSEN_FS'" ;; esac
log "TARGET DISK = $CHOSEN_DISK (${CHOSEN_DISK_LABEL})   ROOT FS = $CHOSEN_FS"

WANT_RESCUE_PART=1
if [ -r /tmp/ncz-components ]; then
    _ck=$(tr -d ' \t\r\n' < /tmp/ncz-components 2>/dev/null || true)
    case ",$_ck," in
        *",rescue-partition,"*) WANT_RESCUE_PART=1 ;;
        *)                       WANT_RESCUE_PART=0 ;;
    esac
fi
minimum_bytes() {
    # Decimal recipe sizes, alignment, filesystem metadata and working
    # space for kernel packages, initramfs generation and post-install hooks.
    reserve=$((2056000000 + WANT_RESCUE_PART * 4096000000))
    case "$CHOSEN_FS" in btrfs) reserve=$((reserve + 1073741824)) ;; esac
    if [ "$CONVERGED" = 1 ]; then
        profile=$(cat "$NCZ_TMP/ncz-profile") || return 1
        case "$profile" in desktop|server) ;; *) return 1 ;; esac
        expanded=$(cat "$NCZ_MEDIA_DIR/expanded-$profile") || return 1
        case "$expanded" in ''|*[!0-9]*) return 1 ;; esac
        staging=$(awk -F '\t' '$3 !~ /^[0-9]+$/ {exit 1} $4 ~ /^https?:/ {n+=$3}
            END {if (!NR) exit 1; printf "%.0f", n}' "$NCZ_MEDIA_DIR/profile-$profile.tsv") || return 1
    else
        expanded=10737418240
        staging=0
        if [ -s "$NCZ_MEDIA_DIR/ncz-fetch-payload.manifest" ]; then staging=5368709120; fi
    fi
    [ "$expanded" -ge 4096000000 ] || expanded=4096000000
    echo $((reserve + expanded + staging + (expanded + staging) / 12 + 2147483648))
}
required=$(minimum_bytes) || abort "cannot determine installation space"
available=$(cat "/sys/block/${CHOSEN_DISK##*/}/size") || abort "cannot determine target capacity"
[ "$((available * 512))" -ge "$required" ] || abort "target needs at least $required bytes"


# --- interactive only: an unmistakable review + confirmation before ANYTHING is erased -----------------------------
# The operator picked a disk and/or filesystem in a dialog (no ncz_disk=/ncz_fs= preset), so show what is about to
# happen and require an explicit Yes; declining stops the install with nothing touched. Presets (unattended runs, the
# KVM gate) skip this and only log.
if [ "$CONVERGED" = 1 ] || [ -z "$OVR_DISK" ] || [ -z "$OVR_FS" ]; then
    _ncz_sel=$(tr -d ' \t\r\n' < /tmp/ncz-components 2>/dev/null || true)
    # Same rule as the recipe below (a readable record decides; only a missing one means "yes"), so this screen never
    # promises a rescue partition the recipe drops, or the reverse.
    if [ -r /tmp/ncz-components ]; then
        case ",$_ncz_sel," in *",rescue-partition,"*) _ncz_resc=yes ;; *) _ncz_resc=no ;; esac
    else
        _ncz_resc=yes
    fi
    # Show the operator display names, not internal tokens (the record carries
    # desktop,browsers,wallpaper-rotator — the latter two are desktop
    # companions, so the screen promises exactly what the desktop toggle does).
    _ncz_disp=""
    if [ "$CONVERGED" != 1 ]; then case ",$_ncz_sel," in *",desktop,"*) _ncz_disp="Full Singularity desktop" ;; esac; fi
    case ",$_ncz_sel," in *",mgmt-container,"*) _ncz_disp="${_ncz_disp:+$_ncz_disp + }management container" ;; esac
    case ",$_ncz_sel," in *",rescue-partition,"*) _ncz_disp="${_ncz_disp:+$_ncz_disp + }rescue partition" ;; esac
    case ",$_ncz_sel," in *",cuda,"*) _ncz_disp="${_ncz_disp:+$_ncz_disp + }NVIDIA driver + CUDA" ;; esac
    [ -n "$_ncz_disp" ] || _ncz_disp="no optional components"
    if command -v ncz_ui_variant >/dev/null 2>&1 && [ "$(ncz_ui_variant)" = server ]; then
    # Magnetar Server: no components to review (the server record is fixed), and the
    # network requirement is stated BEFORE anything is erased: the payload download
    # runs after partitioning, into the new root filesystem.
    cat > /tmp/ncz-confirm.templates <<TPL
Template: ncz/confirm-erase
Type: boolean
Default: false
Description: $(ncz_ui_title 8 "" "Erase disk and install?")
 Disk: ${CHOSEN_DISK_LABEL}
 .
   Target disk:
     ${CHOSEN_DISK_LABEL}
   Root filesystem:   ${CHOSEN_FS}
   Rescue partition:  ${_ncz_resc}
 .
 This install downloads about 3 GB after the disk is erased. Keep a
 wired network cable plugged in until it finishes. If the download
 fails, the disk is left erased with nothing installed on it. Restart
 from the USB stick to try again.
 .
 CONTINUING ERASES EVERYTHING ON ${CHOSEN_DISK_LABEL}. This cannot be undone.
 .
 $(ncz_ui_id)
TPL
    else
    # Step 8 is the last step on every desktop or converged medium: ncz_ui_step prints it as 8/8 there, and as 9/9 on
    # a converged medium with several disks (it adds the profile page and caps at the total).
    cat > /tmp/ncz-confirm.templates <<TPL
Template: ncz/confirm-erase
Type: boolean
Default: false
Description: $(ncz_ui_step 8)$(ncz_ui_brand) - ERASE and install?
 Disk: ${CHOSEN_DISK_LABEL}
 .
   Target disk:
     ${CHOSEN_DISK_LABEL}
   Root filesystem:   ${CHOSEN_FS}
   Rescue partition:  ${_ncz_resc}
   Components:        ${_ncz_disp}
 .
 CONTINUING ERASES EVERYTHING ON ${CHOSEN_DISK_LABEL}. This cannot be undone.
 .
 $(ncz_ui_id)
TPL
    fi
    debconf-loadtemplate ncz /tmp/ncz-confirm.templates 2>/dev/null || abort "could not load the erase-confirmation template (never erase without asking)"
    db_set   ncz/confirm-erase false 2>/dev/null || true
    db_fset  ncz/confirm-erase seen false || abort "db_fset confirm-erase seen failed"
    db_settitle ncz/confirm-erase 2>/dev/null
    db_input critical ncz/confirm-erase || abort "erase confirmation could not be displayed (db_input rc=$?)"
    db_go || abort "erase confirmation cancelled / backed out"
    db_get ncz/confirm-erase || abort "db_get confirm-erase failed"
    [ "$RET" = true ] || abort "the operator did not confirm erasing $CHOSEN_DISK"
    log "operator CONFIRMED erasing $CHOSEN_DISK (${CHOSEN_DISK_LABEL})"
elif [ "$REAPPLY" = 1 ]; then
    log "re-run: erasing $CHOSEN_DISK again (confirmed by the operator earlier this boot)"
else
    log "unattended: erasing $CHOSEN_DISK (ncz_disk=/ncz_fs= preset)"
fi

# --- pin + VERIFY partman FIRST, then wipe (never wipe on an unproven pin) ---
# Root partition uses CHOSEN_FS; ESP (fat32) + rescue (ext4) are fixed, matching
# the static preseed recipe byte-for-byte.
#
# r303: install-time component toggle (see preseed/component-selector.sh) —
# the operator may have opted out of the NCZRESCUE partition. When that's the
# case we build a 2-stanza recipe (ESP + root) instead of the 3-stanza one. The
# fail-closed verification (root-stanza check, byte-identical round-trip) is
# UNCHANGED for both paths — only the recipe string we build differs.
if [ "$WANT_RESCUE_PART" = 1 ]; then
    RECIPE="cixmini :: \
  2048 2048 2048 fat32 \$primary{ } \$bootable{ } method{ efi } format{ } . \
  4096 4096 4096 ext4 \$primary{ } method{ format } format{ } use_filesystem{ } filesystem{ ext4 } label{ NCZRESCUE } . \
  4096 8192 -1 $CHOSEN_FS \$primary{ } method{ format } format{ } use_filesystem{ } filesystem{ $CHOSEN_FS } mountpoint{ / } ."
    log "recipe: 3-stanza (ESP + NCZRESCUE + root) — rescue-partition toggle ON"
else
    RECIPE="cixmini :: \
  2048 2048 2048 fat32 \$primary{ } \$bootable{ } method{ efi } format{ } . \
  4096 8192 -1 $CHOSEN_FS \$primary{ } method{ format } format{ } use_filesystem{ } filesystem{ $CHOSEN_FS } mountpoint{ / } ."
    log "recipe: 2-stanza (ESP + root) — rescue-partition toggle OFF (component-selector)"
fi

# Every db_* here is checked; any failure ABORTS before the dd.
db_set  partman-auto/disk "$CHOSEN_DISK"      || abort "db_set partman-auto/disk failed"
db_set  partman-auto/expert_recipe "$RECIPE"  || abort "db_set partman-auto/expert_recipe failed"
db_set  partman-auto/choose_recipe cixmini    || abort "db_set partman-auto/choose_recipe failed"
db_fset partman-auto/disk seen true           || abort "db_fset partman-auto/disk seen failed"
db_fset partman-auto/expert_recipe seen true  || abort "db_fset partman-auto/expert_recipe seen failed"
db_fset partman-auto/choose_recipe seen true  || abort "db_fset partman-auto/choose_recipe seen failed"

# VERIFY the pins actually stuck before we zero anything. A debconf hiccup must
# not leave a stale fallback recipe/disk in place while we erase the chosen disk.
db_get partman-auto/disk || abort "db_get partman-auto/disk failed"
[ "$RET" = "$CHOSEN_DISK" ] || abort "partman-auto/disk did not pin to $CHOSEN_DISK (got '$RET')"
db_get partman-auto/choose_recipe || abort "db_get partman-auto/choose_recipe failed"
[ "$RET" = "cixmini" ] || abort "partman-auto/choose_recipe did not pin to cixmini (got '$RET')"
db_get partman-auto/expert_recipe || abort "db_get partman-auto/expert_recipe failed"
_pinned_recipe="$RET"
[ -n "$_pinned_recipe" ] || abort "partman-auto/expert_recipe read back EMPTY"
# ROOT-STANZA-SPECIFIC verification (review #5): a plain substring test for
# `filesystem{ $CHOSEN_FS }` is UNSAFE — the RESCUE partition stanza always
# carries `filesystem{ ext4 }`, so with CHOSEN_FS=ext4 a stale/failed pin (e.g.
# the static btrfs-root fallback recipe) would falsely pass. Isolate the
# ` . `-delimited stanza that mounts / (the ONLY partition dots in the recipe
# are the ` . ` separators) and require ITS filesystem to be exactly CHOSEN_FS.
_root_stanza=""
_oldifs=$IFS; IFS='.'
for _st in $_pinned_recipe; do
    case "$_st" in *"mountpoint{ / }"*) _root_stanza="$_st" ;; esac
done
IFS=$_oldifs
[ -n "$_root_stanza" ] || abort "pinned expert_recipe has no root (mountpoint / ) stanza"
case "$_root_stanza" in
    *"filesystem{ $CHOSEN_FS }"*) : ;;
    *) abort "pinned ROOT stanza filesystem is not $CHOSEN_FS — refusing to wipe (root stanza: [$_root_stanza])" ;;
esac
# STRICT EXACT COMPARE (review round-3 #1): the pinned recipe must be
# byte-identical to the recipe WE set. The root-stanza check above proves the
# root fs, but a stale `cixmini` recipe with the SAME root fs (e.g. differing
# only in the ESP/rescue stanzas) would still pass it; exact equality is the real
# guarantee that partman will use OUR recipe and nothing else. If this fails we
# abort and wipe nothing.
[ "$_pinned_recipe" = "$RECIPE" ] || abort "pinned expert_recipe is not byte-identical to the recipe we set (stale/failed pin) — refusing to wipe"
log "partman pins VERIFIED (exact recipe match): disk=$CHOSEN_DISK recipe=cixmini root-fs=$CHOSEN_FS"

# --- ONLY NOW: prep the chosen disk (swapoff / unmount / wipe stale GPT) -----
# Replaces the OLD hardcoded /dev/nvme0n1 dd-zap. We wipe only the OPERATOR-
# CHOSEN, verified, pinned whole disk.
# A visible step: the erase is destructive and used to happen with a blank screen. A debconf progress bar names the disk.
_ncz_prog=0
cat > /tmp/ncz-erase.templates <<TPL
Template: ncz/erase-title
Type: text
Description: $(ncz_ui_title "" "erasing disk" "Erasing disk")

Template: ncz/erase-disk
Type: text
Description: Erasing ${CHOSEN_DISK_LABEL}

Template: ncz/erase-info
Type: text
Description: \${STEP}
TPL
if debconf-loadtemplate ncz /tmp/ncz-erase.templates 2>/dev/null && db_progress START 0 3 ncz/erase-title 2>/dev/null; then
    _ncz_prog=1
fi
ncz_step() {   # n text
    [ "$_ncz_prog" = 1 ] || return 0
    db_subst ncz/erase-info STEP "$2" 2>/dev/null || true
    db_progress INFO ncz/erase-info 2>/dev/null || true
    db_progress SET "$1" 2>/dev/null || true
}
ncz_step 0 "ERASING ${CHOSEN_DISK_LABEL}: stopping swap and unmounting"
D="$CHOSEN_DISK"; base="${D##*/}"
check_identity
printf '%s\n' "$authorized" > "$NCZ_TMP/ncz-authorized" || abort "cannot save disk identity"
: > "$NCZ_TMP/ncz-mounts" || abort "cannot start mount list"
for node in /sys/block/"$base" /sys/block/"$base"/"$base"*; do
    [ -f "$node/dev" ] || continue
    dev="/dev/${node##*/}"
    while read -r swap rest; do
        [ "$(readlink -f "$swap")" = "$dev" ] || continue
        check_identity
        swapoff "$swap" || abort "cannot deactivate swap"
    done < /proc/swaps || abort "cannot inspect swap"
    while read -r source mp rest; do
        [ "$(readlink -f "$source")" = "$dev" ] || continue
        printf '%s\n' "$mp" >> "$NCZ_TMP/ncz-mounts" || abort "cannot record mount"
    done < /proc/mounts || abort "cannot inspect mounts"
done
# Children sort before their parents across all target partitions. Keep
# procfs escapes through sorting so embedded whitespace stays in one record.
LC_ALL=C sort -r "$NCZ_TMP/ncz-mounts" > "$NCZ_TMP/ncz-unmount" || abort "cannot order mounts"
while IFS= read -r encoded; do
    mp=$(printf '%b.' "$encoded") || abort "cannot decode mount"
    mp=${mp%.}
    check_identity
    if ! umount "$mp"; then
        sleep 1
        check_identity
        umount "$mp" || abort "cannot unmount $mp"
    fi
done < "$NCZ_TMP/ncz-unmount" || abort "cannot read mount list"
ncz_step 1 "ERASING ${CHOSEN_DISK_LABEL}: clearing old filesystem signatures and the partition table"
# NCZ-WIPE-SIGNATURES-BEGIN
wipe_fail() { log "ERROR: disk preparation failed ($*)"; exit 1; }
SZ=$(cat "/sys/block/$base/size") || wipe_fail geometry
case "$SZ" in ''|*[!0-9]*) wipe_fail geometry ;; esac
[ "$SZ" -gt 34816 ] || wipe_fail geometry
# An unsuccessful unmount/swapoff must never be followed by raw writes.
# Match mountinfo by device number, so aliases and bind mounts are covered;
# active device-mapper/RAID users are represented by sysfs holders.
if [ ! -r /proc/self/mountinfo ] || [ ! -r /proc/swaps ] || [ ! -r "/sys/block/$base/dev" ]; then
    log "ERROR: cannot establish disk mount/swap state; refusing disk writes"
    exit 1
fi
for _idle_pd in /sys/block/"$base" /sys/block/"$base"/"$base"*; do
    [ -r "$_idle_pd/dev" ] || continue
    _idle_mm=$(cat "$_idle_pd/dev") || wipe_fail device
    if awk -v mm="$_idle_mm" '$3 == mm { found=1 } END { exit !found }' /proc/self/mountinfo; then
        log "ERROR: ${_idle_pd##*/} is still mounted; refusing disk writes"
        exit 1
    fi
    for _holder in "$_idle_pd"/holders/*; do
        [ -e "$_holder" ] || continue
        log "ERROR: ${_idle_pd##*/} has an active holder; refusing disk writes"
        exit 1
    done
    for _swap in $(awk 'NR>1 { print $1 }' /proc/swaps); do
        _swap_dev=$(readlink -f "$_swap" 2>/dev/null || printf '%s' "$_swap")
        if [ "$_swap_dev" = "/dev/${_idle_pd##*/}" ]; then
            log "ERROR: ${_idle_pd##*/} is still active swap; refusing disk writes"
            exit 1
        fi
    done
done
# Old filesystem signatures inside the old partitions survive a new partition
# table. When a new partition starts where an old one did, mkfs leaves e.g. an
# old ext4 superblock (offset 1080) next to a new btrfs one (64 KiB): libblkid
# then reports an ambivalent probe, udev creates no /dev/disk/by-partuuid link
# and the installed system hangs in the initramfs (Macmini5,1 reinstall,
# 2026-10-14). Zero the first 4 MiB and the last 1 MiB of every existing
# partition (ext*, btrfs, xfs, swap, LUKS, md, bcache and ZFS labels live
# there) before the table goes, then the table areas of the whole disk.
for _pd in /sys/block/"$base"/"$base"*; do
    [ -d "$_pd" ] || continue
    _pst=$(cat "$_pd/start") && _psz=$(cat "$_pd/size") || wipe_fail geometry
    case "$_pst:$_psz" in :*|*:|*[!0-9:]*) wipe_fail geometry ;; esac
    [ "$_pst" -gt 0 ] && [ "$_psz" -gt 0 ] && [ "$_psz" -le "$((SZ - _pst))" ] || wipe_fail bounds
    _phead=8192; [ "$_psz" -lt 8192 ] && _phead=$_psz
    check_identity
    dd if=/dev/zero of="$D" bs=512 seek="$_pst" count="$_phead" conv=notrunc || wipe_fail head
    if [ "$_psz" -gt 16384 ]; then
        check_identity
        dd if=/dev/zero of="$D" bs=512 seek=$((_pst + _psz - 2048)) count=2048 conv=notrunc || wipe_fail tail
    fi
    log "cleared signatures of ${_pd##*/} (start $_pst, $_psz sectors)"
done
# NCZ-WIPE-SIGNATURES-END
check_identity
dd if=/dev/zero of="$D" bs=1M count=16 conv=notrunc || wipe_fail GPT-head
check_identity
dd if=/dev/zero of="$D" bs=512 seek=$((SZ-2048)) count=2048 conv=notrunc || wipe_fail GPT-tail
check_identity
sync && blockdev --flushbufs "$D" || wipe_fail reread
# Every write above makes udevd probe the disk and its old partitions again
# when dd closes it. The kernel refuses to reread the table (EBUSY) while any
# partition is open, so a reread straight after the writes loses that race on a
# fast disk that already carries partitions. udevd's workers hold a lock on the
# whole disk while they probe: "udevadm lock" waits for them and keeps new
# probes out during the reread. The retry covers any other short-lived user.
log_disk_users() {
    for _fd in /proc/[0-9]*/fd/*; do
        _open=$(readlink "$_fd" 2>/dev/null) || continue
        case "$_open" in "$D"|"$D"[0-9]*|"$D"p[0-9]*) ;; *) continue ;; esac
        _pid=${_fd#/proc/}; _pid=${_pid%%/*}
        log "$_open is open in process $_pid ($(cat "/proc/$_pid/comm" 2>/dev/null))"
    done
    for _holder in /sys/block/"$base"/holders/* /sys/block/"$base"/"$base"*/holders/*; do
        [ -e "$_holder" ] || continue
        log "active holder: $_holder"
    done
    return 0
}
_try=1
while :; do
    check_identity
    udevadm lock --timeout=30 --device="$D" blockdev --rereadpt "$D" && break
    log "partition table reread $_try of 6 failed on $D"
    log_disk_users
    [ "$_try" -lt 6 ] || wipe_fail reread
    _try=$((_try + 1))
    udevadm settle --timeout=30 || true
    sleep 1
done
udevadm settle || wipe_fail reread
[ "$(cat "/sys/block/$base/size")" = "$SZ" ] || wipe_fail geometry
for _pd in /sys/block/"$base"/"$base"*/partition; do
    [ ! -e "$_pd" ] || wipe_fail stale-partition
done
log "cleared stale GPT on $D (partman pins already verified)"
ncz_step 3 "${CHOSEN_DISK_LABEL} erased; the installer continues"
[ "$_ncz_prog" = 1 ] && db_progress STOP 2>/dev/null

# stash the choices for later hooks / diagnostics
echo "$CHOSEN_DISK" > "$NCZ_TMP/ncz-target-disk" &&
echo "$CHOSEN_FS" > "$NCZ_TMP/ncz-root-fs" &&
echo "$WANT_RESCUE_PART" > "$NCZ_TMP/ncz-want-rescue-partition" &&
: > "$DONE" || wipe_fail record
mkdir -p /target 2>/dev/null || true
log "chooser complete: disk=$CHOSEN_DISK (${CHOSEN_DISK_LABEL}) root-fs=$CHOSEN_FS rescue-partition=$WANT_RESCUE_PART"
exit 0
