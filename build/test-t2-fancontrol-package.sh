#!/bin/bash
# Exercise the installer pool gate and the carried source patch without GTK or a T2 Mac.
set -euo pipefail
repo=$(cd "$(dirname "$0")/.." && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

name=ncz-t2-fancontrol
pkg="$repo/packaging/$name"
version=$(cat "$pkg/version")
filename="${name}_${version}_amd64.deb"
mkdir -p "$work/src" "$work/build" "$work/manifests" "$work/packaging/$name" \
    "$work/root/DEBIAN" "$work/pool/main"
cp "$repo/build/verify-ncz-t2-fancontrol-deb.sh" "$work/build/"
cp "$pkg/version" "$work/packaging/$name/"
cat > "$work/root/DEBIAN/control" <<EOF_CONTROL
Package: $name
Version: $version
Architecture: amd64
Maintainer: Example <example@example.invalid>
Description: Offline pool test fixture
EOF_CONTROL
dpkg-deb --root-owner-group --build "$work/root" "$work/pool/main/$filename" >/dev/null
sha=$(sha256sum "$work/pool/main/$filename" | cut -d ' ' -f1)
(index="$work/Packages"; cd "$work"; dpkg-scanpackages pool/main /dev/null > "$index")

set_pin() {
    printf '%s\t%s\tamd64\t%s\trecipe\trevision\tfixture\n' "$name" "$version" "$1" > "$work/manifests/ncz-packages.tsv"
}

verify() {
    bash "$work/build/verify-ncz-t2-fancontrol-deb.sh" "$work/pool/main" "$work/Packages"
}
set_pin "$sha"
verify >/dev/null
bash "$repo/build/check-ncz-repo-policy.sh" "$work/Packages"

set_pin NULL
if verify >"$work/error" 2>&1; then
    echo "pending binary pin unexpectedly passed" >&2
    exit 1
fi
grep -Fq 'no reviewed SHA-256' "$work/error"

set_pin "$sha"
mv "$work/pool/main/$filename" "$work/not-in-pool"
if verify >"$work/error" 2>&1; then
    echo "missing binary unexpectedly passed" >&2
    exit 1
fi
grep -Fq 'missing or unreviewed' "$work/error"
mv "$work/not-in-pool" "$work/pool/main/$filename"
sed -i 's/^Architecture: amd64$/Architecture: arm64/' "$work/Packages"
if verify >"$work/error" 2>&1; then
    echo "wrong-architecture index unexpectedly passed" >&2
    exit 1
fi
grep -Fq 'does not index the reviewed' "$work/error"

(cd "$pkg" && sha256sum -c SHA256SUMS)
tar -xf "$pkg"/t2-fan-control-source-*.tar.gz -C "$work/src"
application="$work/src/apps/t2-fan-control"
patch --batch --fuzz=0 -d "$application" -p1 < "$pkg/0001-restrict-ipc.patch"
grep -Fq 'from_mode(0o660)' "$application/src/ipc.rs"
grep -Fq 'from_mode(0o750)' "$application/src/ipc.rs"
if grep -Fq 'from_mode(0o666)' "$application/src/ipc.rs"; then
    echo "unexpected IPC socket mode" >&2
    exit 1
fi
grep -Fxq 'Group=ncz-t2-fancontrol' "$pkg/t2-fancontrol.service"
grep -Fxq 'UMask=0007' "$pkg/t2-fancontrol.service"
grep -Fxq 'RuntimeDirectoryMode=0750' "$pkg/t2-fancontrol.service"
grep -Fq 'ncz_is_t2_hardware' "$pkg/t2-fancontrol.service"
echo "test-t2-fancontrol-package: PASS"
