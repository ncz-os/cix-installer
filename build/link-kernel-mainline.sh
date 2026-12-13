#!/bin/bash
# link-kernel-mainline.sh -- create build-local assets/kernel links to the staged
# Sky1 kernel releases named in tracked <line>.release files.
#
# Two tracked releases, one link each (assets/kernel/mainline and
# assets/kernel/stable):
#   assets/kernel/mainline.release -> assets/kernel/mainline   (the "next" line)
#   assets/kernel/stable.release   -> assets/kernel/stable     (the "stable" line)
#
# The release (rNNN-<kver>-sky1-ncz-<date>) is tracked; where the kernel-staging
# pool is mounted is a site setting, so the links are generated per build tree
# and are never committed (.gitignore) or copied into an image layer
# (build/build-squashfs-layers.sh removes them from the base copy):
#   pool = $NCZ_KERNEL_STAGING_DIR, else <NCZ_YOCTO_SHARED_DIR>/kernel-staging
#          (build/lib/ncz-site.sh; docs/BUILD-SITE-CONFIG.md)
#
# Usage: build/link-kernel-mainline.sh [--root DIR] [--name NAME] [--check]
#   --root DIR  tree to act on (default: this script's repository)
#   --name NAME link name under assets/kernel (default: mainline; stable makes
#               the stable-line link from assets/kernel/stable.release).
#               Must match ^[A-Za-z][A-Za-z0-9_-]*$ -- '/' and '..' are
#               rejected explicitly (the name builds a path, never a traversal).
#   --check     print what the link is or would be; change nothing
# Exit: 0 linked (or already correct), 1 no pool configured / release
#       directory missing, 2 usage or tree error.
set -uo pipefail
HERE="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
ROOT="$HERE/.."; CHECK=0; NAME="mainline"
while [ "$#" -gt 0 ]; do
    case "$1" in
        --root)
            # Arity check: with set -u but no -e, a bare `shift 2` on the last
            # argument fails silently and loops forever.
            if [ "$#" -lt 2 ]; then
                echo "link-kernel-mainline: --root requires a DIR argument" >&2; exit 2
            fi
            ROOT="$2"; shift 2 ;;
        --name)
            if [ "$#" -lt 2 ]; then
                echo "link-kernel-mainline: --name requires a NAME argument" >&2; exit 2
            fi
            NAME="$2"; shift 2 ;;
        --check) CHECK=1; shift ;;
        -h|--help) awk 'NR==1{next} /^#/{sub(/^# ?/,""); print; next} {exit}' "$0"; exit 0 ;;
        *) echo "link-kernel-mainline: unknown argument '$1'" >&2; exit 2 ;;
    esac
done
# The name becomes part of a path ($ROOT/assets/kernel/$NAME[.release]) and of
# an ln -sfn target: reject traversal explicitly, then enforce the strict shape
# (a leading letter, then letters/digits/_/-; single-character names are valid).
case "$NAME" in
    */*|*..*) echo "link-kernel-mainline: bad --name '$NAME' (path separators and '..' are not allowed)" >&2; exit 2 ;;
esac
if ! [[ "$NAME" =~ ^[A-Za-z][A-Za-z0-9_-]*$ ]]; then
    echo "link-kernel-mainline: bad --name '$NAME' (must match ^[A-Za-z][A-Za-z0-9_-]*\$)" >&2; exit 2
fi
# shellcheck source=lib/ncz-site.sh
. "$HERE/lib/ncz-site.sh"
REL_FILE="$ROOT/assets/kernel/$NAME.release"
LINK="$ROOT/assets/kernel/$NAME"
[ -r "$REL_FILE" ] || { echo "link-kernel-mainline: $REL_FILE missing" >&2; exit 2; }
REL="$(sed 's/#.*//' "$REL_FILE" | tr -d '[:space:]')"
# The kernel-ci registry's current Sky1 release (build-image.sh exports it from
# build/resolve-kernel-from-registry.py) wins over the committed release file
# for the mainline (next-line) link only.
[ -n "${NCZ_KERNEL_RELEASE:-}" ] && [ "$NAME" = mainline ] \
    && { REL="$NCZ_KERNEL_RELEASE"; REL_FILE="NCZ_KERNEL_RELEASE (kernel-ci registry)"; }
case "$REL" in
    r[0-9]*-*-sky1-ncz-[0-9]*) ;;
    *) echo "link-kernel-mainline: '$REL' in $REL_FILE is not rNNN-<kver>-sky1-ncz-<date>" >&2; exit 2 ;;
esac
case "$REL" in */*|.*) echo "link-kernel-mainline: release must be a plain directory name" >&2; exit 2 ;; esac

if [ -e "$LINK" ] && [ ! -L "$LINK" ]; then
    echo "link-kernel-mainline: $LINK is a real directory; left as is"
    exit 0
fi
POOL="${NCZ_KERNEL_STAGING_DIR:-}"
if [ -z "$POOL" ]; then
    ysd="$(ncz_site_value NCZ_YOCTO_SHARED_DIR yocto-shared-dir)"
    [ -n "$ysd" ] && POOL="${ysd%/}/kernel-staging"
fi
if [ -z "$POOL" ]; then
    if [ -L "$LINK" ]; then
        echo "link-kernel-mainline: no kernel-staging pool configured; keeping $LINK -> $(readlink "$LINK")"
        exit 0
    fi
    echo "link-kernel-mainline: no kernel-staging pool: set NCZ_YOCTO_SHARED_DIR (or ~/.config/ncz/yocto-shared-dir) or NCZ_KERNEL_STAGING_DIR" >&2
    exit 1
fi
TARGET="${POOL%/}/$REL"
if [ "$CHECK" = 1 ]; then
    echo "assets/kernel/$NAME -> $TARGET$([ -d "$TARGET" ] || echo ' (missing)')"
    [ -d "$TARGET" ] && exit 0 || exit 1
fi
if [ ! -d "$TARGET" ]; then
    echo "link-kernel-mainline: staged release $TARGET not found" >&2
    exit 1
fi
if [ -L "$LINK" ] && [ "$(readlink "$LINK")" = "$TARGET" ]; then
    echo "assets/kernel/$NAME -> $TARGET (unchanged)"
    exit 0
fi
ln -sfn "$TARGET" "$LINK" || { echo "link-kernel-mainline: cannot create $LINK" >&2; exit 2; }
echo "assets/kernel/$NAME -> $TARGET"
