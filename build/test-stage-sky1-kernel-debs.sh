#!/bin/bash
# A fresh clone stages the reviewed Sky1 kernel debs from the sky1-kernel-stage pool by name AND ledger sha
# (they cannot be rebuilt reproducibly; they were copied by hand from another clone before).
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); echo "  PASS  $1"; }
bad() { FAIL=$((FAIL+1)); echo "  FAIL  $1"; }
T="$(mktemp -d "${TMPDIR:-$HOME}/.stage-kdebs.XXXXXX")"; trap 'rm -rf "$T"' EXIT
. "$ROOT/build/lib/kernel-lines.sh"
KS="$(ncz_kl_kver stable arm64)"; KN="$(ncz_kl_kver next arm64)"; PS="$(ncz_kl_pkg stable arm64)"; PN="$(ncz_kl_pkg next arm64)"
BV="1.9+$(ncz_kl_get BOOT_REV_arm64)"
mkdir -p "$T/clone/build/lib" "$T/clone/manifests" "$T/stage/kernel-a/debs-versioned" "$T/stage/kernel-a/debs-versioned-hdrfix"
cp "$ROOT/build/stage-sky1-kernel-debs.sh" "$T/clone/build/"; cp "$ROOT/build/lib/kernel-lines.sh" "$T/clone/build/lib/"
mkdir -p "$T/clone/assets/kernel"; cp "$ROOT/assets/kernel/KERNEL-LINES" "$T/clone/assets/kernel/"
names=("linux-image-${KS}_${PS}" "linux-headers-${KS}_${PS}" "linux-image-${KN}_${PN}" "linux-headers-${KN}_${PN}" "cixmini-boot_${BV}")
: > "$T/clone/manifests/ncz-packages.tsv"
for n in "${names[@]}"; do
    f="$T/stage/kernel-a/debs-versioned/${n}_arm64.deb"; echo "good $n" > "$f"
done
# the stable headers deb is replaced in a hdrfix dir; the old one stays in debs-versioned
echo "STALE headers" > "$T/stage/kernel-a/debs-versioned/linux-headers-${KS}_${PS}_arm64.deb"
echo "good headers" > "$T/stage/kernel-a/debs-versioned-hdrfix/linux-headers-${KS}_${PS}_arm64.deb"
for n in "${names[@]}"; do
    f=$(ls "$T"/stage/kernel-a/debs-versioned*/"${n}_arm64.deb" | tail -1)
    [ "${n%%_*}" = "linux-headers-${KS}" ] && f="$T/stage/kernel-a/debs-versioned-hdrfix/${n}_arm64.deb"
    printf '%s\t%s\tarm64\t%s\tx\tx\n' "${n%%_*}" "${n#*_}" "$(sha256sum "$f" | cut -d' ' -f1)" >> "$T/clone/manifests/ncz-packages.tsv"
done
run() { NCZ_SKY1_KERNEL_STAGE_DIR="$T/stage" HOME="$T/nohome" bash "$T/clone/build/stage-sky1-kernel-debs.sh" --root "$T/clone" > "$T/out" 2>&1; echo $?; }
rc="$(run)"
[ "$rc" = 0 ] && [ "$(ls "$T/clone/build/kernel-debs" | wc -l | tr -d ' ')" = 5 ] && ok "a fresh clone gets all five reviewed debs from the pool" || bad "stage failed rc=$rc: $(cat "$T/out")"
grep -q "good headers" "$T/clone/build/kernel-debs/linux-headers-${KS}_${PS}_arm64.deb" && ok "the replacement headers deb is chosen by its ledger sha (the stale one is ignored)" || bad "picked the wrong headers deb"
rc="$(run)"; [ "$rc" = 0 ] && grep -q "already staged" "$T/out" && ok "a second run keeps matching debs" || bad "rerun rc=$rc"
echo "tampered" > "$T/clone/build/kernel-debs/linux-image-${KS}_${PS}_arm64.deb"; rc="$(run)"
[ "$rc" = 0 ] && grep -q "good linux-image-${KS}" "$T/clone/build/kernel-debs/linux-image-${KS}_${PS}_arm64.deb" && ok "a staged deb with the wrong sha is replaced by the reviewed one" || bad "tampered deb kept (rc=$rc)"
rm -f "$T/stage/kernel-a/debs-versioned/linux-image-${KN}_${PN}_arm64.deb" "$T/clone/build/kernel-debs/linux-image-${KN}_${PN}_arm64.deb"; rc="$(run)"
[ "$rc" = 1 ] && grep -q "linux-image-${KN}.*not found" "$T/out" && ok "a deb missing from the pool fails loud" || bad "missing deb accepted (rc=$rc)"
echo "bogus" > "$T/stage/kernel-a/debs-versioned/linux-image-${KN}_${PN}_arm64.deb"; rm -f "$T/clone/build/kernel-debs/linux-image-${KN}_${PN}_arm64.deb"; rc="$(run)"
[ "$rc" = 1 ] && ok "a pool deb with the wrong sha is never used" || bad "wrong-sha pool deb accepted (rc=$rc)"
grep -q 'stage-sky1-kernel-debs.sh' "$ROOT/build/build-image.sh" && ok "build-image.sh stages the debs before verifying them" || bad "build-image.sh does not call the stager"
# New image revision and boot revision advance independently.
FK=7.4.0-sky1-ncz; FP="$FK+r1"; FB=1.9+r322
sed -e "s/^KVER_next_arm64=.*/KVER_next_arm64=$FK/" \
    -e "s/^PKG_next_arm64=.*/PKG_next_arm64=$FP/" \
    -e 's/^BOOT_REV_arm64=.*/BOOT_REV_arm64=r322/' "$ROOT/assets/kernel/KERNEL-LINES" > "$T/clone/assets/kernel/KERNEL-LINES"
for n in "linux-image-${FK}_${FP}" "linux-headers-${FK}_${FP}" "cixmini-boot_${FB}"; do
    f="$T/stage/kernel-a/debs-versioned/${n}_arm64.deb"; echo "good $n" > "$f"
    printf '%s\t%s\tarm64\t%s\tx\tx\n' "${n%%_*}" "${n#*_}" "$(sha256sum "$f" | cut -d' ' -f1)" >> "$T/clone/manifests/ncz-packages.tsv"
done
rc="$(run)"
[ "$rc" = 0 ] && [ -f "$T/clone/build/kernel-debs/cixmini-boot_${FB}_arm64.deb" ] && ok "final r1 stages independent boot r322" || bad "independent boot staging failed: $(cat "$T/out")"
echo "stage-sky1-kernel-debs tests: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
