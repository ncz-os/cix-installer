#!/bin/bash
# test-boot-splash-unit.sh -- post-install/60-boot-splash.sh: the splash unit's
# start timeout outlives the wrapper's own cap, the wrapper's DRM-ownership
# cap is bounded to total <= 8 s (2026-10-27 a Dell test laptop: an unbounded handoff
# wait held DRM 16 s past the greeter's drmSetMaster), a splash that gives up
# at its cap (timeout rc 124/137) or cannot own DRM (rc 1) is a clean exit,
# and a real crash still fails the unit (2026-10-26: TimeoutStartSec
# equalled the wrapper cap, so systemd killed a gracefully-releasing splash
# and the unit failed on a slow first boot). Also asserts the ordering
# contract: greetd is ordered After= the splash unit (55-greeter.sh drop-in),
# the splash no longer claims the greeter-ready marker as a dependency, and
# the splash must not block on that marker beyond its cap.
set -u
HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/.." && pwd)"
PKG="$ROOT/packaging/ncz-boot-fixes/root/usr/lib"
GREET_HOOK="$ROOT/post-install/55-greeter.sh"
T="$(mktemp -d "${TMPDIR:-/tmp}/boot-splash-unit.XXXXXX")" || exit 2
trap 'rm -rf "$T"' EXIT
pass=0; fail=0
ok()  { echo "  PASS  $1"; pass=$((pass + 1)); }
bad() { echo "  FAIL  $1"; fail=$((fail + 1)); }
unit=$(cat "$PKG/systemd/system/singularity-boot-splash.service")
wrap=$(cat "$PKG/ncz/ncz-boot-splash")
[ -n "$unit" ] && [ -n "$wrap" ] || { bad "packaged unit or wrapper missing"; echo "--- $pass passed, $fail failed"; exit 1; }
secs() { case "$1" in *min) echo $(( ${1%min} * 60 )) ;; *s) echo "${1%s}" ;; *) echo "$1" ;; esac; }
# Does a process command line name the splash wrapper? Used only by the test to
# prove a fixture process is a genuinely UNRELATED live process (so the guard
# under test is what suppresses the retry, not the fixture's own identity).
#
# Takes the PATH of a cmdline FILE and inspects its CONTENT (not the path text):
# /proc/<pid>/cmdline, or a file the test writes with the same encoding. The
# file's bytes are NUL-separated argv, so we read it as NUL-delimited tokens --
# `read -r -d ''` splits on NUL, not whitespace -- which means a path is matched
# even when argv holds arguments containing spaces (an embedded space cannot
# break a token in two). A process names the wrapper only if some argv token
# RESOLVES (readlink -f) to the exact same file as the wrapper under test.
# There is deliberately NO literal-substring or basename shortcut: a cmdline
# that merely contains the wrapper's path or name in an argument (a `grep
# ncz-boot-splash`, an editor on the file) is an unrelated process, and
# treating it as the wrapper would silence the retry -- the exact
# misidentification this helper exists to rule out.
cmdline_names_wrapper() {  # cmdline_names_wrapper <cmdline-file> [wrapper-path]
    # The second argument is the wrapper path to compare against (default:
    # "$T/wrapper.sh", the direct fixture). It is resolved with readlink -f and
    # compared token-by-token against the cmdline -- exactly the production
    # once_in_flight rule (the running wrapper's own $0, resolved). Passing the
    # wrapper explicitly means this fixture cannot hide a broken comparison:
    # if the wrapper under test is reached through a symlink, a space-bearing
    # path or a copy, the comparison still runs against THAT path's real file,
    # not silently against whichever file $T/wrapper.sh happens to point at.
    local arg self
    [ -r "$1" ] || return 1
    self=$(readlink -f "${2:-$T/wrapper.sh}" 2>/dev/null || true)
    [ -n "$self" ] || return 1
    while IFS= read -r -d '' arg; do
        # Only a resolved path that is the wrapper's real path counts.
        if [ "$(readlink -f "$arg" 2>/dev/null || true)" = "$self" ]; then
            return 0
        fi
    done < "$1"
    return 1
}
# Write a NUL-separated argv file from in-shell arguments, so a test literal can
# be fed to cmdline_names_wrapper exactly as /proc/<pid>/cmdline would be.
argv_file() {  # argv_file <path> <arg>...
    local path=$1; shift
    printf '%s\0' "$@" > "$path"
}
ts=$(secs "$(sed -n 's/^TimeoutStartSec=//p' <<<"$unit")")
cap=$(sed -n 's/.*timeout --kill-after=\([0-9]*\)s \([0-9]*\)s .*/\2/p' <<<"$wrap")
ka=$(sed -n 's/.*timeout --kill-after=\([0-9]*\)s \([0-9]*\)s .*/\1/p' <<<"$wrap")
if [ -n "$ts" ] && [ -n "$cap" ] && [ -n "$ka" ] && [ "$ts" -gt $((cap + ka)) ]; then
    ok "TimeoutStartSec=${ts}s outlives the wrapper cap ${cap}s + kill-after ${ka}s"
else
    bad "TimeoutStartSec=${ts:-?}s does not exceed the wrapper cap ${cap:-?}s + kill-after ${ka:-?}s"
fi
# The splash's DRM ownership must be bounded: total worst case
# (timeout cap + kill-after) <= 8 s. This is what makes the greetd After=
# ordering terminate instead of stalling the graphical boot, and what kept
# the Dell test laptop panel from waiting on a 16 s handoff.
if [ -n "$cap" ] && [ -n "$ka" ] && [ $((cap + ka)) -le 8 ]; then
    ok "wrapper DRM ownership is bounded: timeout ${cap}s + kill-after ${ka}s = $((cap + ka))s <= 8s"
else
    bad "wrapper DRM ownership ${cap:-?}s + kill-after ${ka:-?}s exceeds the 8s bound"
fi
# The cap must break the wait on the greeter-ready marker, not block on it:
# the marker is a fast handoff hint, the timeout is the hard bound.
grep -q -- '--greeter-ready /run/singularity/greeter-ready' <<<"$wrap" \
    && ok "the wrapper still accepts the greeter-ready marker as a fast handoff" || bad "greeter-ready flag missing from the wrapper"
grep -q 'timeout --kill-after' <<<"$wrap" \
    && ok "the marker wait is bounded by the timeout (it cannot block past the cap)" || bad "no timeout around the marker wait"
