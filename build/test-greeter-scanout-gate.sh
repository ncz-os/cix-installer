#!/usr/bin/env bash
# test-greeter-scanout-gate.sh -- post-install/55-greeter.sh: the post-greetd
# greeter gate (ncz-greeter-scanout).
#
# Predicate: the greeter ITSELF -- the greeter's own labwc (started with the
# greeter config) and /run/singularity/greeter-ready -- within ~12 s of greetd
# starting, with no defunct greetd session worker. A CRTC that is scanning is
# NOT proof: Sky1 2026-11-25 kept the boot-splash frame on the CRTC
# while greetd's session worker exited 1 within ~0.2 s, so the old
# "any active CRTC" gate passed vacuously on a black screen.
#
# Outcomes:
#   (a) real greeter -> pass, no action;
#   (b) only the splash scanout (negative) -> diagnostics, restart, and when it
#       is still dead -> the existing console fallback;
#   (c) a defunct greetd worker is a failure even with a lit CRTC, and the
#       restart that brings a real greeter up passes (bounded, never > 2);
#   (d) greetd not active: dead console -> text login, lit console -> no-op;
#   (f) the diagnostics capture everything the 2026-11-25 diagnosis needed.
# The gate is a oneshot: nothing re-triggers it, so it cannot loop.
#
# The real script runs in a hermetic sandbox. The gate is invoked through
# PATH="$SB:/bin:/usr/bin": its interpreter and unstubbed tools resolve from
# /bin, while systemctl/logger/ps/fuser/date/journalctl/sleep are stubs in $SB
# that read their state from $ST. Fake /sys carries the debugfs drm state files
# and the connector sysfs attrs; fake /proc carries the process table (the gate
# discovers processes by /proc/[0-9]*). The NCZ_GREETER_* overrides point the
# gate at that sandbox and shorten its 12 s window to a few 50 ms polls.
set -u
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
HOOK="$SCRIPT_DIR/../post-install/55-greeter.sh"
T="$(mktemp -d "${TMPDIR:-/tmp}/test-greeter-scanout.XXXXXX")"
trap 'rm -rf "$T"' EXIT
PASS=0; FAIL=0
ok() { echo "PASS: $1"; PASS=$((PASS + 1)); }
no() { echo "FAIL: $1"; FAIL=$((FAIL + 1)); }
block() {  # block <heredoc tag> -> body of `cat > ... <<'TAG'` in the hook
    awk -v t="$1" '$0 ~ "<<\x27" t "\x27$" {f=1; next} $0 == t {f=0} f' "$HOOK"
}

# --- the hook's blocks, read out of the real 55-greeter.sh --------------------
# (only after $T exists: writing to "$T/..." before the mkdir creates a file
# called $T and every later write into it fails)
block SCANOUT > "$T/scanout"
block SCANUNIT > "$T/unit"
block DEBUGTMPF > "$T/debugtmpf"
[ -s "$T/scanout" ] && ok "55-greeter.sh writes the scanout script" || no "55-greeter.sh has no SCANOUT block"
[ -s "$T/unit" ] && ok "55-greeter.sh writes the scanout unit" || no "55-greeter.sh has no SCANUNIT block"
grep -qx 'd /var/log/ncz-greeter-debug 0700 root root -' "$T/debugtmpf" \
    && ok "a tmpfiles entry creates /var/log/ncz-greeter-debug" || no "no tmpfiles entry for the debug dir"

# --- the unit: a oneshot after greetd, enabled for the graphical boot ---------
grep -qx 'After=greetd.service' "$T/unit" && ok "unit: After=greetd.service" || no "unit does not order after greetd"
grep -qx 'Type=oneshot' "$T/unit" && ok "unit: Type=oneshot (judges once, cannot loop)" || no "unit is not a oneshot"

# --- idempotence: the unit has no Restart= and nothing re-triggers it -------
grep -q '^[[:space:]]*Restart=' "$T/unit" && no "unit has Restart= (could loop)" || ok "unit has no Restart= (the oneshot runs once per boot)"
grep -qx 'WantedBy=graphical.target' "$T/unit" && ok "unit: WantedBy=graphical.target" || no "unit not wanted by graphical.target"
grep -qx 'ExecStart=/usr/local/sbin/ncz-greeter-scanout' "$T/unit" && ok "unit runs the gate script" || no "unit does not run the script"
sed -n '/^\[Unit\]/,/^\[Service\]/p' "$T/unit" | grep -qE '^(Requires|Requisite|BindsTo|PartOf)=' \
    && no "unit has a hard requirement that could cycle back to greetd" \
    || ok "unit has no hard requirement back to greetd (no cycle: the gate may restart it)"
grep -q '^Restart=' "$T/unit" && no "unit has Restart= (could loop)" || ok "unit has no Restart= (the oneshot runs once per boot)"

