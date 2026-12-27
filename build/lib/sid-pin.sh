#!/bin/bash
# sid-pin.sh -- exact-pinned security updates from the pinned snapshot's sid.
#
# A manifests/vendor-debs.tsv row whose vendor column is "Debian sid" names one
# deb by name, version, arch, snapshot URL and sha256.  The mirror builder serves
# those debs to apt from a local repository, so apt takes them over the older
# forky build.  There is no sid apt source: a dependency forky cannot satisfy
# needs its own reviewed row, or the mirror build fails.

# ncz_sid_pins <repo> <arch>: print name<TAB>version<TAB>url<TAB>sha256 rows.
ncz_sid_pins() {
    awk -F'\t' -v a="$2" '!/^#/ && $4=="Debian sid" && ($3==a || $3=="all") {print $1"\t"$2"\t"$5"\t"$6}' \
        "$1/manifests/vendor-debs.tsv"
}

# ncz_sid_fetch <repo> <arch> <snapshot> <outdir>: download and verify the
# pinned debs for <arch> into <outdir>.  Fails on a URL outside <snapshot>, a
# sha256 mismatch, or a deb whose control fields differ from its row.  An
# architecture "all" row is taken for every arch.
ncz_sid_fetch() {
    local repo="$1" arch="$2" snap="$3" out="$4" name ver url sha deb
    [ -n "$snap" ] || { echo "ERROR: sid pin: no pinned snapshot" >&2; return 1; }
    mkdir -p "$out" || return 1
    while IFS=$'\t' read -r name ver url sha; do
        [ -n "$name" ] || continue
        case "$url" in
            */archive/debian/"$snap"/pool/*) ;;
            *) echo "ERROR: sid pin $name $ver $arch is not from snapshot $snap; re-review or drop the row" >&2; return 1 ;;
        esac
        deb="$out/${name}_${ver#*:}.deb"
        curl -fsSL --retry 3 "$url" -o "$deb" || { echo "ERROR: sid pin: fetch failed: $url" >&2; return 1; }
        [ "$(sha256sum "$deb" | cut -d' ' -f1)" = "$sha" ] \
            || { echo "ERROR: sid pin $name $ver $arch: sha256 mismatch" >&2; return 1; }
        [ "$(dpkg-deb -f "$deb" Package)|$(dpkg-deb -f "$deb" Version)|$(dpkg-deb -f "$deb" Architecture)" = "$name|$ver|$arch" ] \
            || [ "$(dpkg-deb -f "$deb" Package)|$(dpkg-deb -f "$deb" Version)|$(dpkg-deb -f "$deb" Architecture)" = "$name|$ver|all" ] \
            || { echo "ERROR: sid pin $name $ver $arch: the deb is a different package" >&2; return 1; }
    done < <(ncz_sid_pins "$repo" "$arch")
}
