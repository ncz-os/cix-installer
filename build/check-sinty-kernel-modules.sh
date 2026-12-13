#!/bin/bash
# check-sinty-kernel-modules.sh -- the standing Sinty gate: on the 7.4 kernel
# line the Sinty modules are present, on the 7.3.x (stable) line they are NOT.
#
# Operator rule (2026-11-30): "no Sinty on 7.3.x, ever". The Sky1 (arm64) 7.4
# line now ships CONFIG_SINTY_COMPUTE=m and CONFIG_SINTY_SCHEDULER=m (built from
# the linux-cix branch sky1-rc5-20261129 tip); amd64 ships them on its
# 7.4 line. This gate proves the split in the shipped bytes, not in a comment:
#
#   stable line (7.3.x) kernel debs: no sinty*.ko in the image package and no
#                                    CONFIG_SINTY_*=m in the config
#   next   line (7.4.x) kernel debs: sinty_compute.ko AND sinty_scheduler.ko in
#                                    the image package and both CONFIG_SINTY_*=m
#
# Architecture-agnostic by construction: the KVER and package version come from
# build/lib/kernel-lines.sh (assets/kernel/KERNEL-LINES) for the selected
# --arch, so the same check covers amd64 and arm64.
#
# A deb that is not on disk is SKIPPED with an explicit message (exit 0, the
# line is reported as skipped) -- the gate needs built kernel debs, and the
# orchestrator, not this repo, builds them. --require-all turns a skip into a
# failure (CI/build use). A deb that IS present but wrong always fails.
#
# The kernel config is read from the package that carries it: the IMAGE package
# holds boot/config-<kver> on arm64 (build/build-kernel-debs.sh) and the
# HEADERS package holds the config tree on amd64. The image package is tried
# first, the headers package is the fallback.
#
# The gate FAILS CLOSED: a kernel package that is staged but whose config
# cannot be read is a violation, not a pass. "we could not check" must never
# look like "the kernel is clean" -- that would defeat the rule silently.
#
# Usage:
#   build/check-sinty-kernel-modules.sh [--arch amd64|arm64] [--deb-dir DIR]
#                                       [--require-all] [--root ROOT]
# Exit 0 = every present deb satisfies the rule (and, with --require-all, every
#          deb was present), 1 = violation or missing required deb, 2 = usage.
set -uo pipefail

ARCH=""
DEB_DIR=""
ROOT=""
REQUIRE_ALL=0
while [ "$#" -gt 0 ]; do
    case "$1" in
        --arch)         ARCH="${2:-}"; shift 2 ;;
        --deb-dir)      DEB_DIR="${2:-}"; shift 2 ;;
        --root)         ROOT="${2:-}"; shift 2 ;;
        --require-all)  REQUIRE_ALL=1; shift ;;
        -h|--help)      sed -n '2,30p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
        *) echo "check-sinty-kernel-modules: unknown argument '$1'" >&2; exit 2 ;;
    esac
done

[ -n "$ARCH" ] || ARCH="$(dpkg --print-architecture 2>/dev/null || uname -m | sed 's/aarch64/arm64/;s/x86_64/amd64/')"
case "$ARCH" in amd64|arm64) ;; *) echo "check-sinty-kernel-modules: unsupported arch '$ARCH'" >&2; exit 2 ;; esac

if [ -z "$ROOT" ]; then
    ROOT="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/.." && pwd)"
fi
[ -r "$ROOT/build/lib/kernel-lines.sh" ] || { echo "check-sinty-kernel-modules: missing $ROOT/build/lib/kernel-lines.sh" >&2; exit 2; }
# shellcheck source=lib/kernel-lines.sh
. "$ROOT/build/lib/kernel-lines.sh"

[ -n "$DEB_DIR" ] || DEB_DIR="$ROOT/build/kernel-debs"

SINTY_MODULES=(sinty_compute sinty_scheduler)
SINTY_CONFIGS=(CONFIG_SINTY_COMPUTE CONFIG_SINTY_SCHEDULER)

say()  { echo "check-sinty-kernel-modules: $*"; }
skip() { say "SKIP $*"; }

