#!/bin/bash
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/.." && pwd)
. "$ROOT/build/lib/kernel-lines.sh"
kver=$(ncz_kl_installer_kver arm64)
version=$(ncz_kl_pkg "$(ncz_kl_get INSTALLER_LINE)" arm64)
pkg=linux-image-$kver
deb="${KERNEL_DEBS:-$ROOT/build/kernel-debs}/${pkg}_${version}_arm64.deb"
hash=$(awk -F '\t' -v p="$pkg" -v v="$version" '$1==p && $2==v && $3=="arm64" {print $4}' "$ROOT/manifests/ncz-packages.tsv" | sort -u)
[[ "$hash" =~ ^[0-9a-f]{64}$ ]]
printf '%s  %s\n' "$hash" "$deb" | sha256sum -c -
dpkg-deb -x "$deb" "$1"
printf '%s\n' "$kver" > "$1/KVER"
