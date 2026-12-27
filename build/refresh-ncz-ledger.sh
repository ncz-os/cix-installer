#!/bin/bash
# build/refresh-ncz-ledger.sh -- rebuild the deterministic packages that this
# tree builds from source, compare each sha256 with its row in
# manifests/ncz-packages.tsv, and (with --apply) rewrite ONLY the sha256 field
# of rows whose (name, version, arch) already exists.
#
# The ledger rows for these packages went stale on 2026-11-23: source edits
# (the ncz-fixes packaging, the boot-refresh writer, the patched debootstrap
# stub) changed the rebuilt bytes but the ledger still pinned the old sha256,
# so the build failed late in the provenance stages.
#
# Packages covered (each only when its inputs are present on this host):
#   * build/build-ncz-fixes-debs.sh default set
#     (ncz-boot-fixes, ncz-fixes, ncz-apt-policy)
#   * build/build-ncz-boot-refresh-debs.sh for amd64 and arm64
#     (ncz-boot-refresh, ncz-boot-install)
#   * build/build-ncz-kernel-meta-debs.sh for amd64 and arm64
#   * build/build-ncz-t2-sleep-deb.sh
#     (ncz-kernel-stable, ncz-kernel-next)
#   * the patched debootstrap-udeb (build/iso/patch-debootstrap-stub.py)
#     -- only when the UNPATCHED pinned snapshot source udeb is reachable:
#     NCZ_DEBOOTSTRAP_SOURCE_UDEB or downloads/debootstrap-pool/. The
#     build/iso-cache/v1/ncz-udeb/<key>/ dirs hold the PATCHED result
#     (the +ncz1 artifact staged by the patcher) and are never used as a
#     patch source.
#
# Safety rules:
#   * default is REPORT-ONLY: nothing is modified, not even a whitespace
#     change to the ledger;
#   * --apply rewrites only the sha256 field (column 4) of an EXISTING
#     (name, version, arch) row; it never adds rows, never touches any other
#     column, and appends a dated reason to that row's note column only;
#   * --apply is refused when build/lib/deb-version-gate.sh says the version
#     is already published (byte-different content at a published version is
#     exactly the '1.0 -> 1.0' apt regression the gate exists to stop);
#   * builds happen in a scratch dir under the workspace (never /tmp or a
#     tmpfs), cleaned up on exit.
#
# Usage:
#   build/refresh-ncz-ledger.sh [--apply] [--root DIR]
# Exit: 0 = report complete (and apply complete when requested, with nothing
#       refused); 1 = apply refused for a published version or a build failed;
#       2 = usage error.
set -uo pipefail

# The script lives in the real tree; $ROOT is the tree whose packages are
# rebuilt (defaults to the script's own tree).
HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/.." && pwd)"
APPLY=0
while [ $# -gt 0 ]; do
    case "$1" in
        --apply) APPLY=1; shift ;;
        --root)  ROOT="${2:?--root needs a directory}"; shift 2 ;;
        -h|--help) sed -n '2,45p' "${BASH_SOURCE[0]}"; exit 0 ;;
        *) echo "refresh-ncz-ledger.sh: unknown argument: $1" >&2; exit 2 ;;
    esac
done
[ -d "$ROOT" ] || { echo "refresh-ncz-ledger.sh: root not found: $ROOT" >&2; exit 2; }
ROOT="$(cd "$ROOT" && pwd)"
LEDGER="$ROOT/manifests/ncz-packages.tsv"
[ -f "$LEDGER" ] || { echo "refresh-ncz-ledger.sh: missing ledger: $LEDGER" >&2; exit 2; }

_scratch_parent="$ROOT/build/.scratch"
mkdir -p "$_scratch_parent"
WORK="$(mktemp -d "$_scratch_parent/ncz-ledger.XXXXXX")" || exit 2
trap 'rm -rf -- "$WORK" 2>/dev/null; true' EXIT
export TMPDIR="$WORK/tmp" NCZ_VERSION_GATE_STRICT=0
# Keep caller-provided fixture env for the version gate (tests inject
# NCZ_PUBLISHED_INDEX / NCZ_PUBLISHED_POOL); never override them here.
mkdir -p "$TMPDIR"
# The gate library is read-only: always source it from the script's own tree.
# shellcheck source=lib/deb-version-gate.sh
. "$HERE/lib/deb-version-gate.sh"

