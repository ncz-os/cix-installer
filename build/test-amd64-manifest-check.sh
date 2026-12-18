#!/bin/bash
# test-amd64-manifest-check.sh -- build/check-amd64-manifest.sh must validate
# the TWO-line amd64 staging pool (stable + next, one image + one headers deb
# per KERNEL-LINES line) and fail closed when any part is missing or drifted.
#
# Covers the two-line rewrite of the check (the one-kernel "exactly 1 image +
# 1 headers" pool assertion found 0/0 once staging moved to per-line dirs):
#   * both lines staged with ledger-matching hashes -> PASS
#   * one deb missing from either line -> clear per-line failure
#   * nothing staged yet -> BLOCKED (exit 2), never a silent pass
#   * swapped/corrupt deb bytes -> sha256 drift failure
#   * sidecar / manifest version drift -> coherence failure
#   * missing ledger row -> incomplete-rows failure
#   * duplicate ledger rows: identical hashes collapse (parallel jobs append
#     the same row), conflicting hashes fail closed
#
# Run: bash build/test-amd64-manifest-check.sh     Exit 0 = all cases pass.
set -uo pipefail
HERE="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
REPO="$(cd "$HERE/.." && pwd)"
# shellcheck source=lib/kernel-lines.sh
source "$REPO/build/lib/kernel-lines.sh"

# Scratch lives inside the repo (never a tmpfs); cleaned on exit.
W="$REPO/build/.amd64-manifest-check-test.$$"
mkdir -p "$W"
trap 'rm -rf "$W"' EXIT
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); echo "  PASS  $1"; }
bad() { FAIL=$((FAIL+1)); echo "  FAIL  $1"; [ -n "${2:-}" ] && printf '%s\n' "$2" | sed 's/^/        /'; }

KST="$(ncz_kl_kver stable amd64)"; PST="$(ncz_kl_pkg stable amd64)"
KNX="$(ncz_kl_kver next amd64)";   PNX="$(ncz_kl_pkg next amd64)"
sha() { sha256sum "$1" | cut -d' ' -f1; }

# mkfixture <dir>: a minimal repo carrying the check, the contract library,
# the real KERNEL-LINES, a stable manifest derived from the contract, both
# staged lines (fake deb bytes, hashes computed -- never invented) and a
# ledger pinning exactly those bytes.
mkfixture() {
    local r="$1" line kver pkgv d
    mkdir -p "$r/build/lib" "$r/assets/kernel" "$r/manifests"
    cp "$REPO/build/check-amd64-manifest.sh" "$r/build/"
    cp "$REPO/build/lib/kernel-lines.sh" "$r/build/lib/"
    cp "$REPO/assets/kernel/KERNEL-LINES" "$r/assets/kernel/"
    python3 - "$r/assets/kernel/amd64-stable-manifest.json" "$KST" "$PST" <<'PY'
import json, sys
out, k, p = sys.argv[1:]
json.dump({"schema": 2, "arch": "amd64", "line": "stable", "kver": k,
           "package_revision": p, "artifacts_status": "pending", "artifacts": {},
           "staging_pool_relative": ""}, open(out, "w"), indent=1)
PY
    : > "$r/manifests/ncz-packages.tsv"
    for line in stable next; do
        if [ "$line" = stable ]; then kver="$KST"; pkgv="$PST"; else kver="$KNX"; pkgv="$PNX"; fi
        d="$r/assets/kernel/amd64-$line"
        mkdir -p "$d"
        printf '%s\n' "$kver" > "$d/KVER"
        printf '%s\n' "$pkgv" > "$d/PKGVERSION"
        printf '%s-img\n' "$line" > "$d/linux-image-${kver}_${pkgv}_amd64.deb"
        printf '%s-hdr\n' "$line" > "$d/linux-headers-${kver}_${pkgv}_amd64.deb"
        printf 'linux-image-%s\t%s\tamd64\t%s\tbuild/stage-amd64-kernel.sh\tfixture\t%s line image\n' \
            "$kver" "$pkgv" "$(sha "$d/linux-image-${kver}_${pkgv}_amd64.deb")" "$line" >> "$r/manifests/ncz-packages.tsv"
        printf 'linux-headers-%s\t%s\tamd64\t%s\tbuild/stage-amd64-kernel.sh\tfixture\t%s line headers\n' \
            "$kver" "$pkgv" "$(sha "$d/linux-headers-${kver}_${pkgv}_amd64.deb")" "$line" >> "$r/manifests/ncz-packages.tsv"
    done
}
run_check() { bash "$1/build/check-amd64-manifest.sh" 2>&1; }

