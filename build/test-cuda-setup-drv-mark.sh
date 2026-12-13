#!/bin/bash
# test-cuda-setup-drv-mark.sh -- ncz-cuda-setup attributes a DKMS build failure to THIS install attempt by content,
# never by a timestamp race (2026-11-25).
#
# dkms_first_error used `make.log -nt $DRV_MARK`. File times come from the kernel's coarse clock, so a make.log
# written in the same tick as the mark was ignored, or the previous version's log won the "newest" tie:
# test-amd64-cuda-gates.sh allfail failed 2 of 3 runs on an amd64 test host (records dropped, failed:driver-install). This test
# forces the tie deterministically: the new log gets EXACTLY the mark's mtime.
set -u
ROOT=$(cd "$(dirname "$0")/.." && pwd)
SRC="$ROOT/assets/nvidia/ncz-cuda-setup"
PASS=0 FAIL=0
ok()  { PASS=$((PASS + 1)); echo "ok   $*"; }
nok() { FAIL=$((FAIL + 1)); echo "FAIL $*"; }
W=$(mktemp -d -t drvmark.XXXXXX); trap 'rm -rf "$W"' EXIT
fn() { sed -n "/^$1() {/,/^}/p" "$SRC"; }
[ -n "$(fn make_log_sig)" ] && [ -n "$(fn drv_mark)" ] && [ -n "$(fn dkms_first_error)" ] || { echo "FAIL drv_mark/dkms_first_error not found in $SRC"; exit 1; }
eval "$(fn make_log_sig)"; eval "$(fn drv_mark)"; eval "$(fn dkms_first_error)"
DKMS_TREE="$W/dkms"; DRV_MARK="$W/mark"
mklog() {  # VERSION -> a make.log with a compiler error for kernel 7.4.0-test
    mkdir -p "$DKMS_TREE/nvidia/$1/build"
    printf 'DKMS make.log for nvidia-%s for kernel 7.4.0-test (x86_64)\nfoo.c:1:1: error: boom %s\n' "$1" "$1" \
        > "$DKMS_TREE/nvidia/$1/build/make.log"
}
# an earlier attempt's failure exists before the mark
mklog 615.71.10
drv_mark
out=$(dkms_first_error) && nok "an unchanged earlier log counts as this attempt's failure: $out" \
    || ok "an unchanged earlier log is not this attempt's failure"
# this attempt's log lands in the SAME clock tick as the mark (identical mtime, to the nanosecond)
mklog 615.71.09
# give the NEW log exactly the old log's mtime (the old log is untouched, so its mark entry still matches)
touch -r "$DKMS_TREE/nvidia/615.71.10/build/make.log" "$DKMS_TREE/nvidia/615.71.09/build/make.log"
out=$(dkms_first_error)
case "$out" in
    "7.4.0-test|nvidia|615.71.09|"*) ok "a log written in the mark's clock tick is found and attributed to its version" ;;
    *) nok "same-tick log missed or misattributed: '$out'" ;;
esac
# the next attempt: the 615.71.09 log is now old; a rewritten 615.71.10 log (same path, new content) is the new failure
drv_mark
mklog 615.71.10
printf 'more\n' >> "$DKMS_TREE/nvidia/615.71.10/build/make.log"
touch -r "$DRV_MARK" "$DKMS_TREE/nvidia/615.71.10/build/make.log"
out=$(dkms_first_error)
case "$out" in
    "7.4.0-test|nvidia|615.71.10|"*) ok "a rewritten log at an old path is this attempt's failure" ;;
    *) nok "rewritten log missed: '$out'" ;;
esac
# a same-path rewrite that keeps inode, size and mtime: only the content differs
drv_mark
L="$DKMS_TREE/nvidia/615.71.10/build/make.log"
stamp=$(find "$L" -printf '%T@')
ino=$(find "$L" -printf '%i')
content=$(sed 's/boom 615.71.10/bang 615.71.10/' "$L")
printf '%s\n' "$content" > "$L"   # truncate + write: SAME inode, same size (sed -i would rename a new inode in)
touch -d "@$stamp" "$L"
[ "$(find "$L" -printf '%i')" = "$ino" ] || nok "test setup: the rewrite changed the inode"
out=$(dkms_first_error)
case "$out" in
    *"bang 615.71.10"*) ok "a same-path same-size same-mtime rewrite is this attempt's failure (content checksum)" ;;
    *) nok "same-size rewrite missed: '$out'" ;;
esac
# no mark at all: every log counts (the old -nt behaviour against a missing file)
rm -f "$DRV_MARK"
dkms_first_error >/dev/null && ok "without a mark every log counts" || nok "without a mark no log counted"
echo "PASS=$PASS FAIL=$FAIL"
[ "$FAIL" = 0 ]
