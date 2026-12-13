#!/bin/bash
# test-kernel-per-line-revision.sh -- prove build/build-kernel-debs.sh derives
# the package revision PER LINE from assets/kernel/KERNEL-LINES (2026-11-23
# P2b): --print-build-rev keeps its historical rNNN contract (the next-line
# packaging revision, r316 -- docs/BUILD-RUNBOOK.md and
# test-kernel-revision-pin.sh 3b compare it with mainline.deb-revision), while
# --print-pkg-version reports the full per-line Debian version: next by
# default, stable (PKG_stable_arm64, +r315) with BUILD_REV_OVERRIDE=stable.
# The stable line is never packaged with a single shared BUILD_REV.
#
# Style follows build/test-deb-rev-defaults.sh (clean-checkout builder defaults)
# and build/test-kernel-deb-pin.sh (throwaway fixtures).
#
# Run: bash build/test-kernel-per-line-revision.sh   Exit 0 = all cases pass.
# shellcheck disable=SC2016  # single-quoted grep patterns are deliberate literals
set -uo pipefail
HERE="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
REPO="$(cd "$HERE/.." && pwd)"
SCRIPT="$REPO/build/build-kernel-debs.sh"
[ -f "$SCRIPT" ] || { echo "FAIL: $SCRIPT missing"; exit 1; }
# shellcheck source=build/lib/kernel-lines.sh
. "$REPO/build/lib/kernel-lines.sh"
PKG_STABLE="$(ncz_kl_pkg stable arm64)"   # 7.3.8-sky1-ncz+r315
PKG_NEXT="$(ncz_kl_pkg next arm64)"       # 7.4.0-rc6-sky1-ncz+r316
REV_NEXT="r${PKG_NEXT##*+r}"              # r316
W_BASE="${TMPDIR:-$REPO/.scratch}"
mkdir -p "$W_BASE"
W="$(mktemp -d "$W_BASE/test-kernel-per-line-rev.XXXXXX")"; trap 'rm -rf "$W"; rmdir "$W_BASE" 2>/dev/null; true' EXIT
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); echo "  PASS  $1"; }
bad() { FAIL=$((FAIL+1)); echo "  FAIL  $1"; [ -n "${2:-}" ] && printf '%s\n' "$2" | sed 's/^/        /'; }

echo "== --print-build-rev keeps the rNNN contract (next-line revision) =="
out="$(env -u BUILD_REV -u BUILD_REV_OVERRIDE bash "$SCRIPT" --print-build-rev 2>&1)"; rc=$?
if [ "$rc" -eq 0 ] && [ "$out" = "$REV_NEXT" ]; then
    ok "--print-build-rev = $REV_NEXT (rNNN, next line)"
else
    bad "--print-build-rev wrong (rc=$rc, got '$out', want '$REV_NEXT')" "$out"
fi

echo "== a malformed BUILD_REV override must not break the rNNN contract =="
# BUILD_REV is the one query input not validated elsewhere; a full Debian
# version (or garbage) used to be printed verbatim with rc=0. It must fail
# closed with a clear error, while a valid rNNN override still works.
out="$(BUILD_REV="$PKG_NEXT" bash "$SCRIPT" --print-build-rev 2>&1)"; rc=$?
if [ "$rc" -ne 0 ] && printf '%s' "$out" | grep -q "not an rNNN packaging revision"; then
    ok "BUILD_REV=<full Debian version> refused (rc=$rc)"
else
    bad "full-version BUILD_REV should fail closed (rc=$rc)" "$out"
fi
out="$(BUILD_REV="garbage" bash "$SCRIPT" --print-build-rev 2>&1)"; rc=$?
if [ "$rc" -ne 0 ] && printf '%s' "$out" | grep -q "not an rNNN packaging revision"; then
    ok "BUILD_REV=garbage refused (rc=$rc)"
else
    bad "garbage BUILD_REV should fail closed (rc=$rc)" "$out"
fi
out="$(BUILD_REV="r999" bash "$SCRIPT" --print-build-rev 2>&1)"; rc=$?
if [ "$rc" -eq 0 ] && [ "$out" = "r999" ]; then
    ok "valid BUILD_REV=r999 override still honoured"
else
    bad "valid rNNN override broken (rc=$rc, got '$out')" "$out"
fi

echo "== --print-pkg-version reports the full per-line package version =="
out="$(env -u BUILD_REV -u BUILD_REV_OVERRIDE bash "$SCRIPT" --print-pkg-version 2>&1)"; rc=$?
if [ "$rc" -eq 0 ] && [ "$out" = "$PKG_NEXT" ]; then
    ok "--print-pkg-version = $PKG_NEXT (next line)"
