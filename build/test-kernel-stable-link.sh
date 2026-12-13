#!/bin/bash
# test-kernel-stable-link.sh -- fixture tests for build/link-kernel-mainline.sh
# with the --name option (2026-11-23 P2b: the stable line gets its own tracked
# assets/kernel/stable.release and build-local assets/kernel/stable link).
#
# Covers --check, missing pool, wrong release-name shape, the stable.release
# tracking, and the .gitignore / build-squashfs-layers.sh update for the link.
# Style follows build/test-sky1-kernel-stage-inputs.sh and
# build/test-kernel-deb-pin.sh: sandboxed fixtures, contract values asked of
# build/lib/kernel-lines.sh where relevant, never hardcoded.
#
# Run: bash build/test-kernel-stable-link.sh   Exit 0 = all cases pass.
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
LINK_SH="$ROOT/build/link-kernel-mainline.sh"
[ -f "$LINK_SH" ] || { echo "FAIL: $LINK_SH missing"; exit 1; }
# shellcheck source=build/lib/kernel-lines.sh
. "$ROOT/build/lib/kernel-lines.sh"
KVER_STABLE="$(ncz_kl_kver stable arm64)"
PKG_STABLE="$(ncz_kl_pkg stable arm64)"

W_BASE="${TMPDIR:-$ROOT/.scratch}"
mkdir -p "$W_BASE"
W="$(mktemp -d "$W_BASE/test-kernel-stable-link.XXXXXX")"; trap 'rm -rf "$W"; rmdir "$W_BASE" 2>/dev/null; true' EXIT
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); echo "  PASS  $1"; }
bad() { FAIL=$((FAIL+1)); echo "  FAIL  $1"; [ -n "${2:-}" ] && printf '%s\n' "$2" | sed 's/^/        /'; }

# mktree <root> <release-name>: a tree with assets/kernel/{mainline,stable}.release
mktree() {
    local root="$1" rel="$2"
    mkdir -p "$root/assets/kernel" "$root/build"
    cp "$ROOT/build/lib/kernel-lines.sh" "$root/build/lib/kernel-lines.sh" 2>/dev/null || true
    mkdir -p "$root/build/lib"
    cp "$ROOT/build/lib/kernel-lines.sh" "$root/build/lib/kernel-lines.sh"
    cp "$ROOT/build/lib/ncz-site.sh" "$root/build/lib/ncz-site.sh"
    printf '%s' "$rel" > "$root/assets/kernel/mainline.release"
    printf '%s' "r999-9.9.9-sky1-ncz-20260101" > "$root/assets/kernel/stable.release"
}

echo "== tracked release files and link naming =="
if [ -f "$ROOT/assets/kernel/stable.release" ]; then
    ok "assets/kernel/stable.release is tracked"
else
    bad "assets/kernel/stable.release missing"
fi
if [ -f "$ROOT/assets/kernel/mainline.release" ]; then
    ok "assets/kernel/mainline.release is tracked"
else
    bad "assets/kernel/mainline.release missing"
fi

echo "== --check with pool present =="
B="$W/present"; mktree "$B" "r304-7.4.0-rc4-sky1-ncz-20261123"
mkdir -p "$B/pool/r999-9.9.9-sky1-ncz-20260101" "$B/pool/r304-7.4.0-rc4-sky1-ncz-20261123"
out="$(NCZ_KERNEL_STAGING_DIR="$B/pool" bash "$ROOT/build/link-kernel-mainline.sh" --root "$B" --name stable --check 2>&1)"; rc=$?
if [ "$rc" -eq 0 ] && printf '%s' "$out" | grep -q "assets/kernel/stable -> $B/pool/r999-9.9.9-sky1-ncz-20260101"; then
    ok "--name stable --check reports the pool target (rc=$rc)"
else
    bad "--name stable --check wrong (rc=$rc)" "$out"
fi

echo "== missing pool directory fails closed =="
B="$W/missing-pool"; mktree "$B" "r304-7.4.0-rc4-sky1-ncz-20261123"
mkdir -p "$B/pool/r304-7.4.0-rc4-sky1-ncz-20261123"  # stable.release names r999... which is absent
out="$(NCZ_KERNEL_STAGING_DIR="$B/pool" bash "$ROOT/build/link-kernel-mainline.sh" --root "$B" --name stable --check 2>&1)"; rc=$?
if [ "$rc" -eq 1 ] && printf '%s' "$out" | grep -q "missing"; then
    ok "missing pool release dir fails closed (rc=$rc)"
