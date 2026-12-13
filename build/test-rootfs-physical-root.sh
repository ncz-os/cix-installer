#!/bin/bash
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
SOURCE="${1:-$HERE/build-base-rootfs.sh}"
T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT

mkdir -p "$T/real/clone/build" "$T/real/clone/tmp"
ln -s "$T/real/clone" "$T/linked-clone"
LOGICAL_ROOT="$(cd "$T/linked-clone" && pwd)"
PHYSICAL_ROOT="$(cd "$T/linked-clone" && pwd -P)"
PHYSICAL_TMPDIR="$(cd "$T/real/clone/tmp" && pwd -P)"

if [ "$LOGICAL_ROOT" = "$PHYSICAL_ROOT" ]; then
    echo "FAIL symlink fixture did not distinguish logical and physical paths" >&2
    exit 1
fi
case "$PHYSICAL_TMPDIR" in
    "$LOGICAL_ROOT"/*) ;;
    *) echo "ok   old logical ROOT mismatches physical TMPDIR" ;;
esac
case "$PHYSICAL_TMPDIR" in
    "$PHYSICAL_ROOT"/*) ;;
    *) echo "FAIL physical scratch fixture is not under physical clone root" >&2; exit 1 ;;
esac

if ! grep -Eq '^ROOT="\$\(cd .*&& pwd -P\)"$' "$SOURCE"; then
    echo "FAIL ROOT in $SOURCE does not resolve physically"
    echo "rootfs path test: 0 passed, 1 failed"
    exit 1
fi

echo "ok   new physical ROOT agrees with physical TMPDIR containment"
echo "rootfs path test: 1 passed, 0 failed"