# _deb_names DEB: data-archive member paths, relative, no leading ./.
_deb_names() {
    local deb="$1" m
    case "$deb" in *.deb) ;; *) return 1 ;; esac
    [ -f "$deb" ] || return 1
    if command -v dpkg-deb >/dev/null 2>&1; then
        dpkg-deb -c "$deb" 2>/dev/null \
            | sed -E -e 's/^[^ ]+ +[^ ]+ +[0-9]+ +[0-9-]+ +[0-9:]+ //' -e 's/^\.\///' -e 's/ -> .*$//' -e 's/ link to .*$//'
        return $?
    fi
    command -v ar >/dev/null 2>&1 || return 1
    m="$(ar t "$deb" 2>/dev/null | grep '^data\.tar')" || return 1
    case "$m" in
        *.zst) ar p "$deb" "$m" | zstd -dc | tar -tf - ;;
        *.xz)  ar p "$deb" "$m" | tar -tJf - ;;
        *.gz)  ar p "$deb" "$m" | tar -tzf - ;;
        *)     ar p "$deb" "$m" | tar -tf - ;;
    esac 2>/dev/null | sed 's#^\./##'
}

# _deb_extract MEMBER DEB: contents of one member to stdout.
# Returns non-zero when the member cannot be read -- the caller must treat that
# as a FAILURE, never as "the config says nothing" (that would fail OPEN and
# quietly pass a 7.3.x kernel that does ship Sinty).
_deb_extract() {
    local member="$1" deb="$2" m tmpd rc=0
    if command -v dpkg-deb >/dev/null 2>&1; then
        # dpkg-deb --fsys-tarfile lists members as ./path; accept both forms.
        tmpd="$(mktemp -d "${TMPDIR:-/var/tmp}/sinty-cfg.XXXXXX")" || {
            echo "check-sinty-kernel-modules: cannot create a temp dir under ${TMPDIR:-/var/tmp}" >&2
            return 1
        }
        if ! dpkg-deb --fsys-tarfile "$deb" > "$tmpd/d.tar" 2>/dev/null; then
            rm -rf "$tmpd"
            echo "check-sinty-kernel-modules: cannot read $deb" >&2
            return 1
        fi
        if tar -xOf "$tmpd/d.tar" "./$member" 2>/dev/null; then rm -rf "$tmpd"; return 0; fi
        tar -xOf "$tmpd/d.tar" "$member" 2>/dev/null
        rc=$?
        rm -rf "$tmpd"
        return $rc
    fi
    command -v ar >/dev/null 2>&1 || return 1
    m="$(ar t "$deb" 2>/dev/null | grep '^data\.tar')" || return 1
    tmpd="$(mktemp -d "${TMPDIR:-/var/tmp}/sinty-gate.XXXXXX")" || {
        echo "check-sinty-kernel-modules: cannot create a temp dir under ${TMPDIR:-/var/tmp}" >&2
        return 1
    }
    case "$m" in
        *.zst) ar p "$deb" "$m" | zstd -dc > "$tmpd/d.tar" ;;
        *.xz)  ar p "$deb" "$m" | xz -dc   > "$tmpd/d.tar" ;;
        *.gz)  ar p "$deb" "$m" | gzip -dc > "$tmpd/d.tar" ;;
        *)     ar p "$deb" "$m" > "$tmpd/d.tar" ;;
    esac
    tar -xOf "$tmpd/d.tar" "$member" 2>/dev/null
    rc=$?
    rm -rf "$tmpd"
    return $rc
}

# _module_hits NAMES: sinty module files (sinty*.ko, .ko.xz/.zst/.gz).
# Empty input or no matches yield empty output; grep's exit code is not
# suppressed here (an `|| true` would mask a real grep failure, e.g. a broken
# regex).
_module_hits() {
    printf '%s\n' "$1" \
        | sed -E 's#.*/##' \
        | grep -E '^sinty[a-z0-9_-]*\.ko(\.(xz|zst|gz))?$'
}

