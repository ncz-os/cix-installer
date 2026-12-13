#!/bin/sh
# post-install/lib/ncz-performance-conf.sh -- one writer for the NCZ
# performance preference file, /etc/ncz/performance.conf.
#
# THE RULE. The file holds one key per line ("key=value"). A writer changes
# ITS OWN key and never touches the others: comments, blank lines and every
# unrelated setting survive. Only the key that is being set is replaced; a
# duplicate row for the same key is collapsed to the new value.
#
# WHY (2026-11-30). The scheduler hook and the ncz-performance wrapper both
# used to write the file with
#
#     printf '%s\n' 'scheduler=off' > /etc/ncz/performance.conf
#
# which TRUNCATES the file: every other key, and every comment, was silently
# lost the moment the scheduler was switched. /etc/ncz/performance.conf is a
# shared preference file -- other NCZ components are expected to add their own
# keys to it -- so a truncate-and-rewrite is a data-loss bug, not a style
# choice.
#
# SOURCE this file, do not execute it:
#
#     . "$(dirname "$0")/lib/ncz-performance-conf.sh"
#     ncz_perf_conf_set /etc/ncz/performance.conf scheduler off
#
# Callers on both sides of the package boundary use this one implementation:
# post-install/91-ncz-sinty-scheduler.sh sources it from post-install/lib/,
# and the ncz-performance wrapper shipped by packaging/ncz-sinty-scheduler
# sources the copy the package installs at /usr/lib/ncz/.
#
# ncz_perf_conf_set <file> <key> <value>
#   Rewrite <key> in <file> to <value>, preserving every other line. The file
#   is created (with the key as its only line) when it does not exist. The
#   parent directory is created when missing. The file is left at mode 0644,
#   the mode the scheduler readers expect. Returns non-zero on a write
#   failure; the file is then left untouched.
ncz_perf_conf_set() {
    _ncz_conf=$1
    _ncz_key=$2
    _ncz_val=$3
    if [ -z "$_ncz_conf" ] || [ -z "$_ncz_key" ]; then
        echo "ncz-performance-conf: usage: ncz_perf_conf_set FILE KEY VALUE" >&2
        return 2
    fi
    # A key is compared with index($0, "=") inside the awk program; one that
    # carries '=' or a newline could match unrelated lines or inject one.
    case "$_ncz_key" in
        *=*)
            echo "ncz-performance-conf: invalid key '$_ncz_key' (no '=' allowed)" >&2
            return 2 ;;
    esac
    if [ "$(printf '%s' "$_ncz_key" | tr -d '\n')" != "$_ncz_key" ]; then
        echo "ncz-performance-conf: invalid key '$_ncz_key' (no newline allowed)" >&2
        return 2
    fi
    if [ "$(printf '%s' "$_ncz_conf" | tr -d '\n')" != "$_ncz_conf" ]; then
        echo "ncz-performance-conf: invalid file path '$_ncz_conf' (no newline allowed)" >&2
        return 2
    fi
    _ncz_dir=$(dirname "$_ncz_conf")
    if [ ! -d "$_ncz_dir" ]; then
        mkdir -p "$_ncz_dir" || {
            echo "ncz-performance-conf: cannot create $_ncz_dir" >&2
            return 1
        }
        chmod 0755 "$_ncz_dir" || {
            echo "ncz-performance-conf: cannot set the mode of $_ncz_dir" >&2
            return 1
        }
    fi
    _ncz_tmp=$(mktemp "$_ncz_conf.XXXXXX") || {
        echo "ncz-performance-conf: cannot create a temporary file next to $_ncz_conf" >&2
        return 1
    }
    # TOCTOU guard: the temp file must still be a regular file (not replaced by
    # a symlink) between mktemp and mv.
    [ -f "$_ncz_tmp" ] || {
        rm -f "$_ncz_tmp"
        echo "ncz-performance-conf: temporary file was replaced" >&2
        return 1
    }
    if [ -f "$_ncz_conf" ]; then
        # Keep every line that is not this key; replace the first row of this
        # key with the new value and drop any further rows of the same key.
        # The key is compared after trimming whitespace around the name, so
        # "  scheduler = on" is recognised and "schedulerx=1" is not. A
        # commented-out row ("# scheduler=on") is a comment, not a setting,
        # and is left alone.
        #
        # The key and the value travel through the ENVIRONMENT, not through
        # "awk -v": -v processes escape sequences in its argument, so a value
        # holding a backslash would be silently rewritten.
        NCZ_PERF_KEY=$_ncz_key NCZ_PERF_VALUE=$_ncz_val \
        awk '
            BEGIN { k = ENVIRON["NCZ_PERF_KEY"]; v = ENVIRON["NCZ_PERF_VALUE"] }
            {
                eq = index($0, "=")
                if (eq > 0) {
                    name = substr($0, 1, eq - 1)
                    gsub(/^[ \t]+/, "", name)
                    gsub(/[ \t]+$/, "", name)
                    if (name == k) {
                        if (!done) { print k "=" v; done = 1 }
                        next
                    }
                }
                print
            }
            END { if (!done) print k "=" v }
        ' "$_ncz_conf" > "$_ncz_tmp" || {
            rm -f "$_ncz_tmp"
            echo "ncz-performance-conf: cannot rewrite $_ncz_conf" >&2
            return 1
        }
    else
        printf '%s=%s\n' "$_ncz_key" "$_ncz_val" > "$_ncz_tmp" || {
            rm -f "$_ncz_tmp"
            echo "ncz-performance-conf: cannot write $_ncz_conf" >&2
            return 1
        }
    fi
    chmod 0644 "$_ncz_tmp" || {
        rm -f "$_ncz_tmp"
        echo "ncz-performance-conf: cannot set the mode of $_ncz_conf" >&2
        return 1
    }
    # Replace the file in one step so a reader never sees a half-written file.
    mv -f "$_ncz_tmp" "$_ncz_conf" || {
        rm -f "$_ncz_tmp"
        echo "ncz-performance-conf: cannot replace $_ncz_conf" >&2
        return 1
    }
    return 0
}
