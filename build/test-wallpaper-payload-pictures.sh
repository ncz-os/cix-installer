#!/bin/bash
# Pictures in the desktop payload that the "singularity" pack lacks must be linked
# into the pack directory; pictures the pack already has must be left alone.
set -euo pipefail
R="$(cd "$(dirname "$0")/.." && pwd)"
T="$(mktemp -d "${TMPDIR:-/var/tmp}/payload-pics.XXXXXX")"
trap 'rm -rf "$T"' EXIT
mkdir -p "$T/payload" "$T/pack"
echo new > "$T/payload/only-in-payload.jpg"
echo payload > "$T/payload/both.png"
echo pack > "$T/pack/both.png"
block="$(sed -n '/^# >>> payload-pictures$/,/^# <<< payload-pictures$/p' "$R/post-install/45-wallpaper-rotator.sh")"
[ -n "$block" ] || { echo "FAIL: hook 45 does not link payload pictures into the pack"; exit 1; }
PAYLOAD_PICS="$T/payload" PACK_PICS="$T/pack" bash -euo pipefail -c "$block"
[ "$(cat "$T/pack/only-in-payload.jpg")" = new ] || { echo "FAIL: missing picture not linked"; exit 1; }
[ ! -L "$T/pack/both.png" ] && [ "$(cat "$T/pack/both.png")" = pack ] || { echo "FAIL: pack picture replaced"; exit 1; }
echo "OK: payload pictures listed with the pack"
