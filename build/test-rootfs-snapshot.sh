#!/bin/bash
# test-rootfs-snapshot.sh -- the cached-base-rootfs reuse guard.
#
# WHY (seen 2026-12-21, PR6 amd64 build): ensure_base_tarball_fresh() in
# build/build-squashfs-layers.sh reused assets/rootfs/rootfs-forky-amd64.tar.zst
# on an AGE-ONLY check ("is 0d old (<=5d limit) -- reusing").  That tarball had
# been built on 12-20 from the PREVIOUS snapshot, before the re-pin to
# a newer snapshot; the image then carried apt 3.3.7, passwd 1:4.20.4-1,
# libaudit1 1:4.2.1-1.3, libgmp10 2:6.3.0+dfsg-5+b2, libdebconfclient0 0.283,
# libc6-udeb 2.43-8 and provenance-gate failed 17 rows as "not in the pinned
# snapshot (unknown origin)".
#
# What this checks:
#   1. build/check-rootfs-snapshot.sh (the guard the layers stage calls):
#        matching snapshot        -> rc 0 (reuse)
#        different snapshot       -> rc 1, names both ids
#        missing provenance file  -> rc 1, says so
#        no snapshot= line        -> rc 1, says so
#        plus empty/duplicated snapshot= lines, CRLF, absent tarball
#   2. the pre-fix reuse path (age only, no snapshot comparison) REUSES the
#      stale-provenance fixture -- i.e. the old code path fails this test --
#      and the guard rejects the same fixture.
#   3. the real ensure_base_tarball_fresh() from build-squashfs-layers.sh, run
#      against a fixture tree with build-base-rootfs.sh stubbed: a tarball
#      whose provenance matches the pin is REUSED (generator not run); a
#      different snapshot / missing sidecar / no snapshot= line is REGENERATED
#      with the reason in the log.
#   4. build/build-base-rootfs.sh writes the sidecar for the tarball it
#      produces, so the next run can compare it with the pin.
#   5. Makefile/test wiring is not needed: the guard is called from the stage,
#      and this file is listed in the `parity` test target.
#
# No snapshot id is hard-coded: the pinned id comes from release.conf
# (ncz_pin_snapshot); fixtures use synthetic ids.
#
# Usage: bash build/test-rootfs-snapshot.sh
#   GUARD=<path>   test another copy of the guard script
#   LAYERS=<path>  test another copy of build-squashfs-layers.sh
#   GENERATOR=<path> test another copy of build-base-rootfs.sh
set -uo pipefail

HERE="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
ROOT="$(cd "$HERE/.." && pwd)"
GUARD="${GUARD:-$ROOT/build/check-rootfs-snapshot.sh}"
LAYERS="${LAYERS:-$ROOT/build/build-squashfs-layers.sh}"
GENERATOR="${GENERATOR:-$ROOT/build/build-base-rootfs.sh}"
# shellcheck source=lib/mirror-apt-opts.sh
. "$ROOT/build/lib/mirror-apt-opts.sh"
PIN="$(ncz_pin_snapshot "$ROOT")" || { echo "FAIL: release.conf has no valid snapshot pin" >&2; exit 1; }

PASS=0; FAIL=0
ok()  { PASS=$((PASS + 1)); printf 'ok   %s\n' "$1"; }
bad() { FAIL=$((FAIL + 1)); printf 'FAIL %s\n' "$1" >&2; [ -n "${2:-}" ] && printf '%s\n' "$2" | sed 's/^/     /' >&2; }

W="$(mktemp -d "${TMPDIR:-$HOME}/ncz-rootsnap.XXXXXX")"
trap 'rm -rf "$W"' EXIT

# Synthetic (non-pin) ids for the fixtures; pick ones that can never equal the
# real pin, so a re-pin cannot silently turn a "different snapshot" case into a
# matching one.
OTHER_A="20260101T000000Z"
OTHER_B="20260102T000000Z"
[ "$PIN" != "$OTHER_A" ] || OTHER_A="20250101T000000Z"
[ "$PIN" != "$OTHER_B" ] || OTHER_B="20250102T000000Z"

