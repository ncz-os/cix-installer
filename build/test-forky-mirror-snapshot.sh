#!/bin/bash
# test-forky-mirror-snapshot.sh -- the offline-mirror reuse guard.
#
# WHY (seen 2026-12-21, PR6 build): the `offline-mirror` Makefile target reused
# an existing build/forky-mirror whenever the ncz-boot debs were present, the
# local package versions matched, the seeds verified and the firmware BOM
# verified.  It never compared build/forky-mirror/NCZ_MIRROR_PROVENANCE.txt
# (build/build-forky-mirror.sh writes `snapshot=<id>` there) with the snapshot
# the build is pinned to.  After a re-pin a mirror built from the PREVIOUS
# snapshot was reused and provenance-inputs then failed 316 packages
# ("not authorized by the verified snapshot index").
#
# What this checks:
#   1. build/check-forky-mirror-snapshot.sh (the guard the Makefile calls):
#        matching snapshot        -> rc 0 (reuse)
#        different snapshot       -> rc 1, names both ids
#        missing provenance file  -> rc 1, says so
#        no snapshot= line        -> rc 1, says so
#        plus empty/duplicated snapshot= lines, CRLF, absent mirror dir
#   2. the pre-fix reuse path (the four original conditions, no snapshot
#      comparison) REUSES the stale-provenance fixture -- i.e. the old code
#      path fails this test -- and the guard rejects the same fixture.
#   3. Makefile wiring: the offline-mirror recipe calls the guard, before the
#      manifest-seed reuse check.
#   4. the real offline-mirror recipe, run against a fixture tree and mirror:
#      fresh mirror -> reused (no build-forky-mirror.sh), stale / no provenance
#      / no snapshot= -> rebuilt with the "missing or stale; rebuilding ..."
#      line and the reason.
#
# No snapshot id is hard-coded: the pinned id comes from release.conf
# (ncz_pin_snapshot); fixtures use synthetic ids (M4 / test-no-pin-literals.sh).
#
# Usage: bash build/test-forky-mirror-snapshot.sh
#   GUARD=<path>   test another copy of the guard script
#   MAKEFILE=<path> test another Makefile (e.g. the pre-fix tip)
set -uo pipefail

HERE="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
ROOT="$(cd "$HERE/.." && pwd)"
GUARD="${GUARD:-$ROOT/build/check-forky-mirror-snapshot.sh}"
MK="${MAKEFILE:-$ROOT/Makefile}"
# shellcheck source=build/lib/mirror-apt-opts.sh
. "$ROOT/build/lib/mirror-apt-opts.sh"
PIN="$(ncz_pin_snapshot "$ROOT")" || { echo "FAIL: release.conf has no valid snapshot pin" >&2; exit 1; }

PASS=0; FAIL=0
ok()  { PASS=$((PASS + 1)); printf 'ok   %s\n' "$1"; }
bad() { FAIL=$((FAIL + 1)); printf 'FAIL %s\n' "$1" >&2; [ -n "${2:-}" ] && printf '%s\n' "$2" | sed 's/^/     /' >&2; }

W="$(mktemp -d "${TMPDIR:-$HOME}/ncz-mirrorsnap.XXXXXX")"
trap 'rm -rf "$W"' EXIT

# Synthetic (non-pin) ids for the fixtures; pick ones that can never equal the
# real pin, so a re-pin cannot silently turn a "different snapshot" case into a
# matching one.
OTHER_A="20260101T000000Z"
OTHER_B="20260102T000000Z"
[ "$PIN" != "$OTHER_A" ] || OTHER_A="20250101T000000Z"
[ "$PIN" != "$OTHER_B" ] || OTHER_B="20250102T000000Z"

mkmirror() {  # dir prov-line...
    local dir="$1"; shift
    rm -rf "$dir"; mkdir -p "$dir/pool"
    [ "$#" -gt 0 ] && printf '%s\n' "$@" > "$dir/NCZ_MIRROR_PROVENANCE.txt"
    true
}

run_guard() {  # mirror -> rc ; output in $W/g.out
    bash "$GUARD" --mirror "$1" --label fixture > "$W/g.out" 2>&1
}

