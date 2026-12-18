#!/bin/bash
# build/lib/kernel-lines.sh -- accessors for assets/kernel/KERNEL-LINES, the two-line
# kernel policy (stable = 7.3.x, next = 7.4.x). Source this file; it defines functions
# only. Every script that needs to know which kernel an image flavour boots, which kernel
# the installer or the recovery partition uses, or what the extra boot entry is called
# must ask here instead of encoding a version.
#
#   ncz_kl_kver LINE ARCH            kernel version string (e.g. 7.3.5-t2-ncz)
#   ncz_kl_pkg LINE ARCH             package version of the image/headers pair
#   ncz_kl_default_line FLAVOUR      desktop|server -> stable|next
#   ncz_kl_default_kver FLAVOUR ARCH
#   ncz_kl_extra_line FLAVOUR        the other line, offered as an extra boot entry
#   ncz_kl_extra_label FLAVOUR       its menu label (Stable on desktop, Edge on server)
#   ncz_kl_extra_kver FLAVOUR ARCH
#   ncz_kl_installer_kver ARCH       kernel the installer boots (same on every flavour)
#   ncz_kl_recovery_kver ARCH        kernel of the recovery partition and rescue entry
#   ncz_kl_all_kvers ARCH            both kernel versions, stable first
#   ncz_kl_validate [--strict]       consistency check of the whole file
#
# NCZ_KERNEL_LINES_FILE overrides the file (tests). NCZ_KL_STRICT=1 makes ncz_kl_pkg
# and the validate step refuse a PENDING package version (build gates run strict).
# Errors go to stderr and return non-zero; nothing here ever guesses a value.

_ncz_kl_file() {
    if [ -n "${NCZ_KERNEL_LINES_FILE:-}" ]; then
        printf '%s' "$NCZ_KERNEL_LINES_FILE"
    else
        printf '%s' "$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)/assets/kernel/KERNEL-LINES"
    fi
}

ncz_kl_get() {
    local key="$1" file val
    file="$(_ncz_kl_file)"
    [ -r "$file" ] || { echo "kernel-lines: cannot read $file" >&2; return 2; }
    val="$(grep -E "^${key}=" "$file" | tail -n 1 | cut -d= -f2-)"
    [ -n "$val" ] || { echo "kernel-lines: missing key $key in $file" >&2; return 1; }
    printf '%s\n' "$val"
}

_ncz_kl_check_line() {
    case "$1" in stable|next) return 0 ;; esac
    echo "kernel-lines: unknown line '$1' (stable|next)" >&2; return 1
}
_ncz_kl_check_arch() {
    case "$1" in amd64|arm64) return 0 ;; esac
    echo "kernel-lines: unknown arch '$1' (amd64|arm64)" >&2; return 1
}
_ncz_kl_check_flavour() {
    case "$1" in desktop|server) return 0 ;; esac
    echo "kernel-lines: unknown flavour '$1' (desktop|server)" >&2; return 1
}

ncz_kl_kver() {
    _ncz_kl_check_line "$1" && _ncz_kl_check_arch "$2" || return 1
    ncz_kl_get "KVER_$1_$2"
}

ncz_kl_pkg() {
    local v
    _ncz_kl_check_line "$1" && _ncz_kl_check_arch "$2" || return 1
    v="$(ncz_kl_get "PKG_$1_$2")" || return 1
    if [ "$v" = PENDING ] && [ "${NCZ_KL_STRICT:-0}" = 1 ]; then
        echo "kernel-lines: PKG_$1_$2 is PENDING (no real package pinned yet)" >&2
        return 3
    fi
    printf '%s\n' "$v"
}

ncz_kl_default_line() {
    _ncz_kl_check_flavour "$1" || return 1
    ncz_kl_get "DEFAULT_LINE_$1"
}

ncz_kl_default_kver() {
    local line
    line="$(ncz_kl_default_line "$1")" || return 1
    ncz_kl_kver "$line" "$2"
}

ncz_kl_extra_line() {
    _ncz_kl_check_flavour "$1" || return 1
    ncz_kl_get "EXTRA_LINE_$1"
}

ncz_kl_extra_label() {
    _ncz_kl_check_flavour "$1" || return 1
    ncz_kl_get "EXTRA_LABEL_$1"
}

ncz_kl_extra_kver() {
    local line
    line="$(ncz_kl_extra_line "$1")" || return 1
    ncz_kl_kver "$line" "$2"
}

ncz_kl_installer_kver() {
    local line
    line="$(ncz_kl_get INSTALLER_LINE)" || return 1
    ncz_kl_kver "$line" "$1"
}