grep -q '^Type=oneshot$' <<<"$unit" && ok "the unit is a oneshot (its start lasts as long as the wrapper)" || bad "unit type changed"

# --- ordering contract: greetd After= splash, no cycle back ------------------
# greetd must start only after the splash released DRM (a Dell test laptop lost the
# drmSetMaster race and never retried). The drop-in lives in 55-greeter.sh;
# it must not be a unit rewrite of the splash.
handoff_dropin=$(awk '/<<.GREETDSPLASH.$/{f=1;next} f&&/^GREETDSPLASH$/{f=0} f' "$GREET_HOOK")
if [ -n "$handoff_dropin" ]; then
    ok "55-greeter.sh installs the splash handoff drop-in (GREETDSPLASH)"
    grep -q '^After=singularity-boot-splash.service$' <<<"$handoff_dropin" \
        && ok "greetd is ordered After= singularity-boot-splash.service (exact line)" \
        || bad "handoff drop-in has no After=singularity-boot-splash.service"
    grep -qE '^\[Service\]' <<<"$handoff_dropin" && bad "handoff drop-in touches the splash unit (must be a greetd drop-in only)" \
        || ok "handoff drop-in is greetd-scoped (no splash unit rewrite)"
    grep -q 'greetd.service.d' "$GREET_HOOK" && ok "handoff drop-in is under greetd.service.d" || bad "handoff drop-in not under greetd.service.d"
else
    bad "55-greeter.sh has no GREETDSPLASH drop-in block"
fi
# The splash unit must not order itself after greetd (the direction that would
# cycle), and the old parallel-start comment is gone.
grep -qE '^After=.*greetd' <<<"$unit" && bad "splash unit orders itself after greetd (cycle risk)" \
    || ok "splash unit does not order itself after greetd (no ordering cycle)"
# The old (wrong) comment "greetd starts ... in parallel with this unit" must
# be gone. The ordering-contract comment legitimately says "do not ... in
# parallel", so check for the specific stale phrasing, not the word "parallel".
grep -q 'greetd starts.*in parallel\|starts after USB readiness in parallel' <<<"$unit" \
    && bad "unit still documents greetd starting in parallel" \
    || ok "unit no longer documents a parallel greetd start"
# The unit's start timeout must be a BOUNDED numeric value (not the old 30s
# that let DRM ownership run unbounded). The actual <= 8 s cap is asserted
# numerically above from the wrapper's timeout + kill-after; here we only
# verify TimeoutStartSec is a finite number (any wording change to the
# comment must not break this -- we match the directive, not the prose).
_ts_directive=$(sed -n 's/^TimeoutStartSec=//p' <<<"$unit")
case "$_ts_directive" in
    '') bad "TimeoutStartSec directive missing from the splash unit" ;;
    *?*)
        if printf '%s' "$_ts_directive" | grep -qE '^[0-9]+(s|min)$'; then
            ok "TimeoutStartSec=${_ts_directive} is a bounded numeric value (cap is enforced by the wrapper)"
        else
            bad "TimeoutStartSec=${_ts_directive} is not a bounded numeric value"
        fi
        ;;
esac
# Run the real wrapper against a stub splash: sandboxed sysfs/dev, short cap.
mkdir -p "$T/sys/card0-HDMI-A-1" "$T/dev" "$T/run"
echo connected > "$T/sys/card0-HDMI-A-1/status"; : > "$T/dev/card0"
printf '%s\n' "$wrap" | sed -e "s#/sys/class/drm#$T/sys#g" -e "s#/dev/dri#$T/dev#g" \
    -e "s#/run/singularity#$T/run#g" -e "s#^BSP=.*#BSP=$T/bsp#" \
    -e 's#timeout --kill-after=[0-9]*s [0-9]*s#timeout --kill-after=1s 1s#' > "$T/wrapper.sh"
run() {  # run <stub body> -> wrapper exit code
    # Each invocation gets its own unique state directory (mktemp -d) so that
    # concurrent or sequential runs never share stamp files. The directory is
    # cleaned up immediately after the wrapper exits, preventing accumulation
    # in long-running CI environments.
    printf '#!/bin/sh\n%s\n' "$1" > "$T/bsp"; chmod +x "$T/bsp"
    _run_once="$(mktemp -d "$T/once.XXXXXX")"
    NCZ_BOOT_SPLASH_STATE_DIR="$_run_once" \
        sh "$T/wrapper.sh" > "$T/out" 2>&1; _run_rc=$?
    rm -rf "$_run_once"
    echo "$_run_rc"
}
[ "$(run 'exit 0')" = 0 ] && ok "a splash that hands off to the greeter exits 0" || bad "clean handoff did not exit 0"
[ "$(run 'sleep 30')" = 0 ] && grep -q 'handoff/headless (rc=124)' "$T/out" \
    && ok "a splash that runs into the cap (timeout rc 124) is a clean exit" || bad "cap path is not a clean exit: $(cat "$T/out")"
[ "$(run 'trap "" TERM; sleep 30')" = 0 ] && grep -q 'rc=137' "$T/out" \
    && ok "a splash that ignores TERM and is killed (rc 137) is a clean exit" || bad "kill-after path: $(cat "$T/out")"
[ "$(run 'exit 1')" = 0 ] && ok "a splash that cannot own DRM (rc 1) is a clean exit" || bad "rc 1 not clean"
[ "$(run 'exit 2')" = 2 ] && ok "a splash crash (rc 2) still fails the unit" || bad "rc 2 swallowed"
[ "$(run 'kill -SEGV $$')" = 139 ] && ok "a splash killed by SIGSEGV (rc 139) still fails the unit" || bad "SIGSEGV swallowed"

