#!/bin/bash
# ncz-compat-paths — backward-compatibility migration for the NCZ installer.
#
# The NCZ product was historically named "nclawzero". Legacy installations
# (and fleet-ops automation) still read files under:
#
#   /etc/nclawzero/   and   /var/lib/nclawzero/
#
# New installs use the canonical paths:
#
#   /etc/ncz/         and   /var/lib/ncz/
#
# This script makes the migration idempotent and loss-free:
#   - /etc/ncz and /var/lib/ncz are created as REAL directories.
#   - If /etc/nclawzero (or /var/lib/nclawzero) exists as a real directory,
#     its contents are merged file-by-file into the canonical directory
#     (files that already exist in the new location are NEVER overwritten).
#     Mode, ownership and timestamps are preserved (cp -a / cp -p /
#     chmod+chown --reference); a fresh canonical dir inherits the legacy
#     dir's own mode+owner.
#   - The legacy path is replaced with a relative symlink pointing to the
#     canonical directory.
#   - If the legacy path is already a correct symlink, nothing changes.
#   - If it is a broken or wrong-target symlink, it is repaired.
#
# Contract tests: build/test-ncz-compat-paths.sh (source-level + functional
# sandbox runs).

ncz_compat_merge() {
    local src="$1" dst="$2"
    [ -d "$src" ] && [ ! -L "$src" ] && [ -d "$dst" ] || return 1
    local entry name
    for entry in "$src"/* "$src"/.[!.]* "$src"/..?*; do
        # -e dereferences symlinks; -L keeps dangling symlinks in the walk.
        [ -e "$entry" ] || [ -L "$entry" ] || continue
        name="${entry##*/}"
        if [ -d "$entry" ] && [ ! -L "$entry" ]; then
            # Real directory. If the destination already holds a file or
            # symlink under this name, keep it untouched (never clobber,
            # never replace a file with a directory) and record the skip so
            # the caller preserves the unmerged legacy subtree instead of
            # deleting it.
            if [ -e "$dst/$name" ] || [ -L "$dst/$name" ]; then
                if [ -d "$dst/$name" ] && [ ! -L "$dst/$name" ]; then
                    # Existing real directory: merge into it recursively.
                    ncz_compat_merge "$entry" "$dst/$name" || return 1
                else
                    NCZ_COMPAT_MERGE_SKIPPED=1
                fi
            else
                # Missing destination subdirectory: copy the whole subtree
                # with cp -a so mode, ownership and timestamps survive.
                # mkdir -p would recreate it with the default root:root
                # 0755, breaking e.g. the 1000:1000 0700 openclaw-home and
                # widening restricted dirs. Nothing can conflict here: the
                # destination name does not exist yet.
                cp -a "$entry" "$dst/$name" || return 1
            fi
        else
            # File or symlink (including dangling): copy only if the
            # destination has no entry under this name. An existing
            # destination entry is never overwritten by an older legacy
            # copy; the skip is recorded for the caller's backup step.
            if [ -e "$dst/$name" ] || [ -L "$dst/$name" ]; then
                NCZ_COMPAT_MERGE_SKIPPED=1
                continue
            fi
            if [ -L "$entry" ]; then
                # Preserve the link itself, not its target (cp -P).
                cp -P "$entry" "$dst/$name" || return 1
            else
                cp -p "$entry" "$dst/$name" || return 1
            fi
        fi
    done
    return 0
}

