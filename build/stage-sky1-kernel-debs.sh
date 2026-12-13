#!/bin/bash
# stage-sky1-kernel-debs.sh -- put the REVIEWED Sky1 kernel debs into build/kernel-debs of a fresh clone.
#
# The four versioned kernel debs (stable + next, image + headers) and cixmini-boot are reviewed
# artifacts pinned by sha256 in manifests/ncz-packages.tsv. They are NOT reproducible from
# build-kernel-debs.sh (the versioned pair was repacked from the cixmini debs), so a fresh clone cannot
# rebuild them; they used to be copied by hand from another clone. This script finds each one in the
# sky1-kernel-stage pool by NAME and sha256 (so a replacement such as debs-versioned-hdrfix is picked
# only when the ledger pins it) and copies it. Fails loud when a deb is not found with the ledger sha.
#
# Pool roots tried, in order: $NCZ_SKY1_KERNEL_STAGE_DIR, /mnt/argonas/datapool/projects/sky1-kernel-stage,
# $HOME/ncz-assets/sky1-kernel-stage; each holds kernel-*/debs-versioned*/<deb>.
# Usage: build/stage-sky1-kernel-debs.sh [--root DIR] [--out DIR]   (out default: <root>/build/kernel-debs)
set -uo pipefail
HERE="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
ROOT="$HERE/.."; OUT=""
while [ "$#" -gt 0 ]; do
    case "$1" in
        --root) [ "$#" -ge 2 ] || { echo "stage-sky1-kernel-debs: --root needs a DIR" >&2; exit 2; }; ROOT="$2"; shift 2 ;;
        --out)  [ "$#" -ge 2 ] || { echo "stage-sky1-kernel-debs: --out needs a DIR" >&2; exit 2; }; OUT="$2"; shift 2 ;;
        -h|--help) awk 'NR==1{next} /^#/{sub(/^# ?/,""); print; next} {exit}' "$0"; exit 0 ;;
        *) echo "stage-sky1-kernel-debs: unknown argument '$1'" >&2; exit 2 ;;
    esac
done
ROOT="$(cd "$ROOT" && pwd)"; OUT="${OUT:-$ROOT/build/kernel-debs}"
LEDGER="${NCZ_SKY1_MANIFEST:-$ROOT/manifests/ncz-packages.tsv}"
[ -r "$LEDGER" ] || { echo "stage-sky1-kernel-debs: ledger $LEDGER is missing" >&2; exit 1; }
# shellcheck source=lib/kernel-lines.sh
. "$ROOT/build/lib/kernel-lines.sh"
roots=()
[ -n "${NCZ_SKY1_KERNEL_STAGE_DIR:-}" ] && roots+=("$NCZ_SKY1_KERNEL_STAGE_DIR")
roots+=(/mnt/argonas/datapool/projects/sky1-kernel-stage "$HOME/ncz-assets/sky1-kernel-stage")

want=()   # "name version"
for line in stable next; do
    kver="$(ncz_kl_kver "$line" arm64)" || exit 1; pkg="$(ncz_kl_pkg "$line" arm64)" || exit 1
    want+=("linux-image-$kver $pkg" "linux-headers-$kver $pkg")
done
nextpkg="$(ncz_kl_pkg next arm64)" || exit 1
want+=("cixmini-boot 1.9+r${nextpkg##*+r}")

mkdir -p "$OUT" || exit 1
rc=0
for item in "${want[@]}"; do
    name="${item% *}"; ver="${item#* }"; file="${name}_${ver}_arm64.deb"
    sha="$(awk -F '\t' -v p="$name" -v v="$ver" '$1==p && $2==v && $3=="arm64" {print $4}' "$LEDGER" | sort -u)"
    case "$sha" in ""|*$'\n'*) echo "stage-sky1-kernel-debs: need exactly one ledger sha for $name $ver (got '${sha//$'\n'/,}')" >&2; rc=1; continue ;; esac
    if [ -f "$OUT/$file" ] && [ "$(sha256sum "$OUT/$file" | cut -d' ' -f1)" = "$sha" ]; then
        echo "stage-sky1-kernel-debs: $file already staged (sha ok)"; continue
    fi
    found=""
    for r in "${roots[@]}"; do
        for cand in "$r"/kernel-*/debs-versioned*/"$file"; do
            [ -f "$cand" ] || continue
            if [ "$(sha256sum "$cand" | cut -d' ' -f1)" = "$sha" ]; then found="$cand"; break 2; fi
        done
    done
    if [ -z "$found" ]; then
        echo "stage-sky1-kernel-debs: $file with ledger sha ${sha:0:12} not found under: ${roots[*]}" >&2
        rc=1; continue
    fi
    cp -f "$found" "$OUT/$file" || { rc=1; continue; }
    echo "stage-sky1-kernel-debs: $file <- $found"
done
exit "$rc"
