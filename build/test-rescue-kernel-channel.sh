#!/bin/bash
# test-rescue-kernel-channel.sh -- which kernel post-install/72-rescue-partition.sh
# puts on the arm64 rescue partition.
#
# The contract (assets/kernel/KERNEL-LINES, RECOVERY_LINE) is the RECOVERY
# kernel exactly as its deb installed it: /boot/vmlinuz-<kver>, the initrd and
# the module tree. The hook used to read raw Image and module archives from
# assets/kernel/edge and later assets/kernel/mainline. Those hold another
# channel or the DEFAULT kernel, so the rescue partition and its boot entry
# could disagree; neither may satisfy the hook again.
#
# The real hook runs in a sandbox with every absolute path redirected, up to the
# check that follows the kernel check (the rescue rootfs archive, absent here).
# "rootfs archive missing" therefore means the kernel was accepted.
#
# Exit 0 = all PASS, 1 = one or more FAIL, 2 = harness error.
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
HOOK="$ROOT/post-install/72-rescue-partition.sh"
[ -f "$HOOK" ] || { echo "EXTRACT FAILED: $HOOK missing"; exit 2; }
export NCZ_KERNEL_LINES_FILE="$ROOT/assets/kernel/KERNEL-LINES"
# shellcheck source=build/lib/kernel-lines.sh
. "$ROOT/build/lib/kernel-lines.sh"
RECOVERY="$(ncz_kl_recovery_kver arm64)" || exit 2
DEFAULT="$(ncz_kl_default_kver desktop arm64)" || exit 2
[ "$RECOVERY" != "$DEFAULT" ] || { echo "the recovery and desktop default kernels are the same; the cases below cannot tell them apart"; exit 2; }

PASS=0
FAIL=0
ok()  { PASS=$((PASS + 1)); echo "PASS: $1"; }
bad() { FAIL=$((FAIL + 1)); echo "FAIL: $1"; [ -z "${2:-}" ] || sed 's/^/      /' <<<"$2"; }

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
META=usr/local/lib/cix-installer

install_kernel() {  # install_kernel <root> <kver>
    mkdir -p "$1/boot" "$1/usr/lib/modules/$2"
    echo kernel > "$1/boot/vmlinuz-$2"
    echo initrd > "$1/boot/initrd.img-$2"
}
run_hook() {  # run_hook <root>: prints the hook output, returns its status
    mkdir -p "$1/$META"
    sed -E "s#(^|[^A-Za-z0-9_./\$-])/(boot|usr/lib|usr/local|mnt)/#\1$1/\2/#g" "$HOOK" > "$1/hook.sh"
    NCZ_TARGET_ARCH=arm64 NCZ_KERNEL_LINES_LIB="$ROOT/build/lib/kernel-lines.sh" bash "$1/hook.sh" 2>&1
}
expect_accepted() {
    local out; out="$(run_hook "$2")"
    if grep -q 'rescue-rootfs.tar.zst not present' <<<"$out"; then ok "$1"; else bad "$1" "$out"; fi
}
expect_refused() {
    local out rc=0; out="$(run_hook "$2")" || rc=$?
    if [ "$rc" != 0 ] && grep -q "recovery kernel payload is incomplete for $RECOVERY" <<<"$out"; then ok "$1"; else bad "$1 (rc=$rc)" "$out"; fi
}

install_kernel "$WORK/both" "$RECOVERY"; install_kernel "$WORK/both" "$DEFAULT"
expect_accepted "the installed recovery kernel $RECOVERY satisfies the hook" "$WORK/both"

install_kernel "$WORK/default" "$DEFAULT"
expect_refused "the default kernel $DEFAULT alone does not" "$WORK/default"

for part in "boot/vmlinuz-$RECOVERY" "boot/initrd.img-$RECOVERY" "usr/lib/modules/$RECOVERY"; do
    r="$WORK/no-$(basename "$(dirname "$part")")-$(basename "$part")"
    install_kernel "$r" "$RECOVERY"; rm -r "${r:?}/$part"
    expect_refused "a recovery kernel without $part is refused" "$r"
done

# Raw channel assets must not stand in for the installed recovery kernel.
for channel in edge mainline; do
    r="$WORK/$channel"; install_kernel "$r" "$DEFAULT"
    mkdir -p "$r/$META/assets/kernel/$channel"
    echo "$DEFAULT" > "$r/$META/KVER_NEXT"
    echo image > "$r/$META/assets/kernel/$channel/Image-cixmini.bin"
    echo modules > "$r/$META/assets/kernel/$channel/modules-cixmini.tgz"
    expect_refused "raw assets/kernel/$channel payloads do not satisfy the hook" "$r"
done

# What is copied is that same installed kernel.
for src in '/boot/vmlinuz-$KVER_RESCUE' '/boot/initrd.img-$KVER_RESCUE' '/usr/lib/modules/$KVER_RESCUE/.'; do
    if grep -vE '^[[:space:]]*#' "$HOOK" | grep -E '^[[:space:]]*(install|cp) ' | grep -qF "\"$src\" \"\$MNT/"; then
        ok "the hook copies $src"
    else
        bad "the hook does not copy $src to the rescue partition"
    fi
done

echo "---- $PASS passed, $FAIL failed ----"
[ "$FAIL" -eq 0 ]
