#!/bin/bash
# build/build-libcamera-transition-deb.sh ARCH DEBIAN-DEB
#
# libcamera0.7 0.7.2-1 recommends exactly libcamera-ipa 0.7.2-1. On an installed
# desktop apt keeps that Recommends satisfied and holds libcamera-ipa back while
# libcamera0.8 is installed. This package has the files of the Debian package
# unchanged and no Recommends, so libcamera-ipa moves and nothing is removed.
# Debian's testing suite no longer has libcamera0.7. Its last package is at
# https://snapshot.debian.org/archive/debian/20261201T000000Z/pool/main/libc/libcamera/
set -euo pipefail
umask 022
repo="$(cd "$(dirname "$0")/.." && pwd)"
[ $# = 2 ] || { echo "usage: $0 amd64|arm64 libcamera0.7_0.7.2-1_ARCH.deb" >&2; exit 2; }
arch=$1 input=$2 version=0.7.2-1+ncz1
case "$arch" in
    amd64) want=fb477385637c8afabdd3089a78333964144394872897aec3b31a0b65020eefdb ;;
    arm64) want=d1f5b72aa9460156ba5451294b5577ff847c7c0cfbb8f31df2b6f842a1d499bf ;;
    *) echo "unsupported architecture: $arch" >&2; exit 1 ;;
esac
[ "$(sha256sum "$input" | cut -d' ' -f1)" = "$want" ] || { echo "$input is not the pinned Debian package" >&2; exit 1; }
out="${NCZ_LIBCAMERA_OUT:-$repo/build/libcamera-transition-debs}"
# shellcheck source=lib/deb-version-gate.sh
. "$repo/build/lib/deb-version-gate.sh"
install -d "$out"
work="$(mktemp -d "$out/.libcamera.XXXXXXXX")"
trap 'rm -rf "$work"' EXIT
export TMPDIR="$work" NCZ_VERSION_GATE_EXACT_BYTES=1 SOURCE_DATE_EPOCH=1795132800
dpkg-deb -R "$input" "$work/root"
control="$work/root/DEBIAN/control"
[ "$(grep -c '^Recommends: libcamera-ipa (= 0.7.2-1)$' "$control")" = 1 ] || { echo 'unexpected Recommends' >&2; exit 1; }
sed -i -e '/^Recommends:/d' -e "s/^Version: .*/Version: $version/" \
    -e 's/^Source: libcamera$/Source: libcamera (0.7.2-1)/' \
    -e 's/^Maintainer: .*/Maintainer: Jason Perlow <jperlow@gmail.com>/' "$control"
find "$work/root" -newermt "@$SOURCE_DATE_EPOCH" -exec touch -h -d "@$SOURCE_DATE_EPOCH" {} +
deb="libcamera0.7_${version}_$arch.deb"
dpkg-deb -Zxz --root-owner-group --build "$work/root" "$work/$deb"
diff <(dpkg-deb --fsys-tarfile "$input" | tar -tvf - | awk '{print $1,$2,$3,$6,$7,$8}') \
     <(dpkg-deb --fsys-tarfile "$work/$deb" | tar -tvf - | awk '{print $1,$2,$3,$6,$7,$8}')
if [ -f "$out/$deb" ] && ! cmp -s "$work/$deb" "$out/$deb"; then
    echo "version-gate: FAIL $deb differs from the existing build. Increase the version." >&2; exit 1
fi
ncz_deb_version_gate "$work/$deb"
mv -f "$work/$deb" "$out/$deb"