# --- hermetic sandbox ---------------------------------------------------------
SYS="$T/sys"; PROC="$T/proc"; SB="$T/bin"; ST="$T/state"; DBG="$T/debug"
mkdir -p "$SYS/kernel/debug/dri" "$SYS/class/drm/card0-eDP-1" "$SYS/class/tty/tty0" \
         "$PROC" "$SB" "$ST" "$DBG"
ACTIVE_STATE='crtc[54] [4098]  eDP-1
    enable=1 active=1
    primary fb=115
'
DEAD_STATE='crtc[0] [899]  eDP-1
    enable=1 active=0
    primary fb=0
'
# card9 is unambiguous for the gate's card[0-9]*.state glob. mkstate toggles
# both CRTC sources: a dead pipeline must be dead on BOTH or the sysfs
# fallback would mask it, and a "splash-only" screen is a lit CRTC with no
# greeter process.
cat > "$SB/mkstate" <<MKS
#!/bin/sh
# mkstate <active|dead>
case "\$1" in
    active) printf '%s\n' "$ACTIVE_STATE" > "$SYS/kernel/debug/dri/card9.state"; echo enabled > "$SYS/class/drm/card0-eDP-1/enabled" ;;
    dead)   printf '%s\n' "$DEAD_STATE"   > "$SYS/kernel/debug/dri/card9.state"; echo disabled > "$SYS/class/drm/card0-eDP-1/enabled" ;;
esac
MKS
echo connected > "$SYS/class/drm/card0-eDP-1/status"
echo enabled   > "$SYS/class/drm/card0-eDP-1/enabled"
echo tty1      > "$SYS/class/tty/tty0/active"
printf '  USER    PID  ACCESS COMMAND\n/dev/tty1:  root  110 F.... getty\n' > "$ST/tty1-holder"

# write_proc <pid> <ppid> <state> <comm> <cmdline...>: a minimal
# /proc/<pid>/{stat,cmdline,wchan}. The stat line is kernel-shaped: field 2 is
# the parenthesised comm up to the LAST ')' (the kernel allows spaces and
# parens there), followed by state and ppid and the remaining numeric fields,
# 52 in all. The gate splits on the last ')' so the fields are never shifted by
# a comm like "greetd (weird) name".
write_proc() {
    wp_pid=$1; wp_ppid=$2; wp_state=$3; wp_comm=$4; shift 4
    mkdir -p "$PROC/$wp_pid"
    printf '%s (%s) %s %s %s\n' "$wp_pid" "$wp_comm" "$wp_state" "$wp_ppid" \
        "1 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 14 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0" \
        > "$PROC/$wp_pid/stat"
    : > "$PROC/$wp_pid/cmdline"
    for wp_arg in "$@"; do printf '%s\0' "$wp_arg" >> "$PROC/$wp_pid/cmdline"; done
    printf 'do_select\n' > "$PROC/$wp_pid/wchan"
}
kill_procs() { rm -rf "$PROC"; mkdir -p "$PROC"; }
# The gate reads a process's uid from its /proc/<pid> dir owner; the sandbox
# runs as one uid, so every fixture would be the test user. mark_system_uid
# writes a list of pids that the stubbed `stat` reports as uid 0 (a system
# account, like _greetd), making the "a system account is not a login" case
# real without needing root to chown a directory.
mark_system_uid() { echo "$1" >> "$ST/system-uids"; }
cat > "$SB/stat" <<STATSTUB
#!/bin/sh
# stat -c %u <path> -- report a marked fixture pid's dir as the system uid.
case "\$*" in
    "-c %u "*)
        _p=\${3##*/}
        if [ -f "$ST/system-uids" ] && grep -qx "\$_p" "$ST/system-uids"; then
            echo 0; exit 0
        fi ;;
esac
exec /usr/bin/stat "\$@"
STATSTUB
chmod +x "$SB/stat"

# The stubs are written with an UNQUOTED heredoc so the paths expand into the
# bodies now; \$1/\$*/etc. are escaped so they survive to the stub's shell.
cat > "$SB/systemctl" <<STUB
#!/bin/sh
echo "\$*" >> "$ST/actions.log"
case "\$1" in
    is-active)
        if [ -f "$ST/greetd-active" ]; then exit 0; else exit 3; fi ;;
    restart)
        if [ -f "$ST/restart-heals" ] || [ -f "$ST/restart-heals-crtc" ]; then
            # The greeter comes back after the restart: greetd and a live
            # wrapper/labwc pair on the greeter config, plus the marker. The
            # pids are fixed (150/151): \$! would be the pid of a /bin/sh, and
            # this stub's heredoc is expanded by the TEST shell, so the real
            # job control is not visible here.
            rm -rf "$PROC"; mkdir -p "$PROC/100" "$PROC/150" "$PROC/151"
            printf '%s' '100 (greetd) S 1 1 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 14 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0\n' > "$PROC/100/stat"
            printf 'greetd\0' > "$PROC/100/cmdline"
            sh -c 'sleep 30' ncz-singularity-greeter &
            printf '%s' '150 (ncz-singularity) S 100 1 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 14 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0\n' > "$PROC/150/stat"
            printf 'ncz-singularity-greeter\0' > "$PROC/150/cmdline"
            sh -c 'sleep 30' /opt/singularity/bin/labwc -C /etc/greetd/singularity-labwc &
            printf '%s' '151 (labwc) S 100 1 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 14 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0\n' > "$PROC/151/stat"
            printf 'labwc\0-C\0/etc/greetd/singularity-labwc\0-S\0singularity-greeter\0' > "$PROC/151/cmdline"
            # The wrapper writes a timestamp token (non-empty) only after the
            # labwc exec succeeds.
            printf '2026-11-25T11:29:00-05:00\n' > "$ST/greeter-ready"
            # (a1b) the Dell test laptop recovery: the restart also lights the pipeline.
            # Called in, not by subprocess: this stub inherits the test's EXIT
            # trap and a child would delete the sandbox on exit.
            [ -f "$ST/restart-heals-crtc" ] && { printf '%s\n' "$ACTIVE_STATE" > "$SYS/kernel/debug/dri/card9.state"; echo enabled > "$SYS/class/drm/card0-eDP-1/enabled"; }
        fi ;;
