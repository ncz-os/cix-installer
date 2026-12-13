#!/bin/bash
# test-kernel-deb-pin.sh -- prove the Sky1 kernel-package pin fires on the
# 2026-09-28 incident shape and stays quiet on a correct set.
#
# Builds throwaway linux-image-cixmini / linux-headers-cixmini / cixmini-boot
# .debs (control file only) and drives:
#   * build/check-kernel-deb-pin.sh directly (positive and negative cases);
#   * the real build/build-vendor-mirror.sh end to end with a newer rc in
#     KERNEL_DEBS while the pin says 7.2.8 -- it must FAIL before publishing
#     anything (the pin runs before the network-bound Chrome step, so this
#     negative case needs no network);
#   * the Makefile kernel-debs freshness parser, which must reduce a
#     <KVER>+r<N> filename to <KVER>.
#
# Run: bash build/test-kernel-deb-pin.sh     Exit 0 = all cases pass.

# This suite builds .deb fixtures. If the host cannot, say so once instead of
# letting every assertion fail on an empty archive (build/lib/deb-fixture.sh).
# shellcheck source=lib/deb-fixture.sh
. "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/lib/deb-fixture.sh"
ncz_deb_fixture_check || { echo "test-kernel-deb-pin: ENVIRONMENT: this host cannot build deb fixtures; not a code failure" >&2; exit 3; }

set -uo pipefail
HERE="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
REPO="$(cd "$HERE/.." && pwd)"
PIN="$HERE/check-kernel-deb-pin.sh"
command -v dpkg-deb >/dev/null 2>&1 || { echo "SKIP: dpkg-deb not available" >&2; exit 2; }

W="$(mktemp -d -t kernel-deb-pin.XXXXXX)"
trap 'rm -rf "$W"' EXIT
PASS=0; FAIL=0

mkdeb() {   # dir pkg version
    local d="$1" pkg="$2" ver="$3" root
    root="$W/pkg-$pkg-$ver"
    mkdir -p "$root/DEBIAN" "$d"
    printf 'Package: %s\nVersion: %s\nArchitecture: arm64\nMaintainer: test <t@t>\nDescription: pin fixture\n' \
        "$pkg" "$ver" > "$root/DEBIAN/control"
    dpkg-deb --build --root-owner-group "$root" "$d/${pkg}_${ver}_arm64.deb" >/dev/null
}
good_set() {  # dir
    mkdeb "$1" linux-image-cixmini   7.2.8-sky1-ncz+r277
    mkdeb "$1" linux-headers-cixmini 7.2.8-sky1-ncz+r277
    mkdeb "$1" cixmini-boot          1.2+r277
}
rc5_set() {   # dir
    mkdeb "$1" linux-image-cixmini   7.3.0-rc5-sky1-ncz+r278
    mkdeb "$1" linux-headers-cixmini 7.3.0-rc5-sky1-ncz+r278
    mkdeb "$1" cixmini-boot          1.2+r278
}
printf '7.2.8-sky1-ncz' > "$W/KVER"      # the mainline pointer's KVER (no newline, like the real file)

check() {   # label want_rc cmd...
    local label="$1" want="$2" out rc
    shift 2
    out="$("$@" 2>&1)"; rc=$?
    printf '%s\n' "$out" | sed 's/^/    /'
    if [ "$rc" = "$want" ]; then
        echo "  PASS  $label (rc=$rc)"; PASS=$((PASS + 1))
    else
        echo "  FAIL  $label (rc=$rc, want $want)"; FAIL=$((FAIL + 1))
    fi
}

echo "=== 1 POSITIVE: 7.2.8+r277 set, pin 7.2.8 ==="
good_set "$W/c1"
check "pinned set passes" 0 bash "$PIN" "$W/KVER" "$W/c1"

echo "=== 2 NEGATIVE (the incident): 7.2.8 set plus a newer rc5 set, pin 7.2.8 ==="
good_set "$W/c2"; rc5_set "$W/c2"
check "newer rc beside the shipping kernel fails" 1 bash "$PIN" "$W/KVER" "$W/c2"

