#!/usr/bin/env bash
# test-greeter-console-fallback.sh -- when greetd gives up, tty1 gets a text
# login with a message that says why (post-install/55-greeter.sh).
#
# O6N 2026-10-26: the Mali modules were refused by the kernel, ncz-gpu-env
# refused software rendering (correct), the greeter exited five times, greetd
# hit its start limit, and the screen kept two error lines and no login.
#
# Sky1 2026-11-25: the getty stop that precedes the greeter must COMPLETE, so
# the drop-in's stop is synchronous, paired with a bounded wait script and
# Conflicts=/After= on the unit.
#
# Checks: greetd's drop-in names ncz-greeter-fallback.service in OnFailure=
# and clears a stale message on the next start; the getty stop is synchronous
# with a bounded wait; the unit runs the script; the
# script writes the message (with the ncz-gpu-env reason when the journal has
# one) to the issue file and the tty, and starts getty@tty1.
set -u
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
HOOK="$SCRIPT_DIR/../post-install/55-greeter.sh"
T="$(mktemp -d "${TMPDIR:-/tmp}/test-greeter-fallback.XXXXXX")"
trap 'rm -rf "$T"' EXIT
PASS=0; FAIL=0
ok() { echo "PASS: $1"; PASS=$((PASS + 1)); }
no() { echo "FAIL: $1"; FAIL=$((FAIL + 1)); }
block() {  # block <heredoc tag> -> body of `cat > ... <<'TAG'` in the hook
    awk -v t="$1" '$0 ~ "<<\x27" t "\x27$" {f=1; next} $0 == t {f=0} f' "$HOOK"
}
block FALLBACK > "$T/fallback"; block FBUNIT > "$T/unit"; block GREETDFB > "$T/dropin"
block WAITT > "$T/waitt"
for f in fallback unit dropin waitt; do [ -s "$T/$f" ] && ok "55-greeter.sh writes the $f" || no "55-greeter.sh has no $f block"; done

grep -qx 'OnFailure=ncz-greeter-fallback.service' "$T/dropin" && ok "greetd drop-in: OnFailure=ncz-greeter-fallback.service" || no "greetd drop-in has no OnFailure"
grep -q '/etc/systemd/system/greetd.service.d/12-ncz-console-fallback.conf' "$HOOK" && ok "drop-in path is under greetd.service.d" || no "drop-in not installed under greetd.service.d"
default_issue=$(sed -n 's/^ISSUE=\${NCZ_FALLBACK_ISSUE:-\(.*\)}$/\1/p' "$T/fallback")
grep -qx "ExecStartPre=-/bin/rm -f $default_issue" "$T/dropin" && ok "next greetd start clears the message ($default_issue)" || no "greetd does not clear $default_issue"
# The 2026-11-25 Sky1 race: a non-blocking stop (or a bare synchronous stop
# with no wait and no Conflicts=/After=) let greetd's session worker open VT1
# while the autovt getty was still going away. Pin the whole shape: the stop
# lives in the wait script alone, wired with '-' so it can never abort greetd.
! grep -qE '^ExecStartPre=-?/bin/systemctl( --no-block)? stop getty@tty1\.service$' "$T/dropin" \
    && ok "no stop of getty@tty1 in greetd's unit (the wait script owns it)" \
    || no "greetd still stops getty@tty1 from the unit: $(grep '^ExecStartPre=.*getty' "$T/dropin")"
grep -qx 'ExecStartPre=-/usr/local/sbin/ncz-greeter-wait-tty1' "$T/dropin" && ok "greetd ExecStartPre waits until getty@tty1 is inactive" || no "greetd has no wait for the getty stop to complete"
# Conflicts=/After= are REMOVED on purpose: with them systemd stops
# getty@tty1 as part of launching greetd and greetd queues behind that job, so
# an unresponsive getty would hold greetd's start for systemd's own (90 s)
# stop timeout -- the unbounded wait the bounded wait script exists to remove.
! grep -qx 'Conflicts=getty@tty1.service' "$T/dropin" \
    && ok "greetd does NOT Conflicts= with getty@tty1 (no unbounded stop job in greetd's start)" \
    || no "greetd still declares Conflicts=getty@tty1.service"
! grep -qx 'After=getty@tty1.service' "$T/dropin" \
    && ok "greetd does NOT order After=getty@tty1 (never queues behind the stop job)" \
    || no "greetd still declares After=getty@tty1.service"