# --- 1. the guard ----------------------------------------------------------
echo "== 1. check-forky-mirror-snapshot.sh =="
if [ ! -r "$GUARD" ]; then
    bad "guard script missing: $GUARD"
else
    mkmirror "$W/m-ok" "source=https://snapshot.debian.org/archive/debian/$PIN" "snapshot=$PIN" "built=2026-12-21T00:00:00Z"
    run_guard "$W/m-ok"; rc=$?
    [ "$rc" = 0 ] && ok "matching snapshot -> reuse (rc 0)" || bad "matching snapshot was rejected (rc=$rc)" "$(cat "$W/g.out")"

    mkmirror "$W/m-old" "source=https://snapshot.debian.org/archive/debian/$OTHER_A" "snapshot=$OTHER_A" "built=2026-12-14T00:00:00Z"
    run_guard "$W/m-old"; rc=$?
    if [ "$rc" = 1 ] && grep -q "snapshot $OTHER_A != pin $PIN" "$W/g.out"; then
        ok "different snapshot -> rebuild, names 'snapshot $OTHER_A != pin $PIN'"
    else
        bad "different snapshot: rc=$rc, wanted 1 and the ids in the message" "$(cat "$W/g.out")"
    fi

    mkmirror "$W/m-nofile" "source=x"
    rm -f "$W/m-nofile/NCZ_MIRROR_PROVENANCE.txt"
    run_guard "$W/m-nofile"; rc=$?
    if [ "$rc" = 1 ] && grep -q "missing provenance file" "$W/g.out" && grep -q "$PIN" "$W/g.out"; then
        ok "missing provenance file -> rebuild, says missing and names the pin"
    else
        bad "missing provenance file: rc=$rc, wanted 1 with 'missing provenance file' + pin" "$(cat "$W/g.out")"
    fi

    mkmirror "$W/m-noline" "source=https://snapshot.debian.org/archive/debian/$PIN" "built=2026-12-21T00:00:00Z"
    run_guard "$W/m-noline"; rc=$?
    if [ "$rc" = 1 ] && grep -q "no snapshot= line" "$W/g.out"; then
        ok "missing snapshot= line -> rebuild, says 'no snapshot= line'"
    else
        bad "missing snapshot= line: rc=$rc, wanted 1 with 'no snapshot= line'" "$(cat "$W/g.out")"
    fi

    mkmirror "$W/m-empty" "snapshot=" "built=x"
    run_guard "$W/m-empty"; rc=$?
    if [ "$rc" = 1 ] && grep -q "empty snapshot= line" "$W/g.out"; then
        ok "empty snapshot= line -> rebuild (not read as a match)"
    else
        bad "empty snapshot= line: rc=$rc, wanted 1" "$(cat "$W/g.out")"
    fi

    mkmirror "$W/m-dupe" "snapshot=$PIN" "snapshot=$OTHER_A"
    run_guard "$W/m-dupe"; rc=$?
    if [ "$rc" = 1 ] && grep -q "ambiguous provenance" "$W/g.out"; then
        ok "duplicated snapshot= lines -> rebuild (ambiguous, never a match)"
    else
        bad "duplicated snapshot=: rc=$rc, wanted 1" "$(cat "$W/g.out")"
    fi

    mkmirror "$W/m-crlf" "snapshot=$PIN"$'\r' "built=x"
    run_guard "$W/m-crlf"; rc=$?
    [ "$rc" = 0 ] && ok "a CR-terminated snapshot= line still matches after trimming" \
        || bad "trailing CR made a matching snapshot fail (rc=$rc)" "$(cat "$W/g.out")"

    rm -rf "$W/m-absent"
    run_guard "$W/m-absent"; rc=$?
    if [ "$rc" = 1 ] && grep -q "mirror directory missing" "$W/g.out"; then
        ok "absent mirror directory -> rebuild"
    else
        bad "absent mirror directory: rc=$rc, wanted 1" "$(cat "$W/g.out")"
    fi

    # --release-conf points the pin parser at another checkout: a mirror built
    # from that tree's pin matches it and is stale against this tree's pin.
    mkdir -p "$W/alt"
    cp "$ROOT/release.conf" "$W/alt/release.conf"
    sed -i "s/^NCZ_BASE_MIRROR_SNAPSHOT=.*/NCZ_BASE_MIRROR_SNAPSHOT=\"$OTHER_B\"/" "$W/alt/release.conf"
    mkmirror "$W/m-alt" "snapshot=$OTHER_B"
    bash "$GUARD" --mirror "$W/m-alt" --label alt --release-conf "$W/alt/release.conf" > "$W/g.out" 2>&1; rc=$?
    [ "$rc" = 0 ] && ok "--release-conf: the pin is read from the given tree" \
        || bad "--release-conf: mirror matching the alt tree's pin was rejected (rc=$rc)" "$(cat "$W/g.out")"
    bash "$GUARD" --mirror "$W/m-alt" --label alt > "$W/g.out" 2>&1; rc=$?
    if [ "$rc" = 1 ] && grep -q "snapshot $OTHER_B != pin $PIN" "$W/g.out"; then
        ok "--release-conf: the same mirror is stale against this tree's pin"
    else
        bad "--release-conf: pin comparison rc=$rc" "$(cat "$W/g.out")"
    fi