# --- the once-per-boot guard -------------------------------------------------
# A restart/second start in the same boot must NOT re-take DRM master (that is
# what starved the compositor's modeset on the Dell test laptop). The stamp lives in the
# boot-scoped state dir and disappears with the tmpfs on reboot.
run_once() {  # run_once <stub body> -> "rc:<exit> [second-run exit]"
    printf '#!/bin/sh\n%s\n' "$1" > "$T/bsp"; chmod +x "$T/bsp"
    rm -rf "$T/once"; mkdir -p "$T/once"
    NCZ_BOOT_SPLASH_STATE_DIR="$T/once" sh "$T/wrapper.sh" > "$T/out1" 2>&1; _r1=$?
    NCZ_BOOT_SPLASH_STATE_DIR="$T/once" sh "$T/wrapper.sh" > "$T/out2" 2>&1; _r2=$?
    echo "$_r1:$_r2"
}
[ -e "$T/once/boot-splash.done" ] 2>/dev/null || true
res=$(run_once 'exit 0')
[ "$res" = "0:0" ] && ok "the once guard: a second start in the same boot exits 0" || bad "second start rc=$res"
grep -q 'already handed off this boot' "$T/out2" \
    && ok "the once guard: the second start says it is not re-taking DRM" \
    || bad "second start did not report the guard: $(cat "$T/out2")"
# the second run must NOT invoke the splash binary at all: make the stub
# record its own execution and check it ran once, not twice.
printf '#!/bin/sh\necho ran >> "$MARK"\nexit 0\n' > "$T/bsp"; chmod +x "$T/bsp"
rm -rf "$T/once"; mkdir -p "$T/once"; : > "$T/mark"
MARK="$T/mark" NCZ_BOOT_SPLASH_STATE_DIR="$T/once" sh "$T/wrapper.sh" >/dev/null 2>&1
MARK="$T/mark" NCZ_BOOT_SPLASH_STATE_DIR="$T/once" sh "$T/wrapper.sh" >/dev/null 2>&1
[ "$(wc -l < "$T/mark")" = 1 ] && ok "the once guard: the splash binary runs exactly once per boot" \
    || bad "the splash binary ran $(wc -l < "$T/mark") times in one boot"
# and the guard can be switched off for a controlled first-paint test
rm -rf "$T/once"; mkdir -p "$T/once"; : > "$T/once/boot-splash.done"; : > "$T/mark"
res=$(MARK="$T/mark" NCZ_BOOT_SPLASH_ONCE=0 NCZ_BOOT_SPLASH_STATE_DIR="$T/once" sh "$T/wrapper.sh" >/dev/null 2>&1; echo $?)
[ "$res" = 0 ] && [ "$(wc -l < "$T/mark")" = 1 ] && ok "NCZ_BOOT_SPLASH_ONCE=0 skips the guard (splash still runs)" || bad "guard skip failed: rc=$res runs=$(wc -l < "$T/mark" 2>/dev/null)"

# --- the wrapper must survive a tty1 hangup (SIGHUP) -------------------------
# The unit declares SuccessExitStatus=HUP, so systemd tolerates a hangup, but
# the wrapper should ignore it rather than exit prematurely (T2 MacBook fix).
printf '#!/bin/sh\nsleep 30\n' > "$T/bsp"; chmod +x "$T/bsp"
rm -rf "$T/once"; mkdir -p "$T/once"
NCZ_BOOT_SPLASH_STATE_DIR="$T/once" sh "$T/wrapper.sh" > "$T/out" 2>&1 &
_wrap=$!
# Wait for the wrapper to reach the splash (it prints "using connected DRM" then
# runs the stub). Give it a moment to start, then send SIGHUP.
sleep 0.2
kill -HUP "$_wrap" 2>/dev/null || true
# The wrapper should still be running (it ignores HUP). Wait for it to finish
# its bounded timeout (rc=124 or 137) and check it did not exit immediately
# with HUP-related failure.
wait "$_wrap" 2>/dev/null || true
[ -f "$T/out" ] && ! grep -q "rc=129\|rc=128\|HUP" "$T/out" \
    && ok "the wrapper ignores SIGHUP (survives a tty1 hangup)" \
    || bad "the wrapper did not survive SIGHUP: $(cat "$T/out" 2>/dev/null)"
# The unit also treats HUP as success, so a tty1 hangup never marks the unit failed.
grep -q 'SuccessExitStatus=.*HUP' "$T/wrapper.sh" \
    && ok "the unit declares SuccessExitStatus=HUP" \
    || bad "the unit is missing SuccessExitStatus=HUP"

# --- the greeter state has THREE distinct outcomes --------------------------
# The wrapper's greetd_state must tell "systemctl is not installed" (none)
# apart from "systemctl is present but could not tell" (unknown). Conflating
# them invites a caller to read "unknown" as "not installed" and skip the
# bounded wait. Both are non-owning (the DRM is still ours), so both hand off
# at once, but the log must name each correctly.
mkdir -p "$T/bin"
cat > "$T/bin/systemctl" <<'STUB'
#!/bin/sh
# report whatever STUB_SAYS is set to; an empty value models a systemctl that
# fails without printing (the bus is not up yet).
[ -n "${STUB_SAYS:-}" ] && echo "$STUB_SAYS"
[ "${STUB_RC:-0}" -ne 0 ] && exit "$STUB_RC"
exit 0
STUB
chmod +x "$T/bin/systemctl"
_state() {  # _state <PATH> <systemctl-output> <rc> -> the state word printed
    rm -rf "$T/once"; mkdir -p "$T/once"
    # a greetd unit file must exist, or the wrapper hands off at once for
    # "greetd is not installed" without ever consulting greetd_state.
    # The two install locations are kept DISTINCT ($T/units-etc vs
    # $T/units-lib), so a future change that distinguishes the /etc and
    # /usr/lib paths can be tested here; collapsing them into one directory
    # made each branch indistinguishable from the other.
    mkdir -p "$T/units-etc" "$T/units-lib"
    : > "$T/units-etc/greetd.service"
    : > "$T/units-lib/greetd.service"
    printf '%s\n' "$wrap" | sed -e "s#/sys/class/drm#$T/sys#g" -e "s#/dev/dri#$T/dev#g" \
        -e "s#/run/singularity#$T/run#g" -e "s#^BSP=.*#BSP=$T/bsp#" \
        -e "s#/etc/systemd/system#$T/units-etc#g" -e "s#/usr/lib/systemd/system#$T/units-lib#g" \
        -e 's#timeout --kill-after=[0-9]*s [0-9]*s#timeout --kill-after=1s 1s#' > "$T/wrapper.state.sh"
    printf '#!/bin/sh\nsleep 30\n' > "$T/bsp"; chmod +x "$T/bsp"
    PATH="$1" STUB_SAYS="${2:-}" STUB_RC="${3:-0}" NCZ_BOOT_SPLASH_STATE_DIR="$T/once" \
        sh "$T/wrapper.state.sh" > "$T/outstate" 2>&1
    sed -n 's/^boot-splash: greetd is \([a-z]*\)[ ;].*/\1/p' "$T/outstate" | head -1
}
# A systemctl that prints nothing and exits nonzero -> unknown (not "none").
if _state "$T/bin:/usr/bin:/bin" "" 1 | grep -qx 'unknown'; then
    ok "greetd_state: a silent failing systemctl is reported as 'unknown'"
