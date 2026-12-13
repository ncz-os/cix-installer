#!/bin/bash
# check-kernel-debs-versioned.sh -- verify build/kernel-debs holds the complete
# pinned Sky1 two-line set: both versioned kernel pairs (stable + next, image +
# headers) with filenames derived from KERNEL-LINES, the cixmini-boot handoff
# package at the next-line revision, and NOTHING else (a stale or extra .deb
# fails the set). When --ledger is given, every deb's sha256 must match the
# reviewed row in manifests/ncz-packages.tsv; a named ledger that is missing or
# unreadable fails CLOSED (it is never silently skipped).
#
# The Makefile kernel-debs target uses this for its reuse decision: the whole
# set must be present and ledger-pinned before it is kept. check-kernel-deb-
# pin.sh is NOT used here because it validates against assets/kernel-manifest.
# json (which pins only the next-line pair) and a single mainline KVER file;
# this script checks BOTH lines against the package ledger.
#
# Every headers deb must also carry build/arch/arm64/Makefile (kbuild includes it; the 7.3.5 r305
# headers deb shipped an arch-inc/ layout without it and every DKMS build for that kernel died).
# With --staged-pool DIR (the kernel-staging pool) the headers deb's build/ file list must equal the
# staged headers tarball of that line (assets/kernel/<line>.release names the staged release).
#
# Usage: build/check-kernel-debs-versioned.sh <kernel-debs-dir> <ROOT> [--ledger TSV] [--staged-pool DIR]
# Exit 0 = complete pinned set present (and ledger-matched when --ledger given),
#       1 = missing/mismatched/extra deb or unreadable ledger, 2 = usage error.
set -uo pipefail
export LC_ALL=C
DEB_DIR="${1:?usage: $0 <kernel-debs-dir> <ROOT> [--ledger TSV]}"
ROOT="${2:?usage: $0 <kernel-debs-dir> <ROOT> [--ledger TSV]}"
shift 2
LEDGER=""
STAGED_POOL=""
while [ "$#" -gt 0 ]; do
    case "$1" in
        --ledger)
            # Arity check: with set -u but no -e, a bare `shift 2` on the last
            # argument fails silently and loops forever.
            if [ "$#" -lt 2 ] || [ -z "$2" ]; then
                echo "check-kernel-debs-versioned: --ledger requires a non-empty TSV path argument" >&2
                exit 2
            fi
            LEDGER="$2"; shift 2 ;;
        --staged-pool)
            if [ "$#" -lt 2 ] || [ -z "$2" ]; then
                echo "check-kernel-debs-versioned: --staged-pool requires a directory argument" >&2
                exit 2
            fi
            STAGED_POOL="$2"; shift 2 ;;
        *) echo "check-kernel-debs-versioned: unknown arg '$1'" >&2; exit 2 ;;
    esac
done
# Fail CLOSED when a ledger is named but missing/unreadable: silently skipping
# the sha256 checks would let unreviewed bytes pass the reuse gate. Require a
# REGULAR file too: a directory (or fifo/device) is "[ -r ]" yet awk cannot parse
# it, which would otherwise surface as a misleading LEDGER-MISSING row error.
if [ -n "$LEDGER" ]; then
    if [ ! -f "$LEDGER" ] || [ ! -r "$LEDGER" ]; then
        echo "check-kernel-debs-versioned: ledger '$LEDGER' is missing, not a regular file, or unreadable" >&2
        exit 1
    fi
fi
# shellcheck source=lib/kernel-lines.sh
. "$ROOT/build/lib/kernel-lines.sh"

