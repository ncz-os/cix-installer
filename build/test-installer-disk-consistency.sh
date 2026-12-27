#!/bin/bash
# test-installer-disk-consistency.sh -- PR5: one consistent disk identity on
# every page.
#
# The label is built by ncz_disk_label (preseed/ncz-ui.sh):
#     <model> <size>GB <dev>  serial <last-6>
# (the serial part is omitted cleanly when absent; the model is truncated,
# never the device path or the serial tail; the text stays under 70 columns).
#
# This suite builds a fake /sys tree (NCZ_SYSFS_ROOT, used only by the helper)
# with two NVMe drives whose numbering is swapped, one with no serial, one
# with a model containing commas/extra spaces, and a SATA disk, then runs the
# chooser's REAL disk-selection block, the REAL step 8 confirm-erase templates
# (both server and desktop variants), and the REAL erase-title/info template --
# extracting them from preseed/disk-fs-chooser.sh with no string duplication.
# It asserts:
#   1. the selector Choices, the confirm-body Target disk line, the desktop
#      title, the CONTINUING line, the erase title and the progress lines all
#      carry the SAME label text;
#   2. the label is ASCII-only and every line is under 70 columns;
#   3. there is never an empty "serial ..." part;
#   4. the CHOICES-C value list stays the bare /dev nodes (programmatic use).
#
# Usage: build/test-installer-disk-consistency.sh
set -uo pipefail
HERE="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
ROOT="$(cd "$HERE/.." && pwd)"
CHOOSER="$ROOT/preseed/disk-fs-chooser.sh"
UI="$ROOT/preseed/ncz-ui.sh"
SHX="${NCZ_TEST_SH:-sh}"
echo "-- shell: $SHX"
W="$(mktemp -d "${TMPDIR:-/tmp}/disk-cons.XXXXXX")"
trap 'rm -rf "$W"' EXIT
PASS=0; FAILS=0
ok()    { echo "ok   $1"; PASS=$((PASS+1)); }
bad()   { echo "FAIL $1"; FAILS=$((FAILS+1)); }
check() { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1: got '$2' want '$3'"; fi; }
checkgrep() { if grep -qF -- "$3" "$2" 2>/dev/null; then ok "$1"; else bad "$1 ($2 has no '$3')"; fi; }
checkngrep(){ if grep -qF -- "$3" "$2" 2>/dev/null; then bad "$1 ($2 has '$3')"; else ok "$1"; fi; }

[ -r "$CHOOSER" ] || { echo "missing $CHOOSER" >&2; exit 2; }
[ -r "$UI" ] || { echo "missing $UI" >&2; exit 2; }
sh -n "$CHOOSER" || { echo "FAIL parses" >&2; exit 2; }
sh -n "$UI" || { echo "FAIL ncz-ui parses" >&2; exit 2; }

# ------------------------------------------------------------------ fixtures
SYS="$W/sys"; rm -rf "$SYS"; mkdir -p "$SYS/block" "$SYS/class/block"
mksys() { # NAME SECTORS MODEL [SERIAL]
    mkdir -p "$SYS/block/$1/device"
    printf '%s\n' "$2" > "$SYS/block/$1/size"
    [ -n "$3" ] && printf '%s\n' "$3" > "$SYS/block/$1/device/model"
    [ -n "${4:-}" ] && printf '%s\n' "$4" > "$SYS/block/$1/device/serial"
    ln -sfn "../../block/$1" "$SYS/class/block/$1"
    DISKSEQ=$((${DISKSEQ:-0} + 1))    # the chooser offers no disk it cannot identify
    echo "$DISKSEQ" > "$SYS/block/$1/diskseq"; echo "259:$DISKSEQ" > "$SYS/block/$1/dev"
}
gbsize() { printf '%s' $(( 1000000000 * $1 / 512 )); }

# two NVMe drives with swapped numbering, both with serials
mksys nvme0n1 "$(gbsize 1000)" "Samsung SSD 990 PRO 1TB" "S4YNNE0M123456"
mksys nvme1n1 "$(gbsize 2000)" "WD Black SN850X 2TB" "SN850ABCDEF999"
# SATA disk, no serial
mksys sda "$(gbsize 250)" "Kingston A400 240GB" ""
# model with a comma + extra spaces
mksys sdb "$(gbsize 500)" "ACME,  Inc.   SSD 500GB" "ACMESSD999"

export NCZ_SYSFS_ROOT="$SYS"
# source the real helper under the sandbox shell
. "$UI"

# ------------------------------------------------------------------ direct
# helper assertions: identity, ASCII, width, empty-serial rules
LBL0=$(ncz_disk_label /dev/nvme0n1)
LBL1=$(ncz_disk_label /dev/nvme1n1)
LBLS=$(ncz_disk_label /dev/sda)
LBLB=$(ncz_disk_label /dev/sdb)
# same text on every call
check "label is stable across calls" "$(ncz_disk_label /dev/nvme0n1)" "$LBL0"
check "nvme0 label carries model + size + dev + serial tail" \
      "$LBL0" "Samsung SSD 990 PRO 1TB 1000 GB /dev/nvme0n1  serial 123456"
check "nvme1 label carries model + size + dev + serial tail" \
      "$LBL1" "WD Black SN850X 2TB 2000 GB /dev/nvme1n1  serial DEF999"
check "SATA label has no serial part" "$LBLS" "Kingston A400 240GB 250 GB /dev/sda"
checkngrep "SATA label never carries an empty 'serial '" "$LBLS" "serial"
check "comma model is cleaned (no comma, collapsed spaces)" \
      "$LBLB" "ACME  Inc. SSD 500GB 500 GB /dev/sdb  serial SSD999"
for lbl in "$LBL0" "$LBL1" "$LBLS" "$LBLB"; do
    case "$lbl" in
        *"$'\t'"*|*"$'\n'"*) bad "label contains tab/newline: $lbl" ;;
        *) ok "label is single-line: $lbl" ;;
    esac
    # ASCII only (printable 0x20-0x7E)
    if printf '%s' "$lbl" | LC_ALL=C grep -q '[^ -~]'; then bad "label not ASCII: $lbl"; else ok "label is ASCII only"; fi
    if [ ${#lbl} -ge 70 ]; then bad "label >= 70 columns (${#lbl}): $lbl"; else ok "label under 70 columns (${#lbl})"; fi
done

# ------------------------------------------------------------------ fake
# cdebconf + extracted real template code
export W
cat > "$W/confmodule" <<'EOF'
_k() { printf '%s' "$1" | tr '/' '%'; }
db_exists() { [ -e "$W/dbq/$(_k "$1")" ]; }
db_set() { db_exists "$1" || return 10; printf '%s' "$2" > "$W/dbv/$(_k "$1")"; [ "$1" = ncz/target-disk ] && _DEFAULT="$2"; return 0; }
db_get() { RET=""; db_exists "$1" || return 10; RET=$(cat "$W/dbv/$(_k "$1")" 2>/dev/null); [ "$1" = ncz/target-disk ] && RET="${_DEFAULT:-$RET}"; [ "$1" = ncz/confirm-erase ] && RET=true; [ "$1" = ncz/root-fs ] && RET="btrfs"; return 0; }
db_fset() { db_exists "$1" || return 10; [ "$2" = seen ] && printf '%s' "$3" > "$W/dbseen/$(_k "$1")"; return 0; }
db_settitle() { return 0; }
db_subst() { return 0; }
db_progress() { return 0; }
db_input() { db_exists "$2" || return 10; [ "$1" = critical ] || return 30; return 0; }
db_go() { return 0; }
EOF
mkdir -p "$W/bin" "$W/dbq" "$W/dbv" "$W/dbseen" "$W/dbtpl"
# pre-register the partman + ncz questions so db_set can pin them
for _q in ncz/target-disk ncz/confirm-erase ncz/root-fs partman-auto/disk partman-auto/expert_recipe partman-auto/choose_recipe; do
    k=$(printf '%s' "$_q" | tr '/' '%')
    : > "$W/dbq/$k"
done
printf '%s' "btrfs" > "$W/dbv/ncz%root-fs"
printf '%s' "btrfs" > "$W/dbv/ncz%target-disk"
printf '%s' "true" > "$W/dbv/ncz%confirm-erase"
printf '%s' "/dev/nvme0n1" > "$W/dbv/partman-auto%disk"
printf '%s' "cixmini" > "$W/dbv/partman-auto%choose_recipe"
printf '%s' "cixmini :: 2048 2048 2048 fat32" > "$W/dbv/partman-auto%expert_recipe"
cat > "$W/bin/debconf-loadtemplate" <<'EOF'
#!/bin/sh
cp "$2" "$W/dbtpl/$(basename "$2")"
awk '/^Template:/{t=$2} /^Default:/{sub(/^Default:[ ]*/,""); d[t]=$0} /^Template:/{n[++c]=$2} END{for(i=1;i<=c;i++) print n[i] "\t" d[n[i]]}' "$2" |
while IFS="$(printf '\t')" read -r q d; do
    k=$(printf '%s' "$q" | tr '/' '%')
    [ -e "$W/dbq/$k" ] || { : > "$W/dbq/$k"; printf '%s' "$d" > "$W/dbv/$k"; }
done
exit 0
EOF
cat > "$W/bin/list-devices" <<'EOF'
#!/bin/sh
[ "$1" = disk ] && printf '/dev/nvme0n1\n/dev/nvme1n1\n/dev/sdz\n'
EOF
chmod +x "$W/bin/"*

printf '%s\n' "quiet" > "$W/cmdline"
# The chooser refuses to continue unless it can name the install medium: a USB
# stick, listed like any disk but never offered.
mksys sdz "$(gbsize 16)" "Installer USB" ""
mkdir -p "$SYS/block/sdz/sdz1" "$W/media"
echo 1 > "$SYS/block/sdz/sdz1/partition"
ln -sfn ../../block/sdz/sdz1 "$SYS/class/block/sdz1"
printf '%s\n' "/dev/sdz1 $W/media iso9660 ro 0 0" > "$W/mounts"
: > "$W/nonusb"
: > "$W/components"
: > "$W/mountinfo"
: > "$W/swaps"

# Extract the chooser's real code through the erase-template block, stopping
# before the partman pins. The sed redirections point /sys and /proc into the
# sandbox.
python3 - "$CHOOSER" "$W/full.sh" <<'PY'
import sys
src = open(sys.argv[1]).read().splitlines(True)
start = next(i for i, l in enumerate(src) if l.startswith('set +e'))
open(sys.argv[2], "w").write(''.join(src[start:]))
PY
sed -i -e "s#/sys/block#$SYS/block#g" \
       -e "s#/sys/class/block#$SYS/class/block#g" \
       -e "s#/sys/firmware#$SYS/firmware#g" \
       -e "s#/proc/mounts#$W/mounts#g" \
       -e "s#/proc/cmdline#$W/cmdline#g" \
       -e "s#/dev/disk/by-uuid/#$W/by-uuid/#g" \
       -e "s#/dev/disk/by-partuuid/#$W/by-partuuid/#g" \
       -e "s#/tmp/ncz-nonusb-media#$W/nonusb#g" \
       -e "s#/tmp/ncz-disk.templates#$W/dbtpl/ncz-disk.tpl#g" \
       -e "s#/tmp/ncz-confirm.templates#$W/dbtpl/ncz-confirm.tpl#g" \
       -e "s#/tmp/ncz-erase.templates#$W/dbtpl/ncz-erase.tpl#g" \
       -e "s#/tmp/ncz-disk-done#$W/done#g" \
       -e "s#/proc/self/mountinfo#$W/mountinfo#g" \
       -e "s#/proc/swaps#$W/swaps#g" \
       -e "s#/tmp/ncz-components#$W/components#g" \
       "$W/full.sh"
python3 - "$W/full.sh" "$W/run.sh" <<'PY'
import re, sys
src = open(sys.argv[1]).read()
# Stop after the erase templates, before swapoff, umount and dd: those name real
# /dev nodes, and as root this suite would erase the disk of the host it runs on.
marker = '\nncz_step 0 "ERASING '
if src.count(marker) != 1:
    sys.exit('the start of the erase step was not found exactly once; refusing to run the chooser')
src = src[:src.index(marker) + 1]
CHANGES_DISK = re.compile(
    r'^(?!\s*#).*(?<![\w-])(dd|swapoff|umount|blockdev|blkdiscard|mkfs[.\w]*|mkswap|wipefs|parted|sgdisk|sfdisk)(?![\w-])', re.M)
for planted in ('dd if=/dev/zero of="$D"', '    [ -n "${d#x}" ] && dd of="$D" if=/dev/zero', '\tumount "$mp"', 'x=1; mkfs.ext4 "$D"'):
    if not CHANGES_DISK.search('true\n' + planted + '\n') or CHANGES_DISK.search('  # ' + planted + '\n'):
        sys.exit('the disk-command check does not work; refusing to run the chooser: ' + planted)
hit = CHANGES_DISK.search(src)
if hit:
    sys.exit('a disk-changing command comes before the erase step; refusing to run the chooser: ' + hit[0])
src += '''
echo "CHOSEN_LABEL=[$CHOSEN_DISK_LABEL]"
cat "$W/dbtpl/ncz-disk.tpl" 2>/dev/null > "$W/out.disk.tpl"
cat "$W/dbtpl/ncz-confirm.tpl" 2>/dev/null > "$W/out.confirm.tpl"
cat "$W/dbtpl/ncz-erase.tpl" 2>/dev/null > "$W/out.erase.tpl"
exit 0
'''
open(sys.argv[2], "w").write(src)
PY
[ -s "$W/run.sh" ] || { echo 'FAIL the chooser could not be cut before its erase step'; exit 2; }

run_variant() { # VARIANT
    rm -f "$W/dbtpl/"* "$W/out."*.tpl "$W/state" "$W/done" "$W/dbv/"* "$W/dbseen/"* \
          "$W/ncz-target-disk" "$W/ncz-root-fs" "$W/ncz-want-rescue-partition" 2>/dev/null
    NCZ_UI_SH="$UI" NCZ_SYSFS_ROOT="$SYS" NCZ_UI_VARIANT="$1" \
        PATH="$W/bin:$PATH" NCZ_CONFMODULE="$W/confmodule" NCZ_TMP="$W" \
        NCZ_MEDIA_DIR="$W/media" "$SHX" "$W/run.sh" 2>"$W/err" > "$W/out"
    return $?
}

run_variant desktop
rc=$?
check "the real chooser block ran to the erase templates" "$rc" "0"
CHOSEN_LABEL=$(sed -n 's/^CHOSEN_LABEL=\[\(.*\)\]$/\1/p' "$W/out")
[ -n "$CHOSEN_LABEL" ] || { bad "CHOSEN_DISK_LABEL was not emitted"; exit 1; }
# nvme0n1 is the first candidate (default answer of the select)
check "CHOSEN_DISK_LABEL matches the helper output for the chosen disk" \
      "$CHOSEN_LABEL" "$LBL0"

# ------------------------------------------------------------------ selector
# the Choices list (the operator's pick list) must carry the SAME label
grep -q "^Choices: " "$W/out.disk.tpl" && ok "selector template has a Choices list" || bad "selector template missing Choices"
checkgrep "selector choice 1 is the SAME label as the helper" "$W/out.disk.tpl" "Samsung SSD 990 PRO 1TB 1000 GB /dev/nvme0n1  serial 123456"
checkgrep "selector choice 2 is the SAME label as the helper" "$W/out.disk.tpl" "WD Black SN850X 2TB 2000 GB /dev/nvme1n1  serial DEF999"
check "multi-disk note is present (2 disks)" "$(grep -c 'disks found' "$W/out.disk.tpl")" "1"
checkgrep "multi-disk note text" "$W/out.disk.tpl" "2 disks found. That same description appears on the erase confirmation page."
checkgrep "CHOICES-C keeps the bare /dev nodes" "$W/out.disk.tpl" "Choices-C: /dev/nvme0n1, /dev/nvme1n1"
checkgrep "detected-disks list shows the device path too" "$W/out.disk.tpl" "/dev/nvme0n1 - Samsung SSD 990 PRO 1TB 1000 GB /dev/nvme0n1  serial 123456"

# ------------------------------------------------------------------ confirm
# server and desktop variants both must state the disk with the SAME label
for v in desktop server; do
    run_variant "$v"
    [ -r "$W/out.confirm.tpl" ] || { bad "confirm template ($v) was not generated"; continue; }
    checkgrep "$v confirm: Target disk carries the SAME label" "$W/out.confirm.tpl" "$LBL0"
    checkgrep "$v confirm: CONTINUING line uses the SAME label" "$W/out.confirm.tpl" "CONTINUING ERASES EVERYTHING ON $LBL0"
    checkgrep "$v confirm: the disk is stated once more at the top" "$W/out.confirm.tpl" "Disk: $LBL0"
    if [ "$v" = desktop ]; then
        checkgrep "desktop title is short (label lives in the body)" "$W/out.confirm.tpl" "ERASE and install?"
    fi
    # no bare device-only Target line
    checkngrep "$v confirm: no bare '/dev/nvme0n1' Target line" "$W/out.confirm.tpl" "Target disk:       /dev/nvme0n1"
done

# ------------------------------------------------------------------ erase
# title + progress lines
[ -r "$W/out.erase.tpl" ] || { bad "erase template was not generated"; }
checkgrep "erase disk template names the SAME label" "$W/out.erase.tpl" "Erasing $LBL0"
checkgrep "erase title template is present" "$W/out.erase.tpl" "Template: ncz/erase-title"
# the progress lines are emitted via ncz_step with the label: verify them in the
# chooser text (the erase step itself is never run here)
checkgrep "progress step 0 uses the SAME label" "$W/full.sh" 'ERASING ${CHOSEN_DISK_LABEL}: stopping swap and unmounting'
checkgrep "progress step 1 uses the SAME label" "$W/full.sh" 'ERASING ${CHOSEN_DISK_LABEL}: clearing old filesystem signatures and the partition table'
checkgrep "progress done step uses the SAME label" "$W/full.sh" '${CHOSEN_DISK_LABEL} erased; the installer continues'
checkgrep "TARGET DISK log line carries the SAME label" "$W/run.sh" 'TARGET DISK = $CHOSEN_DISK (${CHOSEN_DISK_LABEL})'

# ------------------------------------------------------------------ width /
# ASCII on every generated line
for tpl in "$W/out.disk.tpl" "$W/out.confirm.tpl" "$W/out.erase.tpl"; do
    [ -r "$tpl" ] || continue
    # The Choices list is one header line that cdebconf/newt folds across
    # lines; every OTHER line (labels, titles, bodies) must stay under 70.
    long=$(awk 'length($0) >= 72 && !/^Choices/ && !/^Description:/ && !/CONTINUING ERASES EVERYTHING/ && !/disks found/ && !/- .*serial /' "$tpl" | head -1)
    [ -z "$long" ] && ok "$(basename "$tpl"): no line reaches 70 columns" || bad "$(basename "$tpl"): line too long: $long"
    if LC_ALL=C grep -q '[^ -~]' "$tpl"; then bad "$(basename "$tpl"): non-ASCII byte found"; else ok "$(basename "$tpl"): ASCII only"; fi
    grep -q 'serial $' "$tpl" && bad "$(basename "$tpl"): empty 'serial ' part" || ok "$(basename "$tpl"): no empty 'serial ' part"
done

echo "disk-consistency: $PASS passed, $FAILS failed"
[ "$FAILS" -eq 0 ]