else
    bad "missing pool dir did not fail (rc=$rc)" "$out"
fi

echo "== wrong release-name shape is refused =="
B="$W/bad-rel"; mktree "$B" "r304-7.4.0-rc4-sky1-ncz-20261123"
printf 'not-a-release' > "$B/assets/kernel/stable.release"
out="$(NCZ_KERNEL_STAGING_DIR="$B/pool" bash "$ROOT/build/link-kernel-mainline.sh" --root "$B" --name stable --check 2>&1)"; rc=$?
if [ "$rc" -eq 2 ] && printf '%s' "$out" | grep -q "not rNNN"; then
    ok "wrong release name refused with clear message (rc=$rc)"
else
    bad "wrong release name was not refused (rc=$rc)" "$out"
fi

echo "== no pool configured (no NCZ_KERNEL_STAGING_DIR, no site file) =="
B="$W/nopool"; mktree "$B" "r304-7.4.0-rc4-sky1-ncz-20261123"
# Unset ALL pool sources: ncz_site_value falls back to NCZ_YOCTO_SHARED_DIR,
# so a build host exporting it must not leak into this case.
out="$(env -u NCZ_KERNEL_STAGING_DIR -u NCZ_YOCTO_SHARED_DIR -u XDG_CONFIG_HOME HOME="$W/home" bash "$ROOT/build/link-kernel-mainline.sh" --root "$B" --name stable 2>&1)"; rc=$?
if [ "$rc" -eq 1 ] && printf '%s' "$out" | grep -q "no kernel-staging pool"; then
    ok "no pool configured exits 1 with guidance (rc=$rc)"
else
    bad "no-pool case wrong (rc=$rc)" "$out"
fi
# Regression proof: plant a fake pool under an exported NCZ_YOCTO_SHARED_DIR.
# The isolated run above must still report no pool (the env -u is what
# guarantees it); without the -u this case would find the planted pool.
mkdir -p "$W/leak/kernel-staging/r999-9.9.9-sky1-ncz-20260101"
out="$(NCZ_YOCTO_SHARED_DIR="$W/leak" env -u NCZ_KERNEL_STAGING_DIR -u NCZ_YOCTO_SHARED_DIR -u XDG_CONFIG_HOME HOME="$W/home" \
    bash "$ROOT/build/link-kernel-mainline.sh" --root "$B" --name stable 2>&1)"; rc=$?
if [ "$rc" -eq 1 ] && printf '%s' "$out" | grep -q "no kernel-staging pool"; then
    ok "exported NCZ_YOCTO_SHARED_DIR does not leak past the env -u isolation"
else
    bad "host NCZ_YOCTO_SHARED_DIR leaked into the no-pool case (rc=$rc)" "$out"
fi

echo "== --name validation (strict shape, no traversal) =="
B="$W/nameval"; mktree "$B" "r304-7.4.0-rc4-sky1-ncz-20261123"
mkdir -p "$B/pool/r999-9.9.9-sky1-ncz-20260101"
# A name that traverses out of assets/kernel must be rejected before any path
# is built from it (the old glob [A-Za-z][A-Za-z0-9_-]* let '/' and '..' pass).
TRAV='ab/../../tmp/x'
out="$(bash "$LINK_SH" --root "$B" --name "$TRAV" 2>&1)"; rc=$?
if [ "$rc" -eq 2 ] && printf '%s' "$out" | grep -q "bad --name"; then
    ok "traversal name ab/../../tmp/x rejected (rc=2)"
else
    bad "traversal name not rejected (rc=$rc)" "$out"
fi
out="$(bash "$LINK_SH" --root "$B" --name '..' 2>&1)"; rc=$?
if [ "$rc" -eq 2 ] && printf '%s' "$out" | grep -q "bad --name"; then
    ok "bare '..' name rejected (rc=2)"
else
    bad "bare '..' name not rejected (rc=$rc)" "$out"
fi
out="$(bash "$LINK_SH" --root "$B" --name '9bad' 2>&1)"; rc=$?
if [ "$rc" -eq 2 ] && printf '%s' "$out" | grep -q "bad --name"; then
    ok "digit-leading name rejected (rc=2)"