else
    bad "greetd_state: a silent failing systemctl was not reported as 'unknown': $(cat "$T/outstate")"
fi
# A systemctl reporting active -> the wrapper waits for the greeter.
if [ "$(_state "$T/bin:/usr/bin:/bin" active 0)" = active ]; then
    ok "greetd_state: a real state is passed through verbatim"
else
    bad "greetd_state: a reported state was not passed through: $(cat "$T/outstate")"
fi

# --- the once-guard: a FAILED first start must stay retryable ----------------
# The guard used to stamp boot-splash.done BEFORE the splash ran, so one
# failed (or interrupted) first attempt silenced the splash for the whole
# boot: the stamp recorded "a start was attempted", not "the splash painted",
# and the recovery path (a later start in the same boot) could never paint.
# The stamp must therefore mean "painted": a failed first start has to let a
# later start try again -- while a compositor that owns the DRM still keeps
# every later start a no-op.
mkdir -p "$T/bin"
cat > "$T/bin/systemctl" <<'STUB'
#!/bin/sh
case "$1" in
    is-active)
        if [ -n "${STUB_GREETD_ACTIVE:-}" ]; then echo active; exit 0; fi
        echo inactive; exit 3 ;;
esac
exit 0
STUB
chmod +x "$T/bin/systemctl"
# a splash that fails the FIRST time (it cannot take the DRM) and succeeds
# on every later attempt
cat > "$T/bsp" <<'STUB'
#!/bin/sh
echo ran >> "$MARK"
if [ -f "$MARK.failed-once" ]; then exit 0; fi
: > "$MARK.failed-once"
exit 1
STUB
chmod +x "$T/bsp"
rm -rf "$T/once"; mkdir -p "$T/once"; : > "$T/mark"
PATH="$T/bin:$PATH" MARK="$T/mark" NCZ_BOOT_SPLASH_STATE_DIR="$T/once" \
    sh "$T/wrapper.sh" > "$T/out1" 2>&1; r1=$?
[ "$r1" = 0 ] && ok "a failed first start is still a clean exit" || bad "failed first start rc=$r1"
[ ! -e "$T/once/boot-splash.done" ] \
    && ok "a failed first start does NOT stamp the boot as done" \
    || bad "a failed first start stamped boot-splash.done: $(cat "$T/out1")"
PATH="$T/bin:$PATH" MARK="$T/mark" NCZ_BOOT_SPLASH_STATE_DIR="$T/once" \
    sh "$T/wrapper.sh" > "$T/out2" 2>&1; r2=$?
[ "$r2" = 0 ] && ok "a later start after a failed first start exits 0" || bad "retry rc=$r2"
[ "$(wc -l < "$T/mark")" = 2 ] \
    && ok "a later start after a failed first start paints again" \
    || bad "the splash binary ran $(wc -l < "$T/mark") times, expected 2: $(cat "$T/out2")"
[ -e "$T/once/boot-splash.done" ] \
    && ok "the successful retry stamps the boot as done" \
    || bad "the successful retry did not stamp boot-splash.done: $(cat "$T/out2")"
PATH="$T/bin:$PATH" MARK="$T/mark" NCZ_BOOT_SPLASH_STATE_DIR="$T/once" \
    sh "$T/wrapper.sh" > "$T/out3" 2>&1
[ "$(wc -l < "$T/mark")" = 2 ] \
    && ok "after a successful paint a later start is still a no-op" \
    || bad "the splash binary ran $(wc -l < "$T/mark") times after a successful paint"

# the retry must NOT steal the DRM from a compositor that is already up: a
# start that died (a stale "started" stamp) plus a live greeter stays a no-op.
# The stamped pid must be guaranteed dead, never a literal like 999999 (a
# valid pid on hosts with a raised pid_max, e.g. 4194304, where it could name
# a live process). Instead use the pid of a background child that has already
# been reaped -- the kernel will not hand that number out again until the pid
# space wraps, and it is certainly not this wrapper.
: & sleep 0.1
dead_pid=$!
wait "$dead_pid" 2>/dev/null
rm -rf "$T/once"; mkdir -p "$T/once"; : > "$T/mark"
echo "$dead_pid" > "$T/once/boot-splash.started"
PATH="$T/bin:$PATH" STUB_GREETD_ACTIVE=1 MARK="$T/mark" NCZ_BOOT_SPLASH_STATE_DIR="$T/once" \
    sh "$T/wrapper.sh" > "$T/out4" 2>&1; r4=$?
[ "$r4" = 0 ] && ok "a stale start with the greeter up exits 0" || bad "greeter-up path rc=$r4"
[ ! -s "$T/mark" ] \
    && ok "a stale start with the greeter up does NOT re-take the DRM" \
    || bad "the splash binary ran while the greeter owns the DRM: $(cat "$T/out4")"
[ ! -e "$T/once/boot-splash.done" ] \
    && ok "a stale start with the greeter up does not stamp the boot as done" \
    || bad "the greeter-up path stamped boot-splash.done: $(cat "$T/out4")"
[ ! -e "$T/once/boot-splash.started" ] \
    && ok "a stale start with the greeter up clears the dead stamp" \
    || bad "the greeter-up path left the dead stamp behind: $(cat "$T/once/boot-splash.started" 2>/dev/null)"

