#!/bin/bash
# stage-amd64-kernel.sh -- stage both contract-pinned amd64 kernel lines.
#
# Kernel artifacts are gitignored and live in the shared kernel-staging pool
# on the artifact store, so this is a plain copy rather than stage-kernel.sh's
# Image/modules/headers/staleness-check ceremony (that machinery is
# Sky1/Yocto-specific).
#
# Line selection comes only from KERNEL-LINES. The source pool directories
# come only from NCZ_AMD64_<LINE>_SRC, the shared pool ($SHARED), or -- for
# the NEXT line -- the artifact-store projects root ($PROJECTS_ROOT via
# NCZ_PROJECTS_ROOT or ~/.config/ncz/projects-dir); there is no developer-local
# fallback -- a pool that lacks the pinned build is an error. Each pair is
# copied into its own staging directory after both hashes match the package
# ledger (name + version + arch).
#
# Usage: build/stage-amd64-kernel.sh [all|stable|next]  (default: all)
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
WHAT="${1:-all}"
# shellcheck source=/dev/null
source "$ROOT/build/lib/kernel-lines.sh"
NCZ_KL_STRICT="${NCZ_KL_STRICT:-1}"; export NCZ_KL_STRICT
ncz_kl_validate || exit 1

# Different hosts mount the shared Yocto export at different local paths, so the
# root comes from NCZ_YOCTO_SHARED_DIR or ~/.config/ncz/yocto-shared-dir
# (build/lib/ncz-site.sh) rather than a hardcoded mount point.
# shellcheck source=/dev/null
. "$ROOT/build/lib/ncz-site.sh"
_ysd="$(ncz_site_value NCZ_YOCTO_SHARED_DIR yocto-shared-dir)"
[ -n "$_ysd" ] && [ -d "$_ysd/kernel-staging" ] && SHARED="$_ysd/kernel-staging"
[ -n "${SHARED:-}" ] || { echo "ERROR: kernel-staging pool not found: set NCZ_YOCTO_SHARED_DIR (or ~/.config/ncz/yocto-shared-dir) to the shared Yocto export root" >&2; exit 1; }

# The NEXT-line pool is not always published into kernel-staging: rc5-style
# builds live in the store's projects tree (projects/t2-kernel-stage/...),
# reachable through the same documented root the other staging tools use
# (NCZ_PROJECTS_ROOT / ~/.config/ncz/projects-dir). The STABLE line stays in
# kernel-staging only; this is a named artifact-store root, not a local path.
_projects="$(ncz_site_value NCZ_PROJECTS_ROOT projects-dir)"
PROJECTS_ROOT="${NCZ_PROJECTS_ROOT:-$_projects}"

# Manifest sha256 lookup: the ledger keys rows by (name, version, arch), so
# filter on all three -- name alone would match a same-name rebuild or the
# other arch and concatenate its hashes. The same (name, version, arch) may
# be recorded more than once (parallel jobs appending ledger rows): identical
# duplicates collapse to one hash; conflicting hashes print every distinct
# value so the caller's equality check fails closed.
manifest_expect() {  # <manifest> <package> <version> <arch> -> sha256 or empty
    awk -F '\t' -v p="$2" -v v="$3" -v a="$4" '$1==p && $2==v && $3==a {h[$4]=1} END {for (s in h) print s}' "$1"
}