TODAY="$(date -u +%Y-%m-%d)"
REFUSED=0
BUILT=0
MATCH=0
MISMATCH=0
NO_ROW=0

# ledger_sha NAME VERSION ARCH -- print the ledger's sha256 for the exact row
ledger_sha() {
    awk -F'\t' -v n="$1" -v v="$2" -v a="$3" '!/^#/ && NF>0 && $1==n && $2==v && $3==a {print $4; exit}' "$LEDGER"
}

# ledger_row_exists NAME VERSION ARCH -- 0 when the row exists
ledger_row_exists() {
    awk -F'\t' -v n="$1" -v v="$2" -v a="$3" '!/^#/ && NF>0 && $1==n && $2==v && $3==a {found=1} END{exit !found}' "$LEDGER"
}

# apply_sha NAME VERSION ARCH NEW_SHA -- rewrite column 4 of the existing row
# and append a dated reason to the note column. Returns 1 when no row matches.
apply_sha() {
    local name="$1" ver="$2" arch="$3" newsha="$4"
    local tmp="$WORK/ledger-edited"
    awk -F'\t' -v OFS='\t' -v n="$name" -v v="$ver" -v a="$arch" -v s="$newsha" -v d="$TODAY" '
        BEGIN { applied = 0 }
        !/^#/ && NF > 0 && $1 == n && $2 == v && $3 == a {
            $4 = s
            $7 = $7 "; " d ": ledger refreshed by build/refresh-ncz-ledger.sh --apply (rebuild from this tree; sha256 re-derived)"
            applied = 1
        }
        { print }
    ' "$LEDGER" > "$tmp" || return 1
    # Verify the rewrite is surgical: the awk program prints every input line
    # unchanged except the one target row, so a line-by-line diff must show
    # EXACTLY ONE changed line (the target) and no additions/deletions. Using
    # `diff` rather than a line count proves the files are structurally
    # identical apart from that single row (blank lines, trailing newlines and
    # ordering are compared byte-for-byte by diff), so a dropped/added/blank-
    # line-mangled rewrite cannot slip through.
    local _changed
    _changed="$(diff "$LEDGER" "$tmp" | awk '
        /^[0-9]+(,[0-9]+)?c[0-9]+(,[0-9]+)?$/ { n++ }   # change hunks (NcM or N,McP,Q)
        /^[0-9]+(,[0-9]+)?[ad][0-9]+(,[0-9]+)?$/ { bad=1 } # additions/deletions
        END { print (bad ? -1 : n+0) }'
    )"
    if [ "$_changed" != "1" ]; then
        echo "refresh-ncz-ledger: apply failed (rewrite not a single-row edit; changed hunks=$_changed) for $name $ver $arch" >&2
        return 1
    fi
    if awk -F'\t' -v n="$name" -v v="$ver" -v a="$arch" -v s="$newsha" '!/^#/ && NF>0 && $1==n && $2==v && $3==a {found=1; ok=($4==s)} END{exit (found && ok) ? 0 : 1}' "$tmp"; then
        cp "$tmp" "$LEDGER"
        return 0
    fi
    echo "refresh-ncz-ledger: apply failed (no row updated) for $name $ver $arch" >&2
    return 1
}