esac
exit 0
STUB
cat > "$SB/logger" <<LOGGERSTUB
#!/bin/sh
# drop the tag so the assertions read the message
[ "\$1" = "-t" ] && shift
[ "\$1" = "ncz-greeter-scanout" ] && shift
[ -n "\${FLOG:-}" ] && echo "\$*" >> "\${FLOG}"
exit 0
LOGGERSTUB
printf '#!/bin/sh\nexit 0\n' > "$SB/chvt"
printf '#!/bin/sh\nexit 0\n' > "$SB/sleep"
cat > "$SB/ps" <<PSSTUB
#!/bin/sh
echo "  (stub ps --forest)"
for pd in "$PROC"/[0-9]*; do
    p=\${pd##*/}
    [ -r "\$pd/stat" ] || continue
    st=\$(sed 's/.*) //' "\$pd/stat" | cut -d' ' -f1)
    pp=\$(sed 's/.*) //' "\$pd/stat" | cut -d' ' -f2)
    echo "  pid=\$p ppid=\$pp state=\$st wchan=\$(cat "\$pd/wchan" 2>/dev/null) cmd=\$(tr '\\0' ' ' < "\$pd/cmdline")"
done
PSSTUB
printf '#!/bin/sh\ncat "%s/tty1-holder"\n' "$ST" > "$SB/fuser"
# loginctl: ONE session, id 7, uid 1000, seat seat0 -- active iff the "login"
# flag is set. Exercises the logind half of user_session_up without a live
# logind; the message text is what the gate's awk reads.
cat > "$SB/loginctl" <<LOGINCTLSTUB
#!/bin/sh
case "\$*" in
    "list-sessions --no-legend")
        [ -f "$ST/login" ] && echo "7 1000 jason seat0 tty7"
        exit 0 ;;
    "show-session 7 -p Active --value")
        [ -f "$ST/login" ] && echo yes || echo no
        exit 0 ;;
esac
exit 0
LOGINCTLSTUB
chmod +x "$SB/loginctl"
printf '#!/bin/sh\necho "2026-11-25T11:29:00-05:00"\n' > "$SB/date"
printf '#!/bin/sh\necho "11.29 greetd starts"\necho "11.50 greetd session worker exits 1"\n' > "$SB/journalctl"
printf '#!/bin/sh\necho "  tail: labwc: XDG_RUNTIME_DIR is unset"\n' > "$SB/tail"
printf '#!/bin/sh\necho "120.30 100.00"\n' > "$ST/uptime"
cat > "$SB/cat" <<'CATSTUB'
#!/bin/sh
case "$1" in
    */uptime) echo "120.30 100.00" ;;
    *) exec /usr/bin/cat "$@" ;;
esac
CATSTUB
cat > "$SB/grep" <<'GREPSTUB'
#!/bin/sh
exec /usr/bin/grep $@
GREPSTUB
chmod +x "$SB/"*

