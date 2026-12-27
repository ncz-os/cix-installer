#!/bin/bash
# test-stage-amd64-kernel.sh -- build/stage-amd64-kernel.sh must stage the
# EXACT contract-pinned amd64 build for BOTH kernel lines (stable + next), not
# a same-name wrong-bytes build, and fail closed on any drift.
#
# Why (2026-11-07 rc4 repin, carried into the two-line P3a staging): the shared
# kernel-staging pool can hold several dirs with the SAME KVER/PKGVERSION but
# different binaries (e.g. a repacked NCZ-Maintainer rebuild). KVER + PKGVERSION
# alone cannot tell them apart. The two-line stage script resolves each line's
# pin from assets/kernel/KERNEL-LINES (ncz_kl_kver / ncz_kl_pkg) and pins the
# exact bytes by the package ledger sha256 (name + version + arch). A pool dir
# whose deb bytes differ from the ledger hash is refused; an env override
# (NCZ_AMD64_<LINE>_SRC) wins but is still sha256-checked.
#
# Run: bash build/test-stage-amd64-kernel.sh     Exit 0 = all cases pass.
set -uo pipefail
HERE="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
REPO="$(cd "$HERE/.." && pwd)"
# Scratch lives inside the repo (never a tmpfs); cleaned on exit.
W="$REPO/.stage-amd64-kernel-test.$$"; mkdir -p "$W"; trap 'rm -rf "$W"' EXIT
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); echo "  PASS  $1"; }
bad() { FAIL=$((FAIL+1)); echo "  FAIL  $1"; [ -n "${2:-}" ] && printf '%s\n' "$2" | sed 's/^/        /'; }

# Contract values, asked of the helper -- never hardcoded.
# shellcheck source=lib/kernel-lines.sh
source "$REPO/build/lib/kernel-lines.sh"
KST="$(ncz_kl_kver stable amd64)"; PST="$(ncz_kl_pkg stable amd64)"
KNX="$(ncz_kl_kver next amd64)";   PNX="$(ncz_kl_pkg next amd64)"
sha() { sha256sum "$1" | cut -d' ' -f1; }

POOL="$W/shared/kernel-staging"
# mkpool <line> <kver> <pkgver> <content-tag>: a shared pool dir holding the
# pinned image+headers pair (fake bytes; hashes computed, never invented).
mkpool() {
    local d="$POOL/amd64-$1" k="$2" p="$3" tag="$4"
    mkdir -p "$d"
    printf '%s\n' "$k" > "$d/KVER"; printf '%s\n' "$p" > "$d/PKGVERSION"
    printf '%s-img\n' "$tag" > "$d/linux-image-${k}_${p}_amd64.deb"
    printf '%s-hdr\n' "$tag" > "$d/linux-headers-${k}_${p}_amd64.deb"
}
# mkrepo <dir>: a minimal repo carrying the stage script + its libs + the real
# KERNEL-LINES, plus a ledger pinning exactly the staged pool bytes.
mkrepo() {
    local r="$1" line k p d
    mkdir -p "$r/build/lib" "$r/assets/kernel" "$r/manifests"
    cp "$REPO/build/stage-amd64-kernel.sh" "$r/build/"
    cp "$REPO/build/lib/kernel-lines.sh" "$r/build/lib/"
    cp "$REPO/build/lib/ncz-site.sh" "$r/build/lib/"
    cp "$REPO/assets/kernel/KERNEL-LINES" "$r/assets/kernel/"
    : > "$r/manifests/ncz-packages.tsv"
    for line in stable next; do
        if [ "$line" = stable ]; then k="$KST"; p="$PST"; else k="$KNX"; p="$PNX"; fi
        d="$POOL/amd64-$line"
        printf 'linux-image-%s\t%s\tamd64\t%s\tbuild/stage-amd64-kernel.sh\tfixture\t%s line image\n' \
            "$k" "$p" "$(sha "$d/linux-image-${k}_${p}_amd64.deb")" "$line" >> "$r/manifests/ncz-packages.tsv"
        printf 'linux-headers-%s\t%s\tamd64\t%s\tbuild/stage-amd64-kernel.sh\tfixture\t%s line headers\n' \
            "$k" "$p" "$(sha "$d/linux-headers-${k}_${p}_amd64.deb")" "$line" >> "$r/manifests/ncz-packages.tsv"
    done
}
stage() {
    NCZ_YOCTO_SHARED_DIR="$W/shared" XDG_CONFIG_HOME="$W/noconf" \
    NCZ_AMD64_STAGE_ROOT="$1/assets/kernel" NCZ_AMD64_MANIFEST="$1/manifests/ncz-packages.tsv" \
    bash "$1/build/stage-amd64-kernel.sh" "${2:-all}" 2>&1
}

