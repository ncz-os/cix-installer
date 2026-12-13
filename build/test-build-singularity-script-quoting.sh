#!/bin/bash
# test-build-singularity-script-quoting.sh -- build-singularity.sh carries the
# in-container build as one single-quoted BUILD_SCRIPT string. A bare single
# quote inside it ends the string early: the outer shell then expands what was
# meant for the container (an unbound variable under set -u aborts the build)
# or silently rewrites a literal pattern. Evaluate the assignment the way the
# script does and check the container text survives intact.
set -u
REPO="$(cd "$(dirname "$0")/.." && pwd)"; F="$REPO/build/build-singularity.sh"
pass=0; fail=0
ok() { echo "PASS: $*"; pass=$((pass + 1)); }
no() { echo "FAIL: $*"; fail=$((fail + 1)); }
start=$(grep -n "^BUILD_SCRIPT='$" "$F" | head -1 | cut -d: -f1)
[ -n "$start" ] && ok "BUILD_SCRIPT assignment found at line $start" || { no "no BUILD_SCRIPT=' line"; echo "test-build-singularity-script-quoting: $pass passed, $fail failed"; exit 1; }
end=$(awk -v s="$start" 'NR>s && /^'"'"'$/ {print NR; exit}' "$F")
[ -n "$end" ] && ok "BUILD_SCRIPT closes at line $end" || no "BUILD_SCRIPT has no closing quote line"
block=$(sed -n "${start},${end}p" "$F")
# the variables the script splices in on purpose ('"$NAME"') get placeholder
# values; anything else the outer shell expands is a quoting bug
spliced=$(printf %s "$block" | grep -oE "'\"\\\$\{?[A-Za-z_][A-Za-z0-9_]*" | sed -E 's/^.."?\$\{?//' | sort -u)
envs=(); for v in $spliced; do envs+=("$v=ncz-test-$v"); done
out=$(env -i PATH=/usr/bin:/bin "${envs[@]}" bash -c 'set -u; eval "$1"; printf %s "$BUILD_SCRIPT"' _ "$block" 2>&1); rc=$?
[ "$rc" -eq 0 ] && ok "the assignment evaluates under set -u with an empty environment" || no "the assignment fails under set -u (rc=$rc): $(printf %s "$out" | tail -1)"
printf %s "$out" | grep -qF "not a number: '\$_icod_n'" \
    && ok "the .iride count error keeps \$_icod_n for the container" \
    || no "the .iride count error lost its container-side \$_icod_n"
printf %s "$out" | grep -qF "grep -qF \"option('iride'\"" \
    && ok "the iride meson-option probe keeps its quoted option('iride' pattern" \
    || no "the iride meson-option probe pattern was rewritten"
# Outer-only variables: a name the outer script assigns before BUILD_SCRIPT and
# the container text uses must be assigned inside the container script or passed
# in with -e NAME=; otherwise the container aborts under set -u (WORK_DIR,
# 2026-11-26, after the iride workspace moved to "$WORK_DIR/iride").
outer_names=$(sed -n "1,$((start - 1))p" "$F" | grep -oE '^[A-Z_][A-Z0-9_]*=' | tr -d '=' | sort -u)
# comment lines may mention outer names; only code counts
inner_text=$(printf %s "$out" | grep -vE "^[[:space:]]*#")
inner_assigned=$(printf %s "$inner_text" | grep -oE '(^|[[:space:];(])(export[[:space:]]+|local[[:space:]]+)?[A-Za-z_][A-Za-z0-9_]*=' \
    | sed -E 's/^[[:space:];(]*//; s/^(export|local)[[:space:]]+//; s/=$//' | sort -u)
passed=$(grep -oE '(^|[[:space:](])-e [A-Z_][A-Z0-9_]*=' "$F" | sed -E 's/.*-e //; s/=$//' | sort -u)
missing=""
for v in $outer_names; do
    printf %s "$inner_text" | grep -qE "\\\$\{?$v([^A-Za-z0-9_]|$)" || continue
    printf '%s\n' "$inner_assigned" "$passed" | grep -qx "$v" && continue
    missing="$missing $v"
done
[ -z "$missing" ] && ok "every outer variable the container script uses is assigned inside it or passed with -e" \
    || no "the container script uses outer-only variables:$missing"
echo "test-build-singularity-script-quoting: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