grep -qx 'ExecStart=/usr/local/sbin/ncz-greeter-fallback' "$T/unit" && grep -qx 'Type=oneshot' "$T/unit" && ok "unit runs the fallback script" || no "unit does not run the script"

# The wait script itself: bounded, synchronous, and it reports honestly.
grep -q 'systemctl stop "$unit"' "$T/waitt" && ok "wait-tty1 stops getty@tty1 synchronously" || no "wait-tty1 does not stop getty@tty1"
# The STOP JOURNAL itself is bounded: a bare `systemctl stop` waits out
# systemd's stop timeout (90 s on a stuck getty), so the stop job runs under
# `timeout` and the script cannot be held there.
grep -q 'timeout -k 1 "$stop_timeout" systemctl stop "$unit"' "$T/waitt" \
    && ok "wait-tty1's stop job runs under timeout (bounded, not systemd's 90 s)" \
    || no "wait-tty1 stops the getty without a bound: a stuck stop job blocks the pre-start"
grep -q 'NCZ_GREETER_GETTY_STOP_TIMEOUT_S:-4' "$T/waitt" && ok "wait-tty1 bounds the stop job to 4 s" || no "wait-tty1 has no stop-job bound"
grep -q 'NCZ_GREETER_GETTY_WAIT_TRIES:-50' "$T/waitt" && ok "wait-tty1 is bounded to 50 settle polls" || no "wait-tty1 has no settle bound"
grep -q 'sleep "$poll"' "$T/waitt" && grep -q 'NCZ_GREETER_GETTY_POLL:-0.05' "$T/waitt" \
    && ok "wait-tty1 polls at 0.05 s" || no "wait-tty1 does not poll"

mkdir -p "$T/bin"
cat > "$T/bin/systemctl" <<STUB
#!/bin/sh
echo "\$*" >> "$T/systemctl.log"
STUB
printf '#!/bin/sh\necho "ncz-gpu-env: an older unrelated line"\n[ -n "${JOURNAL_LINE:-}" ] && echo "$JOURNAL_LINE"\necho "ncz-gpu-env: WARNING a later unrelated line"\nexit 0\n' > "$T/bin/journalctl"
printf '#!/bin/sh\nexit 0\n' > "$T/bin/logger"; printf '#!/bin/sh\nexit 0\n' > "$T/bin/chvt"
chmod +x "$T/bin/"*
run() { PATH="$T/bin:$PATH" NCZ_FALLBACK_TTY="$T/tty1" NCZ_FALLBACK_ISSUE="$T/issue" sh "$T/fallback"; }

JOURNAL_LINE="ncz-gpu-env: a hardware GPU is present but no hardware GPU stack is usable; software rendering REFUSED (NCZ_ALLOW_SOFTWARE_FALLBACK=1 overrides). Run: ncz-gpu-status --require-hardware" run
grep -q 'getty@tty1.service' "$T/systemctl.log" 2>/dev/null && grep -q -- '--no-block start getty@tty1.service' "$T/systemctl.log" && ok "starts getty@tty1 (non-blocking)" || no "getty@tty1 not started: $(cat "$T/systemctl.log" 2>/dev/null)"
grep -q 'the graphical login could not start' "$T/issue" && ok "issue file says the greeter could not start" || no "issue file missing the message"
grep -q '^GPU: ncz-gpu-env: a hardware GPU is present' "$T/issue" && ok "issue file carries the ncz-gpu-env reason" || no "issue file has no GPU reason"
grep -q 'ncz-gpu-status --require-hardware' "$T/issue" && ok "issue file points at ncz-gpu-status" || no "issue file has no next step"
cmp -s "$T/issue" "$T/tty1" && ok "the same message is written to tty1" || no "tty1 did not get the message"
grep -qE 'LIBGL_ALWAYS_SOFTWARE|WLR_RENDERER|pixman|llvmpipe|NCZ_ALLOW_SOFTWARE_FALLBACK' "$T/fallback" && no "fallback touches software rendering" || ok "fallback does not enable software rendering"
rm -f "$T/issue" "$T/tty1" "$T/systemctl.log"
JOURNAL_LINE= run
grep -q 'could not start' "$T/issue" && ! grep -q '^GPU:' "$T/issue" \
    && ok "no refusal line -> no GPU cause is claimed" || no "no-refusal case wrong: $(cat "$T/issue" 2>/dev/null)"
