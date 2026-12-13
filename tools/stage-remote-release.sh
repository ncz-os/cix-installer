#!/usr/bin/env bash
# Stage a remote-image release folder (images stay on public storage, the release
# pages link to them): REMOTE-IMAGES.tsv, SHA256SUMS, NOTES.md, TITLE, PRERELEASE.
# Usage: stage-remote-release.sh --out DIR --images FILE.tsv --notes NOTES.md --title TEXT [--apply]
# FILE.tsv columns: arch zst_name zst_bytes zst_sha256 raw_name raw_bytes raw_sha256 url
# Dry-run is the default and prints what would be staged. Nothing is uploaded or published.
set -euo pipefail
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
. "$here/release-forge-lib.sh"
out='' images='' notes='' title='' apply=0
while [ $# -gt 0 ]; do
  case "$1" in
    --out) out=${2:?}; shift 2 ;; --images) images=${2:?}; shift 2 ;;
    --notes) notes=${2:?}; shift 2 ;; --title) title=${2:?}; shift 2 ;;
    --apply) apply=1; shift ;; --dry-run) apply=0; shift ;;
    -h|--help) sed -n '2,6p' "$0"; exit 0 ;;
    *) echo "ERROR: unknown option $1" >&2; exit 2 ;;
  esac
done
[ -n "$out" ] && [ -f "$images" ] && [ -f "$notes" ] && [ -n "$title" ] || { echo "ERROR: --out, --images, --notes and --title are required" >&2; exit 2; }
[ ! -e "$out" ] || { echo "ERROR: $out already exists" >&2; exit 2; }
s=$(mktemp -d "${TMPDIR:-/tmp}/stage-remote.XXXXXX"); trap 'rm -rf "$s"' EXIT; w=$s/folder; mkdir "$w"
cp "$images" "$w/REMOTE-IMAGES.tsv"; cp "$notes" "$w/NOTES.md"; printf '%s\n' "$title" > "$w/TITLE"; printf 'yes\n' > "$w/PRERELEASE"
awk -F'\t' 'NF >= 8 { printf "%s  %s\n", $7, $5 }' "$images" > "$w/SHA256SUMS"
rf_layout "$w" --need-notes > "$s/layout.tsv" || exit 2
rf_check_remote_notes "$w/NOTES.md" "$w/REMOTE-IMAGES.tsv" | tee "$s/n.txt"
! grep -q '^DIFF' "$s/n.txt" || exit 2
echo "Release files (attached to the release pages):"; cut -f3 "$s/layout.tsv" | sed 's/^/  /'
echo "Images (linked, not attached):"; awk -F'\t' 'NF >= 8 { printf "  %s  %s bytes  %s\n", $2, $3, $8 }' "$images"
[ "$apply" -eq 1 ] || { echo "Dry run: nothing written. Add --apply to create $out"; exit 0; }
mkdir -- "$out"; for f in REMOTE-IMAGES.tsv SHA256SUMS NOTES.md TITLE PRERELEASE; do cp "$w/$f" "$out/$f"; done
echo "Staged $out"
