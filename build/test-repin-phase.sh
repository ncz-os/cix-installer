#!/usr/bin/env bash
# Exercise phase forwarding without starting repin's mutating workflow.
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
mkdir -p "$ROOT/tmp"
T="$(mktemp -d "$ROOT/tmp/repin-phase.XXXXXX")"
trap 'rm -rf "$T"' EXIT
mkdir -p "$T/build"
cat > "$T/build/check-pin-coherence.sh" <<'STUB'
printf '%s\n' "$@"
STUB
# shellcheck source=build/lib/repin-coherence.sh
. "$ROOT/build/lib/repin-coherence.sh"
PASS=0; FAIL=0
for phase in pin ledger; do
    got="$(cd "$T" && ncz_repin_pin_coherence "$T" arm64 "$phase")"
    want="$(printf '%s\n' --root "$T" --arch arm64 --phase "$phase")"
    if [ "$got" = "$want" ]; then
        PASS=$((PASS+1)); printf 'PASS forwards %s phase\n' "$phase"
    else
        FAIL=$((FAIL+1)); printf 'FAIL forwards %s phase\n' "$phase"
    fi
done
rc=0; bash "$ROOT/build/repin.sh" --pin-coherence-phase invalid > /dev/null 2>&1 || rc=$?
if [ "$rc" -eq 2 ]; then PASS=$((PASS+1)); echo 'PASS rejects invalid phase before work'
else FAIL=$((FAIL+1)); echo 'FAIL invalid phase'; fi
# Literal shell variables are the wiring under test.
# shellcheck disable=SC2016
if grep -q '^PIN_COHERENCE_PHASE=ledger$' "$ROOT/build/repin.sh" &&
   grep -q 'ncz_repin_pin_coherence "\$WORK" "\$arch" "\$PIN_COHERENCE_PHASE"' "$ROOT/build/repin.sh"; then
    PASS=$((PASS+1)); echo 'PASS strict default and gate wiring'
else FAIL=$((FAIL+1)); echo 'FAIL default or gate wiring'; fi
printf 'repin phase tests: %s passed, %s failed\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