mkrootfs() {  # <tarball> <prov-line>...
    local tar="$1"; shift
    rm -f "$tar" "${tar}.NCZ_ROOTFS_PROVENANCE.txt"
    printf 'rootfs-bytes\n' > "$tar"
    [ "$#" -gt 0 ] && printf '%s\n' "$@" > "${tar}.NCZ_ROOTFS_PROVENANCE.txt"
    true
}

run_guard() {  # <tarball> -> rc ; output in $W/g.out
    bash "$GUARD" --tarball "$1" --label fixture > "$W/g.out" 2>&1
}

# --- 1. the guard ----------------------------------------------------------
echo "== 1. check-rootfs-snapshot.sh =="
if [ ! -r "$GUARD" ]; then
    bad "guard script missing: $GUARD"
else
    mkrootfs "$W/t-ok.tar.zst" \
        "source=https://snapshot.debian.org/archive/debian/$PIN" \
        "snapshot=$PIN" "suite=forky" "arch=amd64" "built=2026-12-21T00:00:00Z"
    run_guard "$W/t-ok.tar.zst"; rc=$?
    [ "$rc" = 0 ] && ok "matching snapshot -> reuse (rc 0)" || bad "matching snapshot was rejected (rc=$rc)" "$(cat "$W/g.out")"

    mkrootfs "$W/t-old.tar.zst" \
        "source=https://snapshot.debian.org/archive/debian/$OTHER_A" \
        "snapshot=$OTHER_A" "suite=forky" "arch=amd64" "built=2026-12-20T00:00:00Z"
    run_guard "$W/t-old.tar.zst"; rc=$?
    if [ "$rc" = 1 ] && grep -q "snapshot $OTHER_A != pin $PIN" "$W/g.out"; then
        ok "different snapshot -> regenerate, names 'snapshot $OTHER_A != pin $PIN'"
    else
        bad "different snapshot: rc=$rc, wanted 1 and the ids in the message" "$(cat "$W/g.out")"
    fi

    mkrootfs "$W/t-nofile.tar.zst" "source=x"
    rm -f "$W/t-nofile.tar.zst.NCZ_ROOTFS_PROVENANCE.txt"
    run_guard "$W/t-nofile.tar.zst"; rc=$?
    if [ "$rc" = 1 ] && grep -q "missing provenance file" "$W/g.out" && grep -q "$PIN" "$W/g.out"; then
        ok "missing provenance file -> regenerate, says missing and names the pin"
    else
        bad "missing provenance file: rc=$rc, wanted 1 with 'missing provenance file' + pin" "$(cat "$W/g.out")"
    fi

    mkrootfs "$W/t-noline.tar.zst" \
        "source=https://snapshot.debian.org/archive/debian/$PIN" "built=2026-12-21T00:00:00Z"
    run_guard "$W/t-noline.tar.zst"; rc=$?
    if [ "$rc" = 1 ] && grep -q "no snapshot= line" "$W/g.out"; then
        ok "missing snapshot= line -> regenerate, says 'no snapshot= line'"
    else
        bad "missing snapshot= line: rc=$rc, wanted 1 with 'no snapshot= line'" "$(cat "$W/g.out")"
    fi

    mkrootfs "$W/t-empty.tar.zst" "snapshot=" "built=x"
    run_guard "$W/t-empty.tar.zst"; rc=$?
    if [ "$rc" = 1 ] && grep -q "empty snapshot= line" "$W/g.out"; then
        ok "empty snapshot= line -> regenerate (not read as a match)"
    else
        bad "empty snapshot= line: rc=$rc, wanted 1" "$(cat "$W/g.out")"
    fi

    mkrootfs "$W/t-dupe.tar.zst" "snapshot=$PIN" "snapshot=$OTHER_A"
    run_guard "$W/t-dupe.tar.zst"; rc=$?
    if [ "$rc" = 1 ] && grep -q "ambiguous provenance" "$W/g.out"; then
        ok "duplicated snapshot= lines -> regenerate (ambiguous, never a match)"
    else
        bad "duplicated snapshot=: rc=$rc, wanted 1" "$(cat "$W/g.out")"
    fi

    mkrootfs "$W/t-crlf.tar.zst" "snapshot=$PIN"$'\r' "built=x"
    run_guard "$W/t-crlf.tar.zst"; rc=$?
    [ "$rc" = 0 ] && ok "a CR-terminated snapshot= line still matches after trimming" \
        || bad "trailing CR made a matching snapshot fail (rc=$rc)" "$(cat "$W/g.out")"

    printf 'rootfs-bytes\n' > "$W/t-absent.tar.zst"
    rm -f "$W/t-absent.tar.zst.NCZ_ROOTFS_PROVENANCE.txt" "$W/t-missing.tar.zst" "$W/t-missing.tar.zst.NCZ_ROOTFS_PROVENANCE.txt"
    run_guard "$W/t-missing.tar.zst"; rc=$?
    if [ "$rc" = 1 ] && grep -q "tarball missing" "$W/g.out"; then
        ok "absent tarball -> regenerate"
    else
        bad "absent tarball: rc=$rc, wanted 1 with 'tarball missing'" "$(cat "$W/g.out")"
    fi

    # --release-conf points the pin parser at another checkout: a tarball built
    # from that tree's pin matches it and is stale against this tree's pin.
    mkdir -p "$W/alt"
    cp "$ROOT/release.conf" "$W/alt/release.conf"
    sed -i "s/^NCZ_BASE_MIRROR_SNAPSHOT=.*/NCZ_BASE_MIRROR_SNAPSHOT=\"$OTHER_B\"/" "$W/alt/release.conf"
    mkrootfs "$W/t-alt.tar.zst" "snapshot=$OTHER_B"
    bash "$GUARD" --tarball "$W/t-alt.tar.zst" --label fixture --release-conf "$W/alt/release.conf" > "$W/g.out" 2>&1; rc=$?
    [ "$rc" = 0 ] && ok "--release-conf: a tarball from that tree's pin matches it" \
        || bad "--release-conf: that tree's pin was rejected (rc=$rc)" "$(cat "$W/g.out")"
    run_guard "$W/t-alt.tar.zst"; rc=$?
    [ "$rc" = 1 ] && ok "--release-conf: the same tarball is stale against THIS tree's pin" \
        || bad "--release-conf: THIS tree's pin accepted $OTHER_B (rc=$rc)" "$(cat "$W/g.out")"

    printf 'NCZ_BASE_MIRROR_SNAPSHOT="%s"\n' "$OTHER_A" > "$W/alt/custom pin.conf"
    ln -s 'alt/custom pin.conf' "$W/linked.conf"
    mkdir -p "$W/link"
    ln -s '../alt/custom pin.conf' "$W/link/release.conf"
    for conf in "$W/alt/custom pin.conf" "$W/linked.conf" "$W/link/release.conf"; do
        if bash "$GUARD" --tarball "$W/t-old.tar.zst" --release-conf "$conf" > "$W/g.out" 2>&1; then
            ok "--release-conf reuses a tarball matching $conf"
        else
            bad "--release-conf rejected a tarball matching $conf" "$(cat "$W/g.out")"
        fi
        bash "$GUARD" --tarball "$W/t-alt.tar.zst" --release-conf "$conf" > "$W/g.out" 2>&1; rc=$?
        if [ "$rc" = 1 ] && grep -q "snapshot $OTHER_B != pin $OTHER_A" "$W/g.out"; then
            ok "--release-conf rejects a tarball from a different pin than $conf"
        else
            bad "--release-conf did not compare against the pin in $conf (rc=$rc)" "$(cat "$W/g.out")"
        fi
    done

    cp "$W/alt/custom pin.conf" "$W/alt/-"
    if (cd "$W/alt" && bash "$GUARD" --tarball ../t-old.tar.zst --release-conf -) \
        < /dev/null > "$W/g.out" 2>&1; then
        ok "--release-conf opens a relative file named -"
    else
        bad "--release-conf rejected a file named -" "$(cat "$W/g.out")"
    fi
    conf="$W/alt/custom pin.conf"
    for second in "$OTHER_A" "$OTHER_B"; do
        printf 'NCZ_BASE_MIRROR_SNAPSHOT="%s"\n' "$OTHER_A" "$second" > "$conf"
        bash "$GUARD" --tarball "$W/t-old.tar.zst" --release-conf "$conf" > "$W/g.out" 2>&1; rc=$?
        if [ "$rc" = 1 ] && grep -q 'no valid NCZ_BASE_MIRROR_SNAPSHOT pin' "$W/g.out"; then
            ok "--release-conf rejects duplicate assignments ($OTHER_A, $second)"
        else
            bad "--release-conf accepted a duplicate snapshot pin (rc=$rc)" "$(cat "$W/g.out")"
        fi
    done
    for value in "\"$OTHER_A" "$OTHER_A\""; do
        printf 'NCZ_BASE_MIRROR_SNAPSHOT=%s\n' "$value" > "$conf"
        bash "$GUARD" --tarball "$W/t-old.tar.zst" --release-conf "$conf" > "$W/g.out" 2>&1; rc=$?
        if [ "$rc" = 1 ] && grep -q 'no valid NCZ_BASE_MIRROR_SNAPSHOT pin' "$W/g.out"; then
            ok "--release-conf rejects a pin with an unmatched quote"
        else
            bad "--release-conf accepted a pin with an unmatched quote (rc=$rc)" "$(cat "$W/g.out")"
        fi
    done
    timeout 2 bash "$GUARD" --tarball "$W/t-old.tar.zst" --release-conf > "$W/g.out" 2>&1; rc=$?
    [ "$rc" = 2 ] && ok "--release-conf without a value exits with a usage error" \
        || bad "--release-conf without a value returned $rc (expected 2)"

