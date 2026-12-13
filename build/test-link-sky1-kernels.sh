#!/bin/bash
# A fresh clone (no assets/kernel/stable, no assets/kernel/mainline) must get BOTH Sky1 line links from
# the tracked flow, verified against KERNEL-LINES, and fail loud otherwise (75b, 2026-11-24: only the
# hand-made stable link of the first clone let stage 09 find the installer kernel).
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); echo "  PASS  $1"; }
bad() { FAIL=$((FAIL+1)); echo "  FAIL  $1"; }
T="$(mktemp -d "${TMPDIR:-$HOME}/.link-sky1.XXXXXX")"; trap 'rm -rf "$T"' EXIT
. "$ROOT/build/lib/kernel-lines.sh"
KS="$(ncz_kl_kver stable arm64)"; KN="$(ncz_kl_kver next arm64)"
RS="$(sed 's/#.*//' "$ROOT/assets/kernel/stable.release" | tr -d '[:space:]')"
RN="$(sed 's/#.*//' "$ROOT/assets/kernel/mainline.release" | tr -d '[:space:]')"
fresh() {  # fresh clone fixture: only tracked files, no links
    rm -rf "$T/clone"; mkdir -p "$T/clone/build/lib" "$T/clone/assets/kernel"
    cp "$ROOT/build/link-sky1-kernels.sh" "$ROOT/build/link-kernel-mainline.sh" "$T/clone/build/"
    cp "$ROOT/build/lib/kernel-lines.sh" "$ROOT/build/lib/ncz-site.sh" "$T/clone/build/lib/"
    cp "$ROOT/assets/kernel/KERNEL-LINES" "$ROOT/assets/kernel/stable.release" "$ROOT/assets/kernel/mainline.release" "$T/clone/assets/kernel/"
}
pool() {   # pool with both staged releases; $1/$2 = KVER sidecar contents
    rm -rf "$T/pool"; mkdir -p "$T/pool/$RS" "$T/pool/$RN"
    [ -n "$1" ] && printf '%s' "$1" > "$T/pool/$RS/KVER"; [ -n "$2" ] && printf '%s' "$2" > "$T/pool/$RN/KVER"; true
}
run() { NCZ_KERNEL_STAGING_DIR="$T/pool" bash "$T/clone/build/link-sky1-kernels.sh" --root "$T/clone" >"$T/out" 2>&1; echo $?; }

fresh; pool "$KS" "$KN"
[ ! -e "$T/clone/assets/kernel/stable" ] && [ ! -e "$T/clone/assets/kernel/mainline" ] && ok "fixture is a fresh clone (no line links)" || bad "fixture not fresh"
rc="$(run)"
[ "$rc" = 0 ] && [ -L "$T/clone/assets/kernel/stable" ] && [ -L "$T/clone/assets/kernel/mainline" ] && ok "both stable and mainline links are created from the pins" || bad "links not created (rc=$rc): $(cat "$T/out")"
[ "$(readlink "$T/clone/assets/kernel/stable")" = "$T/pool/$RS" ] && ok "stable -> the stable.release directory" || bad "stable link target wrong"
rc="$(run)"; [ "$rc" = 0 ] && ok "a second run is idempotent" || bad "rerun failed: $(cat "$T/out")"
# the installer resolver (build-installer-image.sh) then finds the stable-line assets through the link
mkdir -p "$T/clone/x"; : > "$T/pool/$RS/Image-cixmini.bin"; : > "$T/pool/$RS/modules-cixmini.tgz"
sed -n '/^ncz_sky1_installer_assets() {/,/^}/p' "$ROOT/build/build-installer-image.sh" > "$T/fn.sh"
got="$(. "$T/clone/build/lib/kernel-lines.sh"; . "$T/fn.sh"; ROOT="$T/clone" ncz_sky1_installer_assets "$KS" 2>/dev/null)"
[ "$got" = "$T/clone/assets/kernel/stable" ] && ok "the installer resolver finds the stable-line assets in the fresh clone" || bad "resolver result: [$got]"
# negatives
fresh; pool "$KS" "wrong-9.9.9-sky1-ncz"; rc="$(run)"
[ "$rc" = 1 ] && grep -q "mainline carries KVER 'wrong-9.9.9-sky1-ncz'" "$T/out" && ok "a staged next release with the wrong KVER fails loud" || bad "wrong next KVER accepted (rc=$rc)"
fresh; pool "" "$KN"; rc="$(run)"
[ "$rc" = 1 ] && grep -q "stable carries KVER 'none'" "$T/out" && ok "a staged stable release without a KVER sidecar fails loud" || bad "missing stable sidecar accepted (rc=$rc)"
fresh; mkdir -p "$T/pool2/$RN"; printf '%s' "$KN" > "$T/pool2/$RN/KVER"
NCZ_KERNEL_STAGING_DIR="$T/pool2" bash "$T/clone/build/link-sky1-kernels.sh" --root "$T/clone" >"$T/out" 2>&1; rc=$?
[ "$rc" = 1 ] && grep -q "stable" "$T/out" && ok "a missing staged stable release directory fails loud" || bad "missing stable release accepted (rc=$rc)"
# the tracked flow runs it for arm64
grep -q 'link-sky1-kernels.sh' "$ROOT/build/build-image.sh" && ok "build-image.sh links both lines for arm64" || bad "build-image.sh does not call link-sky1-kernels.sh"
echo "link-sky1-kernels tests: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