# _deb_files DEB: member paths of a deb's data archive, relative (no leading ./).
_deb_files() {
    local deb="$1"
    if command -v dpkg-deb >/dev/null 2>&1; then
        # keep names with spaces; drop the " -> target" of symlinks and " link to ..." of hardlinks
        dpkg-deb -c "$deb" 2>/dev/null \
            | sed -E -e 's/^[^ ]+ +[^ ]+ +[0-9]+ +[0-9-]+ +[0-9:]+ //' -e 's/^\.\///' -e 's/ -> .*$//' -e 's/ link to .*$//'
    elif command -v ar >/dev/null 2>&1; then
        local m; m="$(ar t "$deb" 2>/dev/null | grep '^data\.tar')" || return 1
        case "$m" in
            *.zst) ar p "$deb" "$m" | zstd -dc | tar -tf - ;;
            *.xz)  ar p "$deb" "$m" | tar -tJf - ;;
            *.gz)  ar p "$deb" "$m" | tar -tzf - ;;
            *)     ar p "$deb" "$m" | tar -tf - ;;
        esac 2>/dev/null | sed 's#^\./##'
    else
        return 1
    fi
}

missing=0
expected=" "
for line in stable next; do
    kver="$(ncz_kl_kver "$line" arm64)" || { echo "FATAL: cannot resolve KVER for $line/arm64" >&2; exit 2; }
    pkgver="$(ncz_kl_pkg "$line" arm64)" || { echo "FATAL: cannot resolve PKG for $line/arm64" >&2; exit 2; }
    case "$pkgver" in PENDING) echo "FATAL: PKG_${line}_arm64 is PENDING" >&2; exit 2 ;; esac
    for kind in linux-image linux-headers; do
        pkg="${kind}-${kver}"
        deb="$DEB_DIR/${pkg}_${pkgver}_arm64.deb"
        expected="$expected${pkg}_${pkgver}_arm64.deb "
        if [ ! -f "$deb" ]; then
            echo "MISSING: ${pkg}_${pkgver}_arm64.deb ($line line)" >&2
            missing=1
            continue
        fi
        if [ "$kind" = linux-headers ]; then
            if ! deb_list="$(_deb_files "$deb")" || [ -z "$deb_list" ]; then
                echo "HEADERS-UNREADABLE: cannot list ${pkg}_${pkgver}_arm64.deb (dpkg-deb or ar+tar needed)" >&2
                missing=1
            elif ! grep -qx "usr/lib/modules/${kver}/build/arch/arm64/Makefile" <<<"$deb_list"; then
                echo "HEADERS-NO-ARCH-MAKEFILE: ${pkg}_${pkgver}_arm64.deb has no build/arch/arm64/Makefile (kbuild/DKMS cannot use it)" >&2
                missing=1
            elif [ -n "$STAGED_POOL" ]; then
                rel="$(sed 's/#.*//' "$ROOT/assets/kernel/${line/next/mainline}.release" 2>/dev/null | tr -d '[:space:]')"
                tarball="$STAGED_POOL/$rel/headers-cixmini.tar.zst"
                if [ -z "$rel" ] || [ ! -s "$tarball" ]; then
                    echo "HEADERS-NO-STAGED-TARBALL: $tarball not found ($line line)" >&2
                    missing=1
                else
                    tar_list="$(zstd -dc "$tarball" 2>/dev/null | tar -tf - 2>/dev/null | sed -e 's#^\./##' -e "s#^lib/modules/${kver}/build/##" | grep -v '/$' | grep . | sort -u)"
                    d_list="$(sed -n "s#^usr/lib/modules/${kver}/build/##p" <<<"$deb_list" | grep -v '/$' | grep . | sort -u)"
                    if [ "$tar_list" != "$d_list" ]; then
                        echo "HEADERS-DIFFER-FROM-STAGED: ${pkg} build/ file list differs from $tarball (only-deb: $(comm -23 <(printf '%s\n' "$d_list") <(printf '%s\n' "$tar_list") | head -3 | tr '\n' ' ') only-tarball: $(comm -13 <(printf '%s\n' "$d_list") <(printf '%s\n' "$tar_list") | head -3 | tr '\n' ' '))" >&2
                        missing=1
                    fi
                fi
            fi
        fi
        # Ledger sha256 verification (fail closed when a ledger is supplied).
        if [ -n "$LEDGER" ]; then
            # Extract all matching sha256 values; count lines to detect conflicts.
            matched_shas="$(awk -F '\t' -v p="$pkg" -v v="$pkgver" '$1==p && $2==v && $3=="arm64" {print $4}' "$LEDGER")"
            rowcount="$(printf '%s\n' "$matched_shas" | grep -c . || true)"
            if [ "$rowcount" -gt 1 ]; then
                echo "CONFLICT: $rowcount ledger rows for $pkg $pkgver arm64 with differing sha256" >&2
                missing=1
                continue
            fi
            if [ "$rowcount" -ne 1 ]; then
                echo "LEDGER-MISSING: no reviewed row for $pkg $pkgver arm64 in $LEDGER" >&2
                missing=1
                continue
            fi
            want="$(printf '%s\n' "$matched_shas" | head -1)"
            got="$(sha256sum "$deb" | cut -d' ' -f1)"
            if [ "$got" != "$want" ]; then
                echo "SHA256-MISMATCH: $pkg $pkgver arm64 (got $got, want $want)" >&2
                missing=1
            fi
        fi
    done