ncz_migrate_compat_dir() {
    local newdir="$1" oldpath="$2"
    if [ -z "$newdir" ] || [ -z "$oldpath" ]; then
        echo "[ncz-compat] ERROR: missing arguments (new='$newdir' old='$oldpath')" >&2
        return 1
    fi
    # 1. The real directory must exist. Remember whether it pre-existed:
    #    a freshly created real dir inherits the legacy dir's mode+owner
    #    below; an existing one is never re-attributed (no overwrite).
    local newdir_existed=0
    [ -d "$newdir" ] && newdir_existed=1
    if [ "$newdir_existed" = 0 ]; then
        # Create ONLY when missing: `install -d` resets the mode of an
        # EXISTING leaf directory to 0755 (observed with uutils coreutils
        # 0.10.0), which would widen a restricted /etc/ncz on upgrade.
        # A pre-existing real dir (or symlink-to-dir) is never touched.
        if ! install -d "$newdir"; then
            echo "[ncz-compat] ERROR: cannot create real directory $newdir" >&2
            return 1
        fi
    fi
    # 2. Idempotence fast path: a correct symlink is already in place.
    #    (Check the real directory FIRST, so an already-migrated system is
    #    never disturbed by a remove/recreate cycle.)
    if [ -L "$oldpath" ]; then
        local real_new real_now
        real_new="$(readlink -f "$newdir")" || real_new=""
        real_now="$(readlink -f "$oldpath" 2>/dev/null)" || real_now=""
        if [ -n "$real_new" ] && [ "$real_now" = "$real_new" ]; then
            return 0
        fi
    fi
    # 3. A REAL directory is migrated. [ -d ] alone follows symlinks, so a
    #    wrong-target directory symlink must NOT enter this branch: its
    #    target's contents are unrelated and must never be merged.
    if [ -d "$oldpath" ] && [ ! -L "$oldpath" ]; then
        if [ "$newdir_existed" = 0 ]; then
            # Fresh real dir: inherit the legacy dir's own mode and owner.
            # install -d defaults to root:root 0755, which would widen a
            # 0750 /etc/nclawzero and re-own a 1000:1000 state dir.
            # --reference is GNU coreutils (same family as cp -p/-a above).
            chmod --reference="$oldpath" "$newdir" || return 1
            chown --reference="$oldpath" "$newdir" || return 1
        fi
        NCZ_COMPAT_MERGE_SKIPPED=0
        if ! ncz_compat_merge "$oldpath" "$newdir"; then
            echo "[ncz-compat] ERROR: merge of $oldpath into $newdir failed" >&2
            return 1
        fi
        if [ "$NCZ_COMPAT_MERGE_SKIPPED" = 1 ]; then
            # Some legacy entries conflicted with existing destination
            # entries and were deliberately not copied. Never delete them:
            # move the whole legacy tree aside so nothing is lost.
            local backup="${oldpath}.pre-ncz-rename" n=0
            while [ -e "$backup" ] || [ -L "$backup" ]; do
                n=$((n + 1))
                backup="${oldpath}.pre-ncz-rename.$n"
            done
            if ! mv "$oldpath" "$backup"; then
                echo "[ncz-compat] ERROR: cannot preserve conflicted legacy tree $oldpath" >&2
                return 1
            fi
            echo "[ncz-compat] NOTE: conflicted legacy entries preserved at $backup" >&2
        elif ! rm -rf "$oldpath"; then
            echo "[ncz-compat] ERROR: cannot remove migrated legacy directory $oldpath" >&2
            return 1
        fi
    elif [ -L "$oldpath" ]; then
        # Wrong-target or broken symlink: repair it (remove, recreate below).
        rm -f "$oldpath" || { echo "[ncz-compat] ERROR: cannot remove symlink $oldpath" >&2; return 1; }
    elif [ -e "$oldpath" ]; then
        echo "[ncz-compat] ERROR: $oldpath exists and is neither a directory nor a symlink" >&2
        return 1
    fi
    # 4. Create the symlink with an explicit RELATIVE target (portable; no
    #    GNU-specific flags) so it does not depend on the absolute path.
    local target
    target="$(realpath --relative-to="$(dirname "$oldpath")" "$newdir" 2>/dev/null)" || target=""
    if [ -z "$target" ] || [ "$target" = "$(dirname "$oldpath")" ]; then
        # Portable fallback: strip the common prefix COMPONENT-WISE (a
        # character-wise strip turns /etc/ncz + /etc/nclawzero into ../z,
        # resolving to /z) and add one ../ per remaining component of the
        # link's own directory (dirname of oldpath, not oldpath itself).
        local base a b up tmp ac bc
        base="$(dirname "$oldpath")"
        a="${newdir#/}"
        b="${base#/}"
        while [ -n "$a" ] && [ -n "$b" ]; do
            ac="${a%%/*}"
            bc="${b%%/*}"
            [ "$ac" = "$bc" ] || break
            case "$a" in */*) a="${a#*/}" ;; *) a="" ;; esac
            case "$b" in */*) b="${b#*/}" ;; *) b="" ;; esac
        done
        up=""
        tmp="$b"
        while [ -n "$tmp" ]; do
            up="../$up"
            case "$tmp" in */*) tmp="${tmp#*/}" ;; *) tmp="" ;; esac
        done
        target="${up}${a}"
        [ -n "$target" ] || target="."
    fi
    if ! ln -s "$target" "$oldpath"; then
        echo "[ncz-compat] ERROR: cannot create symlink $oldpath -> $target" >&2
        return 1
    fi
    # 5. Verify the symlink resolves to the real directory.
    local real_new2 real_old2
    real_new2="$(readlink -f "$newdir")" || real_new2=""
    real_old2="$(readlink -f "$oldpath")" || real_old2=""
    if [ "$real_old2" != "$real_new2" ]; then
        echo "[ncz-compat] ERROR: symlink $oldpath resolves to '$real_old2', expected '$real_new2'" >&2
        return 1
    fi
    return 0
}

ncz_compat_paths() {
    local rc=0
    ncz_migrate_compat_dir /etc/ncz /etc/nclawzero || rc=1
    ncz_migrate_compat_dir /var/lib/ncz /var/lib/nclawzero || rc=1
    return "$rc"
}