# --- the in-flight guard: a dead pid is NOT "in flight" ----------------------
# once_in_flight accepted any live pid whose cmdline was unreadable (an
# empty cmdline) as the running start. A defunct shell (a wrapper killed but
# not yet reaped), or a reused pid (a kernel thread) has an empty cmdline, and
# every later start then exited 0 with "a splash start is already running" --
# the splash was silenced for the whole boot and the stale stamp was never
# cleared. A dead pid must be read as dead, so the start retries.
#
# The fixture stamps a KNOWN sleeper pid directly rather than racing a real
# wrapper start: the previous version started the wrapper in the background and
# relied on catching it pre-exec (its "zombie" was only the wrapper's while it
# had not yet exec'd the splash). Stamping a sleeper we start and then kill is
# deterministic and does not depend on that window. The sleep is not the
# wrapper (its cmdline is just `/bin/sleep 30`), and it is dead afterwards, so
# the guard must let the retry paint. Returns 2 if the sleeper could not be
# stamped dead -- a FIXTURE failure surfaced explicitly by the caller.
guarded_run() {  # guarded_run -> rc 0 with GR_STAMP file-backed; rc 2 = FIXTURE failed
    # Contract: on success (rc 0) $T/once/boot-splash.started holds a pid that is
    # dead in the caller's process context -- the wrapper must read it as dead and
    # retry. GR_STAMP is an explicit out-param copied verbatim from that file; if
    # the file is missing or empty we return 2 (fixture failure). The stamp is
    # always file-backed: the wrapper's production logic (and any later test)
    # reads exactly that file, so we never inject state the file does not contain.
    local _gp _gstamp=""
    GR_STAMP=""
    rm -rf "$T/once"; mkdir -p "$T/once"; : > "$T/mark"
    sleep 30 &
    _gp=$!
    echo "$_gp" > "$T/once/boot-splash.started"
    # kill it without reaping yet: for the brief instant before `wait` it is a
    # zombie child of THIS shell (state Z, still answering kill -0). The wrapper
    # is run AFTER it is reaped, so the pid is certainly dead there.
    kill -KILL "$_gp" 2>/dev/null || true
    wait "$_gp" 2>/dev/null || true
    [ -s "$T/once/boot-splash.started" ] || return 2
    _gstamp=$(cat "$T/once/boot-splash.started" 2>/dev/null || true)
    [ -n "$_gstamp" ] || return 2
    GR_STAMP="$_gstamp"
    return 0
}
guarded_run; gr_rc=$?; stamped=$GR_STAMP
if [ "$gr_rc" = 2 ] || [ -z "$stamped" ]; then
    bad "the in-flight guard fixture: the first start stamped no usable pid"
else
    # the retry must run the splash binary once: with the stamp pid dead, the
    # "already running" branch may not fire. The stub sleeps briefly and is
    # cut off by the wrapper's sandboxed 1 s cap (rc 124), so assert on the
    # mark (did it run), not on the exit code.
    : > "$T/mark"
    printf '#!/bin/sh\necho ran >> "$MARK"\nsleep 5\n' > "$T/bsp"; chmod +x "$T/bsp"
    MARK="$T/mark" NCZ_BOOT_SPLASH_STATE_DIR="$T/once" \
        sh "$T/wrapper.sh" > "$T/outz" 2>&1
    [ "$(wc -l < "$T/mark")" = 1 ] \
        && ok "a dead stamped pid is not treated as an in-flight start (the retry paints)" \
        || bad "a dead stamped pid suppressed the retry: runs=$(wc -l < "$T/mark"): $(cat "$T/outz")"
    ! grep -q 'already running' "$T/outz" \
        && ok "the dead stamped pid does not report an in-flight start" \
        || bad "the dead stamped pid was reported as in flight: $(cat "$T/outz")"
    # A REAL zombie must not suppress the retry either. This is behavioural,
    # not a grep of the source shape: the previous version asserted on a
    # literal `case` pattern and so could not tell a correct guard from a
    # broken one (and broke outright when the pattern was rewritten). Fork a
    # child that exits immediately and do NOT reap it, so its pid stays a
    # zombie (state Z) that still answers kill -0; stamp that pid and confirm
    # the retry paints. Reaped at the end with wait.
    # The hold must live inside a helper, not in this bash shell: bash reaps a
    # `cmd &` child in the background before any poll can observe state Z.
    # The helper forks a child that execs /bin/true and exits immediately,
    # writes that child's pid to a regular file, then waits for release --
    # first on the FIFO below, or, if the FIFO is missing, on SIGTERM. While
    # it waits the unreaped child stays a zombie (state Z, empty cmdline) --
    # exactly the defunct shape the guard must reject. The wrapper reads
    # /proc/<pid>/stat during that window.
    zpidf="$T/zpid"; zfifo="$T/zfifo"
    mkfifo "$zfifo" 2>/dev/null || rm -f "$zfifo"
    rm -f "$zpidf"
    cat > "$T/zhold.pl" <<'PERL'
my ($fifo, $pidfile) = @ARGV;
my $p = fork();
if ($p == 0) { exec "/bin/true"; exit 127 }
open(my $f, ">", $pidfile) or die "open: $!";
print $f "$p\n";
close $f;
# hold the unreaped child open: block reading the FIFO (released by writing
# "done" to it), or, with no FIFO, block until SIGTERM (released by kill).
if (-p $fifo) {
    open(my $in, "+<", $fifo) or die "fifo: $!";
    my $line = <$in>;
    close $in;
} else {
    eval {
        local $SIG{TERM} = sub { exit 0 };
        local $SIG{INT}  = sub { exit 0 };
        select undef, undef, undef, 86400 while 1;
    };
}
PERL
    perl "$T/zhold.pl" "$zfifo" "$zpidf" &
    zh=$!
    _i=0
    while [ ! -s "$zpidf" ] && [ "$_i" -lt 100 ]; do _i=$((_i + 1)); sleep 0.02; done
    zpid=$(cat "$zpidf" 2>/dev/null || true)
    zstate=$(awk '{print $3}' "/proc/$zpid/stat" 2>/dev/null || true)
    if [ "$zstate" = Z ]; then
        ok "fixture: the stamped pid is a real zombie (state Z)"
    else
        bad "fixture: could not produce a zombie child (state=${zstate:-none})"
    fi
    # the zombie is a child of the perl holder below, not of this shell; the
    # wrapper reads /proc/<pid>/stat directly, so it sees state Z regardless
    # of parentage. The holder is released only after the wrapper has read
    # the stat.
    printf '%s' "$zpid" > "$T/once/boot-splash.started"
    : > "$T/mark"
    MARK="$T/mark" NCZ_BOOT_SPLASH_STATE_DIR="$T/once" \
        sh "$T/wrapper.sh" > "$T/outzb" 2>&1
    # release the holder only now that the wrapper has read the stat: write
    # "done" to the FIFO (the holder's primary release), then SIGTERM as the
    # fallback for the no-FIFO wait path.
    printf 'done\n' > "$zfifo" 2>/dev/null || true
    kill "$zh" 2>/dev/null || true
    wait "$zh" 2>/dev/null || true
    [ "$(wc -l < "$T/mark")" = 1 ] \
        && ok "a zombie (state Z) stamped pid is not treated as in flight (the retry paints)" \
        || bad "a zombie stamped pid suppressed the retry: runs=$(wc -l < "$T/mark"): $(cat "$T/outzb")"
    ! grep -q 'already running' "$T/outzb" \
        && ok "a zombie stamped pid does not report an in-flight start" \
        || bad "a zombie stamped pid was reported as in flight: $(cat "$T/outzb")"
