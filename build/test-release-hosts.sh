#!/bin/bash
set -eu
cd "$(dirname "$0")/.."
w=$(mktemp -d)
trap 'rm -rf "$w"' EXIT
eval "$(sed -n '/^run_arch_remote()/,/^}/p' build/build-image.sh)"
NCZ_VARIANT=server NCZ_SERVER_PAYLOAD=medium NCZ_EXPECT_RELEASE=abc/def
NCZ_ORCH_CMD='echo "NCZ verified {arch} $NCZ_VARIANT abc/other"'
run_arch_remote amd64 fake "$w" "$w/log" && exit 1
NCZ_ORCH_CMD='test "$NCZ_SERVER_PAYLOAD" = medium && echo "NCZ verified {arch} $NCZ_VARIANT $NCZ_EXPECT_RELEASE"'
run_arch_remote amd64 fake "$w" "$w/log"
NCZ_ORCH_CMD=true
run_arch_remote amd64 fake "$w" "$w/log" && exit 1
ROOT=$w
ncz_err() { :; }
lock() { eval "$(sed -n '/^    exec {checkout_lock}/,+1p' build/build-image.sh)"; }
# Exclusive NFS locks need a writable regular file. Check the actual
# descriptor, then exercise contention with the host's real flock.
flock() {
    if [ "$1" = -n ]; then
        python3 - "$2" <<'PYLOCK' || return 1
import fcntl, os, stat, sys
fd = int(sys.argv[1])
assert stat.S_ISREG(os.fstat(fd).st_mode)
assert fcntl.fcntl(fd, fcntl.F_GETFL) & os.O_ACCMODE == os.O_RDWR
PYLOCK
    fi
    command flock "$@"
}
lock
rc=0; (lock) || rc=$?
[ "$rc" = 3 ]

ncz_err() { echo "$*" >&2; }
RUN_PIN=$w/run.pin
echo old > "$RUN_PIN"
echo new > "$RUN_PIN.new"
rc=0
(eval "$(sed -n '/^if \[ -e "\$RUN_PIN" /,/^fi$/p' build/build-image.sh)") 2>"$w/error" || rc=$?
test "$rc" = 4
test ! -e "$RUN_PIN.new"
grep -Fq -- '--run-dir' "$w/error"

source <(sed -n '/^stage_kvm_gate_server() {/,/^}/p' build/build-image.sh)
NCZ_SERVER_PAYLOAD=online NCZ_KVM_GATE_SERVER_SETS=server
if stage_kvm_gate_server log img work user 2>"$w/error"; then exit 1; fi
grep -Fq 'server-offline-negative' "$w/error"

sed -n '/^    if \[ -n "\${NCZ_EXPECT_RELEASE:-}" /,/^    fi$/p' build/build-image.sh > "$w/final"
git() { echo abc; }
ncz_pin_digest() { echo other; }
rc=0
(source "$w/final") 2>"$w/error" || rc=$?
test "$rc" = 4
grep -Fq abc/other "$w/error"
grep -Fq abc/def "$w/error"

# Even an inherited lock descriptor must not hold up the next build.
sed -n '/^    exec {checkout_lock}/,/^    trap .*NCZ_BUILD_LOCK.* EXIT/p' build/build-image.sh > "$w/lock"
NCZ_BUILD_LOCK=$w/build.lock
flock -u "$checkout_lock"
(source "$w/lock"; sleep 3 &)
test ! -e "$NCZ_BUILD_LOCK"
test "/proc/$$/fd/$checkout_lock" -ef "$ROOT/.ncz-checkout.lock"
lock
