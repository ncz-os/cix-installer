#!/bin/bash
# build/build-ncz-t2-sleep-deb.sh -- sleep policy for Apple T2 Macs as a package.
# Installed systems get it from the amd64 kernel metapackages (docs/T2-POWER-CAP.md).
set -euo pipefail
umask 022
repo="$(cd "$(dirname "$0")/.." && pwd)"
src="$repo/packaging/ncz-t2-sleep"
out="${NCZ_T2_SLEEP_OUT:-$repo/build/ncz-t2-sleep-deb}"
# shellcheck source=lib/deb-version-gate.sh
. "$repo/build/lib/deb-version-gate.sh"
read -r version < "$src/version"
install -d "$out"
work="$(mktemp -d "$out/.t2-sleep.XXXXXXXX")"
trap 'rm -rf "$work"' EXIT
export TMPDIR="$work" NCZ_VERSION_GATE_EXACT_BYTES=1 SOURCE_DATE_EPOCH=1795132800
root="$work/root"
install -D -m 0755 "$src/ncz-t2-sleep" "$root/usr/sbin/ncz-t2-sleep"
install -d "$root/usr/share/ncz-t2-sleep" "$root/DEBIAN"
install -m 0644 "$src"/*.conf "$repo/assets/refind/ncz-t2-detect.sh" "$root/usr/share/ncz-t2-sleep/"
install -m 0755 "$src/postinst" "$src/prerm" "$root/DEBIAN/"
cat > "$root/DEBIAN/control" <<EOF
Package: ncz-t2-sleep
Version: $version
Architecture: amd64
Section: admin
Priority: optional
Maintainer: Jason Perlow <jperlow@gmail.com>
Depends: bash, coreutils, systemd (>= 256)
Description: NCZ-OS sleep policy for Apple T2 Macs
 Turns system sleep off on Apple T2 Macs, where resume is not reliable with
 the shipped kernels. Other computers are not changed. Run
 "ncz-t2-sleep allow" to permit sleep, or remove the package.
EOF
chmod 0644 "$root/DEBIAN/control"
find "$root" -exec touch -h -d "@$SOURCE_DATE_EPOCH" {} +
deb="ncz-t2-sleep_${version}_amd64.deb"
dpkg-deb -Zxz --root-owner-group --build "$root" "$work/$deb"
if [ -f "$out/$deb" ] && ! cmp -s "$work/$deb" "$out/$deb"; then
    echo "version-gate: FAIL $deb differs from the existing build. Increase the version." >&2
    exit 1
fi
ncz_deb_version_gate "$work/$deb"
mv -f "$work/$deb" "$out/$deb"