ncz_kl_recovery_kver() {
    local line
    line="$(ncz_kl_get RECOVERY_LINE)" || return 1
    ncz_kl_kver "$line" "$1"
}

ncz_kl_all_kvers() {
    ncz_kl_kver stable "$1" && ncz_kl_kver next "$1"
}

ncz_kl_validate() {
    local strict="${NCZ_KL_STRICT:-0}" rc=0 line arch flavour k v dl el
    [ "${1:-}" = "--strict" ] && strict=1
    [ -r "$(_ncz_kl_file)" ] || { echo "kernel-lines: cannot read $(_ncz_kl_file)" >&2; return 2; }
    [ "$(ncz_kl_get LINES_SCHEMA 2>/dev/null)" = 1 ] || { echo "kernel-lines: LINES_SCHEMA must be 1" >&2; rc=1; }
    for arch in amd64 arm64; do
        for line in stable next; do
            k="$(ncz_kl_get "KVER_${line}_${arch}" 2>/dev/null)" || { echo "kernel-lines: KVER_${line}_${arch} missing" >&2; rc=1; continue; }
            case "$arch:$k" in
                amd64:*-t2-ncz|arm64:*-sky1-ncz) ;;
                *) echo "kernel-lines: KVER_${line}_${arch}='$k' does not match the $arch kernel naming" >&2; rc=1 ;;
            esac
            v="$(ncz_kl_get "PKG_${line}_${arch}" 2>/dev/null)" || { echo "kernel-lines: PKG_${line}_${arch} missing" >&2; rc=1; continue; }
            if [ "$v" = PENDING ] && [ "$strict" = 1 ]; then
                echo "kernel-lines: PKG_${line}_${arch} is PENDING" >&2; rc=1
            elif [ "$arch" = amd64 ] && [ "$v" != PENDING ]; then
                local base="${k%-t2-ncz}" rev=""
                case "$v" in
                    "$k"+r*) rev="${v#"$k"+r}" ;;
                    "$base"-*) rev="${v#"$base"-}" ;;
                esac
                case "$rev" in
                    ''|*[!0-9]*) echo "kernel-lines: PKG_${line}_${arch} does not match KVER and a numeric revision" >&2; rc=1 ;;
                esac
            elif [ "$arch" = arm64 ] && [ "$v" != PENDING ]; then
                local rev=""
                case "$v" in "$k"+r*) rev="${v#"$k"+r}" ;; esac
                case "$rev" in ''|*[!0-9]*) echo "kernel-lines: PKG_${line}_${arch} does not match KVER and a numeric revision" >&2; rc=1 ;; esac
            fi
        done
        [ "$(ncz_kl_get "KVER_stable_${arch}" 2>/dev/null)" != "$(ncz_kl_get "KVER_next_${arch}" 2>/dev/null)" ] \
            || { echo "kernel-lines: stable and next kernel are identical for $arch" >&2; rc=1; }
    done
    v="$(ncz_kl_get BOOT_REV_arm64 2>/dev/null)" || v=""
    case "$v" in r[0-9]*) case "${v#r}" in *[!0-9]*) rc=1 ;; esac ;; *) echo "kernel-lines: invalid BOOT_REV_arm64" >&2; rc=1 ;; esac
    for flavour in desktop server; do
        dl="$(ncz_kl_get "DEFAULT_LINE_${flavour}" 2>/dev/null)" || { echo "kernel-lines: DEFAULT_LINE_${flavour} missing" >&2; rc=1; continue; }
        el="$(ncz_kl_get "EXTRA_LINE_${flavour}" 2>/dev/null)" || { echo "kernel-lines: EXTRA_LINE_${flavour} missing" >&2; rc=1; continue; }
        _ncz_kl_check_line "$dl" || rc=1
        _ncz_kl_check_line "$el" || rc=1
        [ "$dl" != "$el" ] || { echo "kernel-lines: $flavour default and extra line are both '$dl'" >&2; rc=1; }
        ncz_kl_get "EXTRA_LABEL_${flavour}" >/dev/null 2>&1 || { echo "kernel-lines: EXTRA_LABEL_${flavour} missing" >&2; rc=1; }
    done
    for k in INSTALLER_LINE RECOVERY_LINE; do
        v="$(ncz_kl_get "$k" 2>/dev/null)" || { echo "kernel-lines: $k missing" >&2; rc=1; continue; }
        _ncz_kl_check_line "$v" || rc=1
    done
    return "$rc"
}
