#!/bin/bash
set -euo pipefail
umask 022
root=$(cd "$(dirname "$0")/.." && pwd)
out=${NCZ_FIXES_OUT:-$root/build/ncz-fixes-deb}
export SOURCE_DATE_EPOCH=1795132800
mkdir -p "$out"
out=$(cd "$out" && pwd)
work=$(mktemp -d "$out/.ncz-fixes.XXXXXX")
trap 'rm -rf -- "$work"' EXIT
export TMPDIR="$work" NCZ_VERSION_GATE_EXACT_BYTES=1
. "$root/build/lib/deb-version-gate.sh"

packages=("$@")
if [ "${#packages[@]}" -eq 0 ]; then
    packages=(ncz-boot-fixes ncz-fixes ncz-apt-policy)
fi
for package in "${packages[@]}"; do
    src="$root/packaging/$package"
    stage="$work/$package"
    read -r version < "$src/version"
    arch=all
    if [ -f "$src/architecture" ]; then read -r arch < "$src/architecture"; fi
    mkdir -p "$stage/DEBIAN"
    if [ -d "$src/root" ] && [ "$package" != ncz-usb-recovery ]; then
        cp -a "$src/root/." "$stage/"
    fi
    case "$package" in
        ncz-apt-policy)
            lib="$root/post-install/lib/apt-separation.sh"
            install -D -m 0644 "$lib" "$stage/usr/share/$package/apt-separation.sh"
            . "$lib"
            ncz_apt_install_source_helper "$stage"
            printf '%s\n' "$version" > "$stage/usr/share/$package/stamp"
            install -m 0755 "$src/postinst" "$src/postrm" "$stage/DEBIAN/"
            ;;
        ncz-boot-fixes)
            for part in ncz-console-banner ncz-efi-repair; do
                cp -a "$root/packaging/$part/root/." "$stage/"
            done
            install -D -m 0644 "$root/packaging/ncz-usb-recovery/root/usr/lib/udev/rules.d/70-ncz-usb-interactive.rules" \
                "$stage/usr/lib/udev/rules.d/70-ncz-usb-interactive.rules"
            install -m 0755 "$src/postrm" "$stage/DEBIAN/postrm"
            defaults="$stage/usr/share/$package/defaults"
            for path in lib/kernel/cmdline.d lib/modprobe.d lib/systemd/nspawn \
                        'lib/systemd/system/*.d' lib/udev/rules.d share/pipewire/pipewire.conf.d; do
                for config in "$stage/usr/"$path; do
                    [ -e "$config" ] || [ -L "$config" ] || continue
                    relative=${config#"$stage/usr/"}
                    dest="$defaults/${relative#*/}"
                    mkdir -p "${dest%/*}"
                    mv "$config" "$dest"
                done
            done
            find "$stage/usr" -depth -type d -empty -delete
            install -D -m 0755 "$src/activate" "$stage/usr/lib/$package/activate"
            ;;
    esac
    if [ "$package" = ncz-boot-fixes ]; then
        table="$stage/usr/share/$package/legacy.sha256"
        install -D -m 0644 "$src/legacy.sha256" "$table"
        for part in ncz-console-banner ncz-efi-repair ncz-usb-recovery; do
            printf '\n' >> "$table"
            cat "$root/packaging/$part/legacy.sha256" >> "$table"
        done
        install -D -m 0755 "$root/packaging/adopt-ncz-files" "$stage/usr/lib/$package/adopt"
        sed "s/@PACKAGE@/$package/g" "$root/packaging/ncz-fix-postinst" > "$stage/DEBIAN/postinst"
        chmod 0755 "$stage/DEBIAN/postinst"
    fi
    if [ -f "$src/preinst" ]; then
        {
            head -n 2 "$src/preinst"
            printf 'legacy_digest() {\n    case "$1 $2 $3" in\n'
            awk '!/^#/ && NF {printf "        \"%s %s %s\") return 0 ;;\n", $1, $2, ($3 == "link" ? "link" : "file")}' "$src/legacy.sha256"
            printf '    esac\n    return 1\n}\n'
            sed '1,2d' "$src/preinst" | while IFS= read -r line; do
                case "$line" in
                    @PATHS@) awk '!/^#/ && NF {print $2}' "$src/legacy.sha256" | sort -u ;;
                    *) printf '%s\n' "$line" ;;
                esac
            done
        } > "$stage/DEBIAN/preinst"
        install -m 0755 "$src/postinst" "$stage/DEBIAN/postinst"
        chmod 0755 "$stage/DEBIAN/preinst"
    fi
    {
        printf 'Package: %s\nVersion: %s\nArchitecture: %s\n' "$package" "$version" "$arch"
        printf 'Section: admin\nPriority: optional\nMaintainer: Jason Perlow <jperlow@gmail.com>\n'
        cat "$src/control"
    } > "$stage/DEBIAN/control"
    doc="$stage/usr/share/doc/$package"
    install -D -m 0644 "$root/LICENSE" "$doc/copyright"
    {
        printf '%s (%s) unstable; urgency=medium\n\n' "$package" "$version"
        printf '  * Preview 5 package set.\n\n'
        printf ' -- Jason Perlow <jperlow@gmail.com>  Fri, 20 Nov 2026 00:00:00 +0000\n'
    } | gzip -n -9 > "$doc/changelog.gz"
    # Payload helpers live under these executable-only paths.
    find "$stage" -type f -exec chmod 0644 {} +
    find "$stage/DEBIAN" -type f ! -name control -exec chmod 0755 {} +
    for executable_dir in usr/lib/ncz usr/lib/"$package" usr/sbin; do
        if [ -d "$stage/$executable_dir" ]; then
            find "$stage/$executable_dir" -type f -exec chmod 0755 {} +
        fi
    done
    find "$stage" -type d -exec chmod 0755 {} +
    find "$stage" -exec touch -h -d "@$SOURCE_DATE_EPOCH" {} +
    filename="${package}_${version}_${arch}.deb"
    deb="$work/$filename"
    dpkg-deb -Zxz --build --root-owner-group "$stage" "$deb"
    if [ -f "$out/$filename" ] && ! cmp -s "$deb" "$out/$filename"; then
        echo "version-gate: FAIL $filename differs from the existing build. Bump its version." >&2
        exit 1
    fi
    ncz_deb_version_gate "$deb"
    if [ "$package" = ncz-apt-policy ]; then
        ncz_policy_deb_lib_check "$deb" "$lib"
    fi
    mv -f "$deb" "$out/$filename"
    for prior in "$out/${package}_"*.deb; do
        [ "$prior" = "$out/$filename" ] || rm -f "$prior"
    done
done