# _config_state CONFIGNAME CONFIGTEXT: "m", "y", "n", or "absent".
#
# A kernel .config states a symbol exactly two ways:
#   CONFIG_SINTY_COMPUTE=m            -> built as a module
#   # CONFIG_SINTY_COMPUTE is not set  -> explicitly disabled
# Anything else -- a commented-out assignment ("# CONFIG_X=m"), a symbol with a
# different name ("CONFIG_X_EXTRA=..."), a symbol carrying no value at all
# ("CONFIG_X") -- is NOT a config state for this symbol and must report
# "absent", not "n"/"m"/"other".
#
# The "not set" line carries NO "=" after the name, so the grep alternation is
# split on "(=| is not set)": an assignment needs "=..." immediately after the
# name, a disabled symbol needs " is not set" immediately after it. A leading
# "# " is only legal on the "not set" form. Matching the old combined pattern
# "^(# )?NAME(=| is not set)" made "# CONFIG_X=m" match the "(=)" arm and
# misclassify a commented line as an assignment.
_config_state() {
    local name="$1" text="$2" val
    [ -n "$text" ] || { echo absent; return; }
    val="$(printf '%s\n' "$text" \
        | grep -E "^(# ${name} is not set|${name}=)" | tail -n 1)"
    case "$val" in
        "")                            echo absent ;;
        "# ${name} is not set")        echo n ;;
        "${name}=y")                   echo y ;;
        "${name}=m")                   echo m ;;
        "${name}="*)                   echo "other${val#*=}" ;;
        *)                             echo absent ;;
    esac
}

# _cfg_member NAMES: the kernel config member, if the archive carries one.
#   boot/config-<kver>            -- the arm64 (Sky1) image package
#   usr/lib/modules/<kver>/build/.config, usr/src/linux-headers-<kver>/.config
#                                 -- the header package trees
_cfg_member() {
    printf '%s\n' "$1" \
        | grep -E '(^|/)boot/config-[^/]+$|(^|/)(config-[^/]+|\.config)$' \
        | head -n 1
}

# _read_config DEB NAMES: echo the kernel config carried by DEB.
# Returns 1 when DEB carries no config member or the member cannot be read.
# The caller MUST treat a non-zero return as a failure: an unreadable config
# is not evidence that the kernel has no Sinty symbols.
_read_config() {
    local deb="$1" names="$2" member cfg
    member="$(_cfg_member "$names")"
    [ -n "$member" ] || return 1
    cfg="$(_deb_extract "$member" "$deb")" || return 1
    [ -n "$cfg" ] || return 1
    printf '%s\n' "$cfg"
}

violations=0
reads=0
skipped=0