grep -q 'start getty@tty1.service' "$T/systemctl.log" && ok "no journal reason -> getty still started" || no "no-reason case did not start getty"

# /etc not writable: tty1 must still get the message (root ignores the mode: skip)
if [ "$(id -u)" = 0 ]; then echo "SKIP: unwritable issue dir case needs a non-root user"; else
rm -f "$T/tty1" "$T/systemctl.log"; mkdir -p "$T/ro"; chmod 0555 "$T/ro"
JOURNAL_LINE="ncz-gpu-env: x software rendering REFUSED y" PATH="$T/bin:$PATH" NCZ_FALLBACK_TTY="$T/tty1" NCZ_FALLBACK_ISSUE="$T/ro/issue" sh "$T/fallback" 2>"$T/ro.err"
chmod 0755 "$T/ro"
grep -q 'could not start' "$T/tty1" && grep -q '^GPU: ncz-gpu-env: x software rendering REFUSED y' "$T/tty1" \
    && ok "unwritable issue dir -> tty1 still gets the message" || no "unwritable issue dir lost the tty message"
[ ! -s "$T/ro.err" ] && ok "unwritable issue dir -> no shell error" || no "unwritable issue dir printed: $(cat "$T/ro.err")"
grep -q 'start getty@tty1.service' "$T/systemctl.log" && ok "unwritable issue dir -> getty still started" || no "getty not started"
fi


# --- the wait script against a delayed getty stop -----------------------------
# O6N Sky1 2026-11-25: getty@tty1 took ~0.3 s to go away after its stop
# was requested; greetd's worker opened VT1 inside that window and died. The
# pre-start wait must not report "inactive" until the stop has completed. A
# stub systemctl models the job: `stop` takes GETTY_STOP_S seconds (state file
# flips at the end), `is-active` reads the state file.
W="$T/wait"; mkdir -p "$W/bin"
cat > "$W/bin/systemctl" <<WSTUB
#!/bin/sh
st="$W/active"
case "\$1" in
    stop)
        echo "stop \$2" >> "$W/actions"
        # GETTY_STOP_WEDGE_S models a stop JOB that does not complete (a getty
        # stuck in D-state): the job sits there far longer than any sane bound,
        # which is exactly what systemd's own 90 s stop timeout would absorb.
        sleep "\${GETTY_STOP_WEDGE_S:-0}"
        sleep "\${GETTY_STOP_S:-0}"
        [ "\${GETTY_STOP_FAIL:-0}" = 1 ] || rm -f "\$st" ;;
    kill)
        [ "\${GETTY_KILL_WORKS:-0}" = 1 ] && rm -f "\$st"
        echo "kill \$*" >> "$W/actions" ;;
    is-active)
        [ -f "\$st" ] && { echo active; exit 0; }
        echo inactive; exit 3 ;;
esac
exit 0
WSTUB
printf '#!/bin/sh\nexit 0\n' > "$W/bin/logger"
chmod +x "$W/bin/"*
run_wait() { PATH="$W/bin:$PATH" sh "$T/waitt"; }
# 1. the autovt getty is running and its stop takes 0.3 s: the wait must block
#    through the stop and only then report success (the 2026-11-25 window was
#    ~0.2 s, so a wait that returned early here would be the same race).
touch "$W/active"; t0=$(date +%s%N)
GETTY_STOP_S=0.3 run_wait; rc=$?; t1=$(date +%s%N)
elapsed_ms=$(( (t1 - t0) / 1000000 ))
[ "$rc" = 0 ] && ok "delayed stop (0.3 s): wait exits 0" || no "delayed stop (0.3 s): wait rc=$rc"
[ ! -f "$W/active" ] && ok "delayed stop (0.3 s): getty is inactive when the wait returns" || no "delayed stop: getty still active"
[ "$elapsed_ms" -ge 250 ] && ok "delayed stop (0.3 s): the wait covered the whole stop (${elapsed_ms} ms)" \
    || no "delayed stop: wait returned early after ${elapsed_ms} ms (would race the getty)"
