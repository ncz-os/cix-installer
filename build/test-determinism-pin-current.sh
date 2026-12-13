#!/bin/bash
# test-determinism-pin-current.sh -- the COMMITTED manifests/determinism.pin must match the committed sources.
#
# Why (2026-11-25): a ledger commit changed manifests/ncz-packages.tsv without regenerating determinism.pin; both
# image cells then stopped at preflight (pin-coherence determinism-digests). build/test-pin-coherence.sh only runs
# fixtures, so nothing static looked at the real tree. This runs the generator's own --check on the real tree: any
# change to a pinned manifest (ncz-packages.tsv, kernel manifest, ...) without `build/gen-base-pin.sh` fails here.
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/.." && pwd)
if ! out=$(bash "$ROOT/build/gen-base-pin.sh" --check 2>&1); then
  printf '%s\n' "$out" >&2
  echo "FAIL: manifests/determinism.pin is stale for this tree: run build/gen-base-pin.sh and commit manifests/determinism.pin" >&2
  exit 1
fi
echo "PASS: manifests/determinism.pin matches the committed sources"