for line in stable next; do
    kver="$(ncz_kl_kver "$line" "$ARCH")" || { say "FATAL: cannot resolve KVER for $line/$ARCH"; exit 2; }
    pkgver="$(ncz_kl_pkg "$line" "$ARCH")" || { say "FATAL: cannot resolve PKG for $line/$ARCH"; exit 2; }
    case "$pkgver" in
        PENDING)
            skip "$line/$ARCH ${kver}: package version is PENDING (no built deb to inspect)"
            skipped=$((skipped + 1)); continue ;;
    esac
    image_deb="$DEB_DIR/linux-image-${kver}_${pkgver}_${ARCH}.deb"
    headers_deb="$DEB_DIR/linux-headers-${kver}_${pkgver}_${ARCH}.deb"

    have_image=0; [ -f "$image_deb" ] && have_image=1
    have_headers=0; [ -f "$headers_deb" ] && have_headers=1

    # --- image package (modules) -----------------------------------------
    cfg=""
    cfg_src=""
    if [ "$have_image" -eq 1 ]; then
        reads=$((reads + 1))
        if ! names="$(_deb_names "$image_deb")"; then
            say "FAIL $line/$ARCH ${kver}: cannot list $image_deb"
            violations=$((violations + 1)); names=""
        fi
        if [ "$line" = stable ]; then
            hits="$(_module_hits "$names")"
            if [ -n "$hits" ]; then
                say "FAIL $line/$ARCH ${kver}: 7.3.x image package carries Sinty modules (no Sinty on 7.3.x, ever):"
                printf '%s\n' "$hits" | sed 's/^/    /'
                violations=$((violations + 1))
            else
                say "OK   $line/$ARCH ${kver}: image package has no sinty*.ko"
            fi
        else
            for mod in "${SINTY_MODULES[@]}"; do
                # here-string, not `printf | grep -q`: grep -q exits at the first match, printf then dies of SIGPIPE and
                # pipefail turns the whole test false, so a module that IS in the package was reported missing.
                if grep -Eq "(^|/)${mod}\.ko(\.(xz|zst|gz))?$" <<<"$names"; then
                    say "OK   $line/$ARCH ${kver}: image package ships ${mod}.ko"
                else
                    say "FAIL $line/$ARCH ${kver}: 7.4.x image package is missing ${mod}.ko"
                    violations=$((violations + 1))
                fi
            done
        fi
        # The kernel config rides in the IMAGE package on arm64 (boot/config-<kver>,
        # build/build-kernel-debs.sh) and in the HEADERS package on amd64. Read it
        # from the image package first; the headers package is the fallback.
        if cfg="$(_read_config "$image_deb" "$names")"; then
            cfg_src="$image_deb"
        fi
    else
        skip "$line/$ARCH ${kver}: $image_deb not present"
        skipped=$((skipped + 1))
    fi

    # --- headers package (config fallback) --------------------------------
    if [ "$have_headers" -eq 1 ]; then
        reads=$((reads + 1))
        names_h="$(_deb_names "$headers_deb")"
        if [ -z "$cfg_src" ] && cfg="$(_read_config "$headers_deb" "$names_h")"; then
            cfg_src="$headers_deb"
        fi
    else
        skip "$line/$ARCH ${kver}: $headers_deb not present"
        skipped=$((skipped + 1))
    fi

    # --- CONFIG_SINTY_* ---------------------------------------------------
    # The rule is proved against a config that was actually READ. A config that
    # cannot be read is a FAILURE, not a pass: "we could not check" must never
    # look like "the kernel is clean".
    #
    # The distinction that matters:
    #   * no kernel package staged at all  -> SKIP (the orchestrator builds the
    #     kernel; this repo has nothing to inspect yet)
    #   * a kernel package IS staged but carries no readable config -> FAIL
    #     (the bytes are here and they cannot prove the rule)
    if [ -z "$cfg_src" ]; then
        if [ "$have_image" -eq 0 ] && [ "$have_headers" -eq 0 ]; then
            skip "$line/$ARCH ${kver}: no kernel package staged; CONFIG_SINTY_* not checked"
        else
            say "FAIL $line/$ARCH ${kver}: no readable kernel config in the image or headers package (cannot prove CONFIG_SINTY_*)"
            violations=$((violations + 1))
        fi
    else
        if [ "$cfg_src" = "$image_deb" ]; then
            member="$(_cfg_member "$names")"
        else
            member="$(_cfg_member "$names_h")"
        fi
        for c in "${SINTY_CONFIGS[@]}"; do
            st="$(_config_state "$c" "$cfg")"
            if [ "$line" = stable ]; then
                case "$st" in
                    m|y) say "FAIL $line/$ARCH ${kver}: $c=$st in $cfg_src:$member (no Sinty on 7.3.x, ever)"; violations=$((violations + 1)) ;;
                    *)   say "OK   $line/$ARCH ${kver}: $c is $st" ;;
                esac
            else
                if [ "$st" = m ]; then
                    say "OK   $line/$ARCH ${kver}: $c=m in $cfg_src:$member"
                else
                    say "FAIL $line/$ARCH ${kver}: 7.4.x must have $c=m, found '$st' in $cfg_src:$member"
                    violations=$((violations + 1))
                fi
            fi
        done
    fi
done

if [ "$reads" -eq 0 ]; then
    say "SKIP $ARCH: no kernel debs present under $DEB_DIR (nothing to inspect; needed only when built debs are staged)"
    [ "$REQUIRE_ALL" -eq 1 ] && { say "FAIL --require-all: no kernel debs present"; exit 1; }
    exit 0
fi

if [ "$violations" -gt 0 ]; then
    say "FAIL $ARCH: $violations Sinty rule violation(s) ($reads deb(s) inspected, $skipped deb(s) skipped)"
    exit 1
fi
if [ "$REQUIRE_ALL" -eq 1 ] && [ "$skipped" -gt 0 ]; then
    say "FAIL $ARCH: --require-all but $skipped deb(s) were missing"
    exit 1
fi
say "PASS $ARCH: 7.3.x carries no Sinty, 7.4.x carries sinty_compute.ko + sinty_scheduler.ko ($reads deb(s) inspected, $skipped deb(s) skipped)"
exit 0