report_row() { # STATUS NAME VERSION ARCH BUILT_SHA LEDGER_SHA [EXTRA]
    local status="$1" name="$2" ver="$3" arch="$4" bsha="$5" lsha="${6:-}" reason="${7:-}" extra="${8:-}"
    case "$status" in
        MATCH)    printf 'MATCH    %-20s %-22s %-5s sha256=%s\n' "$name" "$ver" "$arch" "$bsha" ;;
        MISMATCH) printf 'MISMATCH %-20s %-22s %-5s rebuilt=%s ledger=%s%s\n' "$name" "$ver" "$arch" "${bsha:0:16}..." "${lsha:0:16}..." "$extra" ;;
        NO-ROW)   printf 'NO-ROW   %-20s %-22s %-5s rebuilt=%s (no ledger row; nothing to update)\n' "$name" "$ver" "$arch" "${bsha:0:16}..." ;;
        SKIP)     printf 'SKIP     %-20s %s\n' "$name" "$reason" ;;
    esac
}

process_deb() { # DEB [NOAPPLY]
    local deb="$1" noapply="${2:-}"
    local name ver arch bsha lsha
    [ -f "$deb" ] || return 0
    name="$(dpkg-deb -f "$deb" Package)" || return 0
    ver="$(dpkg-deb -f "$deb" Version)" || return 0
    arch="$(dpkg-deb -f "$deb" Architecture)" || return 0
    bsha="$(sha256sum "$deb" | awk '{print $1}')"
    BUILT=$((BUILT + 1))
    lsha="$(ledger_sha "$name" "$ver" "$arch")"
    if ! ledger_row_exists "$name" "$ver" "$arch"; then
        NO_ROW=$((NO_ROW + 1))
        report_row "NO-ROW" "$name" "$ver" "$arch" "$bsha"
        return 0
    fi
    if [ "$bsha" = "$lsha" ]; then
        MATCH=$((MATCH + 1))
        report_row "MATCH" "$name" "$ver" "$arch" "$bsha" "$lsha"
        return 0
    fi
    MISMATCH=$((MISMATCH + 1))
    report_row "MISMATCH" "$name" "$ver" "$arch" "$bsha" "$lsha"
    if [ "$APPLY" = 1 ] && [ "$noapply" != 1 ]; then
        # The version gate: if the published index already carries this exact
        # version with different bytes, bumping the version (not the sha) is
        # the correct fix; rewriting the ledger sha would hide the drift.
        local gate_out gate_rc
        # Guarded: an unguarded assignment with a failing command substitution
        # would abort the script before the REFUSED branch is reached.
        gate_rc=0
        gate_out="$(ncz_deb_version_gate "$deb" 2>&1)" || gate_rc=$?
        if [ "$gate_rc" != 0 ] && printf '%s\n' "$gate_out" | grep -q 'already published with DIFFERENT'; then
            REFUSED=$((REFUSED + 1))
            echo "REFUSED  $name $ver ($arch): the version-gate says this version is already published with DIFFERENT bytes -- bump packaging/$name/version instead of rewriting the ledger sha"
        else
            if apply_sha "$name" "$ver" "$arch" "$bsha"; then
                echo "APPLIED  $name $ver ($arch): ledger sha256 -> $bsha (note updated $TODAY)"
            else
                REFUSED=$((REFUSED + 1))
                echo "REFUSED  $name $ver ($arch): apply failed (row not found or edit verification failed)"
            fi
        fi
    fi
}

process_udeb() { # UDEB NAME VERSION ARCH
    local udeb="$1" name="$2" ver="$3" arch="$4"
    [ -f "$udeb" ] || return 0
    local bsha lsha
    bsha="$(sha256sum "$udeb" | awk '{print $1}')"
    BUILT=$((BUILT + 1))
    lsha="$(ledger_sha "$name" "$ver" "$arch")"
    if ! ledger_row_exists "$name" "$ver" "$arch"; then
        NO_ROW=$((NO_ROW + 1))
        report_row "NO-ROW" "$name" "$ver" "$arch" "$bsha"
        return 0
    fi
    if [ "$bsha" = "$lsha" ]; then
        MATCH=$((MATCH + 1))
        report_row "MATCH" "$name" "$ver" "$arch" "$bsha" "$lsha"
        return 0
    fi
    MISMATCH=$((MISMATCH + 1))
    report_row "MISMATCH" "$name" "$ver" "$arch" "$bsha" "$lsha"
    if [ "$APPLY" = 1 ]; then
        if apply_sha "$name" "$ver" "$arch" "$bsha"; then
            echo "APPLIED  $name $ver ($arch): ledger sha256 -> $bsha (note updated $TODAY)"
        else
            REFUSED=$((REFUSED + 1))
            echo "REFUSED  $name $ver ($arch): apply failed"
        fi
    fi
}