fi

# --- cmdline_names_wrapper: distinguishes the wrapper from an unrelated process ------
# The live-pid fixture below leans on cmdline_names_wrapper to prove its target is
# genuinely unrelated, so pins that helper directly: it must accept the
# wrapper's own path (direct and through a symlink) and reject a token that
# merely names a file that happens to exist, including one in the cwd.
: > "$T/decoy.sh"
ln -sf "$T/wrapper.sh" "$T/wrapper-link.sh"
# a SYMLINK to the wrapper under a directory whose name has a space, to prove a
# wrapper path with an embedded space (from a real NUL-separated cmdline) is
# resolved and matched, not split apart
mkdir -p "$T/dir with space"
ln -sf "$T/wrapper.sh" "$T/dir with space/wrapper.sh"
argv_file "$T/a1" sh "$T/wrapper.sh"
( cd "$T" && cmdline_names_wrapper "$T/a1" ) \
    && ok "cmdline_names_wrapper: accepts the wrapper's own path" \
    || bad "cmdline_names_wrapper: rejected the wrapper's own path"
argv_file "$T/a2" sh "$T/wrapper-link.sh"
( cd "$T" && cmdline_names_wrapper "$T/a2" "$T/wrapper-link.sh" ) \
    && ok "cmdline_names_wrapper: accepts the wrapper through a symlink (real path)" \
    || bad "cmdline_names_wrapper: rejected the wrapper reached via a symlink"
argv_file "$T/a3" "$T/dir with space/wrapper.sh" --arg 'some value'
( cd "$T" && cmdline_names_wrapper "$T/a3" "$T/dir with space/wrapper.sh" ) \
    && ok "cmdline_names_wrapper: matches a wrapper path when argv has space-bearing args" \
    || bad "cmdline_names_wrapper: missed the wrapper when argv args contain spaces"
argv_file "$T/a4" sh "$T/dir with space/wrapper.sh"
( cd "$T" && cmdline_names_wrapper "$T/a4" "$T/dir with space/wrapper.sh" ) \
    && ok "cmdline_names_wrapper: matches a wrapper living under a path with a space" \
    || bad "cmdline_names_wrapper: word-split a wrapper path with an embedded space"
argv_file "$T/a5" sleep 30 decoy.sh
( cd "$T" && ! cmdline_names_wrapper "$T/a5" ) \
    && ok "cmdline_names_wrapper: rejects a cwd-relative token that is not the wrapper" \
    || bad "cmdline_names_wrapper: accepted a cwd-relative non-wrapper token (decoy.sh)"
argv_file "$T/a6" sleep 30 /bin/sleep
( cd "$T" && ! cmdline_names_wrapper "$T/a6" ) \
    && ok "cmdline_names_wrapper: rejects an unrelated absolute path" \
    || bad "cmdline_names_wrapper: accepted an unrelated absolute path (/bin/sleep)"
# A raw NUL-delimited cmdline exactly as the kernel writes it: several arguments,
# NUL separators, wrapper token in the middle. Proves the helper parses the
# file's CONTENT as NUL-delimited argv (not as one path string): several args
# and NUL boundaries neither hide nor fabricate a match.
printf '%s\0%s\0%s\0' /bin/sh "$T/wrapper.sh" "arg with space" > "$T/a7"
cmdline_names_wrapper "$T/a7" \
    && ok "cmdline_names_wrapper: finds the wrapper among NUL-separated argv" \
    || bad "cmdline_names_wrapper: failed to parse a NUL-separated multi-arg cmdline"
# And the same file with an unrelated second arg must be rejected, so the match
# above came from the wrapper token, not from "any multi-NUL file matches".
printf '%s\0%s\0%s\0' /bin/sh /bin/sleep "arg with space" > "$T/a8"
! cmdline_names_wrapper "$T/a8" \
    && ok "cmdline_names_wrapper: rejects a NUL-separated cmdline naming no wrapper" \
    || bad "cmdline_names_wrapper: accepted a NUL-separated cmdline naming no wrapper"
# A process whose ONLY relation to the wrapper is a mention of its name or path
# in an argument (a `grep ncz-boot-splash`, an editor on the wrapper) must be
# rejected: the old basename/substring fallback accepted it, which would let an
# unrelated live process be mistaken for our start and silence the retry.
printf '%s\0%s\0' /bin/grep ncz-boot-splash > "$T/a9"
! cmdline_names_wrapper "$T/a9" \
    && ok "cmdline_names_wrapper: rejects an argument that merely names the wrapper (grep ncz-boot-splash)" \
    || bad "cmdline_names_wrapper: accepted an argument that only mentions the wrapper name"
# Conversely, a token that IS the wrapper's own real path -- wherever it sits
# in argv, and regardless of the program name in argv[0] -- must still match,
# because a genuine start invoked via a symlink, a relative path or `exec -a`
# looks exactly like that and MUST be recognized as in flight. The name-only
# fallback is gone; the resolved-path match is what keeps this working.
printf '%s\0%s\0' /usr/bin/vi "$T/wrapper.sh" > "$T/a10"
cmdline_names_wrapper "$T/a10" \
    && ok "cmdline_names_wrapper: matches a wrapper path in any argv position (resolved path is the identity)" \
    || bad "cmdline_names_wrapper: missed a token that is the wrapper's real path"

