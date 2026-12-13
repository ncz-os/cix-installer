#!/bin/bash
# test-sky1-installer-inputs.sh -- the Sky1 installer kernel inputs under the
# two-kernel-line contract: the installer boots INSTALLER_LINE on every image
# and flavour, and only KVER-verified staged assets may feed the initrd/ESP.
#
# Executes the REAL ncz_sky1_installer_assets / ncz_sky1_modules_kvers
# functions extracted verbatim from build/build-installer-image.sh against
# fixture asset trees (no network, nothing outside the sandbox):
#   * the dedicated sky1-installer pointer wins when its KVER matches;
#   * a stale pointer whose KVER does NOT match the contract is never used
#     (the 2026-09-29 misdirected-mainline incident class);
#   * per-line pointer and dated-dir fallbacks resolve;
#   * the operator override is KVER-verified too — it cannot skip the pin;
#   * the modules tarball must carry exactly the installer KVER;
#   * no matching assets -> hard failure, never a silent guess;
#   * control: flipping INSTALLER_LINE in a fixture contract moves the
#     resolution to the other line (the resolver follows the contract).
#
# Usage: bash build/test-sky1-installer-inputs.sh
# Scratch lives under the checkout's gitignored .test-tmp/ (never /tmp).
set -uo pipefail
ROOT="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/.." && pwd)"
PASS=0; FAIL=0
ok()  { PASS=$((PASS + 1)); printf 'ok   %s\n' "$1"; }
bad() { FAIL=$((FAIL + 1)); printf 'FAIL %s\n' "$1" >&2; }

mkdir -p "$ROOT/.test-tmp"
W="$(mktemp -d "$ROOT/.test-tmp/sky1-inst-inputs.XXXXXX")"
trap 'rm -rf "$W"' EXIT

# shellcheck source=lib/kernel-lines.sh
. "$ROOT/build/lib/kernel-lines.sh"
KV_STABLE="$(ncz_kl_kver stable arm64)"
KV_NEXT="$(ncz_kl_kver next arm64)"
INSTALLER_KV="$(ncz_kl_installer_kver arm64)"
[ -n "$KV_STABLE" ] && [ -n "$KV_NEXT" ] && [ -n "$INSTALLER_KV" ] \
    || { bad "contract incomplete"; exit 1; }

# Load the REAL resolver + modules gate from the build script: extract the
# two function definitions into a scratch file and source it (the repo's
# extract-and-run convention, see test-component-selection.sh) — no eval.
SRC="${NCZ_INSTALLER_SCRIPT:-$ROOT/build/build-installer-image.sh}"
FN="$W/resolver-fn.sh"
sed -n '/^ncz_sky1_installer_assets() {/,/^}/p;/^ncz_sky1_modules_kvers() {/,/^}/p' "$SRC" > "$FN"
# shellcheck source=/dev/null
. "$FN"
declare -F ncz_sky1_installer_assets >/dev/null && ok "resolver extracted from build-installer-image.sh" \
    || { bad "cannot extract ncz_sky1_installer_assets"; exit 1; }
declare -F ncz_sky1_modules_kvers >/dev/null && ok "modules gate extracted from build-installer-image.sh" \
    || { bad "cannot extract ncz_sky1_modules_kvers"; exit 1; }

# fixture assets: <dir> <kver> — KVER sidecar + Image + a real modules tarball
assets() {
    local d="$1" k="$2" t
    mkdir -p "$d"
    printf '%s\n' "$k" > "$d/KVER"
    printf 'IMAGE-%s\n' "$k" > "$d/Image-cixmini.bin"
    t="$W/tarmod"; rm -rf "$t"; mkdir -p "$t/lib/modules/$k/kernel"
    printf 'module\n' > "$t/lib/modules/$k/kernel/dummy.ko"
    tar -C "$t" -czf "$d/modules-cixmini.tgz" "lib/modules/$k"
}
check() { # check <name> <want> <got>
    if [ "$2" = "$3" ]; then ok "$1"; else bad "$1: want [$2] got [$3]"; fi
}

# --- 1. dedicated installer pointer, KVER matches -----------------------------------------
R="$W/r1"; mkdir -p "$R/assets/kernel"
assets "$R/assets/kernel/sky1-installer" "$INSTALLER_KV"
got=$(ROOT="$R" ncz_sky1_installer_assets "$INSTALLER_KV")
check "installer pointer with matching KVER is picked" "$R/assets/kernel/sky1-installer" "$got"
check "modules tarball carries exactly the installer KVER" "$INSTALLER_KV" \
    "$(ncz_sky1_modules_kvers "$R/assets/kernel/sky1-installer/modules-cixmini.tgz")"

