#!/bin/bash
# build/build-ncz-kernel-meta-debs.sh [ARCH] -- one kernel metapackage per line.
#
#   ncz-kernel-stable   follows the stable line of assets/kernel/KERNEL-LINES
#   ncz-kernel-next     follows the next line
#
# Kernel packages carry the release in their name, so apt never moves an
# installed system to a new release without a package that depends on it.
# docs/KERNEL-UPGRADE-PATH.md has the design and the publish order.
#
# Version: <upstream>+ncz<kernel package revision>.<REVISION>, for example
#   7.3.10-3 -> 7.3.10+ncz3.1    7.4.0-sky1-ncz+r1 -> 7.4.0+ncz1.1
# A release candidate is written with "~", so the final release sorts above it.
set -euo pipefail
umask 022
repo="$(cd "$(dirname "$0")/.." && pwd)"
source_dir="${NCZ_KERNEL_META_SOURCE:-$repo/packaging/ncz-kernel-meta}"
out="${NCZ_KERNEL_META_OUT:-$repo/build/ncz-kernel-meta-debs}"
arch="${1:-$(dpkg --print-architecture)}"
case "$arch" in
    amd64) flavor=t2-ncz ;;
    arm64) flavor=sky1-ncz ;;
    *) echo "unsupported architecture: $arch" >&2; exit 1 ;;
esac
# shellcheck source=lib/kernel-lines.sh
. "$repo/build/lib/kernel-lines.sh"
# shellcheck source=lib/deb-version-gate.sh
. "$repo/build/lib/deb-version-gate.sh"
revision="$(sed -n 's/^REVISION=//p' "$source_dir/version")"
refresh_min="$(sed -n 's/^BOOT_REFRESH_MIN=//p' "$source_dir/version")"
[[ "$revision" =~ ^[1-9][0-9]*$ ]] || { echo "invalid REVISION: '$revision'" >&2; exit 1; }
[[ "$refresh_min" =~ ^[0-9]+(\.[0-9]+)+$ ]] || { echo "invalid BOOT_REFRESH_MIN: '$refresh_min'" >&2; exit 1; }
read -r refresh_version < "$repo/packaging/ncz-boot-refresh/version"
dpkg --compare-versions "$refresh_version" ge "$refresh_min" || {
    echo "ncz-boot-refresh $refresh_version is older than the required $refresh_min" >&2; exit 1; }

install -d "$out"
work="$(mktemp -d "$out/.meta-debs.XXXXXXXX")"
trap 'rm -rf "$work"' EXIT
export TMPDIR="$work" NCZ_VERSION_GATE_EXACT_BYTES=1 SOURCE_DATE_EPOCH=1795132800

meta_version() {
    local kver=$1 pkg=$2 base number
    base=${kver%-"$flavor"}
    [[ "$kver" = "$base-$flavor" && "$base" =~ ^[0-9]+\.[0-9]+\.[0-9]+(-rc[0-9]+)?$ ]] || {
        echo "unexpected $arch kernel release: $kver" >&2; return 1; }
    case "$pkg" in
        "$kver+r"*) number=${pkg#"$kver+r"} ;;
        "$base-"*) number=${pkg#"$base-"} ;;
        *) number= ;;
    esac
    [[ "$number" =~ ^[0-9]+$ ]] || { echo "unexpected package version for $kver: $pkg" >&2; return 1; }
    printf '%s+ncz%s.%s\n' "${base/-rc/\~rc}" "$number" "$revision"
}

for line in stable next; do
    kver="$(NCZ_KL_STRICT=1 ncz_kl_kver "$line" "$arch")"
    pkg="$(NCZ_KL_STRICT=1 ncz_kl_pkg "$line" "$arch")"
    version="$(meta_version "$kver" "$pkg")"
    # The amd64 image packages have no dependencies: without the headers the
    # DKMS modules are not built and the boot writer refuses the new kernel.
    recommends=
    [ "$arch" != amd64 ] || recommends=$'\n'"Recommends: ncz-t2-sleep"
    depends="linux-image-$kver (>= $pkg), linux-headers-$kver (>= $pkg), ncz-boot-refresh (>= $refresh_min)"
    if [ "$arch" = arm64 ]; then
        depends+=", cixmini-boot (>= 1.9+$(ncz_kl_get BOOT_REV_arm64))"
    fi
    root="$work/ncz-kernel-$line"
    install -d "$root/DEBIAN"
    cat > "$root/DEBIAN/control" <<EOF
Package: ncz-kernel-$line
Version: $version
Architecture: $arch
Section: kernel
Priority: optional
Maintainer: Jason Perlow <jperlow@gmail.com>
Depends: $depends$recommends
Description: NCZ-OS $line kernel line (metapackage)
 Installs the current kernel and headers of the $line line and moves an
 installed system to each new kernel of that line. Earlier kernels stay
 installed. Remove this package to stay on the installed kernels.
EOF
    find "$root" -type d -exec chmod 0755 {} +
    chmod 0644 "$root/DEBIAN/control"
    find "$root" -exec touch -h -d "@$SOURCE_DATE_EPOCH" {} +
    deb="ncz-kernel-${line}_${version}_$arch.deb"
    dpkg-deb -Zxz --root-owner-group --build "$root" "$work/$deb"
    if [ -f "$out/$deb" ] && ! cmp -s "$work/$deb" "$out/$deb"; then
        echo "version-gate: FAIL $deb differs from the existing build. Increase REVISION." >&2
        exit 1
    fi
    ncz_deb_version_gate "$work/$deb"
done
for deb in "$work"/*.deb; do
    filename=${deb##*/}
    mv -f "$deb" "$out/$filename"
    for prior in "$out/${filename%%_*}_"*"_$arch.deb"; do
        [ "$prior" = "$out/$filename" ] || rm -f -- "$prior"
    done
done
