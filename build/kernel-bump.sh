#!/bin/bash
# Plan or apply a two-line kernel pin update. See docs/KERNEL-UPDATE-PIPELINE.md.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
exec python3 "$ROOT/build/lib/kernel-bump.py" "$@"