echo "== refresh-ncz-ledger.sh: root=$ROOT apply=$APPLY =="

# --- 1. the default ncz-fixes set ---------------------------------------------
# NCZ_BUILDER_INDEX overrides the builder's own version-gate index (tests use
# this to isolate the builder from the tool's published fixture); the tool's
# gate check uses NCZ_PUBLISHED_INDEX / NCZ_PUBLISHED_POOL.
_fix_out="$WORK/fixes"
mkdir -p "$_fix_out"
_builder_idx="${NCZ_BUILDER_INDEX:-}"
if [ -n "$_builder_idx" ]; then
    _fix_env=(NCZ_FIXES_OUT="$_fix_out" NCZ_PUBLISHED_INDEX="$_builder_idx")
else
    _fix_env=(NCZ_FIXES_OUT="$_fix_out")
fi
if env "${_fix_env[@]}" bash "$HERE/build-ncz-fixes-debs.sh" >"$WORK/fixes.log" 2>&1; then
    for d in "$_fix_out"/*.deb; do
        [ -f "$d" ] || continue
        process_deb "$d"
    done
else
    echo "FAIL     build/build-ncz-fixes-debs.sh failed; see $WORK/fixes.log"
    tail -5 "$WORK/fixes.log" | sed 's/^/    /'
    REFUSED=$((REFUSED + 1))
fi

# --- 2. boot-refresh for both arches -------------------------------------------
for _a in amd64 arm64; do
    _br_out="$WORK/boot-refresh-$_a"
    mkdir -p "$_br_out"
    if NCZ_BOOT_REFRESH_OUT="$_br_out" bash "$HERE/build-ncz-boot-refresh-debs.sh" "$_a" >"$WORK/boot-refresh-$_a.log" 2>&1; then
        for d in "$_br_out"/*.deb; do
            [ -f "$d" ] || continue
            process_deb "$d"
        done
    else
        echo "FAIL     build-ncz-boot-refresh-debs.sh ($_a) failed; see $WORK/boot-refresh-$_a.log"
        tail -5 "$WORK/boot-refresh-$_a.log" | sed 's/^/    /'
        REFUSED=$((REFUSED + 1))
    fi
done

# --- 2b. kernel metapackages for both arches ------------------------------------
for _a in amd64 arm64; do
    _km_out="$WORK/kernel-meta-$_a"
    mkdir -p "$_km_out"
    if NCZ_KERNEL_META_OUT="$_km_out" bash "$HERE/build-ncz-kernel-meta-debs.sh" "$_a" >"$WORK/kernel-meta-$_a.log" 2>&1; then
        for d in "$_km_out"/*.deb; do
            [ -f "$d" ] || continue
            process_deb "$d"
        done
    else
        echo "FAIL     build-ncz-kernel-meta-debs.sh ($_a) failed; see $WORK/kernel-meta-$_a.log"
        tail -5 "$WORK/kernel-meta-$_a.log" | sed 's/^/    /'
        REFUSED=$((REFUSED + 1))
    fi
done

# --- 2c. the T2 sleep policy package -------------------------------------------
if NCZ_T2_SLEEP_OUT="$WORK/t2-sleep" bash "$HERE/build-ncz-t2-sleep-deb.sh" >"$WORK/t2-sleep.log" 2>&1; then
    for d in "$WORK"/t2-sleep/*.deb; do process_deb "$d"; done
else
    echo "FAIL     build-ncz-t2-sleep-deb.sh failed; see $WORK/t2-sleep.log"
    tail -5 "$WORK/t2-sleep.log" | sed 's/^/    /'
    REFUSED=$((REFUSED + 1))
fi

# --- 3. the patched debootstrap-udeb -------------------------------------------
# The source udeb comes from the pinned forky snapshot pool. Look for it in
# this order: NCZ_DEBOOTSTRAP_SOURCE_UDEB (explicit), then the iso-cache pool
# dirs, then downloads/.
_src_udeb="${NCZ_DEBOOTSTRAP_SOURCE_UDEB:-}"
if [ -z "$_src_udeb" ]; then
    # downloads/debootstrap-pool/ is the UNPATCHED upstream snapshot source.
    # build/iso-cache/v1/ncz-udeb/<key>/ is where patch-debootstrap-stub.py
    # STAGES ITS PATCHED RESULT (with the +ncz1 suffix); it is never the source.
    for _pool in "$ROOT/downloads"/debootstrap-pool/; do
        [ -d "$_pool" ] || continue
        _cand="$(find "$_pool" -name 'debootstrap-udeb_*_all.udeb' -type f 2>/dev/null | sort | head -1)"
        [ -n "$_cand" ] && { _src_udeb="$_cand"; break; }
    done
fi
if [ -z "$_src_udeb" ] || [ ! -f "$_src_udeb" ]; then
    echo "SKIP     debootstrap-udeb: no pinned snapshot source udeb on this host (set NCZ_DEBOOTSTRAP_SOURCE_UDEB to rebuild it)"
else
    _patch_out="$WORK/debootstrap-patched"
    mkdir -p "$_patch_out"
    if python3 "$HERE/iso/patch-debootstrap-stub.py" \
            --substrate-node-dir "$ROOT" \
            --cache-root "$WORK/cache" \
            --arch amd64 \
            --source-udeb "$_src_udeb" \
            --force >"$WORK/udeb.log" 2>&1; then
        # The patcher stages its result under cache_root/ncz-udeb/<key>/
        _patched="$(find "$WORK/cache" -name 'debootstrap-udeb_*_all.udeb' -type f 2>/dev/null | sort | head -1)"
        if [ -n "$_patched" ] && [ -f "$_patched" ]; then
            _ver="$(dpkg-deb -f "$_patched" Version 2>/dev/null || true)"
            # Fallback for hosts without dpkg-deb: the version segment of a
            # debootstrap-udeb filename may contain dots, uppercase letters and
            # colons (Debian versions like 1.0.128+nmu2ubuntu1.1+ncz1). The
            # pool name is debootstrap-udeb_<ver>_<arch>.udeb for ANY Debian
            # architecture (amd64, arm64, all, armhf, riscv64, mips64el, ...),
            # so the fallback is greedy and anchored on the literal '_' and
            # '.udeb' boundaries: the version is everything up to the final
            # underscore, and no architecture whitelist is used.
            _base="$(basename "$_patched")"
            [ -n "$_ver" ] || _ver="$(printf '%s' "$_base" | sed -E 's/^debootstrap-udeb_([0-9][0-9A-Za-z.:+~-]*)_[^_]+\.udeb$/\1/')"
            if [ -z "$_ver" ] || [ "$_ver" = "$_base" ]; then
                echo "SKIP     debootstrap-udeb: patcher ran but the version could not be parsed from $_base"
            else
                process_udeb "$_patched" "debootstrap-udeb" "$_ver" "all"
            fi
        else
            echo "SKIP     debootstrap-udeb: patcher ran but no staged output found"
        fi
    else
        echo "FAIL     patch-debootstrap-stub.py failed; see $WORK/udeb.log"
        tail -5 "$WORK/udeb.log" | sed 's/^/    /'
        REFUSED=$((REFUSED + 1))
    fi
fi

# --- summary -------------------------------------------------------------------
printf '\n== refresh-ncz-ledger: %d built, %d match, %d mismatch, %d no-row, %d refused ==\n' \
    "$BUILT" "$MATCH" "$MISMATCH" "$NO_ROW" "$REFUSED"
if [ "$APPLY" = 1 ]; then
    echo "ledger after apply: $LEDGER"
fi
[ "$REFUSED" -eq 0 ] || exit 1
exit 0
