#!/bin/bash
# check-forky-mirror-snapshot.sh -- does an existing offline mirror come from the
# snapshot the build is pinned to?
#
# WHY THIS EXISTS (seen 2026-12-21, PR6 build).  The Makefile's offline-mirror
# target reused an existing build/forky-mirror whenever the ncz-boot debs were
# present, the local package versions matched, the seeds verified and the
# firmware BOM verified.  build/build-forky-mirror.sh writes the archive state
# it was built from to build/forky-mirror/NCZ_MIRROR_PROVENANCE.txt
# (`snapshot=<id>`), but nothing ever compared that line with the pin.  After a
# re-pin the mirror from the PREVIOUS snapshot was reused and provenance-inputs
# then failed 316 packages ("not authorized by the verified snapshot index").
# A mirror is only reusable if it was built from THIS pin.
#
# Contract: exit 0 = reuse the mirror, exit 1 = missing or stale (rebuild).
# The caller rebuilds on a non-zero rc; the reason is printed on stdout so the
# Makefile can say why it threw the mirror away.  The pinned snapshot is read
# the same way check-substrate-pin.sh and build-forky-mirror.sh do
# (build/lib/mirror-apt-opts.sh: ncz_pin_snapshot, release.conf
# NCZ_BASE_MIRROR_SNAPSHOT) -- no snapshot id is ever hard-coded here.
#
# Usage:
#   build/check-forky-mirror-snapshot.sh [--mirror DIR] [--label NAME]
#                                        [--release-conf FILE]
#   --mirror        the mirror directory (default: build/<codename>-mirror)
#   --label         name used in the message (default: forky-mirror)
#   --release-conf  release.conf to read the pin from (default: this checkout)
set -uo pipefail
export LC_ALL=C

HERE="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
ROOT="$(cd "$HERE/.." && pwd)"
LABEL="forky-mirror"
MIRROR=""
RELEASE_CONF=""

usage() {
    echo "usage: $0 [--mirror DIR] [--label NAME] [--release-conf FILE]" >&2
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --mirror)       MIRROR="${2:-}"; shift 2 ;;
        --label)        LABEL="${2:-}"; shift 2 ;;
        --release-conf) RELEASE_CONF="${2:-}"; shift 2 ;;
        -h|--help)      usage; exit 0 ;;
        *) echo "ERROR: unknown argument: $1" >&2; usage; exit 2 ;;
    esac
done

# The pin parser owns the trust root (this checkout's release.conf) and takes
# the root as its argument, so --release-conf just selects the root it reads.
PIN_ROOT="$ROOT"
if [ -n "$RELEASE_CONF" ]; then
    PIN_ROOT="$(cd "$(dirname "$RELEASE_CONF")" && pwd)" || {
        echo "ERROR: cannot resolve release.conf directory: $RELEASE_CONF" >&2; exit 2; }
fi

# shellcheck source=lib/mirror-apt-opts.sh
. "$ROOT/build/lib/mirror-apt-opts.sh"

PIN="$(ncz_pin_snapshot "$PIN_ROOT")" || PIN=""
if [ -z "$PIN" ]; then
    echo "$LABEL: rebuild -- release.conf has no valid NCZ_BASE_MIRROR_SNAPSHOT pin"
    exit 1
fi

if [ -z "$MIRROR" ]; then
    SUITE="$(. "$PIN_ROOT/release.conf" 2>/dev/null && printf '%s' "${NCZ_BASE_CODENAME:-forky}")"
    MIRROR="$ROOT/build/$SUITE-mirror"
fi

[ -d "$MIRROR" ] || {
    echo "$LABEL: rebuild -- mirror directory missing: $MIRROR"
    exit 1
}

PROV="$MIRROR/NCZ_MIRROR_PROVENANCE.txt"
if [ ! -f "$PROV" ]; then
    echo "$LABEL: rebuild -- missing provenance file $PROV (cannot confirm the mirror was built from snapshot $PIN)"
    exit 1
fi

# One `snapshot=<id>` line, the shape build-forky-mirror.sh writes.  A file
# with several such lines is ambiguous and must not be read as matching.
count="$(grep -c '^snapshot=' "$PROV" 2>/dev/null || true)"
if [ "${count:-0}" -eq 0 ]; then
    echo "$LABEL: rebuild -- $PROV has no snapshot= line (cannot confirm the mirror was built from snapshot $PIN)"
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

echo "$LABEL: OK -- mirror provenance snapshot $have matches the pin"
exit 0
