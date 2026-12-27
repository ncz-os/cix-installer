#!/bin/bash
# Verify that the profile's explicit seed packages are present in an offline
# mirror. This catches manifest-only changes that local .deb version pinning
# cannot see.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
MIRROR=""
LABEL=""

usage() {
    echo "usage: $0 --mirror DIR [--label NAME]" >&2
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --mirror)
            MIRROR="${2:-}"; shift 2 ;;
        --label)
            LABEL="${2:-}"; shift 2 ;;
        -h|--help)
            usage; exit 0 ;;
        *)
            echo "ERROR: unknown argument: $1" >&2
            usage
            exit 2 ;;
    esac
done

[ -n "$MIRROR" ] || { echo "ERROR: --mirror is required" >&2; usage; exit 2; }
[ -d "$MIRROR" ] || { echo "ERROR: mirror not found: $MIRROR" >&2; exit 1; }
LABEL="${LABEL:-$(basename "$MIRROR")}"

# shellcheck source=../release.conf
. "$ROOT/release.conf"
SUITE="${NCZ_BASE_CODENAME:?release.conf did not define NCZ_BASE_CODENAME}"
# 2026-09-15: was hardcoded "arm64" -- same class of bug as
# build-forky-mirror.sh/build-vendor-mirror.sh, fixed the same way.
ARCH="${ARCH:-${NCZ_TARGET_ARCH:-$(dpkg --print-architecture)}}"
PKG_INDEX="$MIRROR/dists/$SUITE/main/binary-$ARCH/Packages"
[ -s "$PKG_INDEX" ] || {
    echo "ERROR: $LABEL missing Packages index: $PKG_INDEX" >&2
    exit 1
}

TMP="$(mktemp -d)"
cleanup() { rm -rf "$TMP"; }
trap cleanup EXIT

# 2026-09-15: was hardcoded to the arm64 manifest filenames regardless of
# ARCH -- same manifest_for()-style arch fallback as
# preflight-sbom-check.sh/build-forky-mirror.sh: prefer manifests/<name>-
# $ARCH.pkgs when present, fall back to the original filename otherwise.
_seed_manifest_for() {
    local arch_file="$ROOT/manifests/$1-$ARCH.pkgs"
    if [ -f "$arch_file" ]; then echo "$arch_file"; else echo "$ROOT/manifests/$1.pkgs"; fi
}
{
    for manifest in "$(_seed_manifest_for installer-base)" "$(_seed_manifest_for desktop)" "$(_seed_manifest_for firmware)"; do
        [ -s "$manifest" ] || { echo "ERROR: missing manifest: $manifest" >&2; exit 1; }
        sed 's/#.*//' "$manifest" | awk 'NF {print $1}'
    done
    # Optional: see build-forky-mirror.sh (EXTRA_SEED).
    for manifest in "$ROOT/manifests/install-extra.pkgs" "$ROOT/manifests/install-extra-$ARCH.pkgs"; do
        if [ -s "$manifest" ]; then
            sed 's/#.*//' "$manifest" | awk 'NF {print $1}'
        fi
    done
} | LC_ALL=C sort -u > "$TMP/seed"

# LC_ALL=C is load-bearing on all three. `sort` in a UTF-8 locale collates
# punctuation differently than `comm` compares it (comm is a plain byte
# strcmp), and package names are full of hyphens and dots -- gir1.2-gtk-4.0,
# libgtk-4-1, fonts-noto-cjk. Under en_US.UTF-8 (the default on every build
# host) this produced:
#     comm: file 1 is not in sorted order
#     comm: file 2 is not in sorted order
#     comm: input is not in sorted order
# and a missing-list built from a comparison comm had already given up on.
# Measured 2026-09-28 on an amd64 build host: the same invocation with LC_ALL=C forced
# returns a clean, correct list instead of three errors.
awk '/^Package: / {print $2}' "$PKG_INDEX" | LC_ALL=C sort -u > "$TMP/have"
LC_ALL=C comm -23 "$TMP/seed" "$TMP/have" > "$TMP/missing"

if [ -s "$TMP/missing" ]; then
    echo "ERROR: $LABEL is missing explicit manifest package(s):" >&2
    sed 's/^/  /' "$TMP/missing" >&2
    exit 1
fi

if [ "$ARCH" = amd64 ]; then
    bash "$ROOT/build/verify-ncz-t2-fancontrol-deb.sh" "$MIRROR/pool/main" "$PKG_INDEX" >/dev/null
elif grep -qxF ncz-t2-fancontrol "$TMP/have"; then
    echo "ERROR: $LABEL contains ncz-t2-fancontrol on $ARCH" >&2
    exit 1
fi

echo "verify-offline-mirror-seeds: PASS ($LABEL has $(wc -l < "$TMP/seed") explicit seed packages)"