# 2. no getty at all: immediate success, no kill, and the stop is issued once.
rm -f "$W/active" "$W/actions"; run_wait; rc=$?
[ "$rc" = 0 ] && ! grep -q 'kill -s SIGKILL' "$W/actions" 2>/dev/null && ok "no getty: wait exits 0 without a kill" || no "no getty: rc=$rc $(cat "$W/actions" 2>/dev/null)"
# 3. a getty that will not die: one stop, one bounded wait, one SIGKILL, then
#    honest exit 1 -- never an unbounded hang (the boot must still reach the
#    gate), and never a second stop (the drop-in has no stop of its own; the
#    script is the only one).
touch "$W/active"; rm -f "$W/actions"; t0=$(date +%s%N)
GETTY_STOP_S=0 GETTY_STOP_FAIL=1 run_wait; rc=$?; t1=$(date +%s%N)
elapsed_ms=$(( (t1 - t0) / 1000000 ))
[ "$rc" = 1 ] && ok "stuck getty: wait exits 1 (honest failure, the gate judges it)" || no "stuck getty: rc=$rc"
[ "$(grep -c '^stop getty@tty1.service' "$W/actions" 2>/dev/null)" = 1 ] && ok "stuck getty: exactly one stop by the wait script (no duplicate from the unit)" \
    || no "stuck getty: $(grep -c '^stop ' "$W/actions" 2>/dev/null) stops: $(cat "$W/actions" 2>/dev/null)"
grep -q 'kill -s SIGKILL getty@tty1.service' "$W/actions" 2>/dev/null && ok "stuck getty: killed once after the bounded wait" || no "stuck getty: no SIGKILL: $(cat "$W/actions" 2>/dev/null)"
[ "$elapsed_ms" -lt 15000 ] && ok "stuck getty: bounded (${elapsed_ms} ms, not a hang)" || no "stuck getty: waited ${elapsed_ms} ms"
# 3b. systemd semantics: greetd's ExecStartPre runs the script with the '-'
#     prefix, so that exit 1 is logged and IGNORED -- the unit starts anyway.
#     The bare (non '-') form would abort greetd precisely when the getty is
#     stuck, which is the worse failure.
grep -qx 'ExecStartPre=-/usr/local/sbin/ncz-greeter-wait-tty1' "$T/dropin" \
    && ok "the wait is wired with '-' so a stuck getty never aborts greetd's start" \
    || no "the wait ExecStartPre lacks the '-' success prefix: a stuck getty would abort greetd"
[ "$(sed -n 's/^ExecStartPre=.*getty@tty1.*//p' "$T/dropin" | wc -l)" = 0 ] \
    && ok "the wait script is the sole synchronous getty stop in the drop-in" \
    || no "the drop-in still stops getty@tty1 as well: $(grep '^ExecStartPre=.*getty' "$T/dropin")"
# 3c. THE REVIEWER'S CASES 3: the stop JOB itself never completes (a wedged
#     getty holding the stop job open). A bare `systemctl stop` would sit here
#     for systemd's 90 s stop timeout; the script must return in seconds, still
#     try the SIGKILL, and never hang the boot.
touch "$W/active"; rm -f "$W/actions"; t0=$(date +%s%N)
GETTY_STOP_WEDGE_S=60 run_wait; rc=$?; t1=$(date +%s%N)
elapsed_ms=$(( (t1 - t0) / 1000000 ))
[ "$elapsed_ms" -lt 20000 ] && ok "wedged stop job: the wait returned in ${elapsed_ms} ms (not systemd's 90 s)" \
    || no "wedged stop job: waited ${elapsed_ms} ms -- the stop was not bounded"
[ "$rc" = 1 ] && ok "wedged stop job: honest exit 1 (the gate judges the result)" || no "wedged stop job: rc=$rc"
grep -q 'kill -s SIGKILL getty@tty1.service' "$W/actions" 2>/dev/null \
    && ok "wedged stop job: the SIGKILL is still attempted after the bound" \
    || no "wedged stop job: no SIGKILL: $(cat "$W/actions" 2>/dev/null)"
[ "$(grep -c '^stop getty@tty1.service' "$W/actions" 2>/dev/null)" = 1 ] \
    && ok "wedged stop job: exactly one stop issued" || no "wedged stop job: $(cat "$W/actions" 2>/dev/null)"

# 4. SIGKILL reaps it: success.
touch "$W/active"; rm -f "$W/actions"
GETTY_STOP_S=0 GETTY_STOP_FAIL=1 GETTY_KILL_WORKS=1 run_wait; rc=$?
[ "$rc" = 0 ] && ok "stuck getty killed: wait exits 0" || no "stuck getty killed: rc=$rc"

