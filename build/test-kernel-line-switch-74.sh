#!/bin/bash
# shellcheck disable=SC1090
# test-kernel-line-switch-74.sh -- the operator 2026-11-09 22:20Z line-switch
# contract ("move away from 7.3 and go directly to 7.4, on both architectures")
# as it survives in the two-line install hooks:
#
#   1. post-install/10-amd64-kernel.sh   image-build kernel install hook
#   2. build/publish-amd64-kernel.sh     shared-pool publish gate
#   3. post-install/10-our-kernel.sh     arm64 target install hook
#
# The publish gate still carries a release-family `case` guard; it is extracted
# VERBATIM from the shipped script and executed against sample KVERs (same
# posture as test-kernel-purity-guards.sh): 7.3.* / 7.4.* accepted while
# DEFAULT_BASE=7.3,7.4; 7.2.x and anything else stays refused.
#
# Both install hooks were rewritten to install the TWO contract lines per KVER
# (build/lib/kernel-lines.sh accessors, assets/kernel/KERNEL-LINES): there is
# no single-KVER case guard left to extract. Their line-switch assertions run
# against the resolution path the hooks actually use -- each line resolves
# through ncz_kl_kver, the install/prune set is ncz_kl_all_kvers, the flavour
# default through ncz_kl_default_kver -- plus the switched series themselves
# (stable = 7.3, next = 7.4) and a contract-validator refusal of a non-Sky1
# pin. Retired / below-floor pins (the old 7.2.x / 7.3.0-rc7 / 7.4.0-rc2
# reject samples) are refused by the lifecycle gate, covered by
# test-kernel-lifecycle.sh. The boot classifier (ncz-boot-refresh) is covered
# by test-amd64-kernel-classifier.sh; the arm64 channel-pointer class by
# test-arm64-freshness-gate.sh.
#
# Usage: build/test-kernel-line-switch-74.sh
set -uo pipefail

HERE="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
REPO="$(cd "$HERE/.." && pwd)"
HOOK_A="$REPO/post-install/10-amd64-kernel.sh"
PUBLISH="$REPO/build/publish-amd64-kernel.sh"
HOOK_B="$REPO/post-install/10-our-kernel.sh"
for f in "$HOOK_A" "$PUBLISH" "$HOOK_B"; do
    [ -r "$f" ] || { echo "EXTRACT FAILED: cannot read $f"; exit 2; }
done

PASS=0; FAIL=0

extract_case() { # extract_case <file> <anchor-regex> -> prints case..esac block
    local f="$1" anchor="$2" n start
    n=$(grep -n "$anchor" "$f" | head -1 | cut -d: -f1)
    [ -n "$n" ] || return 1
    start=$(head -n "$n" "$f" | grep -n '[[:space:]]*case "' | tail -1 | cut -d: -f1)
    [ -n "$start" ] || return 1
    awk -v s="$start" 'NR>=s {print} NR>=s && /esac/ {exit}' "$f"
}

try_kver() { # try_kver <block-file> <var> <value> -> echoes accept|reject
    local blk="$1" var="$2" val="$3" rc
    # `return 1` (hook A) and `exit 1` (publish, hook B) both surface as a
    # non-zero here; an accepting arm falls off the end of the sourced block.
    rc=$( ( set +e; export "$var=$val"; . "$blk" >/dev/null 2>&1; echo $? ) 2>/dev/null )
    case "$rc" in 0) echo accept ;; *) echo reject ;; esac
}

run_guard() { # run_guard <label> <block-file> <var> <accept...> -- <reject...>
    local label="$1" blk="$2" var="$3"; shift 3
    local v got want
    local mode=accept
    for v in "$@"; do
        if [ "$v" = "--" ]; then mode=reject; continue; fi
        got=$(try_kver "$blk" "$var" "$v")
        want=$mode
        if [ "$got" = "$want" ]; then
            echo "  PASS  $label: $v -> $got"; PASS=$((PASS+1))
        else
            echo "  FAIL  $label: $v -> $got (want $want)"; FAIL=$((FAIL+1))
        fi
    done
}

TMP="$REPO/.kernel-line-switch-test.$$"; mkdir -p "$TMP"
P_BLK="$TMP/publish.sh"
trap 'rm -rf "$TMP"' EXIT

