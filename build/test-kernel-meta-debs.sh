#!/bin/bash
# The kernel metapackages follow KERNEL-LINES, sort correctly, and bring an
# installed system with older kernels to both new lines without a removal.
set -euo pipefail
repo="$(cd "$(dirname "$0")/.." && pwd)"
work="$(mktemp -d "${TMPDIR:-$repo}/ncz-kernel-meta-test.XXXXXXXX")"
trap 'rm -rf "$work"' EXIT
export NCZ_PUBLISHED_INDEX="$work/published"
: > "$NCZ_PUBLISHED_INDEX"
# shellcheck source=lib/kernel-lines.sh
. "$repo/build/lib/kernel-lines.sh"
fail() { echo "FAIL $*" >&2; exit 1; }
read -r refresh < "$repo/packaging/ncz-boot-refresh/version"

for arch in amd64 arm64; do
    out="$work/$arch"
    NCZ_KERNEL_META_OUT="$out" "$repo/build/build-ncz-kernel-meta-debs.sh" "$arch" > /dev/null
    first="$(cd "$out" && sha256sum ./*.deb)"
    NCZ_KERNEL_META_OUT="$out" "$repo/build/build-ncz-kernel-meta-debs.sh" "$arch" > /dev/null
    [ "$first" = "$(cd "$out" && sha256sum ./*.deb)" ] || fail "$arch build is not reproducible"
    [ "$(find "$out" -name '*.deb' | wc -l)" -eq 2 ] || fail "$arch: expected two packages"
    for line in stable next; do
        deb="$(find "$out" -name "ncz-kernel-${line}_*_$arch.deb")"
        depends="$(dpkg-deb -f "$deb" Depends)"
        kver="$(ncz_kl_kver "$line" "$arch")"; pkg="$(ncz_kl_pkg "$line" "$arch")"
        for want in "linux-image-$kver (>= $pkg)" "linux-headers-$kver (>= $pkg)"; do
            grep -Fq "$want" <<< "$depends" || fail "$arch $line lacks $want: $depends"
        done
        case "$arch" in
            arm64) [ -z "$(dpkg-deb -f "$deb" Recommends)" ] || fail "arm64 $line has a Recommends" ;;
            amd64) [ "$(dpkg-deb -f "$deb" Recommends)" = ncz-t2-sleep ] || fail "amd64 $line does not recommend ncz-t2-sleep" ;;
        esac
        case "$arch" in
            arm64) grep -Fq "cixmini-boot (>= 1.9+$(ncz_kl_get BOOT_REV_arm64))" <<< "$depends" || fail "arm64 $line lacks cixmini-boot" ;;
            amd64) ! grep -q cixmini-boot <<< "$depends" || fail "amd64 $line names cixmini-boot" ;;
        esac
    done
    echo "PASS $arch metapackages match KERNEL-LINES"
done