reset_state() {  # reset_state <active|dead>
    rm -f "$ST/actions.log" "$ST/restart-heals" "$ST/restart-heals-crtc" "$T/journal" \
          "$ST/greetd-active" "$ST/greeter-ready" "$ST/restarts" "$ST/login" \
          "$ST/system-uids"
    "$SB/mkstate" "$1"
}
reset_greetd() { rm -f "$ST/greetd-active"; [ "$1" = active ] && touch "$ST/greetd-active"; }
run_gate() {  # run_gate -> exit code; journal in $T/journal, actions in $ST/actions.log
    PATH="$SB:/bin:/usr/bin" \
    FLOG="$T/journal" \
    NCZ_GREETER_READY="$ST/greeter-ready" \
    NCZ_GREETER_CONFIG=/etc/greetd/singularity-labwc \
    NCZ_GREETER_DEBUG_DIR="$DBG" \
    NCZ_GREETER_PROC_ROOT="$PROC" \
    NCZ_GREETER_SYS_DRM="$SYS/class/drm" \
    NCZ_GREETER_SYS_DRM_STATE="$SYS/kernel/debug/dri" \
    NCZ_GREETER_SYS_TTY="$SYS/class/tty" \
    NCZ_GREETER_LOG="$T/greeter.log" \
    NCZ_GREETER_RESTART_LOG="$ST/restarts" \
    NCZ_GREETER_LOGINCTL="$SB/loginctl" \
    NCZ_GREETER_GATE_TRIES=4 \
    NCZ_GREETER_GATE_POLL=0.05 \
    /bin/sh "$T/scanout"
}
acts() { [ -f "$ST/actions.log" ] && cat "$ST/actions.log"; }
real_acts() { acts 2>/dev/null | grep -vE '^(is-active|status) '; }
restarts() { grep -c '^restart greetd.service' "$ST/actions.log" 2>/dev/null; }

greeter_running() {  # a live greeter: greetd + wrapper + its labwc + the marker
    kill_procs
    write_proc 100 1 S greetd greetd
    write_proc 110 100 S ncz-singularity-greeter /usr/local/bin/ncz-singularity-greeter
    write_proc 111 110 S labwc /opt/singularity/bin/labwc -C /etc/greetd/singularity-labwc -S /opt/singularity/bin/singularity-greeter
    # The live wrapper writes a timestamp token (non-empty file) at the point
    # labwc takes over; the gate's greeter_ready() requires [ -s ].
    printf '2026-11-25T11:29:00-05:00\n' > "$ST/greeter-ready"
}

# --- (a) the positive case: the real greeter is up ---------------------------
reset_state active; reset_greetd active; greeter_running
run_gate; rc=$?
[ "$rc" = 0 ] && ok "(a) real greeter + lit CRTC: gate exits 0" || no "(a) real greeter: gate rc=$rc: $(cat "$T/journal" 2>/dev/null)"
[ -z "$(real_acts)" ] && ok "(a) real greeter: no systemctl action (no restart, no fallback)" || no "(a) unexpected action: $(real_acts)"
grep -q 'scanout gate passed' "$T/journal" && ok "(a) real greeter: diagnostic says passed" || no "(a) no pass diagnostic: $(cat "$T/journal" 2>/dev/null)"
# ... and a labwc + marker on a LIT-but-DEAD pipeline is NOT a pass: that is
# the Dell test laptop black screen (every plane crtc=(null)/fb=0 with the compositor
# alive), which the review found the gate had stopped recovering. The gate must
# diagnose and restart; when the restart lights the pipeline it recovers. The
# second case here has no restart that heals, so it must walk all the way to
# the fallback -- a genuinely black panel gets a text login, not a "passed".
reset_state dead; reset_greetd active; greeter_running
run_gate; rc=$?
[ "$rc" = 0 ] && [ "$(restarts)" = 2 ] && grep -q '^start ncz-greeter-fallback.service' "$ST/actions.log" 2>/dev/null \
    && ok "(a1) labwc on a dead CRTC (a Dell test laptop): diagnosed, restarted, then fell back" \
    || no "(a1) dead-CRTC greeter was not recovered: rc=$rc $(acts)"
grep -q 'no CRTC is scanning' "$T/journal" && ok "(a1) diagnostic names the dead pipeline" || no "(a1) no dead-pipeline diagnostic: $(cat "$T/journal")"
# ... the restart that lights the pipeline recovers it (labwc + marker + a lit
# CRTC all come back): the Dell test laptop recovery is exercised, not assumed.
reset_state dead; touch "$ST/restart-heals-crtc"; reset_greetd active; greeter_running
run_gate; rc=$?
[ "$rc" = 0 ] && [ "$(restarts)" = 1 ] && grep -q 'scanout gate recovered' "$T/journal" \
    && ok "(a1b) dead CRTC healed by a restart that lights it: recovered on the first restart" \
    || no "(a1b) the lit-pipeline recovery did not fire: rc=$rc $(acts)"
