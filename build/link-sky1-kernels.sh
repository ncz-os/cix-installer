#!/bin/bash
# link-sky1-kernels.sh -- create BOTH Sky1 kernel line links of a build tree and verify them.
#
# A fresh clone has neither assets/kernel/stable nor assets/kernel/mainline (both are build-local,
# gitignored links into the kernel-staging pool). build-image.sh used to create only `mainline`; the
# stable link existed in the first arm64 clone only because it was made by hand, so every fresh clone
# died at stage 09 ("no staged Sky1 kernel assets for installer kernel 7.3.5-sky1-ncz").
#
#   stable.release   -> assets/kernel/stable    KVER must equal KERNEL-LINES KVER_stable_arm64
#   mainline.release -> assets/kernel/mainline  KVER must equal KERNEL-LINES KVER_next_arm64
#
# Fails loud (exit 1) when a link cannot be made, the staged release directory is missing, or the
# directory's KVER sidecar names another kernel than the pin. Nothing is guessed.
#
# Usage: build/link-sky1-kernels.sh [--root DIR]   (pool: NCZ_KERNEL_STAGING_DIR / NCZ_YOCTO_SHARED_DIR)
set -uo pipefail
HERE="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
ROOT="$HERE/.."
while [ "$#" -gt 0 ]; do
    case "$1" in
        --root) [ "$#" -ge 2 ] || { echo "link-sky1-kernels: --root needs a DIR" >&2; exit 2; }; ROOT="$2"; shift 2 ;;
        -h|--help) awk 'NR==1{next} /^#/{sub(/^# ?/,""); print; next} {exit}' "$0"; exit 0 ;;
        *) echo "link-sky1-kernels: unknown argument '$1'" >&2; exit 2 ;;
    esac
done
ROOT="$(cd "$ROOT" && pwd)"
# shellcheck source=lib/kernel-lines.sh
. "$ROOT/build/lib/kernel-lines.sh"
rc=0
for pair in "stable:stable" "mainline:next"; do
    name="${pair%%:*}"; line="${pair##*:}"
    want="$(ncz_kl_kver "$line" arm64)" || { echo "link-sky1-kernels: no $line arm64 KVER in KERNEL-LINES" >&2; exit 1; }
    out="$(bash "$HERE/link-kernel-mainline.sh" --root "$ROOT" --name "$name" 2>&1)" \
        || { echo "link-sky1-kernels: cannot link assets/kernel/$name: $out" >&2; rc=1; continue; }
    got="$(tr -d '[:space:]' < "$ROOT/assets/kernel/$name/KVER" 2>/dev/null || true)"
    if [ "$got" != "$want" ]; then
        echo "link-sky1-kernels: assets/kernel/$name carries KVER '${got:-none}', the $line pin is '$want' (wrong or incomplete staged release in $name.release)" >&2
        rc=1; continue
    fi
    echo "link-sky1-kernels: $out [KVER $got ok]"
done
exit "$rc"