# Version order across a candidate, a final release, revisions and a new release.
version_for() {
    sed -e "s/^KVER_next_amd64=.*/KVER_next_amd64=$1/" -e "s/^PKG_next_amd64=.*/PKG_next_amd64=$2/" \
        "$repo/assets/kernel/KERNEL-LINES" > "$work/lines"
    rm -rf "$work/order"
    NCZ_KERNEL_LINES_FILE="$work/lines" NCZ_KERNEL_META_OUT="$work/order" \
        "$repo/build/build-ncz-kernel-meta-debs.sh" amd64 > /dev/null
    dpkg-deb -f "$work"/order/ncz-kernel-next_*.deb Version
}
previous=
for pair in 7.4.0-rc7-t2-ncz:7.4.0-rc7-1 7.4.0-rc7-t2-ncz:7.4.0-rc7-2 7.4.0-t2-ncz:7.4.0-t2-ncz+r1 \
            7.4.0-t2-ncz:7.4.0-t2-ncz+r12 7.4.1-t2-ncz:7.4.1-t2-ncz+r1; do
    version="$(version_for "${pair%%:*}" "${pair#*:}")"
    [ -z "$previous" ] || dpkg --compare-versions "$version" gt "$previous" || fail "$version does not sort above $previous"
    previous=$version
done
echo 'PASS metapackage versions sort in release order'
if version_for 7.4.1-t2-ncz 7.4.0-t2-ncz+r1 > "$work/mismatch.log" 2>&1; then
    fail 'a package version of another release was accepted'
fi
echo 'PASS mismatched kernel pins are refused'

# apt: an installed system with the previous kernels and the previous boot setup.
stanza() { printf 'Package: %s\nVersion: %s\nArchitecture: %s\nMaintainer: t\nDescription: fixture\n%s' "$1" "$2" "$3" "${4:+$4
}"; }
for arch in amd64 arm64; do
    root="$work/apt-$arch"
    mkdir -p "$root/etc/apt/"{apt.conf.d,preferences.d,sources.list.d} "$root/var/lib/dpkg" "$root/var/lib/apt/lists/partial" "$root/var/cache/apt/archives/partial" "$root/repo"
    flavor=t2-ncz; [ "$arch" = amd64 ] || flavor=sky1-ncz
    {
        for dep in python3 util-linux coreutils efibootmgr ncz-usb-recovery; do
            stanza "$dep" 9 "$arch" 'Status: install ok installed'; echo
        done
        for kver in "7.3.8-$flavor" "7.4.0-rc6-$flavor"; do
            stanza "linux-image-$kver" 1 "$arch" 'Status: install ok installed'; echo
            stanza "linux-headers-$kver" 1 "$arch" 'Status: install ok installed'; echo
        done
        stanza ncz-boot-refresh 1.1.14 "$arch" 'Status: install ok installed'; echo
        stanza ncz-boot-install 1.1.14 all $'Status: install ok installed\nDepends: ncz-boot-refresh (= 1.1.14)'; echo
        if [ "$arch" = arm64 ]; then
            stanza cixmini-boot 1.9+r316 arm64 $'Status: install ok installed\nPre-Depends: ncz-boot-refresh (>= 1.0.0)'; echo
        fi
    } > "$root/var/lib/dpkg/status"
    NCZ_BOOT_REFRESH_OUT="$root/debs" "$repo/build/build-ncz-boot-refresh-debs.sh" "$arch" > /dev/null
    packages() {
        for deb in "$root"/debs/*.deb "$work/$arch"/*.deb; do
            dpkg-deb -f "$deb"
            printf 'Filename: %s\nSize: 1\nSHA256: %064d\n\n' "${deb##*/}" 0
        done
        [ "$1" = complete ] || return 0
        for line in stable next; do
            kver="$(ncz_kl_kver "$line" "$arch")"; pkg="$(ncz_kl_pkg "$line" "$arch")"
            for kind in image headers; do
                stanza "linux-$kind-$kver" "$pkg" "$arch" "Filename: $kind-$kver.deb"$'\nSize: 1\nSHA256: '"$(printf '%064d' 0)"; echo
            done
        done
        [ "$arch" = arm64 ] || { stanza ncz-t2-sleep 1.0 amd64 $'Filename: t.deb\nSize: 1\nSHA256: '"$(printf '%064d' 0)"; echo; }
        [ "$arch" = amd64 ] || { stanza cixmini-boot "1.9+$(ncz_kl_get BOOT_REV_arm64)" arm64 $'Pre-Depends: ncz-boot-refresh (>= 1.0.0)\nFilename: c.deb\nSize: 1\nSHA256: '"$(printf '%064d' 0)"; echo; }
    }
    echo "deb [trusted=yes] file:$root/repo ./" > "$root/etc/apt/sources.list"
    printf 'Dir "%s";\nAPT::Architecture "%s";\nAPT::Architectures { "%s"; };\nAcquire::Languages "none";\nAPT::Sandbox::User "";\n' "$root" "$arch" "$arch" > "$root/apt.conf"
    for state in complete partial; do
        packages "$state" > "$root/repo/Packages"
        APT_CONFIG="$root/apt.conf" apt-get update > "$root/update.log" 2>&1 || { cat "$root/update.log" >&2; fail "$arch apt update"; }
        APT_CONFIG="$root/apt.conf" apt-get -s full-upgrade > "$root/$state"
        ! grep -q '^Remv ' "$root/$state" || { cat "$root/$state" >&2; fail "$arch $state upgrade removes a package"; }
        grep -q "^Inst ncz-boot-install .*($refresh " "$root/$state" || { cat "$root/$state" >&2; fail "$arch $state does not upgrade ncz-boot-install"; }
        for line in stable next; do
            kver="$(ncz_kl_kver "$line" "$arch")"
            if [ "$state" = complete ]; then
                for package in "ncz-kernel-$line" "linux-image-$kver" "linux-headers-$kver"; do
                    grep -q "^Inst $package " "$root/$state" || { cat "$root/$state" >&2; fail "$arch upgrade does not install $package"; }
                done
                [ "$arch" = arm64 ] || grep -q '^Inst ncz-t2-sleep ' "$root/$state" || fail 'amd64 upgrade does not install ncz-t2-sleep'
            else
                ! grep -q "^Inst ncz-kernel-$line " "$root/$state" || fail "$arch installs ncz-kernel-$line without its kernel"
            fi
        done
    done
    echo "PASS $arch upgrade installs both kernel lines and removes nothing"
done
