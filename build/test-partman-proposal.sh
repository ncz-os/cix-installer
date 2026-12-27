#!/bin/bash
set -eu
cd "$(dirname "$0")/.."
NCZ_TMP=$(mktemp -d)
export NCZ_TMP
trap 'rm -rf "$NCZ_TMP"' EXIT
w=$NCZ_TMP
export NCZ_PARTMAN_LIB=$w/lib DEVICES=$w/devices NCZ_CONFMODULE=/dev/null NCZ_ARCH=amd64 NCZ_CMDLINE=$w/cmd
mkdir -p "$w/check.d" "$w/ncz" "$DEVICES/vda"/{1,2}
cp preseed/{ncz-partman-check,partition-layout-rules}.sh "$w/ncz"
sed -i "s|/dev/console|$w/console|" "$w/ncz/ncz-partman-check.sh"
ln -s ../ncz/ncz-partman-check.sh "$w/check.d/99ncz-layout"
cat > "$w/lib" <<'LIB'
open_dialog() { i=0; }
read_line() { i=$((i+1)); id=$i; size=9999999999; path=/dev/vda$i; if [ "$i" -gt 2 ]; then id=; fi; }
close_dialog() { :; }
LIB
echo advanced > "$w/ncz-partition-mode"
echo /dev/vdb > "$w/ncz-media-disk"
echo desktop > "$w/ncz-components"
echo efi=1 > "$w/cmd"
d=$DEVICES/vda
echo /dev/vda > "$d/device"
echo efi > "$d/1/method"
echo format > "$d/2/method"
echo ext4 > "$d/2/filesystem"
echo / > "$d/2/mountpoint"
touch "$d/2/format"
sh "$w/check.d/99ncz-layout"
grep -qx /dev/vda2 "$w/ncz-root-device"
mv "$d/2/format" "$d/2/keep"
if sh "$w/check.d/99ncz-layout" 2>/dev/null; then exit 1; fi
mv "$d/2/keep" "$d/2/format"
echo /dev/vda > "$w/ncz-media-disk"
if sh "$w/check.d/99ncz-layout" 2>/dev/null; then exit 1; fi