fi

# --- 2. the pre-fix behaviour, and the guard rejects the same fixture ------
echo "== 2. the pre-fix (age-only) path vs the guard =="
# What the old code did: a file that exists and is younger than the limit is
# reused with no other question asked.  Reproduce that check on the stale
# fixture and show it says "reuse", while the guard rejects it.
STALE_TAR="$W/t-prefix.tar.zst"
mkrootfs "$STALE_TAR" "snapshot=$OTHER_A"
age_days=$(( ( $(date +%s) - $(stat -c %Y "$STALE_TAR") ) / 86400 ))
max_age_days=5
old_decision=regenerate
if [ -f "$STALE_TAR" ] && [ "$age_days" -le "$max_age_days" ]; then old_decision=reuse; fi
[ "$old_decision" = reuse ] && ok "the pre-fix age-only check reuses the stale-provenance fixture (bug reproduced)" \
    || bad "the age-only fixture is not fresh enough to reproduce the old bug (age=${age_days}d)"
run_guard "$STALE_TAR"; rc=$?
[ "$rc" = 1 ] && ok "the guard rejects the fixture the age-only check reused" \
    || bad "the guard accepted the stale-provenance fixture (rc=$rc)" "$(cat "$W/g.out")"

# --- 3. the real ensure_base_tarball_fresh() -------------------------------
echo "== 3. ensure_base_tarball_fresh() (build-squashfs-layers.sh) =="
# Extract the function from the script under test, exactly as the other tests
# in this tree do (test-base-stamp.sh, test-amd64-dracut-isolation.sh).
if [ ! -r "$LAYERS" ]; then
    bad "layers script missing: $LAYERS"