else
    bad "--print-pkg-version wrong (rc=$rc, got '$out', want '$PKG_NEXT')" "$out"
fi
out="$(BUILD_REV_OVERRIDE=stable bash "$SCRIPT" --print-pkg-version 2>&1)"; rc=$?
if [ "$rc" -eq 0 ] && [ "$out" = "$PKG_STABLE" ]; then
    ok "BUILD_REV_OVERRIDE=stable --print-pkg-version = $PKG_STABLE"
else
    bad "stable version query wrong (rc=$rc, got '$out', want '$PKG_STABLE')" "$out"
fi

echo "== the script derives versions per line, not from one BUILD_REV =="
# The build loop must pass each line's package version explicitly to the
# builders (build_kernel_deb / build_headers_deb take it as an argument now),
# and the CIXMINI_BOOT version must be anchored to the next-line revision.
if grep -q 'build_kernel_deb "$_line" "$_kver" "$_asset" "$_npu" "$_pkgver"' "$SCRIPT"; then
    ok "build loop passes \$_pkgver to build_kernel_deb"
else
    bad "build loop does not pass the per-line package version to build_kernel_deb"
fi
if grep -q 'build_headers_deb "$_line" "$_kver" "$_asset" "$_pkgver"' "$SCRIPT"; then
    ok "build loop passes \$_pkgver to build_headers_deb"
else
    bad "build loop does not pass the per-line package version to build_headers_deb"
fi
if grep -qE 'CIXMINI_BOOT_VER="1\.9\+r\$\{_NEXT_REV' "$SCRIPT"; then
    ok "cixmini-boot version is anchored to the next-line revision"
else
    bad "cixmini-boot version is not anchored to the next-line revision"
fi

echo "== single BUILD_REV is gone (per-line PKG_* pins are the source) =="
# A global BUILD_REV default (the old r258 fallback) must be absent: the
# revision comes from KERNEL-LINES, never from a constant.
if grep -qE '^BUILD_REV=' "$SCRIPT"; then
    bad "build-kernel-debs.sh still defines a single BUILD_REV"
else
    ok "no single BUILD_REV remains in build-kernel-debs.sh"
fi
# The epoch freeze must key on the per-line package version, not BUILD_REV.
# grep -F: the pattern is a LITERAL string. (grep -E with an unescaped $ turns
# it into an end-of-line anchor that can never match -- the check passed
# unconditionally. -F is proven able to fail by the self-test below.)
if grep -qF 'case "$BUILD_REV" in' "$SCRIPT"; then
    bad "epoch freeze still keys on BUILD_REV"
else
    ok "epoch freeze does not key on BUILD_REV"
fi

echo "== per-line asset directory mapping (stable -> stable, next -> mainline) =="
# The loop must resolve each line's asset dir from its own pinned link:
# stable -> assets/kernel/stable (from stable.release), next -> assets/kernel/mainline
# (from mainline.release). The old bug was a single dir-name variable shared
# by both lines; now each iteration derives its own default.
if grep -qE '_asset_default="stable"' "$SCRIPT" && grep -qE '_asset_default="mainline"' "$SCRIPT"; then
    ok "loop derives per-line asset defaults (stable/mainline)"
else
    bad "loop does not derive per-line asset directory defaults"
fi
# The loop must not use the line name itself as the default dir (the old bug
# that made 'next' look for assets/kernel/next instead of assets/kernel/mainline).
# grep -F with the EXACT removed-bug string (the old -E pattern carried a bogus
# '_${_asset_var}' and could never match it -- proven able to fail below).
if grep -qF '_asset="${!_asset_var:-$_line}"' "$SCRIPT"; then
    bad "loop still uses the line name (\$_line) as the default asset dir"
else
    ok "loop no longer defaults the asset dir to the line name"
fi

echo "== the two negative greps can fail (deliberately broken inputs) =="
# A negative regression check that cannot match its own bug string is vacuous.
# Feed each fixed pattern the exact buggy line it guards against: both MUST
# match (rc 0) here, proving the corresponding checks above can fail.
BROKEN1='case "$BUILD_REV" in'
BROKEN2='_asset="${!_asset_var:-$_line}"'
if printf '%s\n' "$BROKEN1" | grep -qF 'case "$BUILD_REV" in'; then
    ok "BUILD_REV epoch-freeze grep matches the deliberate broken input"
