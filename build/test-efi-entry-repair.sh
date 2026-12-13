#!/bin/bash
set -euo pipefail
# The loader path is printed as File(...) by the libefivar formatter and may appear as a bare
# path elsewhere; run the whole suite once per form so a matcher that accepts only one fails.
if [[ -z ${LOADER_FORM:-} ]]; then
    LOADER_FORM=file bash "$0"
    LOADER_FORM=bare bash "$0"
    exit
fi
if [[ $LOADER_FORM == file ]]; then
    LOADER_PATH='/File(\EFI\BOOT\BOOTAA64.EFI)'
else
    LOADER_PATH='/\EFI\BOOT\BOOTAA64.EFI'
fi
export LOADER_PATH
ROOT=$(cd "$(dirname "$0")/.." && pwd)
W=$(mktemp -d "$ROOT/efi-entry-repair.XXXXXX")
trap 'rm -rf -- "$W"' EXIT
mkdir -p "$W/bin" "$W/esp/EFI/BOOT"
touch "$W/esp/EFI/BOOT/BOOTAA64.EFI"
export W PATH="$W/bin:$PATH" NCZ_ESP_MOUNT="$W/esp"
export GUID=12345678-1234-1234-1234-123456789abc
OLD=01234567-1234-1234-1234-123456789abc

cat > "$W/bin/findmnt" <<'STUB'
#!/bin/sh
case "$*" in
    *efivarfs*) printf '%s\n' "$MOUNT_OPTS" ;;
    *) echo /dev/testdisk7 ;;
esac
STUB
cat > "$W/bin/lsblk" <<'STUB'
#!/bin/sh
case "$*" in
    "-no PARTUUID")
        [ "${INVENTORY_FAIL:-0}" = 0 ] || exit 1
        if [ -f "$W/slept" ]; then extra=${AFTER_WAIT_GUID:-${EXTRA_GUID:-}}; else extra=${EXTRA_GUID:-}; fi
        printf '%s\n' "$GUID" "$extra" ;;
    *PARTUUID*) echo "$GUID" ;;
    *PKNAME*) echo testdisk ;;
esac
STUB
cat > "$W/bin/sleep" <<'STUB'
#!/bin/sh
printf '%s\n' "$*" >> "$W/sleeps"
touch "$W/slept"
STUB
cat > "$W/bin/logger" <<'STUB'
#!/bin/sh
printf '%s\n' "$*" >> "$W/log"
STUB
cat > "$W/bin/efibootmgr" <<'STUB'
#!/bin/sh
case "$1" in
    -v) cat "$W/list"; exit ;;
    --create-only)
        printf 'Boot0009* NCZ-OS\tHD(7,GPT,%s,0x800,0x1000)%s\n' "$GUID" "$LOADER_PATH" >> "$W/list" ;;
esac
printf '%s\n' "$*" >> "$W/writes"
STUB
chmod +x "$W/bin/"*
# Redirect the writable-directory check to the fixture.
sed "s#^vars=.*#vars=$W/esp#" "$ROOT/packaging/ncz-efi-repair/root/usr/lib/ncz/repair-efi-entry" > "$W/repair"

row() {
    printf 'Boot%s* %s\tHD(7,GPT,%s,0x800,0x1000)%s\n' "$1" "$2" "$3" "$LOADER_PATH"
}
fixture() {
    printf 'BootOrder: %s\n' "$1"
    row 0001 'UEFI shell' "$OLD"
    row 0002 'NCZ-OS Rescue' "$OLD"
    row 0004 'UEFI disk' "$OLD"
}
create='--create-only -d /dev/testdisk -p 7 -L NCZ-OS -l \EFI\BOOT\BOOTAA64.EFI'

run_case() {
    local name=$1 expected=$2
    shift 2
    : > "$W/writes"
    : > "$W/log"
    : > "$W/sleeps"
    rm -f "$W/slept"
    sh "$W/repair" "$@" > "$W/result"
    if [[ $(cat "$W/writes") != "$expected" ]]; then
        printf 'FAIL %s\n' "$name"
        cat "$W/writes"
        exit 1
    fi
    printf 'PASS %s\n' "$name"
}