fi

# --- 2. the pre-fix code path fails the stale-provenance fixture -----------
# The pre-fix offline-mirror reuse condition was the four checks below and
# nothing about the documented snapshot.  Reproduce that condition verbatim
# and show it REUSES a mirror whose provenance names another snapshot: the
# defect this change closes.  The guard rejects the same mirror.
echo "== 2. pre-fix reuse path (fails the stale-provenance fixture) =="
old_reuse_condition() {  # mirror -> rc 0 = reuse (pre-fix condition, all four)
    local m="$1"
    [ -d "$m/pool" ] && [ -f "$m/index" ] && [ -f "$m/seeds" ] && [ -f "$m/bom" ]
}
rm -rf "$W/m-prefix"; mkdir -p "$W/m-prefix/pool"
: > "$W/m-prefix/index"; : > "$W/m-prefix/seeds"; : > "$W/m-prefix/bom"
printf 'source=x\nsnapshot=%s\nbuilt=x\n' "$OTHER_A" > "$W/m-prefix/NCZ_MIRROR_PROVENANCE.txt"
if old_reuse_condition "$W/m-prefix"; then
    ok "OLD path: the four original checks alone REUSE the stale mirror (this is the bug)"
else
    bad "OLD path control: fixture does not satisfy the original reuse condition"
fi
if [ -r "$GUARD" ]; then
    run_guard "$W/m-prefix"; rc=$?
    [ "$rc" = 1 ] && ok "NEW guard: the same stale mirror is REJECTED -> the target rebuilds" \
        || bad "NEW guard reused the stale mirror (rc=$rc)" "$(cat "$W/g.out")"
    printf 'source=x\nsnapshot=%s\nbuilt=x\n' "$PIN" > "$W/m-prefix/NCZ_MIRROR_PROVENANCE.txt"
    run_guard "$W/m-prefix"; rc=$?
    [ "$rc" = 0 ] && ok "NEW guard: a current mirror is still reused (no needless rebuild)" \
        || bad "NEW guard rejected a current mirror (rc=$rc)" "$(cat "$W/g.out")"
else
    bad "guard script missing: $GUARD"
fi

# --- 3. Makefile wiring ----------------------------------------------------
echo "== 3. Makefile wiring =="
recipe() { awk '/^offline-mirror:/{f=1;print;next} f&&/^\t/{print; next} f&&/^[^#\t]/{exit}' "$MK"; }
if recipe | grep -q 'build/check-forky-mirror-snapshot.sh'; then
    ok "offline-mirror calls build/check-forky-mirror-snapshot.sh"
else
    bad "offline-mirror recipe does not call build/check-forky-mirror-snapshot.sh"
fi
oc="$(recipe | awk '/check-forky-mirror-snapshot\.sh/{print NR; exit}')"
ov="$(recipe | awk '/verify-offline-mirror-seeds\.sh/{print NR; exit}')"
if [ -n "$oc" ] && [ -n "$ov" ] && [ "$oc" -lt "$ov" ]; then
    ok "the snapshot guard is consulted before the manifest-seed reuse check (recipe lines $oc < $ov)"
