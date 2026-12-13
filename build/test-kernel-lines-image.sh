#!/bin/bash
# Contract-level tests for image kernel resolution and amd64 pin enforcement.
#
# Coverage:
#   * KERNEL-LINES accessor selection (desktop/server/installer/recovery)
#   * stage-amd64-kernel.sh stable, next, and all (both lines)
#   * default strict mode (NCZ_KL_STRICT unset) rejects a PENDING pin
#     (fixture contract copy -- the committed pins are real)
#   * source resolution honours NCZ_AMD64_<LINE>_SRC and the shared pool ($SHARED);
#     a missing pool entry fails with an actionable error (no developer-local path)
#   * manifest sha lookup filters on name AND version AND arch: a multi-version
#     ledger must not leak another version's hash into the pin
#   * a missing manifest row is refused
#   * KVER/PKGVERSION sidecars are written for each staged line
#   * NCZ_KL_STRICT=1 ncz_kl_pkg refuses a PENDING package version
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
# shellcheck source=/dev/null
source "$ROOT/build/lib/kernel-lines.sh"
PASS=0; FAIL=0
ok() { PASS=$((PASS + 1)); printf 'ok   %s\n' "$*"; }
bad() { FAIL=$((FAIL + 1)); printf 'FAIL %s\n' "$*"; }
expect() { local want="$1" got="$2" label="$3"; if [ "$got" = "$want" ]; then ok "$label"; else bad "$label (wanted $want got $got)"; fi; }

expect "$(ncz_kl_kver next amd64)" "$(ncz_kl_default_kver desktop amd64)" "desktop selects next line"
expect "$(ncz_kl_kver stable amd64)" "$(ncz_kl_default_kver server amd64)" "server selects stable line"
expect "$(ncz_kl_kver stable amd64)" "$(ncz_kl_installer_kver amd64)" "installer selects stable line"
expect "$(ncz_kl_kver stable amd64)" "$(ncz_kl_recovery_kver amd64)" "recovery selects stable line"

# --- shared scratch (never a tmpfs): sources live under kernel-staging/<line> --
SCRATCH="$ROOT/build/.kernel-lines-image-test.$$"
mkdir -p "$SCRATCH/kernel-staging" "$SCRATCH/staged"
cleanup() { rm -rf "$SCRATCH"; }
trap cleanup EXIT

KS="$SCRATCH/kernel-staging"
# Source dirs in the shared pool layout ($SHARED/<line>).
mkdir -p "$KS/stable" "$KS/next"
KST="$(ncz_kl_kver stable amd64)"; PST="$(ncz_kl_pkg stable amd64)"
KNX="$(ncz_kl_kver next amd64)"; PNX="$(ncz_kl_pkg next amd64)"
printf 'img-stable\n' > "$KS/stable/linux-image-${KST}_${PST}_amd64.deb"
printf 'hdr-stable\n' > "$KS/stable/linux-headers-${KST}_${PST}_amd64.deb"
printf 'img-next\n' > "$KS/next/linux-image-${KNX}_${PNX}_amd64.deb"
printf 'hdr-next\n' > "$KS/next/linux-headers-${KNX}_${PNX}_amd64.deb"
sha() { sha256sum "$1" | cut -d' ' -f1; }
S_IS=$(sha "$KS/stable/linux-image-${KST}_${PST}_amd64.deb")
S_HS=$(sha "$KS/stable/linux-headers-${KST}_${PST}_amd64.deb")
N_IS=$(sha "$KS/next/linux-image-${KNX}_${PNX}_amd64.deb")
N_HS=$(sha "$KS/next/linux-headers-${KNX}_${PNX}_amd64.deb")

# Manifest with MULTIPLE versions of the same package name (a same-name rebuild
# of the stable line) -- the lookup must pick the row whose version+arch match.
MANIFEST="$SCRATCH/manifest.tsv"
printf 'linux-image-%s\t%s\tamd64\t%s\n' "$KST" "$PST" "$S_IS" > "$MANIFEST"
printf 'linux-image-%s\t%s-old\tamd64\t%s\n' "$KST" "$S_HS" >> "$MANIFEST"   # same name, different version
printf 'linux-headers-%s\t%s\tamd64\t%s\n' "$KST" "$PST" "$S_HS" >> "$MANIFEST"
printf 'linux-headers-%s\t%s-old\tamd64\t%s\n' "$KST" "$S_IS" >> "$MANIFEST"
printf 'linux-image-%s\t%s\tamd64\t%s\n' "$KNX" "$PNX" "$N_IS" >> "$MANIFEST"
printf 'linux-headers-%s\t%s\tamd64\t%s\n' "$KNX" "$PNX" "$N_HS" >> "$MANIFEST"