# 4b. the FALLBACK branch: `timeout` is absent (no coreutils), so the script
#     issues the stop non-blocking (`systemctl stop --no-block`) and relies on
#     wait_inactive as the hard bound. Model it exactly: `timeout` is missing
#     from PATH entirely (`command -v timeout` fails), and the stubbed
#     systemctl records whether `--no-block` was actually passed.
FW="$T/wait-fallback"; mkdir -p "$FW/bin"
cat > "$FW/bin/systemctl" <<FWSTUB
#!/bin/sh
st="$FW/active"
case "\$1" in
    stop)
        echo "stop \$2 \$3 \$4" >> "$W/actions"
        if [ "\${GETTY_STOP_FAIL:-0}" != 1 ]; then
            # --no-block: systemd returns immediately; the job clears the
            # getty asynchronously after GETTY_STOP_S (detached via setsid).
            setsid "$(command -v sh)" -c "$(command -v sleep) \${GETTY_STOP_S:-0}; $(command -v rm) -f '$FW/active'" </dev/null >/dev/null 2>&1 &
        fi ;;
    kill)
        [ "\${GETTY_KILL_WORKS:-0}" = 1 ] && rm -f "\$st"
        echo "kill \$*" >> "$W/actions" ;;
    is-active)
        [ -f "\$st" ] && { echo active; exit 0; }
        echo inactive; exit 3 ;;
esac
exit 0
FWSTUB
# No `timeout` stub here at all -- it is genuinely absent from this PATH.
# (The real system /usr/bin/timeout is also hidden: run_wait_fb restricts PATH.)
printf '#!/bin/sh\nexit 0\n' > "$FW/bin/logger"
ln -sf "$(command -v sh)" "$FW/bin/sh"
ln -sf "$(command -v sleep)" "$FW/bin/sleep"
ln -sf "$(command -v setsid)" "$FW/bin/setsid"
chmod +x "$FW/bin/systemctl" "$FW/bin/logger"
# Restrict PATH so `command -v timeout` finds nothing (the real /usr/bin/timeout
# is hidden), while sh/sleep are reachable via symlinks in $FW/bin.
run_wait_fb() { PATH="$FW/bin" "$FW/bin/sh" "$T/waitt"; }
touch "$FW/active"; rm -f "$W/actions"; t0=$(date +%s%N)
GETTY_STOP_S=0.3 run_wait_fb; rc=$?; t1=$(date +%s%N)
elapsed_ms=$(( (t1 - t0) / 1000000 ))
grep -q -- '--no-block getty@tty1.service' "$W/actions" 2>/dev/null \
    && ok "no-timeout fallback: stop was issued with --no-block" \
    || no "no-timeout fallback: wrong stop form: $(cat "$W/actions" 2>/dev/null)"
[ "$rc" = 0 ] && [ ! -f "$FW/active" ] && ok "no-timeout fallback: getty cleared, wait exits 0" || no "no-timeout fallback: rc=$rc getty=$( [ -f "$FW/active" ] && echo active || echo gone )"
[ "$elapsed_ms" -ge 250 ] && ok "no-timeout fallback: the wait covered the stop (${elapsed_ms} ms)" \
    || no "no-timeout fallback: returned early after ${elapsed_ms} ms"
# and the stuck case: the time-bounded stop still fails, then SIGKILL + wait
# loop, honest exit 1, never a hang.
touch "$FW/active"; rm -f "$W/actions"; t0=$(date +%s%N)
GETTY_STOP_S=0 GETTY_STOP_FAIL=1 run_wait_fb; rc=$?; t1=$(date +%s%N)
elapsed_ms=$(( (t1 - t0) / 1000000 ))
[ "$rc" = 1 ] && ok "no-timeout fallback: stuck getty exits 1 (honest)" || no "no-timeout fallback stuck: rc=$rc"
grep -q 'kill -s SIGKILL getty@tty1.service' "$W/actions" 2>/dev/null \
    && ok "no-timeout fallback: SIGKILL still attempted" || no "no-timeout fallback: no SIGKILL: $(cat "$W/actions" 2>/dev/null)"
[ "$elapsed_ms" -lt 15000 ] && ok "no-timeout fallback: bounded (${elapsed_ms} ms)" || no "no-timeout fallback: hung ${elapsed_ms} ms"

