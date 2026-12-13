#!/bin/bash
# test-kernel-debs-versioned.sh -- fixture tests for build/check-kernel-debs-versioned.sh
# and the Makefile kernel-debs reuse decision (2026-11-23 P2b fix): the reuse
# branch must recognise the COMPLETE pinned set -- both versioned Sky1 pairs
# (stable + next, image + headers) named by assets/kernel/KERNEL-LINES PKG_*
# rows plus the cixmini-boot handoff at the next-line revision -- fail closed
# on a missing member, on stale/extra .deb files, and on a named ledger that
# is missing or unreadable, and refuse a set that carries only the legacy
# linux-image-cixmini name.
#
# Run: bash build/test-kernel-debs-versioned.sh   Exit 0 = all cases pass.
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SCRIPT="$ROOT/build/check-kernel-debs-versioned.sh"
[ -f "$SCRIPT" ] || { echo "FAIL: $SCRIPT missing"; exit 1; }
# shellcheck source=build/lib/kernel-lines.sh
. "$ROOT/build/lib/kernel-lines.sh"
KVER_STABLE="$(ncz_kl_kver stable arm64)"; KVER_NEXT="$(ncz_kl_kver next arm64)"
PKG_STABLE="$(ncz_kl_pkg stable arm64)"; PKG_NEXT="$(ncz_kl_pkg next arm64)"

W_BASE="${TMPDIR:-$ROOT/.scratch}"
mkdir -p "$W_BASE"
W="$(mktemp -d "$W_BASE/test-kernel-debs-versioned.XXXXXX")"; trap 'rm -rf "$W"; rmdir "$W_BASE" 2>/dev/null; true' EXIT
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); echo "  PASS  $1"; }
bad() { FAIL=$((FAIL+1)); echo "  FAIL  $1"; [ -n "${2:-}" ] && printf '%s\n' "$2" | sed 's/^/        /'; }

# mkfake <dir> <pkg> <ver> -- a minimal arm64 .deb (control file only).
mkfake() {
    local dir="$1" pkg="$2" ver="$3" root
    root="$W/root-$$-$RANDOM"
    rm -rf "$root"; mkdir -p "$root/DEBIAN" "$dir"
    printf 'Package: %s\nVersion: %s\nArchitecture: arm64\nMaintainer: t <t@t>\nDescription: fixture\n' \
        "$pkg" "$ver" > "$root/DEBIAN/control"
    # a headers deb carries build/arch/arm64/Makefile (the gate requires it); NOARCH=1 omits it
    case "$pkg" in
        linux-headers-*)
            mkdir -p "$root/usr/lib/modules/${pkg#linux-headers-}/build"
            printf 'all:\n' > "$root/usr/lib/modules/${pkg#linux-headers-}/build/Makefile"
            if [ "${NOARCH:-0}" != 1 ]; then
                mkdir -p "$root/usr/lib/modules/${pkg#linux-headers-}/build/arch/arm64"
                : > "$root/usr/lib/modules/${pkg#linux-headers-}/build/arch/arm64/Makefile"
            fi ;;
    esac
    dpkg-deb --build --root-owner-group "$root" "$dir/${pkg}_${ver}_arm64.deb" >/dev/null 2>&1
    rm -rf "$root"
}

expect() { # label want-rc pool-dir [grep-pattern]
    local label="$1" want="$2" pool="$3" pat="${4:-}" rc=0 out
    out="$(bash "$SCRIPT" "$pool" "$ROOT" 2>&1)"; rc=$?
    if [ "$rc" -ne "$want" ]; then
        bad "$label: rc=$rc, want $want" "$out"; return
    fi
    if [ -n "$pat" ] && ! printf '%s\n' "$out" | grep -qE -- "$pat"; then
        bad "$label: output lacks /$pat/" "$out"; return
    fi
    ok "$label (rc=$rc)"
}