echo "=== both lines staged with ledger-matching hashes -> PASS ==="
r="$W/ok"; mkfixture "$r"
out=$(run_check "$r"); rc=$?
if [ "$rc" = 0 ] && printf '%s' "$out" | grep -q 'PASS'; then
    ok "two-line pool (2 image + 2 headers) passes"
else bad "two-line pool rejected (rc=$rc)" "$out"; fi

echo "=== one missing headers deb (next line) fails clearly ==="
r="$W/no-next-hdr"; mkfixture "$r"
rm "$r/assets/kernel/amd64-next/linux-headers-${KNX}_${PNX}_amd64.deb"
out=$(run_check "$r"); rc=$?
if [ "$rc" = 1 ] && printf '%s' "$out" | grep -q 'amd64-next pool must hold exactly 1 image + 1 headers deb (found 1 / 0)'; then
    ok "missing next headers deb refused with a per-line count error"
else bad "missing next headers deb not refused clearly (rc=$rc)" "$out"; fi

echo "=== one missing image deb (stable line) fails clearly ==="
r="$W/no-stable-img"; mkfixture "$r"
rm "$r/assets/kernel/amd64-stable/linux-image-${KST}_${PST}_amd64.deb"
out=$(run_check "$r"); rc=$?
if [ "$rc" = 1 ] && printf '%s' "$out" | grep -q 'amd64-stable pool must hold exactly 1 image + 1 headers deb (found 0 / 1)'; then
    ok "missing stable image deb refused with a per-line count error"
else bad "missing stable image deb not refused clearly (rc=$rc)" "$out"; fi

echo "=== a whole missing line (next never staged) fails clearly ==="
r="$W/no-next"; mkfixture "$r"
rm -rf "$r/assets/kernel/amd64-next"
out=$(run_check "$r"); rc=$?
if [ "$rc" = 1 ] && printf '%s' "$out" | grep -q 'amd64-next: missing KVER sidecar'; then
    ok "unstaged next line refused (stable alone is not a pass)"
else bad "unstaged next line not refused clearly (rc=$rc)" "$out"; fi

echo "=== nothing staged yet -> BLOCKED (exit 2), never a silent pass ==="
r="$W/blocked"; mkfixture "$r"
rm -f "$r/assets/kernel/amd64-stable/"*.deb "$r/assets/kernel/amd64-next/"*.deb
out=$(run_check "$r"); rc=$?
if [ "$rc" = 2 ] && printf '%s' "$out" | grep -q 'BLOCKED'; then
    ok "empty staging is BLOCKED with the staging instruction"
else bad "empty staging not BLOCKED (rc=$rc)" "$out"; fi

echo "=== corrupt deb bytes -> sha256 drift failure ==="
r="$W/drift"; mkfixture "$r"
printf 'tampered\n' > "$r/assets/kernel/amd64-stable/linux-image-${KST}_${PST}_amd64.deb"
out=$(run_check "$r"); rc=$?
if [ "$rc" = 1 ] && printf '%s' "$out" | grep -q 'sha256 drift'; then
    ok "swapped image bytes refused by the ledger hash"
else bad "sha256 drift not refused (rc=$rc)" "$out"; fi