else
    bad "snapshot guard is not consulted before the seed check (guard=$oc seeds=$ov)"
fi

# --- 4. the offline-mirror recipe, run for real ---------------------------
# Fixture tree: release.conf + guard + the recipe under test, with the
# builders/verifiers it names replaced by stubs that record that they ran.
# Dependencies (desktop-mirror, check-substrate-pin) are not exercised.
echo "== 4. offline-mirror recipe end-to-end (fixture tree) =="
FX="$W/tree"
mkdir -p "$FX/build/lib" "$FX/packaging/ncz-boot-refresh" "$FX/packaging/ncz-boot-fixes" "$FX/packaging/ncz-fixes"
cp "$ROOT/release.conf" "$FX/"
cp "$ROOT/build/lib/mirror-apt-opts.sh" "$FX/build/lib/"
[ -r "$GUARD" ] && cp "$GUARD" "$FX/build/check-forky-mirror-snapshot.sh"
printf '1.1.19\n' > "$FX/packaging/ncz-boot-refresh/version"
printf '1.0.1\n' > "$FX/packaging/ncz-boot-fixes/version"
printf '1.0.1\n' > "$FX/packaging/ncz-fixes/version"
for s in build-forky-mirror.sh verify-local-package-versions.sh \
         verify-offline-mirror-seeds.sh verify-firmware-bom.sh; do
    cat > "$FX/build/$s" <<EOF
#!/bin/bash
echo "RAN $s \$*" >> "\$NCZ_TEST_LOG"
exit 0
EOF
    chmod +x "$FX/build/$s"
done
mkdir -p "$FX/build/fixture"
recipe > "$FX/recipe.mk"
# the recipe's prerequisites are target-only (no recipe) here: make would look
# them up in the real Makefile, so define them as no-ops in the fixture mk.
printf 'desktop-mirror check-substrate-pin:\n\t@true\n' >> "$FX/recipe.mk"
NCZ_TEST_LOG="$W/ran.log"; export NCZ_TEST_LOG

# The recipe's mirror is $(BUILD)/forky-mirror, so the fixture build dir is
# $W/b-<case> and the mirror lives one level down inside it.
mkmirror_full() {  # build-dir snapshot-id|"" [prov-without-snapshot]
    local build="$1" snap="$2" dir="$1/forky-mirror"
    rm -rf "$build"; mkdir -p "$dir/pool"
    : > "$dir/pool/ncz-boot-refresh_1.1.19_amd64.deb"
    : > "$dir/pool/ncz-boot-install_1.1.19_all.deb"
    : > "$dir/pool/ncz-boot-fixes_1.0.1_all.deb"
    : > "$dir/pool/ncz-fixes_1.0.1_all.deb"
    if [ -n "$snap" ]; then
        printf 'source=x\nsnapshot=%s\nbuilt=x\n' "$snap" > "$dir/NCZ_MIRROR_PROVENANCE.txt"
    fi
}
run_recipe() {  # BUILD-dir -> rc ; output in $W/r.out ; ran log in $W/ran.log
    : > "$W/ran.log"
    make -f "$FX/recipe.mk" ROOT="$FX" BUILD="$1" ARCH=amd64 offline-mirror > "$W/r.out" 2>&1
}

# (a) a fresh, complete mirror (provenance matches the pin) -> reused, no build.
mkmirror_full "$W/b-fresh" "$PIN"
run_recipe "$W/b-fresh"; rc=$?
if [ "$rc" = 0 ] && ! grep -q 'RAN build-forky-mirror.sh' "$W/ran.log" \
        && grep -q 'existing mirror matches local package pins and manifest seeds' "$W/r.out"; then
    ok "recipe: a mirror whose provenance matches the pin is reused (no rebuild)"
else
    bad "recipe (fresh) rc=$rc" "$(cat "$W/r.out"; cat "$W/ran.log")"
fi

