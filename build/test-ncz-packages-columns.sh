#!/bin/bash
# build/test-ncz-packages-columns.sh -- every data row of manifests/ncz-packages.tsv must have the
# full seven tab-separated columns (name, version, arch, sha256, recipe, source_revision, note).
# The provenance-predict stage (build/check-inputs-provenance.sh) refuses a shorter row, which
# failed a real build when two rows were written with six columns.
set -u
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
bad=$(awk -F'\t' '!/^#/ && NF>0 && NF<7 {printf "line %d has %d columns: %s\n", NR, NF, substr($1" "$2" "$3,1,60)}' "$ROOT/manifests/ncz-packages.tsv")
if [ -n "$bad" ]; then echo "FAIL ncz-packages.tsv rows with fewer than 7 columns:"; printf '%s\n' "$bad"; exit 1; fi
bad=$(awk -F'\t' '!/^#/ && NF>0 && $4 != "NULL" && $4 !~ /^[0-9a-f]{64}$/ {printf "line %d: bad sha256 for %s %s\n", NR, $1, $2}' "$ROOT/manifests/ncz-packages.tsv")
if [ -n "$bad" ]; then echo "FAIL ncz-packages.tsv rows with a malformed sha256:"; printf '%s\n' "$bad"; exit 1; fi
echo "PASS ncz-packages.tsv: every data row has 7 columns and a 64-hex sha256 or an explicit pending pin"
