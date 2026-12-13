#!/bin/bash
# build-desktop-online.sh -- build the ONLINE desktop medium (Preview 4, r2h).
#
# The desktop medium is self-contained by default (NCZ_DESKTOP_PAYLOAD=medium):
# base.squashfs + desktop.squashfs + desktop.overlay-manifest ride on the medium
# under /ncz-payload (the amd64 image is ~7.2 GB). This wrapper builds the twin
# of the Magnetar server ONLINE mode: the medium pins the published layers in
# ncz-fetch-payload.manifest and the installer stub fetches and sha256-verifies
# them at install time. The medium keeps everything else -- sqtools, assets,
# the offline apt closure, dists/, preseed -- exactly as the default medium
# does.
#
# This wrapper exists so the published-base rule is enforced, not remembered:
#   * --base-url must be https:// (a LAN/local URL is refused by design);
#   * the layers must exist under that base (checked by the build gates, not
#     here -- nothing is uploaded by this script);
#   * the build never publishes.
#
# Usage:
#   build/build-desktop-online.sh --arch amd64 --base-url https://host/prefix [--run-dir DIR]
#   build/build-desktop-online.sh --arch arm64 --base-url ... --run-dir ...
#   build/build-desktop-online.sh --arch amd64 --base-url ... --plan
set -uo pipefail
ROOT="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/.." && pwd)"
ARCH=""; BASE=""; RUN=""; PLAN=0
while [ "$#" -gt 0 ]; do
    case "$1" in
        --arch) ARCH="${2:?--arch needs amd64|arm64}"; shift 2 ;;
        --base-url) BASE="${2:?--base-url needs a URL}"; shift 2 ;;
        --run-dir) RUN="${2:?--run-dir needs a directory}"; shift 2 ;;
        --plan) PLAN=1; shift ;;
        -h|--help) sed -n '2,22p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
        *) echo "build-desktop-online: unknown argument $1" >&2; exit 2 ;;
    esac
done
[ -n "$ARCH" ] && [ -n "$BASE" ] || { echo "build-desktop-online: --arch and --base-url are required" >&2; exit 2; }
case "$ARCH" in amd64|arm64) ;; *) echo "build-desktop-online: --arch must be amd64 or arm64" >&2; exit 2 ;; esac
base="${BASE%/}"
case "$base" in
    https://*) ;;
    *) echo "build-desktop-online: --base-url must be https:// (published media never pin http/LAN URLs): $BASE" >&2; exit 2 ;;
esac
case "$base" in
    *://localhost*|*://127.*|*://10.*|*://192.168.*|*://172.1[6-9].*|*://172.2[0-9].*|*://172.3[01].*)
        echo "build-desktop-online: --base-url is a LAN/local address; a release medium must use the published host: $BASE" >&2
        exit 2 ;;
esac
if [ -z "$RUN" ]; then
    RUN="$ROOT/../desktop-online-$ARCH-$(date -u +%Y%m%dT%H%M%SZ)"
fi
mkdir -p "$RUN" || exit 2

echo "build-desktop-online: arch=$ARCH base=$base"
echo "build-desktop-online: run dir $RUN"
echo "build-desktop-online: this build does NOT publish; the layers are pinned, not uploaded"
echo "build-desktop-online: payload files the medium will pin: base.squashfs, desktop.squashfs, desktop.overlay-manifest (+ desktop-hotfix.squashfs, desktop-hotfix.overlay-manifest when the build produces them)"
if [ "$PLAN" = 1 ]; then
    echo "build-desktop-online: plan only; no build"
    exit 0
fi
exec env NCZ_VARIANT=desktop NCZ_DESKTOP_PAYLOAD=online NCZ_DESKTOP_PAYLOAD_BASE_URL="$base" \
    bash "$ROOT/build/build-image.sh" --arch "$ARCH" --full --sources pinned --substrate pinned --no-publish \
    --run-dir "$RUN"
