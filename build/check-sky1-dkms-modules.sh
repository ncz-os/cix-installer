#!/bin/bash
# Check that every shipped Sky1 kernel tree contains its required CIX DKMS module.
set -u

ROOT=""
while [ $# -gt 0 ]; do
    case "$1" in
        --root) ROOT="${2:-}"; shift 2 ;;
        -h|--help) echo "Usage: $0 --root <staged-or-installed-root>"; exit 0 ;;
        *) echo "check-sky1-dkms-modules: ERROR: unknown argument: $1" >&2; exit 2 ;;
    esac
done

say() { echo "check-sky1-dkms-modules: $*"; }
[ -n "$ROOT" ] || { say "ERROR: --root is required"; exit 2; }
[ -d "$ROOT" ] || { say "FAIL: root directory does not exist: $ROOT"; exit 1; }

# Extend this list when another CIX DKMS module becomes required on Sky1.
REQUIRED_MODULES=(aipu)
found_kernel=0
bad=0
declare -A seen=()
for modules_dir in "$ROOT/lib/modules" "$ROOT/usr/lib/modules"; do
    [ -d "$modules_dir" ] || continue
    for kernel_dir in "$modules_dir"/*-sky1-ncz; do
        [ -d "$kernel_dir" ] || continue
        kver=${kernel_dir##*/}
        [ -n "${seen[$kver]:-}" ] && continue
        seen[$kver]=1
        found_kernel=1
        for module in "${REQUIRED_MODULES[@]}"; do
            if ! find "$kernel_dir" -type f \( -name "$module.ko" -o -name "$module.ko.*" \) -print -quit | grep -q .; then
                say "FAIL: $kver has no built $module.ko under its module tree"
                bad=1
            fi
        done
    done
done
[ "$found_kernel" -eq 1 ] || { say "FAIL: no shipped Sky1 kernel module directory found under $ROOT"; exit 1; }
[ "$bad" -eq 0 ] || exit 1
say "PASS: all shipped Sky1 kernel trees contain required CIX DKMS modules (${REQUIRED_MODULES[*]})"
