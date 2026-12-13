#!/bin/bash
# test-secret-scan-gate.sh -- both-direction tests for build/secret-scan-gate.sh.
#
# The first arm64 image (2026-11-24) failed the gate on terminal colour variables
# (PASS="\e[32m" in shell scripts and kernel build helpers): the quoted-literal
# credential pattern matched them by name. The gate now drops a hit whose whole value
# is one SGR escape sequence, and must still FIRE on a real quoted literal.
# Scratch lives under the checkout's gitignored .test-tmp/ (never /tmp).
set -uo pipefail
ROOT="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/.." && pwd)"
GATE="${NCZ_SECRET_GATE:-$ROOT/build/secret-scan-gate.sh}"
PASS=0; FAIL=0
ok()  { PASS=$((PASS + 1)); printf 'ok   %s\n' "$1"; }
bad() { FAIL=$((FAIL + 1)); printf 'FAIL %s\n' "$1" >&2; }
mkdir -p "$ROOT/.test-tmp"
W="$(mktemp -d "$ROOT/.test-tmp/secret-gate.XXXXXX")"
trap 'rm -rf "$W"' EXIT

gate() { bash "$GATE" "$1" >/dev/null 2>&1; echo $?; }
want() { # <name> <rc-want> <file>
    local got; got="$(gate "$3")"
    if [ "$got" = "$2" ]; then ok "$1"; else bad "$1: want rc $2 got $got"; fi
}
q='"'
# literals are assembled at run time so this file never carries a credential shape
planted="${q}Tr0ub4dor9xQ${q}"

printf 'RED=%s\\e[1;31m%s\nPASS=%s\\e[1;32m%s\nPASS=%s\\033[32m%s\nFAIL=%s\\x1b[0;31m%s\n' \
    "$q" "$q" "$q" "$q" "$q" "$q" "$q" "$q" > "$W/colours.sh"
want "colour escape variables (PASS=\"\\e[32m\") are not a leak" 0 "$W/colours.sh"

printf 'OVR_PASS=%s\nCHOSEN_PASS=%s\n' "${q}${q}" "${q}\${RET}${q}" > "$W/chooser.sh"
want "empty and \${var} password assignments are not a leak" 0 "$W/chooser.sh"

printf 'STORE_PASS=%s\n' "$planted" > "$W/planted.sh"
want "a quoted literal password still FIRES" 1 "$W/planted.sh"

printf 'PASS=%s\\e[1;32m%s\nSTORE_PASS=%s\n' "$q" "$q" "$planted" > "$W/mixed.sh"
want "a colour variable does not hide a real literal next to it" 1 "$W/mixed.sh"

printf 'PASS=%s\\e[Tr0ub4dor9xQ%s\n' "$q" "$q" > "$W/escprefix.sh"
want "a value that only STARTS with an escape still FIRES" 1 "$W/escprefix.sh"

printf -- '-----BEGIN RSA %s-----\nZmFrZS1rZXktYm9keS1mb3ItdGhlLWdhdGUtdGVzdC1vbmx5LW5vdC1hLWtleQ==\n' "PRIVATE KEY" > "$W/key.pem"
want "a private key still FIRES" 1 "$W/key.pem"

printf 'just text\n' > "$W/clean.txt"
want "clean file passes" 0 "$W/clean.txt"

printf '# test-secret-scan-gate: %d passed, %d failed\n' "$PASS" "$FAIL"
[ "$FAIL" = 0 ]
