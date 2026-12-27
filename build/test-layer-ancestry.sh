#!/bin/bash
set -eu
cd "$(dirname "$0")/.."
w=$(mktemp -d)
trap 'rm -rf "$w"' EXIT
echo base > "$w/base.squashfs"
echo upper > "$w/desktop.squashfs"
printf 'whiteout\ta\nopaque\tb\n' > "$w/desktop.overlay-manifest"
args=(--layer desktop --arch amd64 --layers-dir "$w")
python3 build/lib/layerplan.py stamp "${args[@]}" > "$w/desktop.build-fingerprint"
python3 build/lib/layerplan.py check "${args[@]}"
echo stale > "$w/base.squashfs"
if python3 build/lib/layerplan.py check "${args[@]}"; then exit 1; fi
source <(sed -n '/^_stack_source() {/,/^_cat() {/p' build/check-layers.sh | sed '$d')
LOWERS=("$w/base.squashfs")
_has() { [[ "$1" == */base.squashfs || "$2" == b/new ]]; }
for p in a b/old; do if _has_stack "$w/desktop.squashfs" "$p"; then exit 1; fi; done
_has_stack "$w/desktop.squashfs" b/new
_has_stack "$w/desktop.squashfs" untouched

# A missing hotfix must not partially advance a bulk stamp operation.
echo previous > "$w/base.build-fingerprint"
if python3 build/lib/layerplan.py write-stamps --arch amd64 --layers-dir "$w" >"$w/out" 2>"$w/error"; then exit 1; fi
grep -q desktop-hotfix "$w/error"
grep -qx previous "$w/base.build-fingerprint"
test ! -e "$w/mirror.build-fingerprint"
