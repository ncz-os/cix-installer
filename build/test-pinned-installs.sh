#!/bin/bash
# test-pinned-installs.sh -- the image-build package installs must stay pinned and consistent:
#   * Claude Code: assets/claude-code/package.json == package-lock.json == post-install/40-claude-code.sh
#     (constant AND the first-boot helper literal) == preseed/claude-prefetch.sh default pin.
#   * embedkit: assets/embedkit/requirements.lock pins every package with sha256 hashes, includes the
#     hash of the bundled wheel, is staged by build-baked-rootfs.sh, and 47-embedkit.sh installs it
#     with --require-hashes.
# Run: bash build/test-pinned-installs.sh     Exit 0 = pass, 1 = fail.
set -uo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
fail=0
ok()  { echo "  PASS  $1"; }
bad() { echo "  FAIL  $1"; fail=1; }

CC="$ROOT/assets/claude-code"
HOOK="$ROOT/post-install/40-claude-code.sh"
PREF="$ROOT/preseed/claude-prefetch.sh"
pkg=$(python3 -c 'import json,sys;print(json.load(open(sys.argv[1]))["dependencies"]["@anthropic-ai/claude-code"])' "$CC/package.json" 2>/dev/null)
lock=$(python3 -c 'import json,sys;print(json.load(open(sys.argv[1]))["packages"]["node_modules/@anthropic-ai/claude-code"]["version"])' "$CC/package-lock.json" 2>/dev/null)
integ=$(python3 -c 'import json,sys;print(json.load(open(sys.argv[1]))["packages"]["node_modules/@anthropic-ai/claude-code"].get("integrity",""))' "$CC/package-lock.json" 2>/dev/null)
hconst=$(sed -n 's/^CLAUDE_CODE_VERSION=\(.*\)$/\1/p' "$HOOK")
hhelp=$(sed -n 's/.*npm install -g @anthropic-ai\/claude-code@\([0-9][0-9.]*\);.*/\1/p' "$HOOK")
pdef=$(sed -n 's/^pin=\${NCZ_CLAUDE_VERSION:-\(.*\)}$/\1/p' "$PREF")

echo "=== claude-code pins ==="
[[ "$pkg" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] && ok "package.json pins an exact version ($pkg)" || bad "package.json version is not exact: '$pkg'"
[ "$pkg" = "$lock" ]  && ok "package-lock.json version equals package.json" || bad "lock '$lock' != package.json '$pkg'"
[[ "$integ" == sha512-* ]] && ok "package-lock.json records a sha512 integrity" || bad "no sha512 integrity in package-lock.json"
[ "$pkg" = "$hconst" ] && ok "hook constant equals package.json" || bad "hook constant '$hconst' != '$pkg'"
[ "$pkg" = "$hhelp" ]  && ok "first-boot helper literal equals package.json" || bad "helper literal '$hhelp' != '$pkg'"
[ "$pkg" = "$pdef" ]   && ok "prefetch default pin equals package.json" || bad "prefetch pin '$pdef' != '$pkg'"
grep -q 'npm install -g @anthropic-ai/claude-code[^@]' "$HOOK" && bad "an unpinned npm install of claude-code remains in the hook" || ok "no unpinned npm install of claude-code in the hook"

echo "=== embedkit lock ==="
LK="$ROOT/assets/embedkit/requirements.lock"
python3 - "$LK" "$ROOT/assets/embedkit" <<'PY' && ok "every pinned package carries sha256 hashes; bundled wheel hash present" || bad "requirements.lock hash coverage failed"
import glob, hashlib, re, sys
text = open(sys.argv[1]).read()
blocks = re.split(r"\n(?=[A-Za-z0-9._-]+==)", text)
pins = [b for b in blocks if re.match(r"[A-Za-z0-9._-]+==", b)]
assert pins, "no pins"
for b in pins:
    assert "--hash=sha256:" in b, b.split("\n")[0]
for whl in glob.glob(sys.argv[2] + "/mnemos_embedkit-*.whl"):
    assert hashlib.sha256(open(whl, "rb").read()).hexdigest() in text, "bundled wheel hash not in lock"
PY
grep -q 'embedkit; do' "$ROOT/build/build-baked-rootfs.sh" && ok "embedkit assets are staged into the image" || bad "build-baked-rootfs.sh does not stage embedkit"
grep -q -- '--require-hashes -r "$ASSETS/requirements.lock"' "$ROOT/post-install/47-embedkit.sh" && ok "47-embedkit.sh installs with --require-hashes" || bad "47-embedkit.sh does not use the hash lock"

echo
[ "$fail" = 0 ] && { echo "pinned installs: all checks passed"; exit 0; } || { echo "pinned installs: FAILED"; exit 1; }
