#!/usr/bin/env bash
# Dry run and checks for a remote-image release (Preview 5): images stay on public
# storage, the release pages carry NOTES.md and SHA256SUMS and link the images.
# Publishes nothing, uploads nothing, touches no forge or storage.
set -euo pipefail
ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
cd "$ROOT"
TSV=docs/releases/preview5-remote-images.tsv
PAGE=docs/releases/preview5-release-page.md
TAG=${1:-v26.10-preview5}
T=$(mktemp -d "${TMPDIR:-$ROOT/build}/test-remote-release.XXXXXX"); trap 'rm -rf "$T"' EXIT
pass=0; ok() { printf 'ok   %s\n' "$*"; pass=$((pass+1)); }
fail() { printf 'FAIL %s\n' "$*" >&2; exit 1; }
TITLE='NCZ-OS 26.10 "Cygnus" Preview 5'

echo "== stage (dry run)"
tools/stage-remote-release.sh --out "$T/staged" --images "$TSV" --notes "$PAGE" --title "$TITLE" | tee "$T/dry.txt"
[ ! -e "$T/staged" ] || fail "dry run wrote files"; ok "dry run writes nothing"
echo "== stage (apply, local temp folder only)"
tools/stage-remote-release.sh --apply --out "$T/staged" --images "$TSV" --notes "$PAGE" --title "$TITLE" >/dev/null
( cd "$T/staged" && ls -1 ) | tee "$T/ls.txt"
[ "$(tr '\n' ' ' < "$T/ls.txt")" = "NOTES.md PRERELEASE REMOTE-IMAGES.tsv SHA256SUMS TITLE " ] || fail "unexpected staged file set"; ok "staged files: NOTES.md PRERELEASE REMOTE-IMAGES.tsv SHA256SUMS TITLE"
echo "== SHA256SUMS (raw images)"; cat "$T/staged/SHA256SUMS"
. tools/release-forge-lib.sh
echo "== release asset list (rf_layout), in publish order"
rf_layout "$T/staged" --need-notes | tee "$T/layout.txt"
[ "$(cut -f3 "$T/layout.txt" | tr '\n' ' ')" = "SHA256SUMS NOTES.md " ] || fail "asset list"; ok "assets: SHA256SUMS, NOTES.md (no image parts, no join script)"
echo "== notes show every URL and both checksums"
rf_check_remote_notes "$T/staged/NOTES.md" "$T/staged/REMOTE-IMAGES.tsv" | tee "$T/n.txt"
! grep -q '^DIFF' "$T/n.txt" || fail "notes check"; ok "notes carry both images"
echo "== link policy"
bash tools/check-release-links.sh --current-tag "$TAG" --files "$T/staged/NOTES.md"; ok "check-release-links"
echo "== negative cases"
sed "s/$(cut -f4 "$TSV" | head -1)/0000/" "$T/staged/NOTES.md" > "$T/bad.md"
rf_check_remote_notes "$T/bad.md" "$T/staged/REMOTE-IMAGES.tsv" | grep -q '^DIFF' || fail "missing sha not caught"; ok "notes missing a download sha256 are rejected"
mkdir "$T/bad"; cp "$T/staged/"* "$T/bad/"; echo x > "$T/bad/extra.img.zst.part-00"
rf_layout "$T/bad" >/dev/null 2>&1 && fail "extra file accepted"; ok "stray image part in a remote-image folder is rejected"
sed -i '1d' "$T/bad/REMOTE-IMAGES.tsv"; rm "$T/bad/extra.img.zst.part-00"
rf_layout "$T/bad" >/dev/null 2>&1 && fail "one-arch release accepted"; ok "a release without both architectures is rejected"
echo "== release page and file URLs for tag $TAG"
cat <<URLS
GitHub releases page : https://github.com/ncz-os/cix-installer/releases
GitHub this release  : https://github.com/ncz-os/cix-installer/releases/tag/$TAG
GitHub SHA256SUMS    : https://github.com/ncz-os/cix-installer/releases/download/$TAG/SHA256SUMS
GitHub NOTES.md      : https://github.com/ncz-os/cix-installer/releases/download/$TAG/NOTES.md
GitLab releases page : https://gitlab.com/ncz-os/cix-installer/-/releases/permalink/latest
GitLab SHA256SUMS    : https://gitlab.com/ncz-os/cix-installer/-/releases/permalink/latest/downloads/SHA256SUMS
Images (both forges) :
URLS
cut -f8 "$TSV" | sed 's/^/  /'
echo "$pass checks passed"