else
    awk '/^ensure_base_tarball_fresh\(\)\{/{f=1} f{print} f&&/^}$/{f=0}' "$LAYERS" > "$W/fn.sh"
    if [ -s "$W/fn.sh" ]; then ok "ensure_base_tarball_fresh extracted from build-squashfs-layers.sh"
    else bad "could not extract ensure_base_tarball_fresh from $LAYERS"; fi
    if grep -q 'check-rootfs-snapshot.sh' "$W/fn.sh"; then
        ok "the reuse path calls the snapshot guard"
    else
        bad "ensure_base_tarball_fresh does not call check-rootfs-snapshot.sh"
    fi

    # Fixture tree: a copy of this checkout's release.conf (the pin), the real
    # guard, and a stubbed generator that records that it ran.
    F="$W/fixture"; mkdir -p "$F/build" "$F/assets/rootfs"
    cp "$ROOT/release.conf" "$F/release.conf"
    cp "$GUARD" "$F/build/check-rootfs-snapshot.sh"
    cp "$ROOT/build/lib/mirror-apt-opts.sh" "$F/build/mirror-apt-opts.sh" 2>/dev/null || true
    mkdir -p "$F/build/lib"
    cp "$ROOT/build/lib/mirror-apt-opts.sh" "$F/build/lib/mirror-apt-opts.sh"
    cat > "$F/build/build-base-rootfs.sh" <<'EOF'