# NCZ_KL_STRICT=0 keeps the amd64 staging contract test independent of the
# arm64 pin state (the committed arm64 PKG pins are real now; the PENDING
# refusal cases below run against a fixture contract copy).
STAGE_ENV=(NCZ_KL_STRICT=0 NCZ_YOCTO_SHARED_DIR="$SCRATCH" NCZ_AMD64_MANIFEST="$MANIFEST" NCZ_AMD64_STAGE_ROOT="$SCRATCH/staged")

echo "--- stable line: pool dir, correct pin, sidecars ---"
if env "${STAGE_ENV[@]}" bash "$ROOT/build/stage-amd64-kernel.sh" stable >"$SCRATCH/stable.log" 2>&1; then
    d="$SCRATCH/staged/amd64-stable"
    if [ "$(tr -d '[:space:]' <"$d/KVER")" = "$KST" ] \
        && [ "$(tr -d '[:space:]' <"$d/PKGVERSION")" = "$PST" ] \
        && [ "$(cat "$d/linux-image-${KST}_${PST}_amd64.deb")" = "img-stable" ] \
        && [ "$(cat "$d/linux-headers-${KST}_${PST}_amd64.deb")" = "hdr-stable" ]; then
        ok "stable line stages the pool build with correct KVER/PKGVERSION sidecars"
    else
        bad "stable line staged wrong contents or sidecars"
    fi
else
    bad "stable line staging failed: $(tail -1 "$SCRATCH/stable.log")"
fi

echo "--- all: both lines stage together, each with its own pin ---"
rm -rf "$SCRATCH/staged"
if env "${STAGE_ENV[@]}" bash "$ROOT/build/stage-amd64-kernel.sh" all >"$SCRATCH/all.log" 2>&1; then
    ds="$SCRATCH/staged/amd64-stable"; dn="$SCRATCH/staged/amd64-next"
    if [ "$(tr -d '[:space:]' <"$ds/KVER")" = "$KST" ] && [ "$(tr -d '[:space:]' <"$dn/KVER")" = "$KNX" ] \
        && [ "$(tr -d '[:space:]' <"$ds/PKGVERSION")" = "$PST" ] && [ "$(tr -d '[:space:]' <"$dn/PKGVERSION")" = "$PNX" ] \
        && [ "$(cat "$dn/linux-image-${KNX}_${PNX}_amd64.deb")" = "img-next" ] \
        && [ "$(cat "$dn/linux-headers-${KNX}_${PNX}_amd64.deb")" = "hdr-next" ]; then
        ok "all stages both lines with their own KVER/PKGVERSION sidecars"
    else
        bad "all did not stage both lines correctly"
    fi
else
    bad "all staging failed: $(tail -1 "$SCRATCH/all.log")"
fi

echo "--- name-only hash match is refused (version+arch filter is enforced) ---"
# Same package name, wrong version, correct hash: a $1-only awk lookup would pin
# the *-old rows and stage garbage. The files are named after the pinned pair
# (so the pair check passes) but carry the swapped bytes of the pool build,
# i.e. the image bytes match the headers row (version $PST-old) and vice versa.
WRONG="$SCRATCH/wrong/src"
mkdir -p "$WRONG"
cp "$KS/stable/linux-headers-${KST}_${PST}_amd64.deb" "$WRONG/linux-image-${KST}_${PST}_amd64.deb"
cp "$KS/stable/linux-image-${KST}_${PST}_amd64.deb" "$WRONG/linux-headers-${KST}_${PST}_amd64.deb"
if NCZ_KL_STRICT=0 NCZ_YOCTO_SHARED_DIR="$SCRATCH" NCZ_AMD64_STABLE_SRC="$WRONG" \
    NCZ_AMD64_MANIFEST="$MANIFEST" NCZ_AMD64_STAGE_ROOT="$SCRATCH/staged" \
    bash "$ROOT/build/stage-amd64-kernel.sh" stable >"$SCRATCH/wrongver.log" 2>&1; then
    bad "wrong-version artifact (name-only match) was staged"
else
    if grep -q 'sha256 mismatch' "$SCRATCH/wrongver.log"; then ok "wrong-version artifact is refused by the name+version+arch pin"; else bad "wrong-version refusal is not actionable"; fi
fi

echo "--- NCZ_AMD64_<LINE>_SRC override is honoured ---"
OVR="$SCRATCH/override"
mkdir -p "$OVR"
printf 'img-override\n' > "$OVR/linux-image-${KST}_${PST}_amd64.deb"
printf 'hdr-override\n' > "$OVR/linux-headers-${KST}_${PST}_amd64.deb"
O_IS=$(sha "$OVR/linux-image-${KST}_${PST}_amd64.deb")
O_HS=$(sha "$OVR/linux-headers-${KST}_${PST}_amd64.deb")
MAN2="$SCRATCH/manifest-override.tsv"
printf 'linux-image-%s\t%s\tamd64\t%s\n' "$KST" "$PST" "$O_IS" > "$MAN2"
printf 'linux-headers-%s\t%s\tamd64\t%s\n' "$KST" "$PST" "$O_HS" >> "$MAN2"
if NCZ_KL_STRICT=0 NCZ_YOCTO_SHARED_DIR="$SCRATCH" NCZ_AMD64_STABLE_SRC="$OVR" \
    NCZ_AMD64_MANIFEST="$MAN2" NCZ_AMD64_STAGE_ROOT="$SCRATCH/staged" \
    bash "$ROOT/build/stage-amd64-kernel.sh" stable >"$SCRATCH/override.log" 2>&1; then
    if [ "$(cat "$SCRATCH/staged/amd64-stable/linux-image-${KST}_${PST}_amd64.deb")" = "img-override" ]; then
        ok "NCZ_AMD64_STABLE_SRC override is used for the stable line"
    else
        bad "override source was ignored"
    fi
