#!/bin/bash
# Build the amd64 Debian package and matching GPL source archive.
set -euo pipefail
umask 022
export LC_ALL=C TZ=UTC SOURCE_DATE_EPOCH=1797265683

repo=$(cd "$(dirname "$0")/.." && pwd)
packaging="$repo/packaging/ncz-t2-fancontrol"
out=${NCZ_T2_FANCONTROL_OUT:-"$repo/build/ncz-t2-fancontrol-debs"}
version=$(cat "$packaging/version")
name=ncz-t2-fancontrol
filename="${name}_${version}_amd64.deb"
offer="${name}_${version}.source.tar.xz"

if [ "${1:-amd64}" != amd64 ] || [ "$(dpkg --print-architecture)" != amd64 ]; then
    echo "$name requires a native amd64 build" >&2
    exit 1
fi
if ! pkg-config --atleast-version=4.12 gtk4 || ! pkg-config --exists libadwaita-1; then
    echo "$name requires GTK 4.12+ and libadwaita development files (see $packaging/README.md)" >&2
    exit 1
fi
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
work=$(realpath "$work")
export TMPDIR="$work/tmp"
mkdir -p "$TMPDIR" "$out" "$work/source" "$work/offer"
out=$(realpath "$out")

cd "$packaging"
sha256sum -c SHA256SUMS
read -r _ archive < SHA256SUMS
tar -xf "$archive" -C "$work/source"
app="$work/source/apps/t2-fan-control"

# Cargo verifies registry crate checksums against the upstream Cargo.lock.
# A source release contains the vendor directory for offline rebuilding.
mkdir -p "$app/.cargo"
if [ -d "$repo/vendor" ]; then
    cp -a "$repo/vendor" "$work/offer/vendor"
else
    (cd "$app" && cargo vendor --locked --versioned-dirs "$work/offer/vendor" >/dev/null)
fi
cat > "$app/.cargo/config.toml" <<EOF_CONFIG
[source.crates-io]
replace-with = "vendored-sources"

[source.vendored-sources]
directory = "$work/offer/vendor"
EOF_CONFIG

patch --batch --fuzz=0 -d "$app" -p1 < "$packaging/0001-restrict-ipc.patch"
export CARGO_TARGET_DIR="$work/target" CARGO_INCREMENTAL=0
export CARGO_ENCODED_RUSTFLAGS="--remap-path-prefix=$work=/usr/src/$name"
(cd "$app" && cargo build --release --locked --offline)

root="$work/package"
doc="$root/usr/share/doc/$name"
binary="$root/usr/bin/t2-fancontrol-gtk"
install -Dm0755 "$CARGO_TARGET_DIR/release/t2-fancontrol-gtk" "$binary"
strip --strip-unneeded "$binary"
install -Dm0644 "$app/org.t2fancontrol.gtk.desktop" "$root/usr/share/applications/org.t2fancontrol.gtk.desktop"
icon=org.t2fancontrol.gtk.svg
install -Dm0644 "$app/assets/icons/hicolor/scalable/apps/$icon" "$root/usr/share/icons/hicolor/scalable/apps/$icon"
install -Dm0644 "$packaging/t2-fancontrol.service" "$root/usr/lib/systemd/system/t2-fancontrol.service"
install -Dm0644 "$repo/assets/refind/ncz-t2-detect.sh" "$root/usr/lib/ncz/t2-fancontrol/ncz-t2-detect.sh"
install -Dm0644 "$app/LICENSE" "$doc/copyright"
install -Dm0644 "$packaging/README.md" "$doc/source-offer.md"

mkdir -p "$work/debian" "$root/DEBIAN"
touch "$work/debian/control"
depends=$(cd "$work" && dpkg-shlibdeps -O -e"$binary")
depends=${depends#shlibs:Depends=}
[ -n "$depends" ]
cat > "$root/DEBIAN/control" <<EOF_CONTROL
Package: $name
Version: $version
Architecture: amd64
Maintainer: Jason Perlow <jperlow@gmail.com>
Depends: $depends, adduser, init-system-helpers, kmod, systemd
Conflicts: t2fanrd
Section: admin
Priority: optional
Homepage: https://github.com/kaiT2en/KaiT2en-Fedora
Description: Fan control daemon and GTK app for Apple T2 Macs
 Controls fans using the t2smc driver on Apple T2 Macs.
EOF_CONTROL
install -m0755 "$packaging/postinst" "$packaging/prerm" "$root/DEBIAN/"
find "$root" -exec touch -h -d "@$SOURCE_DATE_EPOCH" {} +
dpkg-deb -Zxz --root-owner-group --build "$root" "$work/$filename"

export NCZ_VERSION_GATE_EXACT_BYTES=1
# shellcheck source=lib/deb-version-gate.sh
. "$repo/build/lib/deb-version-gate.sh"
if [ -f "$out/$filename" ] && ! cmp -s "$work/$filename" "$out/$filename"; then
    echo "version-gate: FAIL $filename differs from the existing build. Bump its version." >&2
    exit 1
fi
ncz_deb_version_gate "$work/$filename"

# Carry the recipe, exact upstream bytes, patch, detector and locked crate
# source together. Normalized tar metadata makes this archive reproducible.
source_tree="$work/offer"
install -Dm0755 "$repo/build/build-ncz-t2-fancontrol-deb.sh" "$source_tree/build/build-ncz-t2-fancontrol-deb.sh"
install -Dm0644 "$repo/build/lib/deb-version-gate.sh" "$source_tree/build/lib/deb-version-gate.sh"
install -Dm0644 "$repo/assets/refind/ncz-t2-detect.sh" "$source_tree/assets/refind/ncz-t2-detect.sh"
mkdir -p "$source_tree/packaging"
cp -a "$packaging" "$source_tree/packaging/"
tar --sort=name --mtime="@$SOURCE_DATE_EPOCH" --owner=0 --group=0 --numeric-owner \
    -cJf "$work/$offer" -C "$source_tree" .
mv -f "$work/$offer" "$out/$offer"
mv -f "$work/$filename" "$out/$filename"
sha256sum "$out/$filename" "$out/$offer"