# Both lines' pool dirs with the correct (ledger-pinned) bytes.
mkpool stable "$KST" "$PST" stable
mkpool next   "$KNX" "$PNX" next

echo "=== both contract lines stage with ledger-matching hashes ==="
r="$W/r1"; mkrepo "$r"
out=$(stage "$r"); rc=$?
gs=$(cat "$r/assets/kernel/amd64-stable/linux-image-${KST}_${PST}_amd64.deb" 2>/dev/null)
gn=$(cat "$r/assets/kernel/amd64-next/linux-image-${KNX}_${PNX}_amd64.deb" 2>/dev/null)
if [ "$rc" = 0 ] && [ "$gs" = stable-img ] && [ "$gn" = next-img ]; then
    ok "staged both pinned lines (stable + next) into their own pool dirs"
else bad "two-line staging failed (rc=$rc, stable='$gs' next='$gn')" "$out"; fi

echo "=== a same-name wrong-bytes build is refused by the ledger sha256 ==="
# The exact-build guarantee: a pool dir with the SAME KVER/PKGVERSION but
# different bytes (a different build) must not stage -- the ledger hash pins
# the exact binary, not the first same-name match.
r="$W/r2"; mkrepo "$r"
mkpool stable "$KST" "$PST" wrongbuild   # overwrite stable pool with other bytes
out=$(stage "$r" stable); rc=$?
if [ "$rc" != 0 ] && printf '%s' "$out" | grep -q sha256 \
   && ! ls "$r/assets/kernel/amd64-stable/"*.deb >/dev/null 2>&1; then
    ok "same-name wrong-bytes build refused by sha256; nothing left staged (rc=$rc)"
else bad "wrong-bytes build not refused cleanly (rc=$rc)" "$out"; fi
mkpool stable "$KST" "$PST" stable        # restore correct bytes

echo "=== a staged deb whose sha256 differs from the ledger is refused ==="
r="$W/r3"; mkrepo "$r"
# Corrupt the ledger hash for the stable image (pin no longer matches the bytes).
awk -F'\t' -v OFS='\t' -v n="linux-image-${KST}" '$1==n {$4="0000000000000000000000000000000000000000000000000000000000000000"} {print}' \
    "$r/manifests/ncz-packages.tsv" > "$r/manifests/ncz-packages.tsv.tmp" \
    && mv "$r/manifests/ncz-packages.tsv.tmp" "$r/manifests/ncz-packages.tsv"
out=$(stage "$r" stable); rc=$?
if [ "$rc" != 0 ] && printf '%s' "$out" | grep -q sha256 \
   && ! ls "$r/assets/kernel/amd64-stable/"*.deb >/dev/null 2>&1; then
    ok "sha256 mismatch refused and nothing left staged (rc=$rc)"
else bad "sha256 mismatch not refused cleanly (rc=$rc)" "$out"; fi

echo "=== a missing source pool dir for a line is refused ==="
r="$W/r4"; mkrepo "$r"
rm -rf "$POOL/amd64-next"
out=$(stage "$r"); rc=$?
if [ "$rc" != 0 ] && printf '%s' "$out" | grep -q 'missing pinned amd64 next source directory'; then
    ok "missing next pool dir refused (rc=$rc)"
else bad "missing next pool dir not refused clearly (rc=$rc)" "$out"; fi
mkpool next "$KNX" "$PNX" next            # restore