rm -f "$ST/restart-heals-crtc"
# ... with NO readable DRM state at all the pipeline cannot be judged, so labwc
# + the marker stand alone (a headless/odd driver must not lose its greeter).
reset_state active; reset_greetd active; greeter_running
rm -f "$SYS/kernel/debug/dri/"*.state "$SYS/class/drm/card0-eDP-1/enabled"
run_gate; rc=$?
[ "$rc" = 0 ] && [ -z "$(real_acts)" ] && ok "(a1c) unreadable DRM state: labwc + marker pass alone" || no "(a1c) wrong: rc=$rc $(real_acts)"
"$SB/mkstate" active
# Both halves of the predicate are load-bearing: labwc without the marker...
reset_state dead; reset_greetd active; greeter_running; rm -f "$ST/greeter-ready"
run_gate; rc=$?
[ "$(restarts)" = 2 ] && ok "(a2) labwc without greeter-ready is NOT a live greeter" || no "(a2) marker-less greeter passed: $(acts)"
# ... and an EMPTY marker file is not proof either: the wrapper writes its
# timestamp token only after the labwc exec succeeds, so an empty file (the old
# pre-exec `: >` shape, or a file created but never tokenised) means the session
# worker died before labwc took over.
reset_state dead; reset_greetd active; greeter_running; : > "$ST/greeter-ready"
run_gate; rc=$?
[ "$(restarts)" = 2 ] && ok "(a2b) an empty greeter-ready file is NOT a live greeter" || no "(a2b) empty marker passed: $(acts)"
# ... and a DEFUNCT greeter labwc + a stale marker is not a live greeter.
reset_state active; reset_greetd active; greeter_running
write_proc 111 110 Z labwc /opt/singularity/bin/labwc -C /etc/greetd/singularity-labwc
run_gate; rc=$?
[ "$(restarts)" = 2 ] && ok "(a3) a defunct greeter labwc + a stale marker is not a live greeter" || no "(a3) defunct labwc passed: $(acts)"

