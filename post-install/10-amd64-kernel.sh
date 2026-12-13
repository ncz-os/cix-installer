#!/bin/bash
# Install both pinned amd64 kernel lines from the offline image package set.

# NCZ-PLATFORM-GUARD: amd64 only (docs/PLATFORM-SPLIT-DESIGN.md). Arch order matches
# run-all.sh: NCZ_TARGET_ARCH, then the late.sh BUILD_ARCH stamp, then dpkg. An
# undetectable arch does NOT skip (legacy behavior).
_ncz_pg_arch="${NCZ_TARGET_ARCH:-}"
[ -n "$_ncz_pg_arch" ] || _ncz_pg_arch=$(cat /usr/local/lib/cix-installer/BUILD_ARCH 2>/dev/null | tr -d '[:space:]')
[ -n "$_ncz_pg_arch" ] || _ncz_pg_arch=$(dpkg --print-architecture 2>/dev/null || true)
case "$_ncz_pg_arch" in
    amd64|x86_64|"") ;;
    *) echo "[${0##*/}] platform guard: arch=$_ncz_pg_arch is not amd64; skipping"; exit 0 ;;
esac
unset _ncz_pg_arch
set -euo pipefail

_here=$(cd "$(dirname "$(readlink -f "$0")")" && pwd)
_kl="${NCZ_KERNEL_LINES_LIB:-}"
[ -n "$_kl" ] || _kl="$_here/lib/kernel-lines.sh"
[ -r "$_kl" ] || _kl="$_here/../build/lib/kernel-lines.sh"
[ -r "$_kl" ] || _kl=/usr/local/lib/cix-installer/build/lib/kernel-lines.sh
[ -r "$_kl" ] || _kl=/usr/local/lib/cix-installer/lib/kernel-lines.sh
[ -r "$_kl" ] || { echo "[10-amd64] kernel-lines helper unavailable" >&2; exit 1; }
# shellcheck disable=SC1090,SC1091
. "$_kl"

_purity="$_here/lib/kernel-purity.sh"
# shellcheck disable=SC1090,SC1091
. "$_purity"
ncz_write_kernel_purity_pin
_assets="${NCZ_ASSETS_KERNEL:-/usr/local/lib/cix-installer/assets/kernel}"
_meta=/usr/local/lib/cix-installer
mkdir -p "$_meta"
_list="$_meta/KVER_LIST_AMD64"
: > "$_list"

find_deb() {
    # Scope to THIS line's staged dir (amd64-<line>). Searching all of $_assets
    # would return two matches if stable and next ever pin the same kver/pkgver,
    # aborting on the "found multiple" guard below.
    local line="$1" package="$2" pkgver="$3" found
    local dir="$_assets/amd64-$line"
    [ -d "$dir" ] || { echo "[10-amd64] missing staged line dir $dir" >&2; return 1; }
    found=$(find "$dir" -maxdepth 1 -type f -name "${package}_${pkgver}_amd64.deb" -print)
    [ -n "$found" ] || { echo "[10-amd64] missing pinned package ${package}=${pkgver} in $dir" >&2; return 1; }
    [ "$(printf '%s\n' "$found" | wc -l | tr -d ' ')" -eq 1 ] || {
        echo "[10-amd64] expected one ${package}=${pkgver}, found multiple" >&2; return 1;
    }
    printf '%s\n' "$found"
}

for _line in stable next; do
    _kver=$(ncz_kl_kver "$_line" amd64)
    _pkgver=$(ncz_kl_pkg "$_line" amd64)
    _img=$(find_deb "$_line" "linux-image-$_kver" "$_pkgver")
    _hdr=$(find_deb "$_line" "linux-headers-$_kver" "$_pkgver")
    echo "[10-amd64] installing $_line kernel $_kver ($_pkgver)"
    # dpkg -i does not resolve dependencies; restore the r3 apt-get -f install
    # fallback so an unmet dep of linux-image-*/linux-headers-* is repaired
    # instead of aborting this required hook. The apt call itself is guarded:
    # it may return success WITHOUT changing the installed package (e.g. dpkg
    # rejected the archive before recording it and apt had no broken dep to
    # repair), so we do not trust its exit code alone.
    if ! dpkg -i "$_img" "$_hdr"; then
        echo "[10-amd64] dpkg reported unmet deps — resolving via apt-get -f install"
        # Do NOT mask the repair exit code: apt-get -f install can fail (dpkg
        # locked, network down, unresolvable conflict) and must not be hidden.
        # If it fails, the verification below reports exactly what is broken.
        if ! apt-get -f install -y; then
            echo "[10-amd64] apt-get -f install failed — kernel state verification will report the damage" >&2
        fi
    fi
    # Verify in ONE dpkg-query call per package (status and version together) so
    # the state cannot change between checks. The strict 'install ok installed'
    # match means fully configured — half/unconfigured states fail here.
    # Suppress dpkg-query stderr and report our own precise error.
    _img_check=$(dpkg-query -W -f='${Status}\t${Version}' "linux-image-$_kver" 2>/dev/null) \
        || { echo "[10-amd64] linux-image-$_kver is not found in dpkg" >&2; exit 1; }
    _img_status=${_img_check%%$'\t'*}
    _img_ver=${_img_check#*$'\t'}
    [ "$_img_status" = "install ok installed" ] \
        || { echo "[10-amd64] linux-image-$_kver not fully installed (status: $_img_status)" >&2; exit 1; }
    [ "$_img_ver" = "$_pkgver" ] \
        || { echo "[10-amd64] linux-image-$_kver is at $_img_ver, not the pinned $_pkgver" >&2; exit 1; }
    # Headers: versioned independently of the image, so require installed and
    # fully configured with a concrete version, but do not force $_pkgver.
    _hdr_check=$(dpkg-query -W -f='${Status}\t${Version}' "linux-headers-$_kver" 2>/dev/null) \
        || { echo "[10-amd64] linux-headers-$_kver is not found in dpkg" >&2; exit 1; }
    _hdr_status=${_hdr_check%%$'\t'*}
    _hdr_ver=${_hdr_check#*$'\t'}
    [ "$_hdr_status" = "install ok installed" ] \
        || { echo "[10-amd64] linux-headers-$_kver not fully installed (status: $_hdr_status)" >&2; exit 1; }
    [ -n "$_hdr_ver" ] \
        || { echo "[10-amd64] linux-headers-$_kver reports no installed version" >&2; exit 1; }
    unset _img_check _img_status _img_ver _hdr_check _hdr_status _hdr_ver
    [ -s "/boot/vmlinuz-$_kver" ] || { echo "[10-amd64] missing /boot/vmlinuz-$_kver" >&2; exit 1; }
    [ -d "/lib/modules/$_kver" ] || { echo "[10-amd64] missing modules for $_kver" >&2; exit 1; }
    depmod -a "$_kver"
    # update-initramfs -c fails ("already exists. Cannot create.") whenever the
    # initrd is already present -- linux-image-* postinst triggers usually create
    # it, and baked/re-run installs already have it. Use -u when present, -c only
    # when absent.
    if [ -e "/boot/initrd.img-$_kver" ]; then
        update-initramfs -u -k "$_kver"
    else
        update-initramfs -c -k "$_kver"
    fi
    [ -s "/boot/initrd.img-$_kver" ] || { echo "[10-amd64] missing initramfs for $_kver" >&2; exit 1; }
    printf '%s\n' "$_kver" >> "$_list"
done

apt-get remove -y --purge linux-image-amd64 2>/dev/null || true
apt-get autoremove -y --purge 2>/dev/null || true
echo "[10-amd64] both pinned kernels installed with initramfs"