else
    bad "BUILD_REV epoch-freeze grep is still vacuous (cannot match its bug string)"
fi
if printf '%s\n' "$BROKEN2" | grep -qF '_asset="${!_asset_var:-$_line}"'; then
    ok "line-name asset-dir grep matches the deliberate broken input"
else
    bad "line-name asset-dir grep is still vacuous (cannot match its bug string)"
fi

echo "== per-line SOURCE_DATE_EPOCH freeze =="
# The freeze must resolve EACH line's epoch from its own package version.
# The old startup-only case on $_PKG_NEXT made the *+r315 (stable) arm
# unreachable: stable inherited next's epoch.
if grep -qF '_EPOCH_STABLE="$(kernel_deb_epoch "$_PKG_STABLE")"' "$SCRIPT" \
    && grep -qF '_EPOCH_NEXT="$(kernel_deb_epoch "$_PKG_NEXT")"' "$SCRIPT"; then
    ok "both lines resolve their own frozen epoch at startup"
else
    bad "epoch freeze is not resolved per line from the PKG_* versions"
fi
if grep -qF 'stable) SOURCE_DATE_EPOCH="$_EPOCH_STABLE" ;;' "$SCRIPT"; then
    ok "build loop switches SOURCE_DATE_EPOCH per line"
else
    bad "build loop does not switch SOURCE_DATE_EPOCH per line"
fi
# Behavioural proof in a sandbox: move the next line to an UNfrozen revision
# (r317 -> snapshot epoch) while stable stays frozen at r315 (1796083200).
# The two lines must report DIFFERENT epochs; stable must keep its own.
KD="$W/kd"; mkdir -p "$KD/build/lib" "$KD/assets/kernel" "$KD/manifests"
cp "$SCRIPT" "$KD/build/"
cp "$REPO/build/lib/kernel-lines.sh" "$KD/build/lib/"
cp "$REPO/build/lib/reproducible.py" "$KD/build/lib/"
cp "$REPO/manifests/base.pin" "$KD/manifests/"
sed 's/^PKG_next_arm64=.*/PKG_next_arm64=7.4.0-rc6-sky1-ncz+r317/' \
    "$REPO/assets/kernel/KERNEL-LINES" > "$KD/assets/kernel/KERNEL-LINES"
printf 'r317-7.4.0-rc6-sky1-ncz-20261124' > "$KD/assets/kernel/mainline.release"
printf 'r315-7.3.8-sky1-ncz-20261211' > "$KD/assets/kernel/stable.release"
# A snapshot epoch that is NOT the r316/r315 freeze, so an inherited epoch is
# visible whatever base.pin currently says.
awk -F'\t' -v OFS='\t' '$1=="arm64"{$4="20261202T000000Z"} {print}' \
    "$REPO/manifests/base.pin" > "$KD/manifests/base.pin"
e_next="$(env -u NCZ_KERNEL_DEB_EPOCH bash "$KD/build/build-kernel-debs.sh" --print-deb-epoch 2>&1)"; rc=$?
e_stable="$(env -u NCZ_KERNEL_DEB_EPOCH BUILD_REV_OVERRIDE=stable bash "$KD/build/build-kernel-debs.sh" --print-deb-epoch 2>&1)"; rc2=$?
if [ "$rc" -eq 0 ] && [ "$rc2" -eq 0 ] && [ "$e_stable" = 1796083200 ] && [ "$e_next" != "$e_stable" ]; then
    ok "stable keeps its frozen epoch (1796083200) while next moved on ($e_next)"
else
    bad "per-line epochs wrong (next rc=$rc '$e_next', stable rc=$rc2 '$e_stable'; want stable=1796083200, next!=stable)"
fi

echo "== revision guards fail closed (no PENDING / no-revision skip) =="
# A next pin without a +rNNN revision must be refused, not silently fall back.
sed 's/^PKG_next_arm64=.*/PKG_next_arm64=7.4.0-rc6-sky1-ncz/' \
    "$REPO/assets/kernel/KERNEL-LINES" > "$KD/assets/kernel/KERNEL-LINES"
printf 'r316-7.4.0-rc6-sky1-ncz-20261124' > "$KD/assets/kernel/mainline.release"
out="$(bash "$KD/build/build-kernel-debs.sh" --print-build-rev 2>&1)"; rc=$?
if [ "$rc" -ne 0 ] && printf '%s' "$out" | grep -q "carries no +rNNN"; then
    ok "next pin without +rNNN is refused (no fallback to the staged revision)"
