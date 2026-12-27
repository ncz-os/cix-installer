#!/bin/bash
# build/test-kernel-lines.sh -- tests for assets/kernel/KERNEL-LINES and build/lib/kernel-lines.sh.
# Checks the operator matrix (Desktop default 7.4 + Stable 7.3 line on amd64 / 7.3 line on arm64,
# Server default stable + Edge 7.4, installer and recovery follow the stable line on every
# image), the strict PENDING refusal and that the
# validator really fires on each class of defect (every negative case runs against a temp copy).
set -u
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
# shellcheck disable=SC1091
. "$ROOT/build/lib/kernel-lines.sh"

PASS=0
FAIL=0
ok()   { PASS=$((PASS + 1)); echo "ok   $*"; }
bad()  { FAIL=$((FAIL + 1)); echo "FAIL $*"; }
eq()   { # NAME EXPECTED ACTUAL
    if [ "$2" = "$3" ]; then ok "$1 = $2"; else bad "$1: expected '$2', got '$3'"; fi
}

REAL="$ROOT/assets/kernel/KERNEL-LINES"
T_BASE="${TMPDIR:-$ROOT/.scratch}"
mkdir -p "$T_BASE"
T="$(mktemp -d "$T_BASE/kernel-lines-test.XXXXXX")" || exit 1
trap 'rm -rf "$T"; rmdir "$T_BASE" 2>/dev/null; true' EXIT

# --- the matrix on the committed file -------------------------------------------------
unset NCZ_KERNEL_LINES_FILE
for arch in amd64 arm64; do
    s="$(ncz_kl_kver stable "$arch")"
    n="$(ncz_kl_kver next "$arch")"
    eq "stable kver $arch" "$(ncz_kl_get "KVER_stable_$arch")" "$s"
    eq "next kver $arch" "$(ncz_kl_get "KVER_next_$arch")" "$n"
    eq "desktop default $arch" "$n" "$(ncz_kl_default_kver desktop "$arch")"
    eq "desktop extra $arch" "$s" "$(ncz_kl_extra_kver desktop "$arch")"
    eq "server default $arch" "$s" "$(ncz_kl_default_kver server "$arch")"
    eq "server extra $arch" "$n" "$(ncz_kl_extra_kver server "$arch")"
    eq "installer kver $arch" "$s" "$(ncz_kl_installer_kver "$arch")"
    eq "recovery kver $arch" "$s" "$(ncz_kl_recovery_kver "$arch")"
    eq "all kvers $arch" "$s $n" "$(ncz_kl_all_kvers "$arch" | tr '\n' ' ' | sed 's/ $//')"
done
eq "desktop default line" next "$(ncz_kl_default_line desktop)"
eq "server default line" stable "$(ncz_kl_default_line server)"
eq "desktop extra label" Stable "$(ncz_kl_extra_label desktop)"
eq "server extra label" Edge "$(ncz_kl_extra_label server)"
for arch in amd64 arm64; do
    for line in stable next; do
        eq "$arch $line package" "$(ncz_kl_get "PKG_${line}_${arch}")" "$(ncz_kl_pkg "$line" "$arch")"
    done
done

# --- strict mode refuses PENDING (on a temp copy: the committed arm64 packages
# --- are REAL staged versions now, so the PENDING behaviour is exercised on a
# --- copy that still carries PENDING, not on the committed file) --------------
export NCZ_KERNEL_LINES_FILE="$T/lines"
sed -e 's/^PKG_stable_arm64=.*/PKG_stable_arm64=PENDING/' \
    -e 's/^PKG_next_arm64=.*/PKG_next_arm64=PENDING/' "$REAL" > "$T/lines"
if NCZ_KL_STRICT=1 ncz_kl_pkg stable arm64 >/dev/null 2>&1; then bad "strict pkg stable arm64 must refuse PENDING"; else ok "strict pkg stable arm64 refuses PENDING"; fi
eq "non-strict pkg stable arm64 passes PENDING through" PENDING "$(ncz_kl_pkg stable arm64)"
unset NCZ_KERNEL_LINES_FILE
if ncz_kl_validate >/dev/null 2>&1; then ok "validate (non-strict) passes the committed file"; else bad "validate (non-strict) failed on the committed file"; fi
if ncz_kl_validate --strict >/dev/null 2>&1; then ok "validate (strict) passes the committed file (all packages real)"; else bad "validate (strict) failed on the committed file"; fi