export MOUNT_OPTS=rw
{ fixture 0003,0001,0002,0004; row 0003 NCZ-OS "$OLD"; } > "$W/list"
run_case 'dry run makes no EFI writes' '' --dry-run
# Exact line: the stale list is space-separated in the script and must be
# joined with commas -- no embedded newlines, spaces or trailing comma.
grep -Fxq 'Would replace stale NCZ-OS entries (0003) on /dev/testdisk7; replacement: new' "$W/result"
export EXTRA_GUID=$OLD
run_case 'other live partition makes no EFI writes' ''
unset EXTRA_GUID
export AFTER_WAIT_GUID=$OLD
run_case 'partition appearing after wait makes no EFI writes' ''
grep -qx '5' "$W/sleeps"
unset AFTER_WAIT_GUID
run_case 'stale entry is replaced in place' "$(printf '%s\n' "$create" '-o 0009,0001,0002,0004' '-b 0003 -B')"
grep -q 'Removed stale NCZ-OS Boot0003' "$W/log"
grep -q 'EFI entry repair: removed 1 stale entries (status 0)' "$W/log"
{ fixture 0003,0001,0002,0004; row 0003 NCZ-OS "$GUID"; } > "$W/list"
run_case 'correct entry makes no EFI writes' ''
fixture 0001,0002,0004 > "$W/list"
run_case 'absent exact label makes no EFI writes' ''
{ fixture 0001,0003,0002,0005,0004; row 0003 NCZ-OS "$OLD"; row 0005 NCZ-OS "$OLD"; } > "$W/list"
run_case 'several stale entries dry run' '' --dry-run
grep -Fxq 'Would replace stale NCZ-OS entries (0003,0005) on /dev/testdisk7; replacement: new' "$W/result"
run_case 'several stale entries get one replacement' "$(printf '%s\n' "$create" '-o 0001,0009,0002,0004' '-b 0003 -B' '-b 0005 -B')"
{ fixture 0001,0003,0006,0007,0004; row 0003 NCZ-OS "$OLD"; row 0006 'Windows Boot Manager' "$OLD"; row 0007 debian "$OLD"; } > "$W/list"
run_case 'vanished foreign entries remain untouched' "$(printf '%s\n' "$create" '-o 0001,0009,0006,0007,0004' '-b 0003 -B')"
{ fixture 0001,0003,0006,0007,0004; row 0003 NCZ-OS "$OLD"; row 0006 'Windows Boot Manager' "$GUID"; row 0007 debian "$GUID"; } > "$W/list"
export EXTRA_GUID=$OLD
run_case 'second-disk NCZ-OS and vendor entries remain untouched' ''
unset EXTRA_GUID
{ fixture 0001,0003,0002,0004,0009; row 0003 NCZ-OS "$OLD"; row 0009 NCZ-OS "$GUID"; } > "$W/list"
run_case 'correct ordered entry retains its place' "$(printf '%s\n' '-o 0001,0002,0004,0009' '-b 0003 -B')"
{ fixture 0003,0001,0002,0004; echo 'BootCurrent: 0003'; row 0003 NCZ-OS "$OLD"; } > "$W/list"
run_case 'BootCurrent is protected' ''
{ fixture 0003,0001,0002,0004; echo 'BootNext: 0003'; row 0003 NCZ-OS "$OLD"; } > "$W/list"
run_case 'BootNext is protected' ''
export INVENTORY_FAIL=1
: > "$W/writes"
if sh "$W/repair" > "$W/result"; then echo 'FAIL inventory failure'; exit 1; fi
[ ! -s "$W/writes" ] || { echo 'FAIL inventory failure writes'; exit 1; }
echo 'PASS inventory failure makes no EFI writes'
unset INVENTORY_FAIL
export MOUNT_OPTS=ro
run_case 'read-only efivarfs makes no EFI writes' ''
echo 'EFI entry repair tests: 15 passed, 0 failed'