echo "=== sidecar version drift -> coherence failure ==="
r="$W/sidecar"; mkfixture "$r"
printf '%s\n' "0.0.0-not-the-pin" > "$r/assets/kernel/amd64-next/PKGVERSION"
out=$(run_check "$r"); rc=$?
if [ "$rc" = 1 ] && printf '%s' "$out" | grep -q 'PKGVERSION'; then
    ok "drifted PKGVERSION sidecar refused against KERNEL-LINES"
else bad "sidecar drift not refused (rc=$rc)" "$out"; fi

echo "=== stable manifest drift -> coherence failure ==="
r="$W/manifest"; mkfixture "$r"
python3 - "$r/assets/kernel/amd64-stable-manifest.json" <<'PY'
import json, sys
p = sys.argv[1]
d = json.load(open(p)); d["package_revision"] = "0.0.0-not-the-pin"
json.dump(d, open(p, "w"))
PY
out=$(run_check "$r"); rc=$?
if [ "$rc" = 1 ] && printf '%s' "$out" | grep -q 'package_revision'; then
    ok "drifted stable manifest refused against KERNEL-LINES"
else bad "manifest drift not refused (rc=$rc)" "$out"; fi

echo "=== missing ledger row -> incomplete-rows failure ==="
r="$W/norow"; mkfixture "$r"
grep -v "^linux-headers-${KNX}	" "$r/manifests/ncz-packages.tsv" > "$r/manifests/ncz-packages.tsv.tmp" \
    && mv "$r/manifests/ncz-packages.tsv.tmp" "$r/manifests/ncz-packages.tsv"
out=$(run_check "$r"); rc=$?
if [ "$rc" = 1 ] && printf '%s' "$out" | grep -q 'tsv kernel rows incomplete'; then
    ok "missing next headers ledger row refused"
else bad "missing ledger row not refused (rc=$rc)" "$out"; fi

echo "=== identical duplicate ledger rows collapse (parallel-job appends) ==="
r="$W/dup"; mkfixture "$r"
cat "$r/manifests/ncz-packages.tsv" "$r/manifests/ncz-packages.tsv" > "$r/manifests/ncz-packages.tsv.tmp" \
    && mv "$r/manifests/ncz-packages.tsv.tmp" "$r/manifests/ncz-packages.tsv"
out=$(run_check "$r"); rc=$?
if [ "$rc" = 0 ]; then
    ok "identical duplicate rows still pass (one hash per name+version+arch)"
else bad "identical duplicate rows rejected (rc=$rc)" "$out"; fi

echo "=== conflicting duplicate ledger rows fail closed ==="
r="$W/conflict"; mkfixture "$r"
awk -F'\t' -v OFS='\t' 'NR==1 {$4="0000000000000000000000000000000000000000000000000000000000000000"} {print}' \
    "$r/manifests/ncz-packages.tsv" > "$r/manifests/ncz-packages.tsv.tmp"
cat "$r/manifests/ncz-packages.tsv.tmp" "$r/manifests/ncz-packages.tsv" > "$r/manifests/ncz-packages.tsv.new" \
    && mv "$r/manifests/ncz-packages.tsv.new" "$r/manifests/ncz-packages.tsv" && rm "$r/manifests/ncz-packages.tsv.tmp"
out=$(run_check "$r"); rc=$?
if [ "$rc" = 1 ] && printf '%s' "$out" | grep -q 'ledger disagrees with itself'; then
    ok "conflicting hashes for one name+version+arch refused"
else bad "conflicting duplicate rows not refused (rc=$rc)" "$out"; fi

PNX="${KNX}+r1"
r="$W/plus-r"; mkfixture "$r"
sed "s/^PKG_next_amd64=.*/PKG_next_amd64=${PNX}/" "$r/assets/kernel/KERNEL-LINES" > "$r/lines.new"
mv "$r/lines.new" "$r/assets/kernel/KERNEL-LINES"
out=$(run_check "$r"); rc=$?
[ "$rc" = 0 ] && ok "plus-r filenames and ledger rows pass" || bad "plus-r manifest check (rc=$rc)" "$out"

echo
echo "=== amd64-manifest-check: PASS=$PASS FAIL=$FAIL ==="
[ "$FAIL" = 0 ]