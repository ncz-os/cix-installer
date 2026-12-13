#!/bin/bash
# Record the selected image variant for boot tools and package lifecycle hooks.
set -euo pipefail

_variant="${BUILD_VARIANT:-}"
if [ -z "$_variant" ] && [ -r /usr/local/lib/cix-installer/BUILD_VARIANT ]; then
    _variant=$(tr -d '[:space:]' < /usr/local/lib/cix-installer/BUILD_VARIANT)
fi
_variant="${_variant:-desktop}"
case "$_variant" in
    desktop) _flavour=desktop ;;
    server|headless) _flavour=server ;;
    *) echo "[49-flavour-marker] invalid BUILD_VARIANT '$_variant'" >&2; exit 1 ;;
esac
_root="${NCZ_ROOT:-}"
if [ -n "$_root" ]; then
    _dest="$_root/etc/ncz/flavour"
else
    _dest=/etc/ncz/flavour
fi
mkdir -p "$(dirname "$_dest")"
printf '%s\n' "$_flavour" > "$_dest"
chmod 0644 "$_dest"
echo "[49-flavour-marker] wrote $_flavour to $_dest"