echo "== complete pinned pool =="
B="$W/good"; mkdir -p "$B"
mkfake "$B" "linux-image-$KVER_STABLE"   "$PKG_STABLE"
mkfake "$B" "linux-headers-$KVER_STABLE" "$PKG_STABLE"
mkfake "$B" "linux-image-$KVER_NEXT"     "$PKG_NEXT"
mkfake "$B" "linux-headers-$KVER_NEXT"   "$PKG_NEXT"
# cixmini-boot handoff at the next-line revision (the builder's formula:
# 1.9+r<the +rNNN of PKG_next_arm64>). The image debs Depends on it.
BOOT_VER="1.9+r${PKG_NEXT##*+r}"
BOOT_PAT="${BOOT_VER//+/\\+}"   # escape the ERE '+' for the expect patterns
mkfake "$B" "cixmini-boot" "$BOOT_VER"
expect "complete pinned set (both pairs + cixmini-boot) passes" 0 "$B"

echo "== ledger sha256 verification (--ledger) =="
# The fixture pool's debs are not the reviewed bytes, so the real ledger must
# fail closed with SHA256-MISMATCH; a matching ledger passes; conflicts fail.
out="$(bash "$SCRIPT" "$B" "$ROOT" --ledger "$ROOT/manifests/ncz-packages.tsv" 2>&1)"; rc=$?
if [ "$rc" -eq 1 ] && printf '%s' "$out" | grep -q "SHA256-MISMATCH"; then
    ok "fixture debs fail the real ledger sha256 check (fail closed)"
else
    bad "ledger sha256 check wrong (rc=$rc)" "$out"