else
    bad "override source staging failed: $(tail -1 "$SCRATCH/override.log")"
fi

echo "--- missing pool entry for one line fails with an actionable error ---"
rm -rf "$SCRATCH/no-next"
mkdir -p "$SCRATCH/no-next/kernel-staging/stable"
cp "$KS/stable/"*.deb "$SCRATCH/no-next/kernel-staging/stable/"
if NCZ_KL_STRICT=0 NCZ_YOCTO_SHARED_DIR="$SCRATCH/no-next" NCZ_AMD64_MANIFEST="$MANIFEST" \
    NCZ_AMD64_STAGE_ROOT="$SCRATCH/staged" \
    bash "$ROOT/build/stage-amd64-kernel.sh" all >"$SCRATCH/no-next.log" 2>&1; then
    bad "all succeeded despite a missing next pool dir"
else
    if grep -q 'missing pinned amd64 next source directory' "$SCRATCH/no-next.log" \
        && grep -q '\$SHARED/amd64-next\|kernel-staging/amd64-next\|amd64-next' "$SCRATCH/no-next.log" \
        && ! grep -q 'projects/t2-kernel-stage' "$SCRATCH/no-next.log"; then
        ok "missing pool entry fails with a clear shared-pool error (no developer-local path)"
    else
        bad "missing pool entry error is not actionable: $(tail -2 "$SCRATCH/no-next.log")"
    fi
fi

echo "--- missing-from-manifest deb is refused ---"
MAN3="$SCRATCH/manifest-missing.tsv"
cp "$MANIFEST" "$MAN3"
# drop the headers row for the stable line
grep -v "^linux-headers-${KST}" "$MAN3" > "$MAN3.tmp" && mv "$MAN3.tmp" "$MAN3"
if NCZ_KL_STRICT=0 NCZ_YOCTO_SHARED_DIR="$SCRATCH" NCZ_AMD64_MANIFEST="$MAN3" \
    NCZ_AMD64_STAGE_ROOT="$SCRATCH/staged" \
    bash "$ROOT/build/stage-amd64-kernel.sh" stable >"$SCRATCH/nomanifest.log" 2>&1; then
    bad "missing manifest row was accepted"
else
    if grep -q 'missing manifest pin' "$SCRATCH/nomanifest.log"; then ok "missing manifest row is refused"; else bad "missing-manifest error is not actionable"; fi
fi

echo "--- default strict mode (NCZ_KL_STRICT unset) rejects a PENDING pin ---"
# The committed contract now pins REAL package versions on every line (the
# kernels are staged and gated). The PENDING refusal is proven against a
# fixture copy of the contract with one line still PENDING.
PENDING_LINES="$SCRATCH/kernel-lines-pending"
sed 's/^PKG_stable_arm64=.*/PKG_stable_arm64=PENDING/' "$ROOT/assets/kernel/KERNEL-LINES" > "$PENDING_LINES"
strict_out="$SCRATCH/strict.log"
if NCZ_KERNEL_LINES_FILE="$PENDING_LINES" NCZ_KL_STRICT=1 ncz_kl_pkg stable arm64 >"$strict_out" 2>&1; then
    bad "strict mode rejects a PENDING Sky1 package pin"
else
    if grep -q 'PENDING' "$strict_out"; then ok "strict mode rejects PENDING"; else bad "strict PENDING error is actionable"; fi
fi
# The default strict mode lives inside the script (NCZ_KL_STRICT:-1): run
# stage-amd64-kernel.sh with NCZ_KL_STRICT unset against the PENDING fixture
# and it must refuse before staging anything.
strict_default_out="$SCRATCH/strict-default.log"
env -u NCZ_KL_STRICT NCZ_KERNEL_LINES_FILE="$PENDING_LINES" NCZ_YOCTO_SHARED_DIR="$SCRATCH" \
    bash "$ROOT/build/stage-amd64-kernel.sh" all >"$strict_default_out" 2>&1 && bad "default strict mode (script default) rejects PENDING" \
    || { if grep -q 'PENDING' "$strict_default_out"; then ok "script default NCZ_KL_STRICT=1 rejects a PENDING arm64 package"; else bad "script-default strict error is not actionable"; fi; }

echo "kernel-lines-image: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
