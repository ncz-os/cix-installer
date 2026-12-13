#!/usr/bin/env bash
# Build one installer with online Desktop and Server profiles for one architecture.
set -euo pipefail
root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
usage() {
    echo "Usage: build/build-converged-online.sh --arch amd64|arm64 --base-url HTTPS_PREFIX [--run-dir DIR] [--plan]"
}
arch="" base="" run="" plan=0
while [ "$#" -gt 0 ]; do
    case "$1" in
        --arch|--base-url|--run-dir)
            if [ -z "${2:-}" ] || [[ "$2" == --* ]]; then usage >&2; exit 2; fi
            case "$1" in
                --arch) arch="$2" ;;
                --base-url) base="$2" ;;
                --run-dir) run="$2" ;;
            esac
            shift 2 ;;
        --plan) plan=1; shift ;;
        -h|--help) usage; exit 0 ;;
        *) usage >&2; exit 2 ;;
    esac
done
case "$arch" in amd64|arm64) ;; *) usage >&2; exit 2 ;; esac
base="$(python3 -I "$root/build/converged-manifest.py" check-prefix "$base")"
: "${run:=$root/../converged-online-$arch-$(date -u +%Y%m%dT%H%M%SZ)}"
printf 'Converged online installer for %s\nPublished payload prefix %s\nLocal payload directory %s/payload\n' "$arch" "$base" "$run"
printf '  %s\n' base.squashfs desktop.squashfs desktop.overlay-manifest \
    'desktop-hotfix.squashfs and desktop-hotfix.overlay-manifest (when present)' \
    "ncz-assets-$arch.tar.gz" "ncz-pool-$arch.tar.gz"
echo "The build leaves the image and payload local. Publication is a separate operator step."
if [ "$plan" = 1 ]; then exit 0; fi
exec env NCZ_VARIANT=converged NCZ_DESKTOP_PAYLOAD=online NCZ_DESKTOP_PAYLOAD_BASE_URL="$base" \
    bash "$root/build/build-image.sh" --arch "$arch" --full --sources pinned --substrate pinned \
        --no-publish --run-dir "$run"