# --- the in-flight guard: a LIVE pid that is NOT our start is not in flight --
# The identity check (some argv token of the in-flight cmdline resolving to
# this wrapper's real path) is the ONLY guard that
# rejects a LIVE reused pid: such a process answers kill -0, has a readable
# non-empty cmdline and no Z/X state, so every check above accepts it. Only
# the cmdline naming this wrapper proves it is our splash start. Without this
# check a recycled pid would silence the splash for the whole boot with
# "already running" -- mirroring the stale-stamp defect above, but for a live
# process. Stamp the pid of a live, unrelated process (a sleep, whose cmdline
# does not name the wrapper) and confirm the retry paints. Written as a live
# `sleep` rather than another zombie so the test fails if the identity check
# is removed: a removed check falls through to `return 0` and reports an
# in-flight start, suppressing the paint.
sleep 30 &
live_pid=$!
# the fixture is only valid while that pid is a live, non-zombie process that
# does NOT name the wrapper: otherwise the retry could be suppressed by the
# fixture's own identity, and the assertion would prove nothing.
live_cmd=$(tr '\0' ' ' < "/proc/$live_pid/cmdline" 2>/dev/null || true)
live_state=$(awk '{print $3}' "/proc/$live_pid/stat" 2>/dev/null || true)
if [ -n "$live_cmd" ] && [ "$live_state" != Z ] && [ "$live_state" != X ] \
    && [ "$live_state" != x ] && ! cmdline_names_wrapper "/proc/$live_pid/cmdline"; then
    ok "fixture: the stamped pid is a live process that does not name the wrapper"
else
    bad "fixture: could not hold a live unrelated pid (state=${live_state:-none} cmd=${live_cmd:-empty})"
fi
rm -rf "$T/once"; mkdir -p "$T/once"; : > "$T/mark"
printf '%s' "$live_pid" > "$T/once/boot-splash.started"
printf '#!/bin/sh\necho ran >> "$MARK"\nsleep 5\n' > "$T/bsp"; chmod +x "$T/bsp"
MARK="$T/mark" NCZ_BOOT_SPLASH_STATE_DIR="$T/once" \
    sh "$T/wrapper.sh" > "$T/outlive" 2>&1
kill "$live_pid" 2>/dev/null || true
wait "$live_pid" 2>/dev/null || true
[ "$(wc -l < "$T/mark")" = 1 ] \
    && ok "a live pid that is not our start is not treated as in flight (the retry paints)" \
    || bad "a live unrelated pid suppressed the retry: runs=$(wc -l < "$T/mark"): $(cat "$T/outlive")"
! grep -q 'already running' "$T/outlive" \
    && ok "a live unrelated pid does not report an in-flight start" \
    || bad "a live unrelated pid was reported as in flight: $(cat "$T/outlive")"

# --- the in-flight guard: a process that only MENTIONS the wrapper is dead --
# The old basename substring fallback made once_in_flight accept any live
# process whose argv merely contained the string `ncz-boot-splash` -- a
# `grep ncz-boot-splash`, an `editor ncz-boot-splash`. That is exactly the
# "unrelated process mistaken for the wrapper" case the guard must reject: a
# recycled pid belonging to such a process would silence the splash for the
# whole boot. This is behavioural: stamp a live process whose argv names the
# wrapper but does not RESOLVE to it, and confirm the retry paints.
# a real live process whose argv carries the wrapper's name as an argument:
# `grep ncz-boot-splash` reading an endless NUL stream (a file whose grep runs
# out of input until it is killed). Its argv[0] is grep and it never resolves to
# the wrapper file, so it is the "mentions the name" shape and must be dead.
mkfifo "$T/nulstream" 2>/dev/null || true
( exec yes '' > "$T/nulstream" ) &
_nulfeeder=$!
grep ncz-boot-splash < "$T/nulstream" >/dev/null 2>&1 &
mention_pid=$!
_i=0
while [ ! -s "/proc/$mention_pid/cmdline" ] && [ "$_i" -lt 100 ]; do _i=$((_i + 1)); sleep 0.02; done
mention_cmd=$(tr '\0' ' ' < "/proc/$mention_pid/cmdline" 2>/dev/null || true)
if [ -n "$mention_cmd" ] && ! cmdline_names_wrapper "/proc/$mention_pid/cmdline"; then
    ok "fixture: the stamped pid is a live process that only mentions the wrapper name"
else
    bad "fixture: could not hold a live name-only process (cmd=${mention_cmd:-empty})"
fi
rm -rf "$T/once"; mkdir -p "$T/once"; : > "$T/mark"
printf '%s' "$mention_pid" > "$T/once/boot-splash.started"
printf '#!/bin/sh\necho ran >> "$MARK"\nsleep 5\n' > "$T/bsp"; chmod +x "$T/bsp"
MARK="$T/mark" NCZ_BOOT_SPLASH_STATE_DIR="$T/once" \
    sh "$T/wrapper.sh" > "$T/outmention" 2>&1
kill "$mention_pid" "$_nulfeeder" 2>/dev/null || true
wait "$mention_pid" 2>/dev/null || true
wait "$_nulfeeder" 2>/dev/null || true
[ "$(wc -l < "$T/mark")" = 1 ] \
    && ok "a pid that only mentions the wrapper name is not treated as in flight (the retry paints)" \
    || bad "a name-mentioning pid suppressed the retry: runs=$(wc -l < "$T/mark"): $(cat "$T/outmention")"
! grep -q 'already running' "$T/outmention" \
    && ok "a name-mentioning pid does not report an in-flight start" \
    || bad "a name-mentioning pid was reported as in flight: $(cat "$T/outmention")"

