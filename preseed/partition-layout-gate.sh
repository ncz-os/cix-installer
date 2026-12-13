#!/bin/sh
# Validate the operator's advanced layout before extracting the target system.
#
# The rules themselves live in partition-layout-rules.sh, the one library the
# partitioner's own check (ncz-partman-check.sh, installed as
# /lib/partman/check.d/99ncz-layout) sources too. This wrapper is the LAST line
# of defence: run by the debootstrap stub after partman, it stops the install
# when the mounted target still does not satisfy the rules (a check the
# partitioner was asked to re-run but the operator skipped, a layout that only
# became visible once the filesystems were mounted, and so on).
set -eu
TARGET=${1:-/target}
fail() {
    echo "Advanced layout check failed: $*" >/dev/console 2>/dev/null || true
    echo "Advanced layout check failed: $*" >&2
    exit 1
}
[ -d "$TARGET" ] || fail "target root is unavailable"

_rules=""
for _dir in "$(dirname "$0")" "${NCZ_RULES_DIR:-}" /ncz /lib/partman/ncz; do
    [ -n "$_dir" ] || continue
    if [ -r "$_dir/partition-layout-rules.sh" ]; then
        _rules="$_dir/partition-layout-rules.sh"
        break
    fi
done
[ -n "$_rules" ] || fail "the layout rule library is unavailable; refusing the manual layout"
# shellcheck source=preseed/partition-layout-rules.sh
. "$_rules"

# The gate runs after partman and debootstrap have mounted the target, so it
# evaluates the mounted view ('mounts'). The partitioner's own check runs
# inside partman, before any filesystem exists, and forces 'partitions' (see
# ncz-partman-check.sh). Each call site sets NCZ_LAYOUT_SOURCE explicitly; the
# library never guesses, and every rule reads it, so the semantics stay
# anchored to the call site.
NCZ_LAYOUT_SOURCE="${NCZ_LAYOUT_SOURCE:-mounts}"
export NCZ_LAYOUT_SOURCE
# ncz_layout_rules prints one finding per line and returns 1 when it found
# any, so its status is the verdict: a non-zero status is a layout that must
# not be installed, not an error in the check itself. Its output is collected
# and echoed below, one console line per finding. The status is captured with
# `if` (not `var=$(cmd) || rc=$?`), which is reliable under `set -e` in every
# POSIX shell including dash.
if _findings=$(ncz_layout_rules "$TARGET"); then
    _rc=0
else
    _rc=$?
fi
if [ "$_rc" -ne 0 ] || [ -n "$_findings" ]; then
    if [ -n "$_findings" ]; then
        _old_ifs=$IFS; IFS='
'
        for _line in $_findings; do
            echo "Advanced layout check failed: ${_line#layout: }" >&2
            echo "Advanced layout check failed: ${_line#layout: }" >/dev/console 2>/dev/null || true
        done
        IFS=$_old_ifs
    else
        fail "the layout rules reported a failure without a finding"
    fi
    exit 1
fi
exit 0