else
    bad "next pin without +rNNN was not refused (rc=$rc)" "$out"
fi
cp "$REPO/assets/kernel/KERNEL-LINES" "$KD/assets/kernel/KERNEL-LINES"
# Stable downgrade guard: stable.release newer than PKG_stable_arm64.
printf 'r316-7.3.8-sky1-ncz-20261211' > "$KD/assets/kernel/stable.release"
out="$(bash "$KD/build/build-kernel-debs.sh" --print-build-rev 2>&1)"; rc=$?
if [ "$rc" -ne 0 ] && printf '%s' "$out" | grep -q "older than the staged stable kernel directory"; then
    ok "stable pin older than stable.release is refused"
else
    bad "stable downgrade was not refused (rc=$rc)" "$out"
fi
printf 'r315-7.3.8-sky1-ncz-20261211' > "$KD/assets/kernel/stable.release"
# mainline.deb-revision must agree with PKG_next_arm64 when mainline.release
# stages the current next line (a repackaging bump is never silently ignored).
printf 'r317\n' > "$KD/assets/kernel/mainline.deb-revision"
out="$(bash "$KD/build/build-kernel-debs.sh" --print-build-rev 2>&1)"; rc=$?
if [ "$rc" -ne 0 ] && printf '%s' "$out" | grep -q "disagrees with PKG_next_arm64"; then
    ok "deb-revision bump that disagrees with PKG_next_arm64 is refused"
else
    bad "deb-revision/PKG_next disagreement was not refused (rc=$rc)" "$out"
fi
printf 'r316\n' > "$KD/assets/kernel/mainline.deb-revision"
out="$(bash "$KD/build/build-kernel-debs.sh" --print-build-rev 2>&1)"; rc=$?
if [ "$rc" -eq 0 ] && [ "$out" = r316 ]; then
    ok "agreeing deb-revision passes and --print-build-rev reports it (r316)"
else
    bad "agreeing deb-revision wrong (rc=$rc, got '$out', want r316)" "$out"
fi

echo "== no mainline.deb-revision: --print-build-rev reports PKG_next's revision, not the directory's =="
# mainline.release stages the current next line at r316 while PKG_next_arm64 was bumped to
# r317 (a repackaging bump) and no mainline.deb-revision exists: the query must say r317.
rm -f "$KD/assets/kernel/mainline.deb-revision"
sed 's/^PKG_next_arm64=.*/PKG_next_arm64=7.4.0-rc6-sky1-ncz+r317/' \
    "$REPO/assets/kernel/KERNEL-LINES" > "$KD/assets/kernel/KERNEL-LINES"
printf 'r316-7.4.0-rc6-sky1-ncz-20261124' > "$KD/assets/kernel/mainline.release"
out="$(env -u BUILD_REV -u BUILD_REV_OVERRIDE bash "$KD/build/build-kernel-debs.sh" --print-build-rev 2>&1)"; rc=$?
if [ "$rc" -eq 0 ] && [ "$out" = r317 ]; then
    ok "bumped PKG_next without a deb-revision file reports r317 (not the staged r316)"
else
    bad "print-build-rev fell back to the staged directory revision (rc=$rc, got '$out', want r317)" "$out"
fi
cp "$REPO/assets/kernel/KERNEL-LINES" "$KD/assets/kernel/KERNEL-LINES"
printf 'r316\n' > "$KD/assets/kernel/mainline.deb-revision"

echo "== --print-build-rev is QUERY-ONLY (never falls through to the build) =="
# The historical contract (base 5aed6974 and docs/BUILD-RUNBOOK.md): the flag
# prints the revision and exits 0 WITHOUT building. Removing the `exit 0` would
# make every query caller (release orchestration, runbook checks) trigger a
# full kernel build. Prove it: in the sandbox, the query must succeed, print
# exactly r316, and leave NO build artifacts behind.
out="$(bash "$KD/build/build-kernel-debs.sh" --print-build-rev 2>&1)"; rc=$?
debs="$(find "$KD" -name '*.deb' 2>/dev/null)"
if [ "$rc" -eq 0 ] && [ "$out" = r316 ] && [ -z "$debs" ] && [ ! -d "$KD/build/kernel-debs" ]; then
    ok "--print-build-rev prints r316 and exits without building (query-only)"
else
    bad "--print-build-rev fell through to the build (rc=$rc, out='$out', debs='$debs')" "$out"
fi

echo "RESULT: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]