echo "=== versioned pool dirs (amd64-stable-<kver>-<stamp>) resolve by KVER sidecar for both lines ==="
r="$W/r4v"; mkrepo "$r"
# Publish both lines the way build/publish-amd64-kernel.sh names them: one
# versioned directory per kernel; the unversioned amd64-<line> names are gone.
for line in stable next; do
    if [ "$line" = stable ]; then k="$KST"; p="$PST"; else k="$KNX"; p="$PNX"; fi
    mkdir -p "$POOL/amd64-stable-${k}-20261121"
    cp "$POOL/amd64-$line"/* "$POOL/amd64-stable-${k}-20261121/"
done
# A stale older build of the same line must lose to the pinned KVER.
mkdir -p "$POOL/amd64-stable-0.0.1-t2-ncz-20200101"; printf '0.0.1-t2-ncz\n' > "$POOL/amd64-stable-0.0.1-t2-ncz-20200101/KVER"
mv "$POOL/amd64-stable" "$POOL/.hold-stable"; mv "$POOL/amd64-next" "$POOL/.hold-next"
out=$(stage "$r"); rc=$?
if [ "$rc" = 0 ] && [ "$(cat "$r/assets/kernel/amd64-stable/KVER")" = "$KST" ] && [ "$(cat "$r/assets/kernel/amd64-next/KVER")" = "$KNX" ]; then
    ok "both lines staged from versioned pool dirs"
else bad "versioned pool dirs not resolved (rc=$rc)" "$out"; fi
mv "$POOL/amd64-stable-${KNX}-20261121" "$POOL/amd64-next-${KNX}-r2-20261221"
out=$(stage "$r" next); rc=$?
if [ "$rc" = 0 ] && [[ "$out" == *"amd64-next-${KNX}-r2-20261221"* ]]; then
    ok "next line staged from its versioned amd64-next directory"
else bad "versioned amd64-next directory not resolved (rc=$rc)" "$out"; fi
rm -rf "$POOL"/amd64-stable-* "$POOL/amd64-next-${KNX}-r2-20261221"
mv "$POOL/.hold-stable" "$POOL/amd64-stable"; mv "$POOL/.hold-next" "$POOL/amd64-next"

echo "=== a pool dir missing the pinned headers deb is refused ==="
r="$W/r5"; mkrepo "$r"
rm -f "$POOL/amd64-stable/linux-headers-${KST}_${PST}_amd64.deb"
out=$(stage "$r" stable); rc=$?
if [ "$rc" != 0 ] && printf '%s' "$out" | grep -q 'missing pinned image/header pair'; then
    ok "incomplete image/header pair refused (rc=$rc)"
else bad "incomplete pair not refused clearly (rc=$rc)" "$out"; fi
mkpool stable "$KST" "$PST" stable        # restore

echo "=== NCZ_AMD64_STABLE_SRC override wins, and is still sha256-checked ==="
r="$W/r6"; mkrepo "$r"
# An alternate build dir with the SAME pin name but different bytes: the
# override selects it, but the ledger sha256 must still refuse the mismatch.
ALT="$W/alt-stable"; mkdir -p "$ALT"
printf 'alt-img\n' > "$ALT/linux-image-${KST}_${PST}_amd64.deb"
printf 'alt-hdr\n' > "$ALT/linux-headers-${KST}_${PST}_amd64.deb"
out=$(NCZ_AMD64_STABLE_SRC="$ALT" stage "$r" stable); rc=$?
if [ "$rc" != 0 ] && printf '%s' "$out" | grep -q sha256; then
    ok "override to a different build is refused by the sha256 check (rc=$rc)"
else bad "override to a different build was staged" "$out"; fi
# An override whose bytes MATCH the ledger stages (override wins over pool dir).
printf '%s-img\n' stable > "$ALT/linux-image-${KST}_${PST}_amd64.deb"
printf '%s-hdr\n' stable > "$ALT/linux-headers-${KST}_${PST}_amd64.deb"
out=$(NCZ_AMD64_STABLE_SRC="$ALT" stage "$r" stable); rc=$?
got=$(cat "$r/assets/kernel/amd64-stable/linux-image-${KST}_${PST}_amd64.deb" 2>/dev/null)
if [ "$rc" = 0 ] && [ "$got" = stable-img ]; then
    ok "override with ledger-matching bytes stages (override wins)"
else bad "override with matching bytes rejected (rc=$rc)" "$out"; fi

echo "=== the 7.4 next line stages (operator 2026-11-09 22:20Z line switch) ==="
r="$W/r7"; mkrepo "$r"
out=$(stage "$r" next); rc=$?
got=$(cat "$r/assets/kernel/amd64-next/linux-image-${KNX}_${PNX}_amd64.deb" 2>/dev/null)
case "$KNX" in
    7.4.*) series_ok=1 ;;
    *) series_ok=0 ;;
esac
if [ "$rc" = 0 ] && [ "$got" = next-img ] && [ "$series_ok" = 1 ]; then
    ok "next line $KNX (7.4 series) staged"
else bad "7.4 next line not staged (rc=$rc, kver=$KNX)" "$out"; fi

echo "=== conflicting ledger hashes for one name+version+arch fail closed ==="
r="$W/r8"; mkrepo "$r"
# Parallel jobs appending a CONFLICTING hash for the same pin must be refused.
# Build a copy whose stable-image row (matched by name+version+arch, not line
# number) carries a zeroed hash, then append the original (correct) rows: the
# union holds two different sha256s for one (name, version, arch) key.
awk -F'\t' -v OFS='\t' -v n="linux-image-${KST}" -v p="$PST" \
    '($1==n && $2==p && $3=="amd64") {$4="0000000000000000000000000000000000000000000000000000000000000000"} {print}' \
    "$r/manifests/ncz-packages.tsv" > "$r/manifests/ncz-packages.tsv.tmp"
cat "$r/manifests/ncz-packages.tsv.tmp" "$r/manifests/ncz-packages.tsv" > "$r/manifests/ncz-packages.tsv.new" \
    && mv "$r/manifests/ncz-packages.tsv.new" "$r/manifests/ncz-packages.tsv" && rm -f "$r/manifests/ncz-packages.tsv.tmp"
# Prove the fixture is GENUINELY conflicted (>=2 distinct hashes for the key) so
# the negative test cannot pass vacuously if the awk ever stops matching.
distinct=$(awk -F'\t' -v n="linux-image-${KST}" -v p="$PST" \
    '($1==n && $2==p && $3=="amd64"){h[$4]=1} END{print length(h)}' "$r/manifests/ncz-packages.tsv")
if [ "$distinct" -ge 2 ]; then
    out=$(stage "$r" stable); rc=$?
    # Require a non-zero exit; accept the precise conflict message (the wording
    # stage-amd64-kernel.sh emits) so a different refusal reason is not mistaken
    # for the conflict guard.
    if [ "$rc" != 0 ] && printf '%s' "$out" | grep -q 'conflicting ledger sha256s'; then
        ok "conflicting ledger hashes refused (rc=$rc, $distinct distinct hashes in fixture)"
    else bad "conflicting ledger hashes not refused (rc=$rc)" "$out"; fi
else
    bad "conflict fixture not built (only $distinct distinct hash for linux-image-${KST})"
fi

echo "=== identical duplicate ledger rows collapse (parallel-job appends) ==="
r="$W/r9"; mkrepo "$r"
cat "$r/manifests/ncz-packages.tsv" "$r/manifests/ncz-packages.tsv" > "$r/manifests/ncz-packages.tsv.tmp" \
    && mv "$r/manifests/ncz-packages.tsv.tmp" "$r/manifests/ncz-packages.tsv"
out=$(stage "$r"); rc=$?
[ "$rc" = 0 ] && ok "identical duplicate rows still stage (one hash per name+version+arch)" \
    || bad "identical duplicate rows rejected (rc=$rc)" "$out"

echo "=== the real ledger pins both amd64 lines with well-formed sha256s ==="
# `python3 - FILE KST PST KNX PNX` reads the SCRIPT from stdin (the '-' flag);
# the trailing words become sys.argv[1:] -- argv[1]=FILE, argv[2]=KST, argv[3]=PST,
# argv[4]=KNX, argv[5]=PNX. The data is read from the FILE argument, not stdin.
python3 - "$REPO/manifests/ncz-packages.tsv" "$KST" "$PST" "$KNX" "$PNX" <<'PY' \
    && ok "real ledger: versioned rows for both amd64 lines, 64-hex sha256 each" \
    || bad "real ledger lacks a pinned amd64 line row or its sha256 is malformed"
import csv, sys
assert len(sys.argv) == 6, f"expected FILE + 4 pin args, got {sys.argv[1:]}"
ledger, kst, pst, knx, pnx = sys.argv[1:6]
want = {(f"linux-{kind}-{k}", p) for k, p in ((kst, pst), (knx, pnx)) for kind in ("image", "headers")}
seen = {}
for row in csv.reader(open(ledger), delimiter="\t"):
    if len(row) < 4 or row[2] != "amd64":
        continue
    key = (row[0], row[1])
    if key in want:
        s = row[3]
        assert len(s) == 64 and all(c in "0123456789abcdef" for c in s), f"{key}: bad sha256 {s!r}"
        if key in seen:
            assert seen[key] == s, f"{key}: conflicting ledger hashes"
        seen[key] = s
assert set(seen) == want, f"missing ledger rows: {sorted(want - set(seen))}"
PY

# Exercise a future plus-r version with synthetic bytes and ledger rows.
PNX="${KNX}+r1"
mkpool next "$KNX" "$PNX" future
r="$W/plus-r"; mkrepo "$r"
sed "s/^PKG_next_amd64=.*/PKG_next_amd64=${PNX}/" "$r/assets/kernel/KERNEL-LINES" > "$r/lines.new"
mv "$r/lines.new" "$r/assets/kernel/KERNEL-LINES"
out=$(stage "$r"); rc=$?
[ "$rc" = 0 ] && [ "$(cat "$r/assets/kernel/amd64-next/PKGVERSION")" = "$PNX" ] && ok "plus-r image and headers stage against ledger" || bad "plus-r stage (rc=$rc)" "$out"

echo
echo "=== summary: PASS=$PASS FAIL=$FAIL ==="
[ "$FAIL" = 0 ]