# --- 2. negative: stale pointer with the WRONG KVER is never used ---------------------------
R="$W/r2"; mkdir -p "$R/assets/kernel"
assets "$R/assets/kernel/sky1-installer" "$KV_NEXT"     # wrong line for INSTALLER_LINE=stable
assets "$R/assets/kernel/mainline" "$KV_NEXT"           # legacy pointer, also wrong
got=$(ROOT="$R" ncz_sky1_installer_assets "$INSTALLER_KV") && rc=0 || rc=1
check "mismatched KVER pointers are rejected (rc)" 1 "$rc"
check "mismatched KVER pointers yield no directory" "" "$got"

# --- 3. stale mainline skipped, dated dir for the right KVER resolves -----------------------
R="$W/r3"; mkdir -p "$R/assets/kernel"
assets "$R/assets/kernel/mainline" "$KV_NEXT"
assets "$R/assets/kernel/r900-$INSTALLER_KV-20261120" "$INSTALLER_KV"
got=$(ROOT="$R" ncz_sky1_installer_assets "$INSTALLER_KV")
check "dated dir for the contract KVER resolves past a stale mainline" \
    "$R/assets/kernel/r900-$INSTALLER_KV-20261120/" "$got"

# --- 3b. determinism: several dated stagings of the same KVER -> newest first ----------------
R="$W/r3b"; mkdir -p "$R/assets/kernel"
assets "$R/assets/kernel/r900-$INSTALLER_KV-20261120" "$INSTALLER_KV"
assets "$R/assets/kernel/r901-$INSTALLER_KV-20261121" "$INSTALLER_KV"
assets "$R/assets/kernel/r899-$INSTALLER_KV-20261119" "$INSTALLER_KV"
got=$(ROOT="$R" ncz_sky1_installer_assets "$INSTALLER_KV")
check "newest dated staging wins deterministically" "$R/assets/kernel/r901-$INSTALLER_KV-20261121/" "$got"
got2=$(ROOT="$R" ncz_sky1_installer_assets "$INSTALLER_KV")
check "resolution is repeatable" "$got" "$got2"

# --- 4. per-line pointer resolves -------------------------------------------------------------
R="$W/r4"; mkdir -p "$R/assets/kernel"
assets "$R/assets/kernel/sky1-stable" "$INSTALLER_KV"
got=$(ROOT="$R" ncz_sky1_installer_assets "$INSTALLER_KV")
check "per-line pointer sky1-stable resolves" "$R/assets/kernel/sky1-stable" "$got"

# --- 4b. the line link link-kernel-mainline.sh makes (assets/kernel/stable) resolves -----------
# Stage 09 of the first arm64 run died with "no staged Sky1 kernel assets": only the stable and
# mainline links exist in a build tree, nothing creates sky1-<line>.
R="$W/r4b"; mkdir -p "$R/assets/kernel"
assets "$R/assets/kernel/stable" "$INSTALLER_KV"
assets "$R/assets/kernel/mainline" "$KV_NEXT"
got=$(ROOT="$R" ncz_sky1_installer_assets "$INSTALLER_KV")
check "stable line link resolves with only stable+mainline links" "$R/assets/kernel/stable" "$got"
R="$W/r4c"; mkdir -p "$R/assets/kernel"
assets "$R/assets/kernel/stable" "$KV_NEXT"          # stable link on the wrong KVER
got=$(ROOT="$R" ncz_sky1_installer_assets "$INSTALLER_KV") && rc=0 || rc=1
check "a stable link with the wrong KVER is rejected (rc)" 1 "$rc"

# --- 5. negative: the operator override cannot skip the KVER pin ---------------------------
R="$W/r5"; mkdir -p "$R/assets/kernel"
assets "$R/override" "$KV_NEXT"                          # wrong KVER
assets "$R/assets/kernel/sky1-installer" "$INSTALLER_KV"
got=$(ROOT="$R" NCZ_SKY1_INSTALLER_KERNEL_DIR="$R/override" ncz_sky1_installer_assets "$INSTALLER_KV")
check "override with wrong KVER falls through to the verified pointer" "$R/assets/kernel/sky1-installer" "$got"
# The fall-through result must actually carry the installer KVER — the wrong-KVER
# override was rejected, not merely deprioritized.
check "override fall-through result carries the installer KVER" "$INSTALLER_KV" \
    "$(tr -d '[:space:]' < "$got/KVER")"