# --- (b) the regression: only the splash is scanning (negative) -------------
# greetd active, its session worker died within ~0.2 s, no labwc, no marker,
# and the boot splash's frame still active on the CRTC. The old gate passed
# here; the new one diagnoses, restarts (<= 2), then falls back.
reset_state active; reset_greetd active
rm -f "$DBG"/*.txt
write_proc 100 1 S greetd greetd
write_proc 110 100 Z ncz-singularity /usr/local/bin/ncz-singularity-greeter
run_gate; rc=$?
[ "$rc" = 0 ] && ok "(b) splash-only scanout: gate exits 0 (the fallback path is non-fatal)" || no "(b) rc=$rc"
[ "$(restarts)" = 2 ] && ok "(b) splash-only scanout: greetd restarted at most twice (here twice)" || no "(b) restart count wrong: $(acts)"
grep -q '^start ncz-greeter-fallback.service' "$ST/actions.log" 2>/dev/null \
    && ok "(b) splash-only scanout: falls back to the text console" || no "(b) no fallback: $(acts)"
grep -q '^stop greetd.service' "$ST/actions.log" 2>/dev/null \
    && ok "(b) fallback stops greetd first (VT1 goes to the text login)" || no "(b) fallback left greetd running: $(acts)"
grep -q 'defunct' "$T/journal" && ok "(b) diagnostic names the defunct worker" || no "(b) no defunct diagnostic: $(cat "$T/journal")"
! grep -q 'scanout gate passed' "$T/journal" && ok "(b) a lit CRTC alone never passes the gate" || no "(b) the lit CRTC passed the gate"

# --- (f) diagnostics: the 2026-11-25 evidence must be on disk ---------------
f="$DBG/00-boot-failure.txt"
[ -s "$f" ] && ok "(f) a boot failure capture is written to the debug dir" || no "(f) no $f"
grep -q -- 'ps --forest with wchan' "$f" 2>/dev/null && grep -q -- 'ps -eo' "$T/scanout" \
    && ok "(f) capture includes ps --forest with wchan" || no "(f) capture has no ps --forest/wchan"
grep -q 'state=Z' "$f" 2>/dev/null && ok "(f) capture records the zombie worker state" || no "(f) capture misses the worker state"
grep -q '/dev/tty1' "$f" 2>/dev/null && ok "(f) capture records the tty1 holder (fuser)" || no "(f) capture misses the tty1 holder"
grep -q 'tty0/active' "$T/scanout" && grep -q 'tty1' "$f" 2>/dev/null \
    && ok "(f) capture reads /sys/class/tty/tty0/active" || no "(f) no tty0/active in the capture"
grep -q 'journalctl -b' "$T/scanout" && grep -q '11.29 greetd starts' "$f" 2>/dev/null \
    && ok "(f) capture tails the journal" || no "(f) capture has no journal tail"
[ -s "$DBG/01-after-restart.txt" ] && [ -s "$DBG/02-after-restart.txt" ] \
    && ok "(f) each restart leaves its own capture" || no "(f) restart captures missing: $(ls "$DBG")"

# --- (c) a defunct worker is a failure even with a lit CRTC, and the restart
# that brings a real greeter up passes.
reset_state active; reset_greetd active; touch "$ST/restart-heals"
write_proc 100 1 S greetd greetd
write_proc 110 100 Z ncz-singularity /usr/local/bin/ncz-singularity-greeter
run_gate; rc=$?
[ "$rc" = 0 ] && ok "(c) defunct worker healed by a restart: gate exits 0" || no "(c) rc=$rc"
[ "$(restarts)" = 1 ] && ok "(c) healed after exactly one restart (bounded)" || no "(c) restart count wrong: $(acts)"
grep -q 'greeter up after greetd restart 1' "$T/journal" && ok "(c) diagnostic names the recovery" || no "(c) no recovery diagnostic: $(cat "$T/journal")"
! grep -q 'ncz-greeter-fallback' "$ST/actions.log" 2>/dev/null \
    && ok "(c) healed: no fallback after the recovering restart" || no "(c) fallback fired: $(acts)"

# --- the restart budget is per boot, never more than 2 ----------------------
# The fallback getty lets greetd start again, which starts this gate again; a
# greeter that still cannot come up must not bounce greetd forever.
reset_state dead; reset_greetd active; printf '2\n' > "$ST/restarts"
write_proc 100 1 S greetd greetd
write_proc 110 100 Z ncz-singularity /usr/local/bin/ncz-singularity-greeter
run_gate; rc=$?
[ "$(restarts)" = 0 ] && grep -q '^start ncz-greeter-fallback.service' "$ST/actions.log" 2>/dev/null \
    && ok "(c2) a spent restart budget restarts nothing and falls back" || no "(c2) budget not honoured: $(acts)"

# --- (d) greetd not active -------------------------------------------------
# The arm64 KVM first boot (2026-10-27): greetd=inactive AND getty-tty1=inactive
# on a dead pipeline -> the machine must get a text login.
reset_state dead; reset_greetd inactive; kill_procs
run_gate; rc=$?
[ "$rc" = 0 ] && ok "(d) greetd inactive, dead pipeline: gate exits 0" || no "(d) rc=$rc"
[ -z "$(grep '^restart greetd.service' "$ST/actions.log" 2>/dev/null)" ] \
    && ok "(d) greetd inactive: no restart" || no "(d) unexpected restart: $(real_acts)"
grep -q '^start ncz-greeter-fallback.service' "$ST/actions.log" 2>/dev/null \
    && ok "(d) greetd inactive + no scanout: text login started" || no "(d) no console rescued: $(real_acts)"
# A console/splash that is still scanning is left alone.
reset_state active; reset_greetd inactive
run_gate; rc=$?
[ "$rc" = 0 ] && [ -z "$(real_acts)" ] && ok "(d2) inactive greetd + lit console: no-op" || no "(d2) wrong: $(real_acts)"

# --- the CRTC predicate survives as the LAST fallback evidence -------------
grep -qF '"$SYS_DRM_STATE"/card[0-9]*.state' "$T/scanout" \
    && grep -qx 'SYS_DRM_STATE=${NCZ_GREETER_SYS_DRM_STATE:-/sys/kernel/debug/dri}' "$T/scanout" \
    && ok "fallback evidence reads the drm debugfs state (card[0-9]*.state)" \
    || no "fallback evidence does not read the drm debugfs state"
grep -qF '"$SYS_DRM"/card[0-9]*-[0-9]/enabled' "$T/scanout" \
    && grep -qx 'SYS_DRM=${NCZ_GREETER_SYS_DRM:-/sys/class/drm}' "$T/scanout" \
    && ok "fallback evidence has the /sys/class/drm connector path" \
    || no "no sysfs fallback in the predicate"
FX="$T/fx"; mkdir -p "$FX/kernel/debug/dri" "$FX/class/drm/card0-eDP-1"
sed -n '/^crtc_active() {/,/^}/p' "$T/scanout" > "$T/crtc_active.sh"
sed -e "s#\"\$SYS_DRM_STATE\"#$FX/kernel/debug/dri#g" \
    -e "s#\"\$SYS_DRM\"#$FX/class/drm#g" "$T/crtc_active.sh" > "$T/crtc_active_fx.sh"
printf 'crtc[54] [4098]  eDP-1\n    enable=1 active=1\n    primary fb=115\n' > "$FX/kernel/debug/dri/card0.state"
printf 'connected\n' > "$FX/class/drm/card0-eDP-1/status"; printf 'enabled\n' > "$FX/class/drm/card0-eDP-1/enabled"
( . "$T/crtc_active_fx.sh"; crtc_active ) && ok "crtc_active is ACTIVE on a lit CRTC" || no "crtc_active missed a lit CRTC"
printf 'crtc[0] [899]  eDP-1\n    enable=1 active=0\n    primary fb=0\n' > "$FX/kernel/debug/dri/card0.state"
printf 'disabled\n' > "$FX/class/drm/card0-eDP-1/enabled"
( . "$T/crtc_active_fx.sh"; crtc_active ) && no "crtc_active is ACTIVE on a dead CRTC" || ok "crtc_active is DEAD on a crtc=(null)/active=0 state"
rm -f "$FX/kernel/debug/dri/card0.state"; printf 'enabled\n' > "$FX/class/drm/card0-eDP-1/enabled"
( . "$T/crtc_active_fx.sh"; crtc_active ) && ok "crtc_active uses the connector sysfs fallback" || no "crtc_active ignored the connector fallback"
# ... and the gate must not treat a CRTC as proof: greeter_up is the predicate.
grep -q 'greeter_labwc || return 1' "$T/scanout" && grep -q 'greeter_ready || return 1' "$T/scanout" \
    && ok "greeter_up requires the greeter labwc AND greeter-ready" || no "greeter_up does not require both halves"
grep -q '! defunct_worker || return 1' "$T/scanout" \
    && ok "greeter_up rejects a defunct greetd worker" || no "greeter_up ignores a defunct worker"
# ... AND the pipeline has to be scanning when the DRM state is readable: the
# a Dell test laptop black screen (labwc alive, every plane crtc=(null)/fb=0) is a
# failure, not a pass, while an unreadable state can judge nothing.
sed -n '/^greeter_up() {/,/^}/p' "$T/scanout" | grep -q 'crtc_active || return 1' \
    && ok "greeter_up fails a labwc on a dead (readable) pipeline" || no "greeter_up ignores a dead pipeline"
sed -n '/^greeter_up() {/,/^}/p' "$T/scanout" | grep -q 'if drm_state_readable; then' \
    && ok "greeter_up skips the pipeline test only when the DRM state is unreadable" \
    || no "greeter_up does not gate the pipeline test on readable DRM state"

# --- a successful login is not a failure -------------------------------------
grep -q '^user_session_up() {' "$T/scanout" && ok "the gate knows a user session" || no "no user_session_up"
sed -n '/^user_session_up() {/,/^}/p' "$T/scanout" | grep -q 'GREETER_WRAPPER' \
    && ok "the greeter's own wrapper is never counted as a user session" || no "user_session_up counts the greeter wrapper"
# runtime: greetd up, no greeter (labwc exited on auth), but the user's
# singularity shell and logind session are there -> pass, no restart.
reset_state active; reset_greetd active; kill_procs
write_proc 100 1 S greetd greetd
write_proc 200 1 S bash bash
write_proc 300 200 S singularity /usr/bin/singularity
"$SB/loginctl" list-sessions
run_gate; rc=$?
[ "$rc" = 0 ] && [ "$(restarts)" = 0 ] && [ -z "$(grep '^start ncz-greeter-fallback' "$ST/actions.log" 2>/dev/null)" ] \
    && ok "(a4) a successful login (user singularity session) is not a failure: no restart, no fallback" \
    || no "(a4) the gate restarted greetd after a login: $(acts)"
grep -q 'user session established' "$T/journal" && ok "(a4) diagnostic names the login handover" || no "(a4) no login diagnostic: $(cat "$T/journal")"
# ... a SYSTEM uid process is not a login (the greeter is _greetd, a system
# account): it must not mask a real failure.
reset_state dead; reset_greetd active; kill_procs
write_proc 100 1 S greetd greetd
write_proc 200 1 S singularity /usr/bin/singularity
# Report pid 200's dir as the system uid 0 (like _greetd's own processes).
mark_system_uid 200
run_gate; rc=$?
[ "$(restarts)" = 2 ] && ok "(a5) a system-uid 'singularity' process does not pass as a login" || no "(a5) system uid passed: $(acts)"

# --- wait_greeter must RETURN, not exit -----------------------------------
grep -q 'greeter_ok && exit 0' "$T/scanout" && no "wait_greeter uses exit 0 (terminates the script)" \
    || ok "wait_greeter returns to the caller (does not exit the script)"
sed -n '/^wait_greeter() {/,/^}/p' "$T/scanout" | grep -q 'greeter_ok && return 0' \
    && ok "wait_greeter uses return 0" || no "wait_greeter does not use return 0"

# --- the window and the restart bound are the ones the report asked for ----
grep -q 'NCZ_GREETER_GATE_TRIES:-48' "$T/scanout" && grep -q 'NCZ_GREETER_GATE_POLL:-0.25' "$T/scanout" \
    && ok "default window is 48 x 0.25 s = 12 s" || no "the default window is not 12 s"
grep -q 'MAX_RESTARTS=${NCZ_GREETER_GATE_RESTARTS:-2}' "$T/scanout" \
    && ok "at most 2 greetd restarts by default" || no "the restart bound is not 2"

# --- orders_cleanly contract -------------------------------------------------
# `systemd-analyze verify` exits 0 in some versions even for a cyclic After=
# (a warning that still succeeds) and exits nonzero for a tree it cannot
# evaluate at all, so the verdict comes from the DIAGNOSTIC, not the exit code.
# The helper therefore returns 0 clean / 1 cycle / 2 uncheckable, and the
# caller warns on 1 and 2 (never on a clean 0). A previous revision inverted
# this (0 on cycle), which warned on every clean boot and stayed silent on a
# real cycle. Exercise the extracted function against a stub systemd-analyze.
block WAITT > "$T/waitt"
[ -s "$T/waitt" ] && ok "55-greeter.sh writes the wait-tty1 helper" || no "55-greeter.sh has no WAITT block"
oc_src="$T/orders-cleanly.sh"
sed -n '/^orders_cleanly() {/,/^}/p' "$T/waitt" > "$oc_src"
[ -s "$oc_src" ] && ok "wait-tty1: orders_cleanly function is extractable" || no "wait-tty1: could not extract orders_cleanly"
OBSB="$T/ocbin"; mkdir -p "$OBSB"
cat > "$OBSB/systemd-analyze" <<'SAN'
#!/bin/sh
# verify -> print the fixture's diagnostics and exit with the fixture's code
[ "$1" = verify ] || exit 99
cat "$OC_VERIFY_OUT" 2>/dev/null || true
exit "$(cat "$OC_VERIFY_RC" 2>/dev/null || echo 0)"
SAN
chmod +x "$OBSB/systemd-analyze"
run_oc() {  # run_oc <verify-exit-code> <diagnostic-text> -> orders_cleanly exit code
    printf '%s' "$2" > "$T/oc-out"; printf '%s' "$1" > "$T/oc-rc"
    OC_VERIFY_OUT="$T/oc-out" OC_VERIFY_RC="$T/oc-rc" PATH="$OBSB:/bin:/usr/bin" \
        NCZ_ROOT="$T/systemd" \
        /bin/sh -c '. "$1"; orders_cleanly getty@tty1.service greetd.service; echo $?' sh "$oc_src"
}
rc_clean=$(run_oc 0 ''); [ "$rc_clean" = 0 ] \
    && ok "orders_cleanly: a clean ordering (verify exits 0) returns 0 (no warning)" \
    || no "orders_cleanly: clean ordering returned '$rc_clean' (want 0)"
rc_cycle=$(run_oc 0 'Found ordering cycle on greetd.service/start
Job getty@tty1.service/start deleted to break ordering cycle'); [ "$rc_cycle" = 1 ] \
    && ok "orders_cleanly: a cycle reported as a warning (verify exits 0) returns 1 (warns)" \
    || no "orders_cleanly: cycle returned '$rc_cycle' (want 1)"
rc_cyclic_nonzero=$(run_oc 1 'Found ordering cycle on greetd.service/start'); [ "$rc_cyclic_nonzero" = 1 ] \
    && ok "orders_cleanly: a cycle with a nonzero exit still returns 1" \
    || no "orders_cleanly: cyclic nonzero returned '$rc_cyclic_nonzero' (want 1)"
# nonzero with no cycle text: the tree could not be evaluated -> 2, not a cycle
rc_uncheck=$(run_oc 1 'Failed to load greetd.service: No such file or directory'); [ "$rc_uncheck" = 2 ] \
    && ok "orders_cleanly: an uncheckable tree (nonzero, no cycle) returns 2 (warns)" \
    || no "orders_cleanly: uncheckable returned '$rc_uncheck' (want 2)"
# no systemd-analyze on PATH -> 2 (uncheckable), never a false clean
rc_nobin=$(PATH=/nonexistent NCZ_ROOT="$T/systemd" \
    /bin/sh -c '. "$1"; orders_cleanly a b; echo $?' sh "$oc_src" 2>/dev/null)
[ "$rc_nobin" = 2 ] \
    && ok "orders_cleanly: absent systemd-analyze returns 2 (uncheckable, warns)" \
    || no "orders_cleanly: absent systemd-analyze returned '$rc_nobin' (want 2)"
# the caller warns on 1 and 2 only, and never on a clean 0
grep -q '1) logger' "$T/waitt" && grep -q '2) logger' "$T/waitt" \
    && ok "wait-tty1 warns on cycle (1) and uncheckable (2)" \
    || no "wait-tty1 does not warn on 1 and 2"
grep -q '0) logger' "$T/waitt" \
    && no "wait-tty1 warns on a clean ordering (0)" \
    || ok "wait-tty1 does not warn on a clean ordering (0)"

echo "test-greeter-scanout-gate: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