stage_line() {
    local line="$1" kver pkgver src src_var dest img hdr f manifest package expect got
    # KERNEL-LINES is the single source: every ncz_kl_* call is checked.
    kver="$(ncz_kl_kver "$line" amd64)" || { echo "ERROR: KERNEL-LINES: cannot read KVER for $line/amd64" >&2; return 1; }
    pkgver="$(ncz_kl_pkg "$line" amd64)" || { echo "ERROR: KERNEL-LINES: cannot read PKG for $line/amd64 (PENDING in strict mode?)" >&2; return 1; }
    [ -n "$kver" ] && [ -n "$pkgver" ] || { echo "ERROR: KERNEL-LINES returned an empty $line/amd64 pin (kver='$kver' pkg='$pkgver')" >&2; return 1; }
    # Source directory: an explicit env override wins, then the shared pool.
    # Never a developer-local dated path.
    src_var="NCZ_AMD64_${line^^}_SRC"
    src="${!src_var:-}"
    if [ -z "$src" ]; then
        # Pool directories are published under VERSIONED names
        # (amd64-stable-* and amd64-next-*; older kernels also live in
        # amd64-t2-*/<run>/). Pick the newest directory whose KVER
        # sidecar equals the pinned KVER and that holds the pinned image deb, for
        # either line. The unversioned $line / amd64-$line names stay accepted.
        if [ -d "$SHARED/$line" ]; then
            src="$SHARED/$line"
        elif [ -d "$SHARED/amd64-$line" ]; then
            src="$SHARED/amd64-$line"
        else
            local cand
            while IFS= read -r cand; do
                [ -d "$cand" ] && [ -s "$cand/KVER" ] || continue
                [ "$(tr -d '[:space:]' < "$cand/KVER")" = "$kver" ] || continue
                [ -f "$cand/linux-image-${kver}_${pkgver}_amd64.deb" ] || continue
                src="${cand%/}"
            done < <(printf '%s\n' "$SHARED"/amd64-stable-*/ "$SHARED"/amd64-next-*/ "$SHARED"/amd64-t2-*/*/ | sort -V)
            # NEXT line only: the projects-root pool (t2-kernel-stage) is the
            # documented location for rc builds not published to kernel-staging.
            # Same KVER + image-deb contract check; the ledger sha256 below still
            # pins the exact bytes either way.
            if [ -z "$src" ] && [ "$line" = next ] && [ -n "$PROJECTS_ROOT" ]; then
                while IFS= read -r cand; do
                    [ -d "$cand" ] && [ -s "$cand/KVER" ] || continue
                    [ "$(tr -d '[:space:]' < "$cand/KVER")" = "$kver" ] || continue
                    [ -f "$cand/linux-image-${kver}_${pkgver}_amd64.deb" ] || continue
                    src="${cand%/}"
                done < <(printf '%s\n' "$PROJECTS_ROOT"/t2-kernel-stage/kernel-* | sort -V)
            fi
            if [ -z "$src" ]; then
                echo "ERROR: missing pinned amd64 $line source directory: set $src_var or stage the pool dir $SHARED/amd64-$line (a versioned amd64-stable-* or amd64-next-* dir whose KVER is $kver and that holds linux-image-${kver}_${pkgver}_amd64.deb also works; publish with build/publish-amd64-kernel.sh; shared root: $SHARED$([ "$line" = next ] && printf '; or a t2-kernel-stage pool dir under projects-dir (NCZ_PROJECTS_ROOT) with the same KVER sidecar and image deb (projects root: %s)' "$PROJECTS_ROOT"))" >&2
                return 1
            fi
        fi
    fi
    [ -d "$src" ] || { echo "ERROR: missing pinned amd64 $line source directory: $src" >&2; return 1; }
    img="$src/linux-image-${kver}_${pkgver}_amd64.deb"
    hdr="$src/linux-headers-${kver}_${pkgver}_amd64.deb"
    [ -f "$img" ] && [ -f "$hdr" ] || { echo "ERROR: missing pinned image/header pair for $kver ($pkgver) in $src" >&2; return 1; }
    for f in "$img" "$hdr"; do
        manifest="${NCZ_AMD64_MANIFEST:-$ROOT/manifests/ncz-packages.tsv}"
        case "$(basename "$f")" in
            linux-image-*) package="linux-image-${kver}" ;;
            *) package="linux-headers-${kver}" ;;
        esac
        expect="$(manifest_expect "$manifest" "$package" "$pkgver" amd64)"
        got="$(sha256sum "$f" | cut -d' ' -f1)"
        # Parallel jobs may append the SAME row twice (identical hashes collapse
        # to one value in manifest_expect). If the ledger holds CONFLICTING hashes
        # for one name+version+arch, manifest_expect returns multiple lines; that
        # is an authority dispute, not a match -- fail closed with a clear error.
        case "$expect" in
            *$'\n'*) echo "ERROR: conflicting ledger sha256s for $package $pkgver amd64 (parallel-job append dispute); refusing to stage" >&2; return 1 ;;
        esac
        [ -n "$expect" ] && [ "$got" = "$expect" ] || { echo "ERROR: sha256 mismatch for $(basename "$f"): got $got expected ${expect:-<missing manifest pin>}" >&2; return 1; }
    done
    dest="${NCZ_AMD64_STAGE_ROOT:-$ROOT/assets/kernel}/amd64-${line}"
    # stage_line is invoked as `stage_line ... || rc=1`, which disables set -e
    # for its whole body. Guard every fallible step explicitly so a copy,
    # permission or out-of-space failure propagates instead of being swallowed
    # by the final echo returning 0.
    mkdir -p "$dest" || return 1
    find "$dest" -maxdepth 1 -type f -name '*.deb' -delete || return 1
    cp "$img" "$hdr" "$dest/" || return 1
    printf '%s\n' "$kver" > "$dest/KVER" || return 1
    printf '%s\n' "$pkgver" > "$dest/PKGVERSION" || return 1
    echo "[stage-amd64-kernel] amd64-$line <- $src ($kver; image+headers SHA-256 pinned by name+version+arch)"
}

rc=0
case "$WHAT" in
    all|default) stage_line stable || rc=1; stage_line next || rc=1 ;;
    stable|next) stage_line "$WHAT" || rc=1 ;;
    *) echo "usage: $0 [all|stable|next]" >&2; rc=2 ;;
esac
exit "$rc"