done

# cixmini-boot: build-kernel-debs.sh builds it at 1.9+r<next revision> and the
# versioned image debs Depend on it (>= CIXMINI_BOOT_MIN_VER). A set without it
# (or with a stale one) must never be reused. Derive the revision exactly as
# the builder does: the trailing +rNNN of PKG_next_arm64.
next_pkgver="$(ncz_kl_pkg next arm64)" || { echo "FATAL: cannot resolve PKG for next/arm64" >&2; exit 2; }
next_rev=""
case "$next_pkgver" in *+r[0-9]*) next_rev="${next_pkgver##*+r}" ;; esac
case "$next_rev" in *[!0-9]*) next_rev="" ;; esac
if [ -z "$next_rev" ]; then
    echo "FATAL: PKG_next_arm64 ($next_pkgver) carries no +rNNN revision; cannot derive the cixmini-boot version" >&2
    exit 2
fi
boot_ver="1.9+r${next_rev}"
boot_deb="$DEB_DIR/cixmini-boot_${boot_ver}_arm64.deb"
expected="${expected}cixmini-boot_${boot_ver}_arm64.deb "
if [ ! -f "$boot_deb" ]; then
    echo "MISSING: cixmini-boot_${boot_ver}_arm64.deb (boot handoff for the next line)" >&2
    missing=1
elif [ -n "$LEDGER" ]; then
    matched_shas="$(awk -F '\t' -v p="cixmini-boot" -v v="$boot_ver" '$1==p && $2==v && $3=="arm64" {print $4}' "$LEDGER")"
    rowcount="$(printf '%s\n' "$matched_shas" | grep -c . || true)"
    if [ "$rowcount" -gt 1 ]; then
        echo "CONFLICT: $rowcount ledger rows for cixmini-boot $boot_ver arm64 with differing sha256" >&2
        missing=1
    elif [ "$rowcount" -ne 1 ]; then
        echo "LEDGER-MISSING: no reviewed row for cixmini-boot $boot_ver arm64 in $LEDGER" >&2
        missing=1
    else
        want="$(printf '%s\n' "$matched_shas" | head -1)"
        got="$(sha256sum "$boot_deb" | cut -d' ' -f1)"
        if [ "$got" != "$want" ]; then
            echo "SHA256-MISMATCH: cixmini-boot $boot_ver arm64 (got $got, want $want)" >&2
            missing=1
        fi
    fi
fi

# Reject stale/extra .deb files: anything in the directory that is not one of
# the five pinned members (e.g. a leftover linux-image-cixmini_* or an older
# kernel deb) contaminates the set and must force a rebuild, never a reuse.
for deb in "$DEB_DIR"/*.deb; do
    [ -e "$deb" ] || [ -L "$deb" ] || continue
    base="${deb##*/}"
    case "$expected" in
        *" $base "*) ;;
        *) echo "EXTRA-DEB: $base is not part of the pinned two-line set" >&2; missing=1 ;;
    esac
done

if [ "$missing" -ne 0 ]; then
    exit 1
fi
exit 0