fi
B2="$W/ledger-pass"; mkdir -p "$B2"
cp -a "$B"/*.deb "$B2/" 2>/dev/null
LED="$W/ledger.tsv"
: > "$LED"
for d in "$B2"/*.deb; do
    base="$(basename "$d")"
    name="${base%_*_arm64.deb}"
    ver="${base#*_}"; ver="${ver%_arm64.deb}"
    sha="$(sha256sum "$d" | cut -d' ' -f1)"
    printf '%s\t%s\tarm64\t%s\tfixture\tfixture\n' "$name" "$ver" "$sha" >> "$LED"
done
out="$(bash "$SCRIPT" "$B2" "$ROOT" --ledger "$LED" 2>&1)"; rc=$?
if [ "$rc" -eq 0 ]; then
    ok "pool matching a reviewed ledger passes"
else
    bad "matching ledger should pass (rc=$rc)" "$out"
fi
LED2="$W/ledger-conflict.tsv"
printf 'linux-image-%s\t%s\tarm64\t%064d\tfixture\tfixture\n' "$KVER_STABLE" "$PKG_STABLE" 1 >> "$LED2"
printf 'linux-image-%s\t%s\tarm64\t%064d\tfixture\tfixture\n' "$KVER_STABLE" "$PKG_STABLE" 2 >> "$LED2"
out="$(bash "$SCRIPT" "$B2" "$ROOT" --ledger "$LED2" 2>&1)"; rc=$?
if [ "$rc" -eq 1 ] && printf '%s' "$out" | grep -q "CONFLICT"; then
    ok "conflicting ledger sha256s fail closed"
else
    bad "conflicting ledger should fail (rc=$rc)" "$out"
fi

echo "== cixmini-boot must be present and ledger-pinned =="
NB="$W/no-boot"; mkdir -p "$NB"
mkfake "$NB" "linux-image-$KVER_STABLE"   "$PKG_STABLE"
mkfake "$NB" "linux-headers-$KVER_STABLE" "$PKG_STABLE"
mkfake "$NB" "linux-image-$KVER_NEXT"     "$PKG_NEXT"
mkfake "$NB" "linux-headers-$KVER_NEXT"   "$PKG_NEXT"
expect "set without cixmini-boot fails closed" 1 "$NB" "MISSING.*cixmini-boot_${BOOT_PAT}_arm64\.deb"

WB="$W/wrong-boot"; mkdir -p "$WB"
cp -a "$B"/*.deb "$WB/"
rm -f "$WB/cixmini-boot_${BOOT_VER}_arm64.deb"
mkfake "$WB" "cixmini-boot" "1.8+r303"
expect "stale-revision cixmini-boot fails closed (pinned version missing)" 1 "$WB" "MISSING.*cixmini-boot_${BOOT_PAT}_arm64\.deb"

# A present boot deb with no reviewed ledger row must fail closed too.
LEDNB="$W/ledger-no-boot.tsv"
awk -F '\t' '$1 != "cixmini-boot"' "$LED" > "$LEDNB"
out="$(bash "$SCRIPT" "$B" "$ROOT" --ledger "$LEDNB" 2>&1)"; rc=$?
if [ "$rc" -eq 1 ] && printf '%s' "$out" | grep -q "LEDGER-MISSING.*cixmini-boot"; then
    ok "cixmini-boot without a reviewed ledger row fails closed"
else
    bad "unpinned cixmini-boot should fail (rc=$rc)" "$out"
fi

echo "== stale/extra debs contaminate the set =="
ED="$W/extra-deb"; mkdir -p "$ED"
cp -a "$B"/*.deb "$ED/"
mkfake "$ED" "linux-image-cixmini" "${KVER_NEXT}+r303"
expect "leftover legacy deb alongside the pinned set fails closed" 1 "$ED" "EXTRA-DEB.*linux-image-cixmini"
ED2="$W/extra-deb2"; mkdir -p "$ED2"
cp -a "$B"/*.deb "$ED2/"
mkfake "$ED2" "linux-image-$KVER_NEXT" "7.4.0-rc3-sky1-ncz+r303"
expect "older kernel deb alongside the pinned set fails closed" 1 "$ED2" "EXTRA-DEB"

echo "== a named ledger must exist and be readable (fail closed) =="
out="$(bash "$SCRIPT" "$B" "$ROOT" --ledger "$W/does-not-exist.tsv" 2>&1)"; rc=$?
if [ "$rc" -ne 0 ] && printf '%s' "$out" | grep -q "not a regular file, or unreadable"; then
    ok "missing ledger file fails closed (rc=$rc)"
else
    bad "missing ledger should fail closed (rc=$rc)" "$out"
fi
UNR="$W/unreadable.tsv"; cp "$LED" "$UNR"; chmod 000 "$UNR"
if [ "$(id -u)" -ne 0 ]; then
    out="$(bash "$SCRIPT" "$B" "$ROOT" --ledger "$UNR" 2>&1)"; rc=$?
    if [ "$rc" -ne 0 ] && printf '%s' "$out" | grep -q "not a regular file, or unreadable"; then
        ok "unreadable ledger file fails closed (rc=$rc)"
    else
        bad "unreadable ledger should fail closed (rc=$rc)" "$out"
    fi
else
    ok "unreadable-ledger case skipped (running as root)"
fi
chmod 644 "$UNR"

echo "== an empty --ledger value must be rejected (fail closed) =="
out="$(bash "$SCRIPT" "$B" "$ROOT" --ledger "" 2>&1)"; rc=$?
if [ "$rc" -eq 2 ] && printf '%s' "$out" | grep -q "non-empty"; then
    ok "empty --ledger value is a usage error (rc=2), not a silent pass"
else
    bad "empty --ledger should exit 2 (rc=$rc)" "$out"
fi
# a dangling .deb symlink in the pool is an unexpected file, not a skipped glob
B3="$W/dangling"; cp -R "$B" "$B3"; ln -s /nonexistent/x.deb "$B3/dangling_1.0_arm64.deb"
out="$(bash "$SCRIPT" "$B3" "$ROOT" 2>&1)"; rc=$?
if [ "$rc" -eq 1 ] && printf '%s' "$out" | grep -q "EXTRA-DEB"; then
    ok "dangling .deb symlink is flagged as an extra deb"
else
    bad "dangling .deb symlink should fail with EXTRA-DEB (rc=$rc)" "$out"
fi

echo "== a named ledger must be a regular file (fail closed) =="
# A directory is "[ -r ]" but awk cannot parse it; without the -f guard this
# surfaced as a misleading LEDGER-MISSING row error. It must fail closed with a
# clear "not a regular file" diagnostic instead.
out="$(bash "$SCRIPT" "$B" "$ROOT" --ledger "$W" 2>&1)"; rc=$?
if [ "$rc" -ne 0 ] && printf '%s' "$out" | grep -q "not a regular file"; then
    ok "directory passed as --ledger fails closed with a clear message (rc=$rc)"
else
    bad "directory-as-ledger should fail closed clearly (rc=$rc)" "$out"
fi

echo "== --ledger without a value exits 2 (no infinite loop) =="
out="$(timeout 10 bash "$SCRIPT" "$B" "$ROOT" --ledger 2>&1)"; rc=$?
if [ "$rc" -eq 2 ]; then
    ok "value-less --ledger exits 2 instead of looping"
else
    bad "value-less --ledger wrong (rc=$rc, want 2; 124 means it hung)" "$out"
fi

echo "== fail closed: missing line / wrong revision =="
B="$W/missing-stable"; mkdir -p "$B"
mkfake "$B" "linux-image-$KVER_STABLE"   "$PKG_STABLE"
# stable headers missing; next line complete
mkfake "$B" "linux-image-$KVER_NEXT"     "$PKG_NEXT"
mkfake "$B" "linux-headers-$KVER_NEXT"   "$PKG_NEXT"
expect "missing stable headers pair fails closed naming the deb" 1 "$B" "MISSING.*linux-headers-${KVER_STABLE}.*_arm64\.deb"

B="$W/wrong-rev"; mkdir -p "$B"
# All four present but stable carries the NEXT revision (mismatched pin)
mkfake "$B" "linux-image-$KVER_STABLE"   "$PKG_NEXT"
mkfake "$B" "linux-headers-$KVER_STABLE" "$PKG_NEXT"
mkfake "$B" "linux-image-$KVER_NEXT"     "$PKG_NEXT"
mkfake "$B" "linux-headers-$KVER_NEXT"   "$PKG_NEXT"
expect "stable pair at wrong revision fails closed (missing pinned name)" 1 "$B" "MISSING.*linux-image-${KVER_STABLE}_.*_arm64"

B="$W/legacy-only"; mkdir -p "$B"
# Legacy linux-image-cixmini name only -- never counts as a versioned pair
mkfake "$B" "linux-image-cixmini" "${KVER_NEXT}+r304"
expect "legacy linux-image-cixmini set fails closed (versioned pairs absent)" 1 "$B" "MISSING"

B="$W/empty"; mkdir -p "$B"
expect "empty pool fails closed" 1 "$B" "MISSING"

echo "== Makefile decision: source of the reuse check =="
# The Makefile must call check-kernel-debs-versioned.sh in the kernel-debs
# target; otherwise the fixture cases above prove nothing about the target.
if grep -q 'check-kernel-debs-versioned.sh' "$ROOT/Makefile"; then
    ok "Makefile kernel-debs references check-kernel-debs-versioned.sh"
else
    bad "Makefile kernel-debs does not reference check-kernel-debs-versioned.sh"
fi
# The old legacy parser (linux-image-cixmini_ ... sed extraction) must be gone
# from the reuse branch: versioned debs never match it.
if grep -q 'linux-image-cixmini_\*' "$ROOT/Makefile"; then
    bad "Makefile still uses the legacy linux-image-cixmini_* freshness parser"
else
    ok "legacy linux-image-cixmini parser removed from Makefile"
fi


echo "== a REAL-SIZE headers deb (thousands of members) is read correctly =="
# `grep -q` closing a pipe made the gate report a missing Makefile for the real 11k-file headers debs
# (pipefail + SIGPIPE) while every small fixture passed.
BIG="$W/big"; mkdir -p "$BIG"
mkfake "$BIG" "linux-image-$KVER_STABLE"   "$PKG_STABLE"
mkfake "$BIG" "linux-image-$KVER_NEXT"     "$PKG_NEXT"
mkfake "$BIG" "linux-headers-$KVER_NEXT"   "$PKG_NEXT"
mkfake "$BIG" "cixmini-boot" "1.9+r${PKG_NEXT##*+r}"
br="$W/bigroot"; rm -rf "$br"; mkdir -p "$br/DEBIAN" "$br/usr/lib/modules/$KVER_STABLE/build/arch/arm64" "$br/usr/lib/modules/$KVER_STABLE/build/include"
printf 'Package: linux-headers-%s\nVersion: %s\nArchitecture: arm64\nMaintainer: t <t@t>\nDescription: fixture\n' "$KVER_STABLE" "$PKG_STABLE" > "$br/DEBIAN/control"
: > "$br/usr/lib/modules/$KVER_STABLE/build/arch/arm64/Makefile"
for i in $(seq 1 6000); do : > "$br/usr/lib/modules/$KVER_STABLE/build/include/f$i.h"; done
dpkg-deb --build --root-owner-group "$br" "$BIG/linux-headers-${KVER_STABLE}_${PKG_STABLE}_arm64.deb" >/dev/null 2>&1
expect "a 6000-member headers deb with the arch Makefile passes" 0 "$BIG"
rm -rf "$br"

echo "== headers deb must carry build/arch/arm64/Makefile =="
N="$W/noarch"; mkdir -p "$N"
mkfake "$N" "linux-image-$KVER_STABLE"   "$PKG_STABLE"
NOARCH=1 mkfake "$N" "linux-headers-$KVER_STABLE" "$PKG_STABLE"
mkfake "$N" "linux-image-$KVER_NEXT"     "$PKG_NEXT"
mkfake "$N" "linux-headers-$KVER_NEXT"   "$PKG_NEXT"
mkfake "$N" "cixmini-boot" "1.9+r${PKG_NEXT##*+r}"
expect "a headers deb without arch/arm64/Makefile fails" 1 "$N" 'HEADERS-NO-ARCH-MAKEFILE'
# staged-pool equality: the headers deb's build/ file list must equal the staged tarball
if command -v zstd >/dev/null 2>&1; then
    P="$W/pool"; REL="$(sed 's/#.*//' "$ROOT/assets/kernel/stable.release" | tr -d '[:space:]')"
    mkdir -p "$P/$REL/t/lib/modules/$KVER_STABLE/build/arch/arm64"
    : > "$P/$REL/t/lib/modules/$KVER_STABLE/build/arch/arm64/Makefile"; printf 'all:\n' > "$P/$REL/t/lib/modules/$KVER_STABLE/build/Makefile"
    tar -C "$P/$REL/t" -cf - lib | zstd -q -o "$P/$REL/headers-cixmini.tar.zst"
    G="$W/good2"; mkdir -p "$G"
    mkfake "$G" "linux-image-$KVER_STABLE" "$PKG_STABLE"; mkfake "$G" "linux-headers-$KVER_STABLE" "$PKG_STABLE"
    mkfake "$G" "linux-image-$KVER_NEXT" "$PKG_NEXT"; mkfake "$G" "linux-headers-$KVER_NEXT" "$PKG_NEXT"
    mkfake "$G" "cixmini-boot" "1.9+r${PKG_NEXT##*+r}"
    out="$(bash "$SCRIPT" "$G" "$ROOT" --staged-pool "$P" 2>&1)"; echo "$out" | grep -q "HEADERS-DIFFER-FROM-STAGED.*linux-headers-$KVER_STABLE" \
        && bad "an equal stable headers deb is reported as different" "$out" || ok "a headers deb equal to the staged tarball passes the equality check (stable)"
    printf 'x\n' > "$P/$REL/t/lib/modules/$KVER_STABLE/build/extra-file"; tar -C "$P/$REL/t" -cf - lib | zstd -q -f -o "$P/$REL/headers-cixmini.tar.zst"
    out="$(bash "$SCRIPT" "$G" "$ROOT" --staged-pool "$P" 2>&1)"; echo "$out" | grep -q "HEADERS-DIFFER-FROM-STAGED" && ok "a headers deb that differs from the staged tarball fails" || bad "difference from the staged tarball not detected" "$out"
else
    echo "  SKIP  staged-pool equality (zstd missing)"
fi

echo "RESULT: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
