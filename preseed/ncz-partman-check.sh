#!/bin/sh
# ncz-partman-check.sh -- the advanced (manual) layout check as partman runs it.
#
# Installed into the installer runtime as /lib/partman/check.d/99ncz-layout.
# partman runs every executable in that directory after the operator leaves a
# partitioning step; a script that exits non-zero shows its message and returns
# the operator to the partitioning menu, exactly like the stock checks
# (root filesystem required, ESP required on UEFI, mount point conflicts).
#
# The rules are NOT written here: this script sources partition-layout-rules.sh,
# the one library preseed/partition-layout-gate.sh sources too. One
# implementation, two call sites: this check keeps the operator inside the
# partitioner, and the post-partman gate is the last line of defence for a
# layout that was reverted or skipped.
#
# It acts only in the advanced (manual) mode: in guided mode partman's own
# recipe is the layout and the operator is not editing it.
set -u

NCZ_TMP=${NCZ_TMP:-/tmp}
# partman runs the check with the partition name as $1; nothing is needed from
# it, everything is read from the running installer.

_mode=""
if [ -r "$NCZ_TMP/ncz-partition-mode" ]; then
    _mode=$(tr -d ' \t\r\n' < "$NCZ_TMP/ncz-partition-mode" 2>/dev/null || true)
fi
[ "$_mode" = advanced ] || exit 0

# Find the shared library next to this script (the initrd bakes both into
# /lib/partman/ncz/), on the install medium, or where preseed.cfg placed it.
_rules=""
for _dir in \
    "$(dirname "$0")" \
    "$(dirname "$0")/../ncz" \
    "${NCZ_RULES_DIR:-}" \
    /lib/partman/ncz \
    /ncz; do
    [ -n "$_dir" ] || continue
    if [ -r "$_dir/partition-layout-rules.sh" ]; then
        _rules="$_dir/partition-layout-rules.sh"
        break
    fi
done

# ncz_show TEXT -- write TEXT to the installer log and console, and, when the
# debconf frontend is usable, show it in a dialog. The dialog is best effort:
# the exit status of this script is what partman acts on, never whether the
# dialog could be drawn.
#
# The dialog runs in a SUBSHELL that sources the debconf confmodule, because
# confmodule re-execs the shell it is sourced into; isolating it keeps the
# partman check's own environment intact. A question is only usable once its
# template is REGISTERED: the previous code set a value with
# debconf-set-selections without registering the question, so db_input failed
# and the operator saw nothing. The template is registered here with
# debconf-loadtemplate (Type: note -- a message the operator acknowledges),
# the same call the installer's own prompts use.
ncz_show() {
    printf '%s\n' "$1" >&2
    printf '%s\n' "$1" >/dev/console 2>/dev/null || true
    # One template file per invocation (PID and a counter): concurrent partman
    # checks must not register each other's template files.
    _tpl="${NCZ_TMP:-/tmp}/ncz-layout.$$.templates"
    # debconf Description: a leading space on a body line keeps its text, a
    # " ." line breaks a paragraph. Each line of TEXT becomes its own indented
    # body line so a multi-line finding list renders in full.
    {
        printf 'Template: ncz-layout/error\n'
        printf 'Type: note\n'
        printf 'Description: This manual partition layout is not accepted\n'
        printf '%s\n' "$1" | while IFS= read -r _l; do
            if [ -n "$_l" ]; then printf ' %s\n' "$_l"; else printf ' .\n'; fi
        done
    } > "$_tpl" 2>/dev/null || return 0
    (
        for _cm in "${NCZ_CONFMODULE:-/usr/share/debconf/confmodule}" \
                   /usr/lib/cdebconf/confmodule; do
            [ -r "$_cm" ] || continue
            # shellcheck disable=SC1090
            . "$_cm" 2>/dev/null || continue
            if debconf-loadtemplate ncz-layout "$_tpl" 2>/dev/null; then
                db_input critical ncz-layout/error 2>/dev/null || true
                db_go 2>/dev/null || true
            fi
            break
        done
    ) >/dev/null 2>&1 || true
    return 0
}

if [ -z "$_rules" ]; then
    ncz_show "The manual partition layout cannot be checked: the shared layout rules are missing from the installer."
    exit 1
fi

# shellcheck source=preseed/partition-layout-rules.sh
. "$_rules"

# The partitioner's view: what the table says now, before anything is mounted.
NCZ_LAYOUT_SOURCE=partitions
export NCZ_LAYOUT_SOURCE

_findings=$(ncz_layout_rules /target 2>/dev/null)
_rc=$?
if [ "$_rc" -eq 0 ] && [ -z "$_findings" ]; then
    exit 0
fi

_msg=""
_old_ifs=$IFS; IFS='
'
for _line in $_findings; do
    _msg="$_msg
- ${_line#layout: }"
done
IFS=$_old_ifs
[ -n "$_msg" ] || _msg="
- the layout rules could not be evaluated"
_msg=$(printf '%s\n' "$_msg" | LC_ALL=C tr -c '\040-\176\n' '?')

ncz_show "This manual partition layout is not accepted:$(
    printf '%s' "$_msg"
)

The partitioning menu is open again. Change the layout to match the rules above."
exit 1
