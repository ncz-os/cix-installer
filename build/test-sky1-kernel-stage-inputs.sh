#!/bin/bash
# shellcheck disable=SC1091
# test-sky1-kernel-stage-inputs.sh -- build/build-image.sh's arm64 stage-inputs
# hook (ncz_stage_sky1_kernels) must verify BOTH versioned Sky1 image/header
# deb pairs (stable + next, pinned by assets/kernel/KERNEL-LINES PKG_* rows)
# in the pool the offline mirror reads (build/build-vendor-mirror.sh publishes
# $KERNEL_DEBS, default build/kernel-debs), and FAIL CLOSED when a pair is
# absent, drifted, or still PENDING. The base stub returned 0 unconditionally,
# so a pool missing a line silently shipped a single-kernel image.
#
# Sandboxed: fake debs + a fixture ledger (sha256 of the fake contents); no
# network, no root, no real kernel artifacts. Contract values are asked of
# build/lib/kernel-lines.sh, never hardcoded.
#
# Run: bash build/test-sky1-kernel-stage-inputs.sh   Exit 0 = all cases pass.
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
BI="$ROOT/build/build-image.sh"
[ -f "$BI" ] || { echo "FAIL: $BI missing"; exit 1; }
# shellcheck source=build/lib/kernel-lines.sh
. "$ROOT/build/lib/kernel-lines.sh"
S_STABLE="$(ncz_kl_kver stable arm64)"; S_NEXT="$(ncz_kl_kver next arm64)"
P_STABLE="$(ncz_kl_pkg stable arm64)";  P_NEXT="$(ncz_kl_pkg next arm64)"

W_BASE="${TMPDIR:-$ROOT/.scratch}"
mkdir -p "$W_BASE"
W="$(mktemp -d "$W_BASE/test-sky1-stage.XXXXXX")"; trap 'rm -rf "$W"; rmdir "$W_BASE" 2>/dev/null; true' EXIT
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); echo "  PASS  $1"; }
bad() { FAIL=$((FAIL+1)); echo "  FAIL  $1"; [ -n "${2:-}" ] && printf '%s\n' "$2" | sed 's/^/        /'; }

# Extract ONLY the hook from build-image.sh (it is defined inside
# stage_stage_inputs, indented 4 spaces) and load it standalone.
sed -n '/^    ncz_stage_sky1_kernels() {/,/^    }/p' "$BI" > "$W/hook.sh"
if grep -q 'ncz_stage_sky1_kernels()' "$W/hook.sh"; then
    ok "ncz_stage_sky1_kernels extracted from build-image.sh"
else
    bad "ncz_stage_sky1_kernels not found in build-image.sh"; echo "RESULT: $PASS passed, $FAIL failed"; exit 1
fi
# shellcheck disable=SC1090
. "$W/hook.sh"

# mkpool <box>: fake debs for all four pinned packages + a matching ledger.
mkpool() {
    local b="$1" line kind kver pkg deb v
    mkdir -p "$b/pool"
    : > "$b/ledger.tsv"
    for line in stable next; do
        v="S_${line^^}"; kver="${!v}"
        v="P_${line^^}"; pkg="${!v}"
        for kind in linux-image linux-headers; do
            deb="$b/pool/${kind}-${kver}_${pkg}_arm64.deb"
            printf 'fake %s %s %s\n' "$kind" "$kver" "$pkg" > "$deb"
            printf '%s-%s\t%s\tarm64\t%s\tfixture\n' "$kind" "$kver" "$pkg" \
                "$(sha256sum "$deb" | cut -d' ' -f1)" >> "$b/ledger.tsv"
        done
    done
}
# run_hook <box> -> rc; the hook reads KERNEL_DEBS / NCZ_SKY1_MANIFEST.
run_hook() {
    local b="$1"
    (
        export KERNEL_DEBS="$b/pool" NCZ_SKY1_MANIFEST="$b/ledger.tsv"
        ncz_stage_sky1_kernels
    ) > "$b/out" 2>&1
}

echo "== the good pool =="
B="$W/good"; mkpool "$B"
if run_hook "$B"; then
    ok "both versioned Sky1 pairs present + ledger-matched pass"
else
    bad "a complete pinned pool was refused" "$(cat "$B/out")"
fi

echo "== fail closed: absent / drifted pairs =="
B="$W/missing"; mkpool "$B"
rm "$B/pool/linux-headers-${S_NEXT}_${P_NEXT}_arm64.deb"
rc=0; run_hook "$B" || rc=$?
if [ "$rc" -ne 0 ] && grep -q "missing.*linux-headers-${S_NEXT}_${P_NEXT}_arm64.deb" "$B/out"; then
    ok "missing next headers pair fails closed naming the deb"
else
    bad "missing next headers did not fail closed (rc=$rc)" "$(cat "$B/out")"
fi

B="$W/empty"; mkdir -p "$B/pool"; : > "$B/ledger.tsv"
rc=0; run_hook "$B" || rc=$?
if [ "$rc" -ne 0 ] && grep -q "missing" "$B/out"; then
    ok "empty kernel-debs pool fails closed (base stub returned 0)"
else
    bad "empty pool passed the hook (rc=$rc)" "$(cat "$B/out")"
fi

B="$W/drift"; mkpool "$B"
printf 'tampered\n' >> "$B/pool/linux-image-${S_STABLE}_${P_STABLE}_arm64.deb"
rc=0; run_hook "$B" || rc=$?
if [ "$rc" -ne 0 ] && grep -q "sha256 mismatch" "$B/out"; then
    ok "sha256 drift against the ledger fails closed"
else
    bad "sha256 drift was not refused (rc=$rc)" "$(cat "$B/out")"
fi

B="$W/noledger"; mkpool "$B"; rm "$B/ledger.tsv"
rc=0; run_hook "$B" || rc=$?
if [ "$rc" -ne 0 ] && grep -q "ledger" "$B/out"; then
    ok "missing package ledger fails closed"
else
    bad "missing ledger was not refused (rc=$rc)" "$(cat "$B/out")"
fi

echo "== fail closed: PENDING pin =="
B="$W/pending"; mkpool "$B"
sed 's/^PKG_next_arm64=.*/PKG_next_arm64=PENDING/' "$ROOT/assets/kernel/KERNEL-LINES" > "$B/KERNEL-LINES"
rc=0
(
    export NCZ_KERNEL_LINES_FILE="$B/KERNEL-LINES" NCZ_KL_STRICT=0
    run_hook "$B"
) || rc=$?
if [ "$rc" -ne 0 ] && grep -q "PENDING" "$B/out"; then
    ok "PENDING PKG_next_arm64 fails closed with a clear message"
else
    bad "PENDING pin was not refused (rc=$rc)" "$(cat "$B/out")"
fi

echo ""
echo "test-sky1-kernel-stage-inputs: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]