# --- bad arguments --------------------------------------------------------------------
if ncz_kl_kver beta amd64 >/dev/null 2>&1; then bad "unknown line accepted"; else ok "unknown line refused"; fi
if ncz_kl_kver stable riscv >/dev/null 2>&1; then bad "unknown arch accepted"; else ok "unknown arch refused"; fi
if ncz_kl_default_line laptop >/dev/null 2>&1; then bad "unknown flavour accepted"; else ok "unknown flavour refused"; fi

# --- the validator fires on each defect class (negative cases on temp copies) ----------
export NCZ_KERNEL_LINES_FILE="$T/lines"
neg() { # NAME SED-EXPR   -- the defect must make validate fail
    sed "$2" "$REAL" > "$T/lines"
    if cmp -s "$REAL" "$T/lines"; then bad "$1: sed expression did not change the file (test is vacuous)"; return; fi
    if ncz_kl_validate >/dev/null 2>&1; then bad "$1: validate passed a defective file"; else ok "$1: validate fails"; fi
}
neg "missing server default"          '/^DEFAULT_LINE_server=/d'
neg "unknown default line"            's/^DEFAULT_LINE_desktop=.*/DEFAULT_LINE_desktop=beta/'
neg "default equals extra"            's/^EXTRA_LINE_server=.*/EXTRA_LINE_server=stable/'
neg "identical kernels for amd64"     "s/^KVER_next_amd64=.*/KVER_next_amd64=$(ncz_kl_get KVER_stable_amd64)/"
neg "wrong arch naming"               's/^KVER_stable_arm64=.*/KVER_stable_arm64=7.3.8-t2-ncz/'
neg "missing recovery line"           '/^RECOVERY_LINE=/d'
neg "bad schema"                      's/^LINES_SCHEMA=.*/LINES_SCHEMA=9/'
neg "missing extra label"             '/^EXTRA_LABEL_desktop=/d'
sed 's/^PKG_stable_arm64=.*/PKG_stable_arm64=PENDING/' "$REAL" > "$T/lines"
if ncz_kl_validate --strict >/dev/null 2>&1; then bad "strict validate passed with a PENDING package"; else ok "strict validate fails on PENDING"; fi
cp "$REAL" "$T/lines"
sed -i.bak -e "s/^PKG_stable_arm64=.*/PKG_stable_arm64=$(ncz_kl_get KVER_stable_arm64)+r1/" -e "s/^PKG_next_arm64=.*/PKG_next_arm64=$(ncz_kl_get KVER_next_arm64)+r1/" "$T/lines"
if ncz_kl_validate --strict >/dev/null 2>&1; then ok "strict validate passes when every package is pinned"; else bad "strict validate failed with every package pinned"; fi
cp "$REAL" "$T/lines"
k="$(ncz_kl_get KVER_next_amd64)"
sed "s/^PKG_next_amd64=.*/PKG_next_amd64=${k}+r1/" "$REAL" > "$T/lines"
if ncz_kl_validate --strict >/dev/null 2>&1; then ok "strict validate accepts amd64 plus-r"; else bad "strict validate rejects amd64 plus-r"; fi
sed "s/^PKG_next_amd64=.*/PKG_next_amd64=${k}+rBAD/" "$REAL" > "$T/lines"
if ! ncz_kl_validate --strict >/dev/null 2>&1; then ok "strict validate rejects malformed amd64 revision"; else bad "strict validate accepts malformed amd64 revision"; fi
export NCZ_KERNEL_LINES_FILE="$T/does-not-exist"
if ncz_kl_get LINES_SCHEMA >/dev/null 2>&1; then bad "missing file accepted"; else ok "missing file refused"; fi

echo "kernel-lines: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