# --- greetd with this drop-in: a delayed getty stop still starts the greeter --
# systemd's own ExecStartPre rule, modelled exactly: a command with the '-'
# success prefix does NOT fail the unit on a non-zero exit (only a fork/exec
# failure does); without the prefix a non-zero exit aborts the start. The real
# drop-in lines are replayed in order against the stub systemctl.
dropin_start() {  # -> 0 = greetd starts, 1 = an ExecStartPre aborted it
    _ds=0
    _lines="$W/prelines"
    sed -n 's/^ExecStartPre=//p' "$T/dropin" > "$_lines"
    while IFS= read -r _pre; do
        [ -n "$_pre" ] || continue
        _nopre=${_pre#-}
        _exe=${_nopre%% *}
        if [ "$_exe" != /usr/local/sbin/ncz-greeter-wait-tty1 ] \
           && ! PATH="$W/bin:$PATH" sh -c "command -v '$_exe' >/dev/null 2>&1"; then
            [ "${_pre%"$_nopre"}" = "-" ] || { _ds=1; break; }
            continue
        fi
        case "$_nopre" in
            /usr/local/sbin/ncz-greeter-wait-tty1)       # installed by the hook
                PATH="$W/bin:$PATH" sh "$T/waitt" >/dev/null 2>&1 ;;
            *)  PATH="$W/bin:$PATH" sh -c "$_nopre" >/dev/null 2>&1 ;;
        esac
        _rc=$?
        if [ "$_rc" != 0 ]; then
            if [ "${_pre%"$_nopre"}" = "-" ]; then
                echo "$_pre (rc=$_rc)" >> "$W/ignored"
            else
                _ds=1; break          # a bare ExecStartPre aborts greetd's start
            fi
        fi
    done < "$_lines"
    return "$_ds"
}
# 5. the getty is slow to stop (0.3 s) and greetd's pre-start runs: greetd must
#    start, after a wait that covered the stop (the KVM-repro shape).
touch "$W/active"; rm -f "$W/actions" "$W/ignored"; t0=$(date +%s%N)
GETTY_STOP_S=0.3 dropin_start; rc=$?; t1=$(date +%s%N)
elapsed_ms=$(( (t1 - t0) / 1000000 ))
[ "$rc" = 0 ] && ok "delayed getty stop: greetd's ExecStartPre list does not abort the start" \
    || no "delayed getty stop: greetd's start was aborted"
[ ! -f "$W/active" ] && ok "delayed getty stop: getty inactive before greetd starts" || no "delayed getty stop: getty still active at greetd start"
[ "$elapsed_ms" -ge 250 ] && ok "delayed getty stop: the pre-start covered the whole stop (${elapsed_ms} ms)" \
    || no "delayed getty stop: pre-start returned after ${elapsed_ms} ms"
[ "$(grep -c '^stop getty@tty1.service' "$W/actions" 2>/dev/null)" = 1 ] \
    && ok "delayed getty stop: the getty is stopped exactly once (the wait script only)" \
    || no "delayed getty stop: $(cat "$W/actions" 2>/dev/null)"
# 6. the regression the reviewer found: a getty that NEVER goes away. The wait
#    exits 1, and with the '-' prefix greetd still starts -- the scanout gate,
#    not systemd, judges the result; without the prefix it would abort here.
touch "$W/active"; rm -f "$W/actions" "$W/ignored"
GETTY_STOP_S=0 GETTY_STOP_FAIL=1 dropin_start; rc=$?
[ "$rc" = 0 ] && ok "stuck getty: greetd still starts (the wait's exit 1 does not abort it)" \
    || no "stuck getty: greetd's start was aborted by the wait script"
[ -s "$W/ignored" ] 2>/dev/null \
    && ok "stuck getty: the wait's non-zero exit was logged and ignored, not fatal ($(cat "$W/ignored"))" \
    || no "stuck getty: no ignored non-zero ExecStartPre recorded"
sed -n 's/^ExecStartPre=\([^-].*ncz-greeter-wait-tty1\)$/\1/p' "$T/dropin" > "$W/bare" 2>/dev/null
[ ! -s "$W/bare" ] && ok "no bare (fatal) ExecStartPre of the wait script in the drop-in" \
    || no "drop-in has a fatal wait ExecStartPre: $(cat "$W/bare")"

echo "test-greeter-console-fallback: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
