#!/bin/bash
# pin-singularity-wlroots.sh LABWC_DIR
#
# labwc's wlroots wrap names the upstream branch 0.20, so a rebuild picks up
# whatever that branch points at. Rewrite the wrap to one commit before meson
# fetches it: tag 0.20.2, the wlroots the PR6 packages ship.
set -euo pipefail
commit="${NCZ_WLROOTS_COMMIT:-d783533489e1f75d6886c2ab5c5960090ef268f8}"
dir="${1:?usage: pin-singularity-wlroots.sh LABWC_DIR}"
wrap="$dir/subprojects/wlroots.wrap"
[[ "$commit" =~ ^[0-9a-f]{40}$ ]] || { echo "ERROR: wlroots pin must be a full commit id: $commit" >&2; exit 1; }
[ -f "$wrap" ] || { echo "ERROR: wlroots wrap not found: $wrap" >&2; exit 1; }
[ "$(grep -cE '^revision *=' "$wrap")" = 1 ] || { echo "ERROR: expected one revision line in $wrap" >&2; exit 1; }
sed -i "s/^revision *=.*/revision = $commit/" "$wrap"
# A checkout left by an earlier build would be reused as it is.
src="$dir/subprojects/wlroots"
if [ -d "$src" ] && [ "$(git -c safe.directory="*" -C "$src" rev-parse HEAD 2>/dev/null)" != "$commit" ]; then
    rm -rf "$src"
fi
echo "[wlroots] pinned to $commit"
