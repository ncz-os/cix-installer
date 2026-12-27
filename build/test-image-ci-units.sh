#!/usr/bin/env bash
# test-image-ci-units.sh -- the installed-loop units must stay valid and inert.
#
# The image CI loop is three files: a oneshot service, a timer, and a host env
# example. They are INSTALLED BY THE OPERATOR, so a broken unit is a silent
# failure at 3 a.m. rather than in CI. This test keeps them honest offline:
# systemd's own parser when it is available, and structural assertions for the
# properties that matter (it must actually build, and it must never publish).
set -uo pipefail

HERE="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
REPO="$(cd "$HERE/.." && pwd)"
D="$REPO/build/systemd"
SVC="$D/image-ci-poll.service"
TMR="$D/image-ci-poll.timer"
ENVF="$D/image-ci.env.example"
pass=0; fail=0
ok()  { pass=$((pass + 1)); echo "  PASS  $1"; }
bad() { fail=$((fail + 1)); echo "  FAIL  $1"; [ -n "${2:-}" ] && printf '%s\n' "$2" | sed 's/^/        /'; }

for f in "$SVC" "$TMR" "$ENVF"; do
    [ -s "$f" ] && ok "$(basename "$f") exists and is non-empty" || bad "$(basename "$f") exists and is non-empty"
done

# 1. systemd's own parser, when present
if command -v systemd-analyze >/dev/null 2>&1; then
    out="$(systemd-analyze verify --man=no "$SVC" "$TMR" 2>&1)"; rc=$?
    if [ "$rc" = 0 ] && ! grep -q 'image-ci' <<< "$out"; then
        ok "systemd-analyze verify accepts both units with no finding about them"
    else
        bad "systemd-analyze verify accepts both units" "$(printf '%s\n' "$out" | grep image-ci | head -3)"
    fi
else
    echo "  SKIP  systemd-analyze is not installed here"
fi

# 2. the service must actually build (--execute) and must never publish
grep -q 'image-ci-run.sh --execute' "$SVC" \
    && ok "the service runs the runner with --execute (it builds, not just plans)" \
    || bad "the service does not run image-ci-run.sh --execute"
grep -q '^Type=oneshot' "$SVC" && ok "the service is oneshot" || bad "the service is not Type=oneshot"
# Directives only: a comment saying "the runner refuses to publish" is not a hook.
if grep -qiE '^(ExecStart|ExecStartPre|ExecStop|Environment)=.*(publish|reprepro|r2/)' "$SVC"; then
    bad "the service executes a publish hook"
else
    ok "no ExecStart/Environment directive publishes"
fi
grep -q 'EnvironmentFile=-/etc/ncz/image-ci.env' "$SVC" \
    && ok "host-specific paths come from an environment file, not the unit" \
    || bad "the unit hardcodes or omits the environment file"

# 3. the timer must be periodic and survive a missed run
for want in 'OnUnitActiveSec=30min' 'Persistent=true' 'RandomizedDelaySec=' 'WantedBy=timers.target'; do
    grep -q -- "$want" "$TMR" && ok "timer: $want" || bad "timer is missing: $want"
done

# 4. the env example must name every input the runner needs
# NCZ_IMAGE_CI_REPO may be commented out: the unit supplies the %h default.
for want in NCZ_IMAGE_CI_REPO NCZ_PAYLOAD_SRC_ROOT NCZ_SSPLUGIN_SRC_ROOT; do
    grep -qE "^#?$want=" "$ENVF" && ok "env example names $want" || bad "env example never names $want"
done
# 4b. the clone path must have a host-agnostic default, and it must live where
# systemd actually expands %h: ExecStart. EnvironmentFile values are literal, so
# a %h in the env file would be passed through as text (review caught exactly that).
grep -q '%h/' "$SVC" && ok "the unit's ExecStart carries the %h clone default" \
    || bad "the unit has no %h default for the clone path"
# only ASSIGNMENT lines matter; the comments explain why %h is unusable here
if grep -E '^[[:space:]]*[A-Z_]+=' "$ENVF" | grep >/dev/null '%h'; then
    bad "an env example assignment uses %h, which EnvironmentFile does not expand"
else
    ok "no env example assignment uses %h (only the comments mention it)"
fi
grep -q 'EnvironmentFile files are read LITERALLY' "$ENVF" \
    && ok "the env example says why %h cannot be used there" \
    || bad "the env example does not explain the literal-read rule"

# 5. the units must not be installed by this repo (operator's action)
if grep -rq 'systemctl enable' "$D" 2>/dev/null; then
    bad "the repo installs the timer itself (that is the operator's call)"
else
    ok "nothing here installs the timer by itself"
fi

echo "test-image-ci-units: $pass passed, $fail failed"
[ "$fail" = 0 ]