# (b) stale provenance (built from OTHER_A) -> rebuild, with the reason.
mkmirror_full "$W/b-stale" "$OTHER_A"
run_recipe "$W/b-stale"; rc=$?
if [ "$rc" = 0 ] && grep -q 'RAN build-forky-mirror.sh' "$W/ran.log" \
        && grep -q "\[offline-mirror\] missing or stale; rebuilding .*snapshot $OTHER_A != pin $PIN" "$W/r.out"; then
    ok "recipe: a mirror whose provenance names another snapshot is rebuilt, with the reason"
else
    bad "recipe (stale snapshot) rc=$rc" "$(cat "$W/r.out"; cat "$W/ran.log")"
fi

# (c) missing provenance file -> rebuild.
mkmirror_full "$W/b-noprov" ""
run_recipe "$W/b-noprov"; rc=$?
if [ "$rc" = 0 ] && grep -q 'RAN build-forky-mirror.sh' "$W/ran.log" \
        && grep -q '\[offline-mirror\] missing or stale; rebuilding' "$W/r.out"; then
    ok "recipe: a mirror with no provenance file is rebuilt"
else
    bad "recipe (no provenance) rc=$rc" "$(cat "$W/r.out"; cat "$W/ran.log")"
fi

# (d) provenance with no snapshot= line -> rebuild.
mkmirror_full "$W/b-nosnap" ""
printf 'source=x\nbuilt=x\n' > "$W/b-nosnap/forky-mirror/NCZ_MIRROR_PROVENANCE.txt"
run_recipe "$W/b-nosnap"; rc=$?
if [ "$rc" = 0 ] && grep -q 'RAN build-forky-mirror.sh' "$W/ran.log" \
        && grep -q '\[offline-mirror\] missing or stale; rebuilding' "$W/r.out"; then
    ok "recipe: provenance with no snapshot= line is rebuilt"
else
    bad "recipe (no snapshot= line) rc=$rc" "$(cat "$W/r.out"; cat "$W/ran.log")"
fi

echo
# (e) a mirror from the pinned snapshot that holds another ncz-fixes version is
#     rebuilt. The version loop used to leave the whole recipe shell with
#     status 1 here, so make stopped instead of rebuilding.
mkmirror_full "$W/b-fixes" "$PIN"
rm -f "$W/b-fixes/forky-mirror/pool/ncz-fixes_1.0.1_all.deb"
: > "$W/b-fixes/forky-mirror/pool/ncz-fixes_1.0.0_all.deb"
run_recipe "$W/b-fixes"; rc=$?
if [ "$rc" = 0 ] && grep -q 'RAN build-forky-mirror.sh' "$W/ran.log" \
        && grep -q 'rebuilding from refreshed vendor mirror' "$W/r.out"; then
    ok "recipe: a mirror with another ncz-fixes version is rebuilt"
else
    bad "recipe (other ncz-fixes version) rc=$rc" "$(cat "$W/r.out"; cat "$W/ran.log")"
fi

# (f) a kernel metapackage of another version is rebuilt, an equal one is not.
mkdir -p "$FX/build/ncz-kernel-meta-debs"
: > "$FX/build/ncz-kernel-meta-debs/ncz-kernel-next_7.4.0+ncz3.1_amd64.deb"
for have in 7.4.0+ncz2.1 7.4.0+ncz3.1; do
    mkmirror_full "$W/b-meta" "$PIN"
    : > "$W/b-meta/forky-mirror/pool/ncz-kernel-next_${have}_amd64.deb"
    run_recipe "$W/b-meta"; rc=$?
    built=0; grep -q 'RAN build-forky-mirror.sh' "$W/ran.log" && built=1
    want=0; [ "$have" = 7.4.0+ncz3.1 ] || want=1
    if [ "$rc" = 0 ] && [ "$built" = "$want" ]; then
        ok "recipe: metapackage $have against 7.4.0+ncz3.1 gives rebuild=$want"
    else
        bad "recipe (metapackage $have) rc=$rc rebuild=$built want=$want" "$(cat "$W/r.out"; cat "$W/ran.log")"
    fi
done
rm -rf "$FX/build/ncz-kernel-meta-debs"

echo "== forky-mirror snapshot tests: $PASS passed, $FAIL failed =="
[ "$FAIL" -eq 0 ]