# --- the in-flight guard: the SAME wrapper under another name is in flight ---
# once_in_flight matches the in-flight cmdline by resolving each token to the
# wrapper's real path, so a genuine start whose cmdline names a DIFFERENT path
# to this file is still recognized as in flight -- a live start must NOT be
# treated as dead (a second splash would then steal the DRM). Launch a first
# start through a symlink placed next to the wrapper and hold it live: its
# argv carries `sh <symlink-path>`, a DIFFERENT absolute path string than the
# retry's `sh $T/wrapper.sh` (a literal whole-string match would miss it) that
# readlink -f resolves to the same file. The `sh <path>` form runs the wrapper
# in the launched shell, so it stamps its own pid ($$) -- the pid captured
# below -- and the retry's real-path identity match must recognize it and
# report "already running".
#
# This exercises identity-by-resolved-real-path (a symlink is a different path
# to the same file) but, because the wrapper stamps the shell's own $$ before
# it execs the splash, it does not cover a start whose argv[0] is a bash/dash
# `exec -a` alias that names no resolvable path to the file; that pathological
# shape is out of scope here and would (correctly) be read as dead.
ln -sf "$T/wrapper.sh" "$T/wrapper-link.sh"
rm -rf "$T/once"; mkdir -p "$T/once"; : > "$T/mark"
printf '#!/bin/sh\necho ran >> "$MARK"\nsleep 5\n' > "$T/bsp"; chmod +x "$T/bsp"
NCZ_BOOT_SPLASH_STATE_DIR="$T/once" sh "$T/wrapper-link.sh" >/dev/null 2>&1 &
link_gp=$!
_i=0
while [ ! -s "$T/once/boot-splash.started" ] && [ "$_i" -lt 250 ]; do _i=$((_i + 1)); sleep 0.02; done
link_stamped=$(cat "$T/once/boot-splash.started" 2>/dev/null || true)
if [ "$link_stamped" = "$link_gp" ]; then
    ok "fixture: an in-flight start invoked via a symlink stamped its own pid"
else
    bad "fixture: the symlinked start did not stamp itself (stamped=${link_stamped:-none} want=$link_gp)"
fi
# the fixture is only meaningful if that start's cmdline really names the
# wrapper by a path that DIFFERS from the retry's `$T/wrapper.sh` (the symlink)
# yet resolves to the same file -- otherwise the test would pass even for a
# literal whole-string match and would prove nothing about real-path identity.
link_cmd=$(tr '\0' ' ' < "/proc/$link_gp/cmdline" 2>/dev/null || true)
link_tok=$(tr '\0' '\n' < "/proc/$link_gp/cmdline" 2>/dev/null | grep -F "$T/wrapper-link.sh" | head -n1 || true)
if cmdline_names_wrapper "/proc/$link_gp/cmdline" \
    && [ -n "$link_tok" ] && [ "$link_tok" != "$T/wrapper.sh" ]; then
    ok "fixture: the symlinked start's cmdline names the wrapper by a different path (real path)"
else
    bad "fixture: the symlinked start's cmdline does not name the wrapper by a distinct path: ${link_cmd:-empty}"
fi
: > "$T/mark"
MARK="$T/mark" NCZ_BOOT_SPLASH_STATE_DIR="$T/once" \
    sh "$T/wrapper.sh" > "$T/outlink" 2>&1
kill -KILL "$link_gp" 2>/dev/null || true
wait "$link_gp" 2>/dev/null || true
[ ! -s "$T/mark" ] \
    && ok "an in-flight start under a different path suppresses the retry (the real-path match recognizes it)" \
    || bad "a live in-flight start was read as dead and re-painted: runs=$(wc -l < "$T/mark"): $(cat "$T/outlink")"
grep -q 'already running' "$T/outlink" \
    && ok "an in-flight start under a different path is reported as already running" \
    || bad "the different-path in-flight start was not reported as running: $(cat "$T/outlink")"

# --- the in-flight guard: a wrapper under a path with a SPACE is in flight ---
# The production once_in_flight must read the cmdline as NUL-delimited argv, not
# `tr '\0' ' '` + word-split: a live start whose own $0 contains a space (an
# install path such as "/opt/my dir/ncz-boot-splash") is ONE argv token. A
# whitespace split breaks it in two, neither half resolves to the wrapper, the
# live start is misread as dead and a second splash steals the DRM -- the exact
# defect the guard exists to prevent. Reach the SAME wrapper through a path whose
# directory name has a space (a symlink to $T/wrapper.sh under "dir with space")
# and hold it in flight; stamping its pid must suppress the retry. The token's
# real path is the wrapper's, so only a word-split can break the match. If the
# production loop still word-splits, the space-bearing token will not resolve
# and the retry will paint (the assertion fails).
mkdir -p "$T/dir with space"
ln -sf "$T/wrapper.sh" "$T/dir with space/my splash"
rm -rf "$T/once"; mkdir -p "$T/once"; : > "$T/mark"
printf '#!/bin/sh\necho ran >> "$MARK"\nsleep 5\n' > "$T/bsp"; chmod +x "$T/bsp"
NCZ_BOOT_SPLASH_STATE_DIR="$T/once" sh "$T/dir with space/my splash" >/dev/null 2>&1 &
space_gp=$!
_i=0
while [ ! -s "$T/once/boot-splash.started" ] && [ "$_i" -lt 250 ]; do _i=$((_i + 1)); sleep 0.02; done
space_stamped=$(cat "$T/once/boot-splash.started" 2>/dev/null || true)
if [ "$space_stamped" = "$space_gp" ]; then
    ok "fixture: an in-flight start under a path with a space stamped its own pid"
else
    bad "fixture: the space-path start did not stamp itself (stamped=${space_stamped:-none} want=$space_gp)"
fi
# confirm the live cmdline really does carry the space as ONE token (NUL
# boundaries only), so a word-split is the only thing that could break it.
space_joined=$(tr '\0' '\n' < "/proc/$space_gp/cmdline" 2>/dev/null | grep -F "$T/dir with space/my splash" || true)
if [ -n "$space_joined" ]; then
    ok "fixture: the space-path start's cmdline keeps the wrapper path as one token"
else
    bad "fixture: the space-path start's cmdline did not carry the wrapper path as one token"
fi
: > "$T/mark"
MARK="$T/mark" NCZ_BOOT_SPLASH_STATE_DIR="$T/once" \
    sh "$T/wrapper.sh" > "$T/outspace" 2>&1
kill -KILL "$space_gp" 2>/dev/null || true
wait "$space_gp" 2>/dev/null || true
[ ! -s "$T/mark" ] \
    && ok "an in-flight start under a space-bearing path suppresses the retry (NUL-delimited match)" \
    || bad "a space-path in-flight start was read as dead and re-painted (word-split regression): runs=$(wc -l < "$T/mark"): $(cat "$T/outspace")"
grep -q 'already running' "$T/outspace" \
    && ok "a space-path in-flight start is reported as already running" \
    || bad "the space-path in-flight start was not reported as running: $(cat "$T/outspace")"
echo "--- $pass passed, $fail failed"
[ "$fail" = 0 ]
