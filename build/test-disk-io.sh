#!/bin/bash
set -eu
cd "$(dirname "$0")/.."
w=$(mktemp -d)
trap 'rm -rf "$w"' EXIT
source <(sed -n '/^ncz_extract_part() {/,/^}/p' build/kvm-install-gate-gpt.sh)
truncate -s 4M "$w/raw"
ncz_extract_part "$w/raw" 1 8000 "$w/out"
test "$(stat -c %b "$w/out")" -lt 8000
if ncz_extract_part "$w/raw" 1 9999 "$w/out"; then exit 1; fi
dd() { return 4; }
if ncz_extract_part "$w/raw" 1 8000 "$w/out"; then exit 1; fi
mkdir -p "$w/sys/x"
echo 100000 > "$w/sys/x/size"
sed -n '/^wipe_fail()/p; /# NCZ-WIPE-SIGNATURES-END/,/^log "cleared stale GPT/p' preseed/disk-fs-chooser.sh | sed "s|/sys/block|$w/sys|g" > "$w/check"
SZ=100000 D="$w/raw" base=x
log() { :; }
check_identity() { :; }
sync() { test "$fail" != sync; }
blockdev() { test "$fail" != "$1"; }
udevadm() {
    case "$1" in
        lock) shift; while [[ "$1" == --* ]]; do shift; done; "$@" ;;
        settle) test "$fail" != settle ;;
    esac
}
sleep() { :; }
dd() { test "$fail" != dd; }
for fail in dd sync --flushbufs --rereadpt settle; do
    if (source "$w/check"); then exit 1; fi
done
fail=none
source "$w/check"

# The reread meets a disk udev is still probing (EBUSY). It must take udev's
# disk lock, try again a bounded number of times with the target identity
# checked before each one, name who holds the disk, and stop if it stays busy.
# Runs in busybox sh, the installer's shell, when it is available.
if command -v busybox >/dev/null; then sh="busybox sh"; else sh=sh; fi
mkdir -p "$w/bin"
cat > "$w/bin/blockdev" <<'EOF'
#!/bin/sh
[ "$1" = --rereadpt ] || exit 0
[ -n "$LOCKED" ] || { echo "reread without the udev lock" >> "$W/calls"; exit 1; }
n=$(($(cat "$W/n") + 1)); echo "$n" > "$W/n"
[ "$n" -gt "$BUSY" ] || { echo "blockdev: $2: Device or resource busy" >&2; exit 1; }
EOF
cat > "$w/bin/udevadm" <<'EOF'
#!/bin/sh
[ "$1" = lock ] || exit 0
shift
d=0
while :; do case "$1" in --device="$W/raw") d=1 ;; --timeout=*) ;; *) break ;; esac; shift; done
[ "$d" = 1 ] || exit 1
LOCKED=1 exec "$@"
EOF
printf '#!/bin/sh\nexit 0\n' > "$w/bin/sleep"
cp "$w/bin/sleep" "$w/bin/dd"; cp "$w/bin/sleep" "$w/bin/sync"
chmod +x "$w/bin"/*
reread() { # number of busy answers; log in $w/log
    echo 0 > "$w/n"; : > "$w/calls"; : > "$w/ids"
    { echo 'log() { echo "$*"; }; check_identity() { echo check >> "$W/ids"; }'
      echo 'dd() { "$W/bin/dd"; }; sync() { "$W/bin/sync"; }; sleep() { "$W/bin/sleep"; }'
      echo 'blockdev() { "$W/bin/blockdev" "$@"; }' # busybox would run its own applet
      echo 'exec 7< "$D"'
      cat "$w/check"; } > "$w/run.sh"
    W="$w" BUSY="$1" SZ=100000 D="$w/raw" base=x PATH="$w/bin:$PATH" $sh "$w/run.sh" > "$w/log" 2>&1
}
reread 3 || { cat "$w/log"; echo "FAIL: a disk that is busy three times stopped the install" >&2; exit 1; }
test "$(cat "$w/n")" = 4 && test ! -s "$w/calls"
# head, tail and one check before each of the four rereads
test "$(wc -l < "$w/ids")" = 7
grep -q "cleared stale GPT" "$w/log"
grep -q "raw is open in process [0-9]* (" "$w/log"
if reread 99; then echo "FAIL: accepted a disk that stayed busy" >&2; exit 1; fi
test "$(cat "$w/n")" = 6
grep -q "disk preparation failed (reread)" "$w/log"
if grep -q "cleared stale GPT" "$w/log"; then exit 1; fi
echo "PASS disk write status, sparse reads and the busy-disk reread"
