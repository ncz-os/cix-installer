#!/bin/bash
# check-rootfs-snapshot.sh -- is a cached, snapshot-derived rootfs tarball
# (an assets/rootfs/*.tar.zst build artifact) still the pinned snapshot?
#
# WHY THIS EXISTS (seen 2026-12-21, PR6 amd64 build).  The layers stage's
# ensure_base_tarball_fresh() (build/build-squashfs-layers.sh) reused an
# existing assets/rootfs/rootfs-forky-amd64.tar.zst on an AGE-ONLY check:
#   "is 0d old (<=5d limit) -- reusing"
# The tarball had been built on 12-20 from the PREVIOUS snapshot, before the
# re-pin to 20261220T144540Z.  build/build-base-rootfs.sh writes nothing about
# which snapshot its output came from, so nothing could catch this: the
# tarball stayed "fresh enough" while carrying the old archive state (apt
# 3.3.7, passwd 1:4.20.4-1, libaudit1 1:4.2.1-1.3, ...), and provenance-gate
# then failed 17 rows as "not in the pinned snapshot (unknown origin)".
#
# Same bug class as the offline mirror's NCZ_MIRROR_PROVENANCE.txt (2026-12-21,
# job 01a299b4-26d3): an artifact that is derived from the pinned Debian
# snapshot must record the snapshot it was built from NEXT TO ITSELF, and must
# be reused only when that record EQUALS the current pin.
#
# Here the sidecar is "<tarball>.NCZ_ROOTFS_PROVENANCE.txt", written by
# build/build-base-rootfs.sh at the moment the tarball is produced (so it
# describes THIS artifact, not a parent directory shared by several), with the
# same one-line shape the mirror's file uses:
#
#   source=https://snapshot.debian.org/archive/debian/<id>
#   snapshot=<id>
#   suite=<codename>
#   arch=<arch>
#   built=<UTC timestamp>
#
# Contract: exit 0 = reuse the tarball, exit 1 = missing or stale (regenerate).
# The caller regenerates on a non-zero rc; the reason is printed on stdout so
# the build log says why the tarball was thrown away.  The pinned snapshot is
# read the same way the rest of the tree does it (build/lib/mirror-apt-opts.sh
# -> release.conf NCZ_BASE_MIRROR_SNAPSHOT); no snapshot id is ever hard-coded.
#
# Usage:
#   build/check-rootfs-snapshot.sh --tarball PATH [--label NAME]
#                                  [--release-conf FILE]
#   --tarball       the rootfs tarball to check (required)
#   --label         name used in the message (default: basename of tarball)
#   --release-conf  release.conf to read the pin from (default: this checkout)
set -uo pipefail
export LC_ALL=C

HERE="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
ROOT="$(cd "$HERE/.." && pwd)"
TARBALL=""
LABEL=""
RELEASE_CONF=""

usage() {
    echo "usage: $0 --tarball PATH [--label NAME] [--release-conf FILE]" >&2
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --tarball|--label|--release-conf)
            if [ "$#" -lt 2 ] || [ -z "$2" ]; then
                echo "ERROR: $1 requires a value" >&2
                usage
                exit 2
            fi
            case "$1" in
                --tarball)      TARBALL="$2" ;;
                --label)        LABEL="$2" ;;
                --release-conf) RELEASE_CONF="$2" ;;
            esac
            shift 2
            ;;
        -h|--help)      usage; exit 0 ;;
        *) echo "ERROR: unknown argument: $1" >&2; usage; exit 2 ;;
    esac
done

if [ -z "$TARBALL" ]; then
    echo "ERROR: --tarball is required" >&2
    usage
    exit 2
fi
[ -n "$LABEL" ] || LABEL="$(basename "$TARBALL")"

# shellcheck source=lib/mirror-apt-opts.sh
. "$ROOT/build/lib/mirror-apt-opts.sh"

RELEASE_CONF="${RELEASE_CONF:-$ROOT/release.conf}"
if ! PIN="$(ncz_pin_snapshot_file "$RELEASE_CONF")"; then
    echo "$LABEL: rebuild -- $RELEASE_CONF has no valid NCZ_BASE_MIRROR_SNAPSHOT pin"
    exit 1
fi

if [ ! -f "$TARBALL" ]; then
    echo "$LABEL: rebuild -- tarball missing: $TARBALL"
    exit 1
fi

PROV="${TARBALL}.NCZ_ROOTFS_PROVENANCE.txt"
if [ ! -f "$PROV" ]; then
    echo "$LABEL: rebuild -- missing provenance file $PROV (cannot confirm the rootfs was built from snapshot $PIN)"
    exit 1
fi

# One `snapshot=<id>` line, the shape build-base-rootfs.sh writes.  A file with
# several such lines is ambiguous and must not be read as matching.
count="$(grep -c '^snapshot=' "$PROV" 2>/dev/null || true)"
if [ "${count:-0}" -eq 0 ]; then
    echo "$LABEL: rebuild -- $PROV has no snapshot= line (cannot confirm the rootfs was built from snapshot $PIN)"
    exit 1
fi
if [ "$count" -gt 1 ]; then
    echo "$LABEL: rebuild -- $PROV has $count snapshot= lines; ambiguous provenance"
    exit 1
fi

have="$(grep '^snapshot=' "$PROV" | head -1 | cut -d= -f2- | tr -d '\r' \
        | sed 's/^[[:space:]]*//; s/[[:space:]]*$//')"
if [ -z "$have" ]; then
    echo "$LABEL: rebuild -- $PROV has an empty snapshot= line (pin is $PIN)"
    exit 1
fi

if [ "$have" != "$PIN" ]; then
    echo "$LABEL: rebuild -- snapshot $have != pin $PIN"
    exit 1
fi

echo "$LABEL: OK -- rootfs provenance snapshot $have matches the pin"
exit 0
