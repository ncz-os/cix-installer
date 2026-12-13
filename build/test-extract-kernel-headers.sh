#!/usr/bin/env bash
# test-extract-kernel-headers.sh -- build/extract-kernel-headers.sh must stage
# everything `make modules_prepare` needs on the target.
#
# 2026-12-06: the Sky1 7.3.7 (r308) and 7.3.8 (r309) header tarballs carried the
# generated include/generated/asm-offsets.h but not arch/arm64/kernel/asm-offsets.c,
# the source modules_prepare regenerates it from, so modules_prepare failed on
# the target (DKMS only worked because it reuses the staged header).
#
# Cases (arm64 and x86 trees):
#   - the arch asm-offsets*.c sources are staged;
#   - a tree with the generated asm-offsets.h but no asm-offsets source is refused;
#   - a staged kernel.release that differs from --kver is refused;
#   - the happy path still produces a tarball.
set -u
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPT="$SCRIPT_DIR/extract-kernel-headers.sh"
T="$(mktemp -d "${TMPDIR:-$HOME}/test-extract-headers.XXXXXX")"
trap 'rm -rf "$T"' EXIT
PASS=0; FAIL=0
ok() { echo "PASS: $1"; PASS=$((PASS + 1)); }
no() { echo "FAIL: $1"; FAIL=$((FAIL + 1)); }

for tool in zstd rsync tar find; do
    command -v "$tool" >/dev/null 2>&1 || { echo "SKIP: missing tool $tool"; exit 0; }
done
tar --version 2>/dev/null | grep -q 'GNU tar' || { echo "SKIP: needs GNU tar (script uses --owner)"; exit 0; }

# mktree <dir> <arch> <kver> <with-asm-offsets-source: yes|no> <release>
mktree() {
    local d=$1 arch=$2 kver=$3 withsrc=$4 rel=$5
    mkdir -p "$d/scripts" "$d/include/config" "$d/include/generated" \
             "$d/arch/$arch/kernel" "$d/arch/$arch/include/generated" "$d/kernel"
    printf 'VERSION = 7\nPATCHLEVEL = 3\nSUBLEVEL = 8\nEXTRAVERSION =\n' > "$d/Makefile"
    : > "$d/scripts/Makefile"; : > "$d/.config"; : > "$d/Module.symvers"
    : > "$d/kernel/bounds.c"
    printf '#define CONFIG_X 1\n' > "$d/include/generated/autoconf.h"
    printf '/* generated */\n' > "$d/include/generated/asm-offsets.h"
    printf '%s\n' "$rel" > "$d/include/config/kernel.release"
    printf '' > "$d/arch/$arch/Makefile"
    case "$withsrc" in
        yes)
            printf 'int main(void){return 0;}\n' > "$d/arch/$arch/kernel/asm-offsets.c"
            [ "$arch" = x86 ] && printf '/* 64 */\n' > "$d/arch/$arch/kernel/asm-offsets_64.c" ;;
    esac
}

run() {  # run <arch> <kver> <src> <out>
    ARCH=$1 bash "$SCRIPT" --kernel-src "$3" --kver "$2" --output "$4" >"$T/log" 2>&1
}
listing() { zstd -dc "$1" 2>/dev/null | tar -t 2>/dev/null; }

for arch in arm64 x86; do
    kv="7.3.8-test-ncz"
    # 1. asm-offsets sources are staged
    d="$T/$arch-ok"; mktree "$d" "$arch" "$kv" yes "$kv"
    if run "$arch" "$kv" "$d" "$T/$arch-ok.tar.zst"; then
        ok "$arch: happy path builds a tarball"
        l="$(listing "$T/$arch-ok.tar.zst")"
        echo "$l" | grep -q "arch/$arch/kernel/asm-offsets.c$" \
            && ok "$arch: arch/$arch/kernel/asm-offsets.c is staged" \
            || no "$arch: asm-offsets.c missing from the tarball"
        if [ "$arch" = x86 ]; then
            echo "$l" | grep -q "arch/x86/kernel/asm-offsets_64.c$" \
                && ok "x86: asm-offsets_64.c is staged" || no "x86: asm-offsets_64.c missing"
        fi
    else
        no "$arch: happy path failed: $(tail -2 "$T/log" | tr '\n' ' ')"
    fi
    # 2. generated header without its source is refused
    d="$T/$arch-nosrc"; mktree "$d" "$arch" "$kv" no "$kv"
    if run "$arch" "$kv" "$d" "$T/$arch-nosrc.tar.zst"; then
        no "$arch: a tree with asm-offsets.h but no asm-offsets source was accepted"
    else
        grep -q 'asm-offsets' "$T/log" && ok "$arch: missing asm-offsets source is refused" || no "$arch: refused for the wrong reason: $(tail -1 "$T/log")"
    fi
    # 3. kernel.release must equal --kver
    d="$T/$arch-rel"; mktree "$d" "$arch" "$kv" yes "7.3.8"
    if run "$arch" "$kv" "$d" "$T/$arch-rel.tar.zst"; then
        no "$arch: a kernel.release that differs from --kver was accepted"
    else
        grep -q 'kernel.release' "$T/log" && ok "$arch: kernel.release != --kver is refused" || no "$arch: refused for the wrong reason: $(tail -1 "$T/log")"
    fi
done

echo "passed=$PASS failed=$FAIL"
[ "$FAIL" -eq 0 ]
