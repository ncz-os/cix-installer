#!/bin/bash
set -euo pipefail
umask 022
repo="$(cd "$(dirname "$0")/.." && pwd)"
source_dir="$repo/packaging/ncz-boot-refresh"
out="${NCZ_BOOT_REFRESH_OUT:-$repo/build/ncz-boot-refresh-debs}"
arch="${1:-$(dpkg --print-architecture)}"
case "$arch" in
    arm64) efi=refind_aa64.efi ;;
    amd64) efi=refind_x64.efi ;;
    *) echo "unsupported architecture: $arch" >&2; exit 1 ;;
esac
install -d "$out"
work="$(mktemp -d "$out/.boot-debs.XXXXXXXX")"
trap 'rm -rf "$work"' EXIT
read -r version < "$source_dir/version"
export TMPDIR="$work" NCZ_VERSION_GATE_EXACT_BYTES=1
# shellcheck source=lib/deb-version-gate.sh
. "$repo/build/lib/deb-version-gate.sh"
export SOURCE_DATE_EPOCH=1795132800

package() {
    local name=$1 architecture=$2 depends=$3 description=$4
    mkdir -p "$work/$name/DEBIAN"
    cat > "$work/$name/DEBIAN/control" <<EOF
Package: $name
Version: $version
Architecture: $architecture
Section: admin
Priority: optional
Maintainer: Jason Perlow <jperlow@gmail.com>
Depends: $depends
Description: $description
EOF
}

depends='python3, util-linux, coreutils, efibootmgr'
if [ "$arch" = arm64 ]; then depends+=', ncz-usb-recovery'; fi
package ncz-boot-refresh "$arch" "$depends" 'NCZ rEFInd ESP refresh'
root="$work/ncz-boot-refresh"
install -Dm0755 "$source_dir/refresh" "$root/usr/lib/ncz/boot-refresh"
install -Dm0755 "$source_dir/adopt" "$root/usr/lib/ncz/boot-refresh-adopt"
install -Dm0644 "$source_dir/pr4.sha256" "$root/usr/lib/ncz/pr4-boot.sha256"
# The two-line contract the installed writer reads (kernel_lines_path()).
install -Dm0644 "$source_dir/KERNEL-LINES" "$root/usr/share/ncz-boot-refresh/KERNEL-LINES"
install -Dm0644 "$repo/assets/refind/$efi" "$root/usr/lib/ncz/refind/$efi"
if [ "$arch" = amd64 ]; then
    install -Dm0644 "$repo/assets/refind/ncz-t2-detect.sh" "$root/usr/lib/ncz/refind/ncz-t2-detect.sh"
fi
# The graphical menu's assets. Without icons/ next to refind.conf rEFInd forces textonly ("Icons directory doesn't
# exist; setting textonly = TRUE!"), and the Cygnus theme needs its images; the refresh copies both to EFI/BOOT.
for icon in "$repo"/assets/refind/icons/*; do
    [ -f "$icon" ] && install -Dm0644 "$icon" "$root/usr/lib/ncz/refind/icons/${icon##*/}"
done
for themefile in theme.conf background-1920x1080.png os_ncz.png selection_big.png selection_small.png; do
    install -Dm0644 "$repo/assets/refind/cygnus/$themefile" "$root/usr/lib/ncz/refind/themes/cygnus/$themefile"
done
install -Dm0755 "$source_dir/queue" "$root/usr/lib/ncz/boot-refresh-queue"
for hook in kernel/postinst.d kernel/postrm.d initramfs/post-update.d; do
    install -d "$root/etc/$hook"
    ln -s /usr/lib/ncz/boot-refresh-queue "$root/etc/$hook/zzzz-ncz-boot-refresh"
done
cat > "$root/DEBIAN/triggers" <<'EOF'
interest-await ncz-boot-refresh
interest-noawait /usr/bin/dracut
interest-noawait /usr/sbin/update-initramfs
EOF
cat > "$root/DEBIAN/postinst" <<'EOF'
#!/bin/sh
set -e
case "$1" in
    configure)
        /usr/lib/ncz/boot-refresh-adopt local
        /usr/lib/ncz/boot-refresh-queue
        ;;
    triggered) exec /usr/lib/ncz/boot-refresh ;;
esac
EOF

package ncz-boot-install all "ncz-boot-refresh (= $version)" 'Initialize the NCZ rEFInd ESP'
# Installed systems have this package but no kernel metapackage. A newly added
# Recommends is followed by full-upgrade, which brings in both kernel lines
# (docs/KERNEL-UPGRADE-PATH.md). It is not a Depends: removing a kernel line must
# never remove the boot setup package.
sed -i '/^Depends:/a Recommends: ncz-kernel-stable, ncz-kernel-next' "$work/ncz-boot-install/DEBIAN/control"
cat > "$work/ncz-boot-install/DEBIAN/postinst" <<'EOF'
#!/bin/sh
set -e
if [ "$1" = configure ]; then exec /usr/lib/ncz/boot-refresh --initialize; fi
EOF

for root in "$work"/*; do
    if [ -f "$root/DEBIAN/postinst" ]; then chmod 0755 "$root/DEBIAN/postinst"; fi
    find "$root" -type d -exec chmod 0755 {} +
    find "$root" -exec touch -h -d "@$SOURCE_DATE_EPOCH" {} +
    filename="$(basename "$root")_${version}_$(sed -n 's/^Architecture: //p' "$root/DEBIAN/control").deb"
    dpkg-deb -Zxz --root-owner-group --build "$root" "$work/$filename"
    if ! dpkg-deb -c "$work/$filename" | awk '$6 == "./" && $1 == "drwxr-xr-x" {ok=1} END {exit !ok}'; then
        echo "ERROR: $filename package root must have mode 0755" >&2
        exit 1
    fi
    if [ -f "$out/$filename" ] && ! cmp -s "$work/$filename" "$out/$filename"; then
        echo "version-gate: FAIL $filename differs from the existing build. Bump its version." >&2
        exit 1
    fi
    ncz_deb_version_gate "$work/$filename"
done
for deb in "$work"/*.deb; do
    filename=${deb##*/}
    name=${filename%%_*}
    architecture=${filename##*_}
    mv -f "$deb" "$out/$filename"
    for prior in "$out/${name}_"*"_$architecture"; do
        [ "$prior" = "$out/$filename" ] || rm -f -- "$prior"
    done
done
