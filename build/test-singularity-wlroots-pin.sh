#!/bin/bash
# The compositor must not follow the moving wlroots branch.
set -u
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
fails=0
ok() { echo "ok   - $*"; }
bad() { echo "FAIL - $*" >&2; fails=$((fails + 1)); }
T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
mkdir -p "$T/subprojects"
printf '[wrap-git]\nurl = x\nrevision = 0.20\ndiff_files = a.patch\n' > "$T/subprojects/wlroots.wrap"
bash "$ROOT/build/pin-singularity-wlroots.sh" "$T" >/dev/null \
    && grep -qx 'revision = d783533489e1f75d6886c2ab5c5960090ef268f8' "$T/subprojects/wlroots.wrap" \
    && grep -qx 'diff_files = a.patch' "$T/subprojects/wlroots.wrap" \
    && ok "wrap pinned to 0.20.2, rest kept" || bad "wrap not pinned"
NCZ_WLROOTS_COMMIT=0.20 bash "$ROOT/build/pin-singularity-wlroots.sh" "$T" >/dev/null 2>&1 \
    && bad "a branch name was accepted" || ok "a branch name is refused"
rm "$T/subprojects/wlroots.wrap"
bash "$ROOT/build/pin-singularity-wlroots.sh" "$T" >/dev/null 2>&1 \
    && bad "a missing wrap was accepted" || ok "a missing wrap is refused"
a="$(grep -n 'pin-singularity-wlroots.sh subprojects/labwc' "$ROOT/build/build-singularity.sh" | head -1 | cut -d: -f1)"
b="$(grep -n 'if \[ -f Makefile \] && grep -q LABWC_BUILD Makefile' "$ROOT/build/build-singularity.sh" | head -1 | cut -d: -f1)"
[ -n "$a" ] && [ -n "$b" ] && [ "$a" -lt "$b" ] \
    && ok "the build pins before labwc is compiled" || bad "the build does not pin wlroots"
[ "$fails" = 0 ]