#!/bin/bash
echo "GEN $2" >> "$GEN_LOG"
# Mimic the real generator: writes the tarball AND its provenance sidecar.
printf 'rootfs-bytes\n' > "$2"
{
    echo "source=https://snapshot.debian.org/archive/debian/$NCZ_BASE_MIRROR_SNAPSHOT"
    echo "snapshot=$NCZ_BASE_MIRROR_SNAPSHOT"
    echo "suite=forky"
    echo "arch=${4:-amd64}"
} > "$2.NCZ_ROOTFS_PROVENANCE.txt"
EOF
    chmod +x "$F/build/build-base-rootfs.sh"

    TAR="$F/assets/rootfs/rootfs-forky-amd64.tar.zst"
    run_fresh() {  # -> log in $W/l.out ; GEN_LOG in $W/gen.log
        : > "$W/gen.log"
        ( set +e
          export ROOT="$F" BASE_TARBALL="$TAR" NCZ_TARGET_ARCH=amd64 GEN_LOG="$W/gen.log"
          # the generator stub needs the pin too (the real one sources
          # release.conf, which the stub does not).
          NCZ_BASE_MIRROR_SNAPSHOT="$PIN" export NCZ_BASE_MIRROR_SNAPSHOT
          log(){ echo "$*"; }
          eval "$(cat "$W/fn.sh")"
          ensure_base_tarball_fresh
        ) > "$W/l.out" 2>&1
    }

    # (a) fresh sidecar naming the pin -> reused, generator NOT run.
    mkrootfs "$TAR" "snapshot=$PIN" "suite=forky" "arch=amd64"
    touch "$TAR"
    run_fresh; rc=$?
    if [ "$rc" = 0 ] && [ ! -s "$W/gen.log" ] && grep -q -- '-- reusing' "$W/l.out"; then
        ok "tarball with the pinned snapshot's sidecar is reused (generator not run)"
    else
        bad "dedup (fresh) rc=$rc" "$(cat "$W/l.out"; cat "$W/gen.log")"
    fi

    # (b) sidecar naming ANOTHER snapshot -> regenerated, reason names both ids.
    mkrootfs "$TAR" "snapshot=$OTHER_A" "suite=forky" "arch=amd64"
    touch "$TAR"
    run_fresh; rc=$?
    if [ "$rc" = 0 ] && grep -q "GEN $TAR" "$W/gen.log" \
            && grep -q "snapshot $OTHER_A != pin $PIN" "$W/l.out" \
            && grep -q -- '-- regenerating' "$W/l.out"; then
        ok "tarball from another snapshot is regenerated, with the reason"
    else
        bad "dedup (stale snapshot) rc=$rc" "$(cat "$W/l.out"; cat "$W/gen.log")"
    fi

    # (c) no sidecar at all -> regenerated.
    mkrootfs "$TAR" "snapshot=$PIN"
    rm -f "$TAR.NCZ_ROOTFS_PROVENANCE.txt"
    touch "$TAR"
    run_fresh; rc=$?
    if [ "$rc" = 0 ] && grep -q "GEN $TAR" "$W/gen.log" \
            && grep -q 'missing provenance file' "$W/l.out"; then
        ok "tarball with no provenance sidecar is regenerated"
    else
        bad "dedup (no sidecar) rc=$rc" "$(cat "$W/l.out"; cat "$W/gen.log")"
    fi

    # (d) sidecar without a snapshot= line -> regenerated.
    mkrootfs "$TAR" "source=x" "built=x"
    touch "$TAR"
    run_fresh; rc=$?
    if [ "$rc" = 0 ] && grep -q "GEN $TAR" "$W/gen.log" \
            && grep -q 'no snapshot= line' "$W/l.out"; then
        ok "provenance with no snapshot= line is regenerated"
    else
        bad "dedup (no snapshot=) rc=$rc" "$(cat "$W/l.out"; cat "$W/gen.log")"
    fi

    # (e) the age gate still fires first, and still says so.
    mkrootfs "$TAR" "snapshot=$PIN"
    touch -d '10 days ago' "$TAR"
    run_fresh; rc=$?
    if [ "$rc" = 0 ] && grep -q "GEN $TAR" "$W/gen.log" \
            && grep -q -- 'd old (>5d limit) -- regenerating' "$W/l.out"; then
        ok "an aged tarball is still regenerated by the age limit"
    else
        bad "dedup (aged) rc=$rc" "$(cat "$W/l.out"; cat "$W/gen.log")"
    fi

    # (f) absent tarball -> generated (as before).
    rm -f "$TAR" "$TAR.NCZ_ROOTFS_PROVENANCE.txt"
    run_fresh; rc=$?
    if [ "$rc" = 0 ] && grep -q "GEN $TAR" "$W/gen.log" \
            && grep -q 'absent -- generating' "$W/l.out"; then
        ok "an absent tarball is generated"
    else
        bad "dedup (absent) rc=$rc" "$(cat "$W/l.out"; cat "$W/gen.log")"
    fi
fi

# --- 4. the generator writes the sidecar -----------------------------------
echo "== 4. build-base-rootfs.sh writes the sidecar =="
if [ ! -r "$GENERATOR" ]; then
    bad "generator missing: $GENERATOR"
else
    if grep -q 'NCZ_ROOTFS_PROVENANCE.txt' "$GENERATOR" && grep -q '^    echo "snapshot=' "$GENERATOR"; then
        ok "build-base-rootfs.sh writes <tarball>.NCZ_ROOTFS_PROVENANCE.txt with a snapshot= line"
    else
        bad "build-base-rootfs.sh does not write the provenance sidecar"
    fi
    # The sidecar must describe THIS artifact (per-tarball path), not a shared
    # directory -- an amd64 and an arm64 tarball are built separately and would
    # otherwise overwrite each other's record.
    if grep -q '> "${OUT}.NCZ_ROOTFS_PROVENANCE.txt"' "$GENERATOR"; then
        ok "the sidecar is written next to the tarball it describes"
    else
        bad "the sidecar is not keyed to the output tarball path"
    fi
fi

echo
echo "== rootfs snapshot tests: $PASS passed, $FAIL failed =="
[ "$FAIL" -eq 0 ]