echo "=== 3 NEGATIVE: only the rc5 set, pin 7.2.8 ==="
rc5_set "$W/c3"
check "rc5-only set fails" 1 bash "$PIN" "$W/KVER" "$W/c3"

echo "=== 4 NEGATIVE: Sky1 kernel debs but no KVER pin file ==="
good_set "$W/c4"
check "unpinnable set fails" 1 bash "$PIN" "$W/no-such-KVER" "$W/c4"

echo "=== 5 POSITIVE: no Sky1 kernel packages (amd64-style dir), no pin file ==="
mkdeb "$W/c5" google-chrome-stable 154.0-1
check "dir without Sky1 kernels passes" 0 bash "$PIN" "$W/no-such-KVER" "$W/c5"

echo "=== 6 NEGATIVE: cixmini-boot from a different build than the image ==="
mkdeb "$W/c6" linux-image-cixmini   7.2.8-sky1-ncz+r277
mkdeb "$W/c6" linux-headers-cixmini 7.2.8-sky1-ncz+r277
mkdeb "$W/c6" cixmini-boot          1.2+r276
check "mixed-build boot package fails" 1 bash "$PIN" "$W/KVER" "$W/c6"

echo "=== 6b NEGATIVE: right KVER, revision older than the staged pointer dir ==="
mkdir -p "$W/pool/r277-7.2.8-sky1-ncz-20260927"
printf '7.2.8-sky1-ncz' > "$W/pool/r277-7.2.8-sky1-ncz-20260927/KVER"
ln -s "$W/pool/r277-7.2.8-sky1-ncz-20260927" "$W/mainline"
mkdeb "$W/c6b" linux-image-cixmini   7.2.8-sky1-ncz+r258
mkdeb "$W/c6b" linux-headers-cixmini 7.2.8-sky1-ncz+r258
mkdeb "$W/c6b" cixmini-boot          1.2+r258
check "r258 build of the r277 kernel fails" 1 bash "$PIN" "$W/mainline/KVER" "$W/c6b"
check "r277 build through the same pointer passes" 0 bash "$PIN" "$W/mainline/KVER" "$W/c1"

echo "=== 7 NEGATIVE end to end: build-vendor-mirror.sh with rc5 in KERNEL_DEBS, pin 7.2.8 ==="
good_set "$W/c7-debs"; rc5_set "$W/c7-debs"
mkdir -p "$W/c7-mirror"
check "vendor mirror refuses to ingest the newer rc" 1 env \
    KERNEL_DEBS="$W/c7-debs" VENDOR_MIRROR="$W/c7-mirror" SKY1_KVER_FILE="$W/KVER" \
    ARCH=arm64 USB_RECOVERY_DEBS="$W/none" SINTY_DEBS="$W/none" CHROME_DEB_CACHE="$W/chrome" \
    bash "$REPO/build/build-vendor-mirror.sh"
if find "$W/c7-mirror" -name '*.deb' | grep >/dev/null .; then
    echo "  FAIL  vendor mirror pool is not empty after the refused run"; FAIL=$((FAIL + 1))
else
    echo "  PASS  nothing was published by the refused run"; PASS=$((PASS + 1))
fi

echo "=== 8 Makefile kernel-debs reuse decision uses versioned pairs ==="
# The old legacy parser (sed -nE on linux-image-cixmini_*) is gone; the reuse
# branch now checks for both pinned versioned pairs via
# build/check-kernel-debs-versioned.sh (test-kernel-debs-versioned.sh covers
# the fail-closed cases).
if [ -f "$REPO/build/check-kernel-debs-versioned.sh" ] && grep -q 'check-kernel-debs-versioned.sh' "$REPO/Makefile"; then
    echo "  PASS  Makefile kernel-debs calls check-kernel-debs-versioned.sh"; PASS=$((PASS + 1))
else
    echo "  FAIL  Makefile does not call check-kernel-debs-versioned.sh"; FAIL=$((FAIL + 1))
fi

echo
echo "=== kernel deb pin test: PASS=$PASS FAIL=$FAIL ==="
[ "$FAIL" -eq 0 ]
