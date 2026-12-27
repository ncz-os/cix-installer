#!/bin/bash
# Print the reviewed package path for the media pool builder.
set -euo pipefail
repo=$(cd "$(dirname "$0")/.." && pwd)
name=ncz-t2-fancontrol
version=$(cat "$repo/packaging/$name/version")
filename="${name}_${version}_amd64.deb"
deb="${1:?package directory required}/$filename"

sha=$(awk -F '\t' -v name="$name" -v version="$version" \
    '$1 == name && $2 == version && $3 == "amd64" {print $4}' "$repo/manifests/ncz-packages.tsv")
if [[ ! "$sha" =~ ^[0-9a-f]{64}$ ]]; then
    echo "ERROR: $filename has no reviewed SHA-256 in manifests/ncz-packages.tsv. Build it with make t2-fancontrol-deb and review the output." >&2
    exit 1
fi
if [ ! -f "$deb" ] || ! printf '%s  %s\n' "$sha" "$deb" | sha256sum --check --status; then
    echo "ERROR: missing or unreviewed $deb. Stage the reviewed package before building media." >&2
    exit 1
fi
if [ "$(dpkg-deb -f "$deb" Package Version Architecture)" != "$(printf 'Package: %s\nVersion: %s\nArchitecture: amd64' "$name" "$version")" ]; then
    echo "ERROR: control metadata does not match the media pin for $deb" >&2
    exit 1
fi

# Cached mirrors must carry the same package, exactly once, in their index.
if [ "$#" -eq 2 ] && ! awk -v name="$name" -v version="$version" -v sha="$sha" -v file="pool/main/$filename" '
    BEGIN { RS=""; FS="\n" }
    { delete fields; for (i=1; i<=NF; i++) { split($i, field, ": "); fields[field[1]]=field[2] } }
    fields["Package"] == name {
        count++
        if (fields["Version"] == version && fields["Architecture"] == "amd64" &&
            fields["Filename"] == file && fields["SHA256"] == sha) match_count++
    }
    END { exit !(count == 1 && match_count == 1) }
' "$2"; then
    echo "ERROR: $2 does not index the reviewed $filename" >&2
    exit 1
fi
printf '%s\n' "$deb"