assets "$R/override-ok" "$INSTALLER_KV"
got=$(ROOT="$R" NCZ_SKY1_INSTALLER_KERNEL_DIR="$R/override-ok" ncz_sky1_installer_assets "$INSTALLER_KV")
check "override with matching KVER is honoured" "$R/override-ok" "$got"
# Strongest form: a mismatched override as the ONLY candidate must FAIL, never be
# used — the operator cannot point the installer at a different kernel line.
R="$W/r5only"; mkdir -p "$R/assets/kernel"
assets "$R/override-bad" "$KV_NEXT"
got=$(ROOT="$R" NCZ_SKY1_INSTALLER_KERNEL_DIR="$R/override-bad" ncz_sky1_installer_assets "$INSTALLER_KV") && rc=0 || rc=1
check "lone mismatched override is rejected (rc)" 1 "$rc"
check "lone mismatched override yields no directory" "" "$got"

# --- 6. negative: modules tarball for a different KVER is detected ----------------------------
R="$W/r6"; mkdir -p "$R/assets/kernel"
assets "$R/assets/kernel/sky1-installer" "$INSTALLER_KV"
# corrupt the tarball: rebuild it with the OTHER line's module tree
t="$W/tarmod"; rm -rf "$t"; mkdir -p "$t/lib/modules/$KV_NEXT/kernel"
tar -C "$t" -czf "$R/assets/kernel/sky1-installer/modules-cixmini.tgz" "lib/modules/$KV_NEXT"
got=$(ncz_sky1_modules_kvers "$R/assets/kernel/sky1-installer/modules-cixmini.tgz")
check "modules gate sees the wrong KVER" "$KV_NEXT" "$got"
[ "$got" != "$INSTALLER_KV" ] && ok "modules gate would FATAL the build (mismatch)" \
    || bad "modules gate cannot see the mismatch"
# Run the ACTUAL build gate block (extracted verbatim) against the corrupt
# tarball: it must exit non-zero; against a correct tarball it must pass.
GATE="$W/modules-gate.sh"
# The gate calls ncz_sky1_modules_kvers, so prepend that definition.
sed -n '/^ncz_sky1_modules_kvers() {/,/^}/p' "$SRC" > "$GATE"
sed -n '/^  _sky1_mod_kvers=\$(ncz_sky1_modules_kvers/,/^    exit 1; }$/p' "$SRC" >> "$GATE"
grep -q '_sky1_mod_kvers' "$GATE" || bad "cannot extract the modules gate from $SRC"
( SKY1_KERNEL_DIR="$R/assets/kernel/sky1-installer" SKY1_INSTALLER_KVER="$INSTALLER_KV" \
  bash "$GATE" ) >/dev/null 2>&1 && grc=0 || grc=1
check "build gate REJECTS the mismatched modules tarball" 1 "$grc"
assets "$R/assets/kernel/sky1-installer" "$INSTALLER_KV"   # restore correct tarball
( SKY1_KERNEL_DIR="$R/assets/kernel/sky1-installer" SKY1_INSTALLER_KVER="$INSTALLER_KV" \
  bash "$GATE" ) >/dev/null 2>&1 && grc=0 || grc=1
check "build gate ACCEPTS the matching modules tarball" 0 "$grc"

# --- 7. negative: nothing staged -> failure, never a guess -------------------------------------
R="$W/r7"; mkdir -p "$R/assets/kernel"
got=$(ROOT="$R" ncz_sky1_installer_assets "$INSTALLER_KV") && rc=0 || rc=1
check "no assets: resolver fails" 1 "$rc"
check "no assets: no directory printed" "" "$got"

# --- 8. control: the resolver follows the contract, not a hardcoded line ----------------------
R="$W/r8"; mkdir -p "$R/assets/kernel"
assets "$R/assets/kernel/sky1-installer" "$KV_STABLE"
assets "$R/assets/kernel/sky1-next" "$KV_NEXT"
KL_FLIP="$W/KERNEL-LINES.flip"
sed 's/^INSTALLER_LINE=stable$/INSTALLER_LINE=next/' "$ROOT/assets/kernel/KERNEL-LINES" > "$KL_FLIP"
got=$(ROOT="$R" NCZ_KERNEL_LINES_FILE="$KL_FLIP" ncz_sky1_installer_assets "$KV_NEXT")
check "INSTALLER_LINE=next resolves the next-line assets" "$R/assets/kernel/sky1-next" "$got"
rm -rf "$R/assets/kernel/sky1-next"
flip_kver=$(NCZ_KERNEL_LINES_FILE="$KL_FLIP" ncz_kl_installer_kver arm64)
check "flipped contract derives the next-line installer KVER" "$KV_NEXT" "$flip_kver"
got=$(ROOT="$R" NCZ_KERNEL_LINES_FILE="$KL_FLIP" ncz_sky1_installer_assets "$flip_kver") && rc=0 || rc=1
check "with only stable assets staged, the flipped installer pin fails" 1 "$rc"

echo "# test-sky1-installer-inputs: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]