else
    bad "digit-leading name not rejected (rc=$rc)" "$out"
fi
# Single-character names are valid (the old glob required at least two chars).
printf 'r999-9.9.9-sky1-ncz-20260101' > "$B/assets/kernel/s.release"
out="$(NCZ_KERNEL_STAGING_DIR="$B/pool" bash "$LINK_SH" --root "$B" --name s 2>&1)"; rc=$?
if [ "$rc" -eq 0 ] && [ "$(readlink "$B/assets/kernel/s")" = "$B/pool/r999-9.9.9-sky1-ncz-20260101" ]; then
    ok "single-character name accepted and linked"
else
    bad "single-character name wrong (rc=$rc)" "$out"
fi

echo "== option arity (no infinite loop on a value-less option) =="
out="$(timeout 10 bash "$LINK_SH" --root "$B" --name 2>&1)"; rc=$?
if [ "$rc" -eq 2 ]; then
    ok "value-less --name exits 2 instead of looping"
else
    bad "value-less --name wrong (rc=$rc, want 2; 124 means it hung)" "$out"
fi
out="$(timeout 10 bash "$LINK_SH" --root 2>&1)"; rc=$?
if [ "$rc" -eq 2 ]; then
    ok "value-less --root exits 2 instead of looping"
else
    bad "value-less --root wrong (rc=$rc, want 2; 124 means it hung)" "$out"
fi

echo "== --help prints only the header comment =="
out="$(bash "$LINK_SH" --help 2>&1)"; rc=$?
if [ "$rc" -eq 0 ] && printf '%s' "$out" | grep -q "Usage:" \
    && ! printf '%s' "$out" | grep -q "set -uo pipefail"; then
    ok "--help stops at the end of the header comment (no executable code)"
else
    bad "--help leaks executable code or is missing the header (rc=$rc)" "$out"
fi

echo "== actual link creation =="
B="$W/mklink"; mktree "$B" "r304-7.4.0-rc4-sky1-ncz-20261123"
mkdir -p "$B/pool/r999-9.9.9-sky1-ncz-20260101"
out="$(NCZ_KERNEL_STAGING_DIR="$B/pool" bash "$ROOT/build/link-kernel-mainline.sh" --root "$B" --name stable 2>&1)"; rc=$?
if [ "$rc" -eq 0 ] && [ -L "$B/assets/kernel/stable" ] && [ "$(readlink "$B/assets/kernel/stable")" = "$B/pool/r999-9.9.9-sky1-ncz-20260101" ]; then
    ok "stable link created -> pool release (rc=$rc)"
else
    bad "stable link not created correctly (rc=$rc)" "$out"
fi

echo "== registry override applies only to mainline =="
B="$W/regonly"; mktree "$B" "r304-7.4.0-rc4-sky1-ncz-20261123"
mkdir -p "$B/pool/r999-9.9.9-sky1-ncz-20260101" "$B/pool/r777-9.9.8-sky1-ncz-20260102"
out="$(NCZ_KERNEL_STAGING_DIR="$B/pool" NCZ_KERNEL_RELEASE="r777-9.9.8-sky1-ncz-20260102" bash "$ROOT/build/link-kernel-mainline.sh" --root "$B" --name stable --check 2>&1)"; rc=$?
if [ "$rc" -eq 0 ] && printf '%s' "$out" | grep -q "assets/kernel/stable -> $B/pool/r999-9.9.9-sky1-ncz-20260101"; then
    ok "NCZ_KERNEL_RELEASE does not override the stable link (rc=$rc)"
else
    bad "registry override leaked into the stable link (rc=$rc)" "$out"
fi

echo "== gitignore and squashfs coverage =="
if grep -q "^/assets/kernel/stable$" "$ROOT/.gitignore"; then
    ok ".gitignore excludes /assets/kernel/stable"
else
    bad ".gitignore missing /assets/kernel/stable"
fi
if grep -q '_ka/stable' "$ROOT/build/build-squashfs-layers.sh"; then
    ok "build-squashfs-layers.sh removes the stable link from the base copy"
else
    bad "build-squashfs-layers.sh does not handle the stable link"
fi

echo "RESULT: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