# amd64 installation now resolves its exact line set from KERNEL-LINES rather
# than using a broad release-family case statement.
# shellcheck disable=SC1091
source "$REPO/build/lib/kernel-lines.sh"
for _line in stable next; do
    _k=$(ncz_kl_kver "$_line" amd64)
    grep -Fq "ncz_kl_kver \"\$_line\" amd64" "$HOOK_A" || {
        echo "FAIL: amd64 installer does not resolve $_line through kernel-lines"; exit 1;
    }
    echo "PASS: amd64 installer resolves $_line as $_k"
done
# "is not the unified 7.3" matches both the pre-switch and post-switch message wording.
extract_case "$PUBLISH" "is not the unified 7.3" > "$P_BLK" \
    || { echo "EXTRACT FAILED: publish-amd64-kernel.sh guard case"; exit 2; }

echo "=== publish-amd64-kernel.sh pool publish gate ==="
run_guard "publish" "$P_BLK" KVER \
    7.3.3-t2-ncz 7.3.0-rc7-t2-ncz 7.4.0-rc2-t2-ncz \
    -- 7.2.9-2-t2-ncz 6.1.0-13-amd64 7.5.0-t2-ncz

echo "=== 10-our-kernel.sh arm64 two-line resolution path ==="
# The Sky1 payload job rewrote this hook to install BOTH contract lines per
# KVER (ncz_kl_* accessors over assets/kernel/KERNEL-LINES). There is no
# single-KVER release-family case guard left to extract, so the line-switch
# assertions run against the resolution path the hook actually uses. Each
# assertion keeps the original intent: installer resolves stable, the default
# is per flavour, and the two lines are the switched 7.3 / 7.4 series.
arm64_assert() { # arm64_assert <label> <ok-rc>
    if [ "$2" = 0 ]; then echo "  PASS  hook-arm64 $1"; PASS=$((PASS+1));
    else echo "  FAIL  hook-arm64 $1"; FAIL=$((FAIL+1)); fi
}
grep -Fq 'ncz_kl_kver "$_line" arm64' "$HOOK_B"; arm64_assert "resolves each line through ncz_kl_kver" $?
grep -Fq 'ncz_kl_all_kvers arm64' "$HOOK_B"; arm64_assert "install/prune set is ncz_kl_all_kvers" $?
grep -Fq 'ncz_kl_default_kver "$_flavour" arm64' "$HOOK_B"; arm64_assert "flavour default through ncz_kl_default_kver" $?
# The switched series themselves: stable = 7.3, next = 7.4 (operator line switch).
_sk="$(ncz_kl_kver stable arm64)"; _nk="$(ncz_kl_kver next arm64)"
case "$_sk" in 7.3.*) arm64_assert "stable line is the 7.3 series ($_sk)" 0 ;; *) arm64_assert "stable line $_sk is the 7.3 series" 1 ;; esac
case "$_nk" in 7.4.*) arm64_assert "next line is the 7.4 series ($_nk)" 0 ;; *) arm64_assert "next line $_nk is the 7.4 series" 1 ;; esac
# The flavour default selects next on desktop, stable on server.
_dd="$(ncz_kl_default_kver desktop arm64)"; _sd="$(ncz_kl_default_kver server arm64)"
[ "$_dd" = "$_nk" ]; arm64_assert "desktop default = next ($_dd)" $?
[ "$_sd" = "$_sk" ]; arm64_assert "server default = stable ($_sd)" $?
# The old broad family guard's reject intent now lives in the contract
# validator's arch-naming check: a non-Sky1 arm64 pin must be refused.
sed 's/^KVER_stable_arm64=.*/KVER_stable_arm64=7.3.8-t2-ncz/' \
    "$REPO/assets/kernel/KERNEL-LINES" > "$TMP/lines-nonsky1"
if NCZ_KERNEL_LINES_FILE="$TMP/lines-nonsky1" ncz_kl_validate >/dev/null 2>&1; then
    arm64_assert "contract refuses a non-Sky1 arm64 pin" 1
else
    arm64_assert "contract refuses a non-Sky1 arm64 pin" 0
fi

echo
echo "=== kernel line-switch 7.4 guard test: PASS=$PASS FAIL=$FAIL ==="
[ "$FAIL" -eq 0 ]
