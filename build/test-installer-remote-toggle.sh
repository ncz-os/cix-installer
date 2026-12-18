#!/usr/bin/env bash
# Unit/shell tests for the single installer remote-access toggle
# (ncz_remote_access): one switch that enables/disables SSH into the live
# installer AND the diagnostic telnet, and forces the installed system's SSH
# choice off. Default = current behaviour (both on, LAN only).
#
# Covers:
#   * the canonical parser is byte-identical in diag-console.sh, sshd-watcher.sh
#     and late.sh (no drift between live installer and installed system)
#   * parameter parsing in both states, synonym sets, last-token-wins,
#     invalid values, and the cmdline > record > preseed > on precedence
#   * stop_remote_access only ever signals validated numeric pids (an empty or
#     malformed pidof/pidfile result can never become a bare `kill`)
#   * remote_access_tick is the single enforcement point (off stops, on starts;
#     the value the respawn loop already read is honoured)
#   * sshd-watcher's ncz_ra_off agrees with the parser in both states
#   * late.sh's generated /etc/ncz/remote-access.conf in both states, including
#     "explicit ncz_ssh= on the cmdline still wins over the toggle"
#   * component-selector.sh asks the toggle in the interactive flow, records the
#     answer, folds a preseed/cmdline value without a dialog, and unticks SSH in
#     the per-service screen when the toggle is off
set -u
ROOT=$(cd "$(dirname "$0")/.." && pwd)
export TMPDIR="${TMPDIR:-$ROOT/.tmp}"
mkdir -p "$TMPDIR"
W=$(mktemp -d "$TMPDIR/ira-test.XXXXXX")
trap 'rm -rf "$W"' EXIT
pass=0; fail=0
ok()  { printf 'ok   %s\n' "$1"; pass=$((pass+1)); }
bad() { printf 'FAIL %s\n' "$1"; fail=$((fail+1)); }
chk() { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1 (got [$2], want [$3])"; fi; }

DIAG="$ROOT/preseed/diag-console.sh"
WATCH="$ROOT/preseed/sshd-watcher.sh"
LATE="$ROOT/preseed/late.sh"
SEL="$ROOT/preseed/component-selector.sh"

# ---- extract a shell function verbatim (python, robust to nested braces) ----
extract_fn() { # file function
    python3 - "$1" "$2" <<'PY'
import re, sys
text = open(sys.argv[1]).read()
name = re.escape(sys.argv[2])
m = re.search(r'^' + name + r'\(\) \{\n.*?^\}\n', text, re.S | re.M)
if not m:
    sys.exit("function %s not found in %s" % (sys.argv[2], sys.argv[1]))
sys.stdout.write(m.group(0))
PY
}

# ---- 1. canonical parser is identical across the three scripts --------------
extract_fn "$DIAG" ncz_remote_access_state > "$W/fn.diag"
extract_fn "$WATCH" ncz_remote_access_state > "$W/fn.watch"
extract_fn "$LATE" ncz_remote_access_state > "$W/fn.late"
if cmp -s "$W/fn.diag" "$W/fn.watch" && cmp -s "$W/fn.diag" "$W/fn.late"; then
    ok "canonical ncz_remote_access_state parser is byte-identical in diag/watcher/late"
else
    bad "canonical parser drifted between diag-console.sh / sshd-watcher.sh / late.sh"
fi

# ---- parser sandbox: source the canonical function with test seams ----------
# A fake debconf-get on PATH answers from $FDB/pre/<key>; the seams point the
# cmdline and record files into the sandbox so nothing touches the host.
mkdir -p "$W/bin" "$W/pre"
cat > "$W/bin/debconf-get" <<EOF
#!/bin/sh
cat "$W/pre/\$1" 2>/dev/null
EOF
chmod +x "$W/bin/debconf-get"
cp "$W/fn.diag" "$W/parser.sh"
cat >> "$W/parser.sh" <<'EOF'
ncz_remote_access_state
EOF

parse() { # name cmdline state tmp preseed want
    local name=$1 cmd=$2 state=$3 tmp=$4 pre=$5 want=$6
    printf '%s\n' "$cmd" > "$W/cmdline"
    rm -f "$W/state" "$W/tmp" "$W/pre/ncz_remote_access"
    [ "$state" = "-" ] || printf '%s\n' "$state" > "$W/state"
    [ "$tmp" = "-" ] || printf '%s\n' "$tmp" > "$W/tmp"
    [ "$pre" = "-" ] || printf '%s\n' "$pre" > "$W/pre/ncz_remote_access"
    local got
    got=$(PATH="$W/bin:$PATH" NCZ_CMDLINE="$W/cmdline" \
          NCZ_RA_STATE_FILE="$W/state" NCZ_RA_TMP_FILE="$W/tmp" \
          sh "$W/parser.sh")
    chk "parse: $name" "$got" "$want"
}

# ---- 2. parsing in both states + precedence ---------------------------------
parse "no input defaults on"            "quiet"                          -    -    -    on
parse "cmdline off"                     "ncz_remote_access=off"          -    -    -    off
parse "cmdline on"                      "ncz_remote_access=on"           -    -    -    on
parse "cmdline 0 -> off"                "ncz_remote_access=0"            -    -    -    off
parse "cmdline no -> off"               "ncz_remote_access=no"           -    -    -    off
parse "cmdline false -> off"            "ncz_remote_access=false"        -    -    -    off
parse "cmdline disable -> off"          "ncz_remote_access=disable"      -    -    -    off
parse "cmdline disabled -> off"         "ncz_remote_access=disabled"     -    -    -    off
parse "cmdline 1 -> on"                 "ncz_remote_access=1"            -    -    -    on
parse "cmdline yes -> on"               "ncz_remote_access=yes"          -    -    -    on
parse "cmdline true -> on"              "ncz_remote_access=true"         -    -    -    on
parse "cmdline enable -> on"            "ncz_remote_access=enable"       -    -    -    on
parse "cmdline enabled -> on"           "ncz_remote_access=enabled"      -    -    -    on
parse "last valid token wins (on off)"  "ncz_remote_access=on ncz_remote_access=off" - - - off
parse "last valid token wins (off on)"  "ncz_remote_access=off ncz_remote_access=on" - - - on
parse "invalid cmdline ignored -> on"   "ncz_remote_access=maybe"        -    -    -    on
parse "invalid cmdline falls to record" "ncz_remote_access=maybe"        off  -    -    off
parse "record state off"                "quiet"                          off  -    -    off
parse "record tmp off"                  "quiet"                          -    off  -    off
parse "state record beats tmp"          "quiet"                          on   off  -    on
parse "invalid record ignored -> on"    "quiet"                          junk -    -    on
parse "preseed off"                     "quiet"                          -    -    off  off
parse "cmdline beats record+preseed"    "ncz_remote_access=on"           off  -    off  on
parse "record beats preseed"            "quiet"                          off  -    on   off
parse "cmdline off beats record on"     "ncz_remote_access=off"          on   -    -    off

# ---- 3. stop_remote_access pid safety ---------------------------------------
extract_fn "$DIAG" stop_remote_access > "$W/stop.sh"
mkdir -p "$W/run" "$W/kbin"
cat > "$W/kbin/kill" <<EOF
#!/bin/sh
printf 'KILL[%s]\n' "\$*" >> "$W/killlog"
exit 0
EOF
chmod +x "$W/kbin/kill"
# pidof stub: prints whatever $W/pidof.out holds (may be empty / garbage)
cat > "$W/kbin/pidof" <<EOF
#!/bin/sh
cat "$W/pidof.out" 2>/dev/null
EOF
chmod +x "$W/kbin/pidof"

run_stop() { # name pidof-output pidfile-content
    local name=$1 pout=$2 pfile=$3
    printf '%s' "$pout" > "$W/pidof.out"
    rm -f "$W/killlog" "$W/run/telnetd.pid" "$W/run/httpd.pid" "$W/run/sshd.pid"
    [ "$pfile" = "-" ] || printf '%s\n' "$pfile" > "$W/run/sshd.pid"
    PATH="$W/kbin:$PATH" RUN="$W/run" sh -c ". '$W/stop.sh'; stop_remote_access"
    # every kill invocation must carry at least one argument and only decimals
    if [ -f "$W/killlog" ]; then
        if grep -q 'KILL\[\]' "$W/killlog"; then
            bad "stop: $name (bare kill with no arguments)"
        elif grep -qvE '^KILL\[[0-9 ]+\]$' "$W/killlog"; then
            bad "stop: $name (non-numeric pid passed to kill: $(tr '\n' ';' < "$W/killlog"))"
        else
            ok "stop: $name"
        fi
    else
        ok "stop: $name (no kill issued)"
    fi
}
run_stop "empty pidof, no pidfile -> no kill"      ""        "-"
run_stop "empty pidof, empty pidfile -> no kill"   ""        ""
run_stop "pidof multiple pids all killed"          "123 456" "-"
run_stop "pidof garbage skipped"                   "abc"     "-"
run_stop "pidof mixed valid+garbage"               "123 abc" "-"
run_stop "non-numeric pidfile skipped"             ""        "not-a-pid"
run_stop "numeric pidfile killed"                  ""        "789"
run_stop "pidfile and pidof both numeric"          "123"     "789"
# explicit: with empty pidof AND empty pidfile, kill must never be called at all
printf '' > "$W/pidof.out"; rm -f "$W/killlog" "$W/run/sshd.pid"
PATH="$W/kbin:$PATH" RUN="$W/run" sh -c ". '$W/stop.sh'; stop_remote_access"
chk "stop: empty inputs issue zero kill calls" "$([ -f "$W/killlog" ] && wc -l < "$W/killlog" || echo 0)" "0"

# ---- 4. remote_access_tick is the single enforcement point ------------------
extract_fn "$DIAG" remote_access_tick > "$W/tick.sh"
cat > "$W/tickrun.sh" <<EOF
. "$W/tick.sh"
ncz_remote_access_state() { cat "$W/tickstate"; }
start_telnetd() { echo telnetd >> "$W/tickcalls"; }
start_httpd()   { echo httpd   >> "$W/tickcalls"; }
start_sshd()    { echo sshd    >> "$W/tickcalls"; }
stop_remote_access() { echo stop >> "$W/tickcalls"; }
remote_access_tick "\$1"
EOF
tick() { # name state arg want-calls
    local name=$1 state=$2 arg=$3 want=$4
    printf '%s' "$state" > "$W/tickstate"
    rm -f "$W/tickcalls"
    sh "$W/tickrun.sh" "$arg"
    chk "tick: $name" "$(tr '\n' ',' < "$W/tickcalls" 2>/dev/null)" "$want"
}
tick "off stops, never starts"        off ""  "stop,"
tick "on starts all three, no stop"   on  ""  "telnetd,httpd,sshd,"
tick "passed off honoured over state" on  off "stop,"
tick "passed on honoured over state"  off on  "telnetd,httpd,sshd,"
# the start_* helpers must NOT carry their own redundant toggle guard
if grep -q 'ra_state\|ncz_remote_access_state' <(extract_fn "$DIAG" start_sshd); then
    bad "start_sshd still has a redundant toggle guard"
else
    ok "start_sshd has no redundant toggle guard (tick is the single source)"
fi

# ---- 5. sshd-watcher ncz_ra_off agrees with the parser ----------------------
extract_fn "$WATCH" ncz_ra_off > "$W/off.sh"
cat "$W/fn.watch" "$W/off.sh" > "$W/watchfn.sh"
cat >> "$W/watchfn.sh" <<'EOF'
if ncz_ra_off; then echo off; else echo on; fi
EOF
watch_state() { # name cmdline state tmp preseed want
    local name=$1 cmd=$2 state=$3 tmp=$4 pre=$5 want=$6
    printf '%s\n' "$cmd" > "$W/cmdline"
    rm -f "$W/state" "$W/tmp" "$W/pre/ncz_remote_access"
    [ "$state" = "-" ] || printf '%s\n' "$state" > "$W/state"
    [ "$tmp" = "-" ] || printf '%s\n' "$tmp" > "$W/tmp"
    [ "$pre" = "-" ] || printf '%s\n' "$pre" > "$W/pre/ncz_remote_access"
    local got
    got=$(PATH="$W/bin:$PATH" NCZ_CMDLINE="$W/cmdline" \
          NCZ_RA_STATE_FILE="$W/state" NCZ_RA_TMP_FILE="$W/tmp" \
          sh "$W/watchfn.sh")
    chk "watcher: $name" "$got" "$want"
}
watch_state "no input -> not off"        "quiet"                 -   -   -   on
watch_state "cmdline off -> off"         "ncz_remote_access=off" -   -   -   off
watch_state "cmdline on -> not off"      "ncz_remote_access=on"  -   -   -   on
watch_state "record off -> off"          "quiet"                 off -   -   off
watch_state "preseed off -> off"         "quiet"                 -   -   off off
watch_state "cmdline on beats record off" "ncz_remote_access=on" off -   -   on
watch_state "last token wins"            "ncz_remote_access=off ncz_remote_access=on" - - - on

# ---- 6. late.sh generated conf in both states -------------------------------
# Extract the remote-access persistence block (defaults -> "remote access
# persisted") and run it with /proc/cmdline, /target and the per-service record
# paths redirected into the sandbox; the toggle's own record/cmdline paths use
# the NCZ_* seams. Mirrors build/test-remote-access-select.sh.
awk '/^_ncz_telnet=on _ncz_ssh=on _ncz_failsafe=on$/,/remote access persisted/' "$LATE" > "$W/late.block"
mkdir -p "$W/fake"
cat > "$W/fake/debconf-get" <<EOF
#!/bin/sh
cat "$W/pre/\$1" 2>/dev/null
EOF
chmod +x "$W/fake/debconf-get"
late() { # name cmdline perkey-record toggle-state toggle-tmp toggle-pre want-ssh
    local name=$1 cmd=$2 rec=$3 tstate=$4 ttmp=$5 tpre=$6 want=$7
    local d="$W/late.$name"; mkdir -p "$d/etc/ncz"
    printf '%s\n' "$cmd" > "$d/cmdline"
    rm -f "$W/pre/ncz_remote_access" "$W/pre/ncz_ssh" "$d/rec" "$d/tstate" "$d/ttmp"
    [ "$rec" = "-" ]    || printf '%s\n' "$rec" > "$d/rec"
    [ "$tstate" = "-" ] || printf '%s\n' "$tstate" > "$d/tstate"
    [ "$ttmp" = "-" ]   || printf '%s\n' "$ttmp" > "$d/ttmp"
    [ "$tpre" = "-" ]   || printf '%s\n' "$tpre" > "$W/pre/ncz_remote_access"
    sed -e "s#/proc/cmdline#$d/cmdline#g" \
        -e "s#/target/#$d/#g" \
        -e "s#/var/lib/ncz-components/REMOTE_ACCESS#$d/rec#g" \
        -e "s#/tmp/ncz-remote-access#$d/none#g" \
        "$W/late.block" > "$d/late.sh"
    PATH="$W/fake:$PATH" NCZ_CMDLINE="$d/cmdline" \
        NCZ_RA_STATE_FILE="$d/tstate" NCZ_RA_TMP_FILE="$d/ttmp" \
        bash "$d/late.sh" > "$d/log" 2>&1
    local got
    got=$(sed -n 's/^ssh=//p' "$d/etc/ncz/remote-access.conf" 2>/dev/null)
    chk "late conf: $name" "$got" "$want"
}
late "default-all-on"            "quiet"                 -          -   -   -   on
late "toggle-off-via-cmdline"    "ncz_remote_access=off" -          -   -   -   off
late "toggle-off-via-record"     "quiet"                 -          off -   -   off
late "toggle-off-via-tmp"        "quiet"                 -          -   off -   off
late "toggle-off-via-preseed"    "quiet"                 -          -   -   off off
late "explicit-ncz-ssh-on-wins"  "ncz_remote_access=off ncz_ssh=on" - - - - on
late "explicit-ncz-ssh-off"      "ncz_ssh=off"           -          -   -   -   off
late "toggle-on-changes-nothing" "ncz_remote_access=on"  -          -   -   -   on
late "invalid-toggle-on"         "ncz_remote_access=maybe" -        -   -   -   on
late "per-service-record-ssh-off" "quiet"                "ssh=off"  -   -   -   off
# telnet/failsafe are NOT governed by the installer toggle (installed-system
# per-service choice); only SSH follows it.
late "toggle-off-leaves-telnet-on" "ncz_remote_access=off" - - - - off
d="$W/late.toggle-off-leaves-telnet-on"
chk "late conf: toggle off keeps telnet=on" "$(sed -n 's/^telnet=//p' "$d/etc/ncz/remote-access.conf")" "on"
chk "late conf: toggle off keeps failsafe=on" "$(sed -n 's/^failsafe=//p' "$d/etc/ncz/remote-access.conf")" "on"

# ---- 7. component-selector.sh: dialog, record, preseed/cmdline folding -------
# File-backed cdebconf stand-in proven by build/test-remote-access-select.sh:
# questions are stored with '/' encoded as '%', db_input queues into
# inputs/pending, db_go copies the prepared answers into the value store.
cat > "$W/confmodule" <<'EOF'
_k() { printf '%s' "$1" | tr '/' '%'; }
db_exists() { [ -e "$FDB/q/$(_k "$1")" ]; }
db_set() { db_exists "$1" || return 10; printf '%s' "$2" > "$FDB/v/$(_k "$1")"; return 0; }
db_get() { RET=""; db_exists "$1" || return 10; RET=$(cat "$FDB/v/$(_k "$1")" 2>/dev/null); return 0; }
db_fset() { db_exists "$1" || return 10; [ "$2" = seen ] && printf '%s' "$3" > "$FDB/s/$(_k "$1")"; return 0; }
db_settitle() { return 0; }
db_input() {
    db_exists "$2" || return 10
    [ "$1" = critical ] || return 30
    [ "$(cat "$FDB/s/$(_k "$2")" 2>/dev/null)" = true ] && return 30
    echo "$2" >> "$FDB/inputs"; echo "$2" >> "$FDB/pending"; return 0
}
db_go() {
    [ -s "$FDB/pending" ] || return 0
    while read -r _q; do
        [ -e "$FDB/ans/$(_k "$_q")" ] && cp "$FDB/ans/$(_k "$_q")" "$FDB/v/$(_k "$_q")"
        printf true > "$FDB/s/$(_k "$_q")"
    done < "$FDB/pending"
    : > "$FDB/pending"; return 0
}
EOF
cat > "$W/bin/debconf-loadtemplate" <<'EOF'
#!/bin/sh
cp "$2" "$FDB/tpl/$(basename "$2")"
awk '/^Template:/{t=$2; n[++c]=$2} /^Default:/{sub(/^Default:[ ]*/,""); d[t]=$0} END{for(i=1;i<=c;i++) print n[i] "\t" d[n[i]]}' "$2" |
while IFS="$(printf '\t')" read -r q d; do
    k=$(printf '%s' "$q" | tr '/' '%')
    [ -e "$FDB/q/$k" ] || { : > "$FDB/q/$k"; printf '%s' "$d" > "$FDB/v/$k"; }
done
EOF
cat > "$W/bin/logger" <<'EOF'
#!/bin/sh
exit 0
EOF
cat > "$W/bin/debconf-get" <<'EOF'
#!/bin/sh
cat "$FDB/pre/$1" 2>/dev/null
EOF
chmod +x "$W/bin/"*
mkdir -p "$W/pci"   # no NVIDIA

newdb() { # tag [cmdline]
    T=$1; FDB="$W/db.$T"; STMP="$W/tmp.$T"; STATE="$W/state.$T"; TGT="$W/target.$T"
    rm -rf "$FDB" "$STMP" "$STATE" "$TGT"
    mkdir -p "$FDB/q" "$FDB/v" "$FDB/s" "$FDB/ans" "$FDB/tpl" "$FDB/pre" "$STMP" "$TGT/etc/ncz"
    : > "$FDB/inputs"; : > "$FDB/pending"
    printf '%s\n' "${2:-BOOT_IMAGE=/install.amd/vmlinuz auto=true priority=critical}" > "$W/cmdline.$T"
    export FDB
    IRA_REC="$STATE/INSTALLER_REMOTE_ACCESS"
}
ans()   { printf '%s' "$2" > "$FDB/ans/$(printf '%s' "$1" | tr '/' '%')"; }
pre()   { printf '%s' "$2" > "$FDB/pre/$1"; }
asked() { grep -cx "$1" "$FDB/inputs" 2>/dev/null || true; }
sel()   {
    PATH="$W/bin:$PATH" NCZ_CONFMODULE="$W/confmodule" NCZ_CMDLINE="$W/cmdline.$T" NCZ_TMP="$STMP" \
        NCZ_COMP_STATE="$STATE" NCZ_TARGET="$TGT" NCZ_LOGGER="$W/bin/logger" NCZ_UNAME_M=x86_64 \
        NCZ_PCI_DEVICES="$W/pci" NCZ_UI_SH=/nonexistent \
        sh "$SEL" "$@" >> "$W/log.$T" 2>&1
    echo $?
}
ira_rec() { tr -d ' \t\r\n' < "$IRA_REC" 2>/dev/null; }

# interactive: the toggle is asked; answer false -> record off
newdb ira-off
sel >/dev/null
ans ncz/installer-remote-access false
ans ncz/remote-access "telnet, failsafe"
chk "selector: interactive --prompt exits 0" "$(sel --prompt)" "0"
chk "selector: interactive asks the toggle once" "$(asked ncz/installer-remote-access)" "1"
chk "selector: toggle false recorded off" "$(ira_rec)" "off"

# interactive: answer true -> record on
newdb ira-on
sel >/dev/null
ans ncz/installer-remote-access true
ans ncz/remote-access "ssh, telnet, failsafe"
sel --prompt >/dev/null
chk "selector: toggle true recorded on" "$(ira_rec)" "on"

# toggle off unticks SSH in the per-service screen default
newdb ira-untick
sel >/dev/null
ans ncz/installer-remote-access false
ans ncz/remote-access "telnet, failsafe"
sel --prompt >/dev/null
chk "selector: toggle off unticks ssh in per-service default" \
    "$(sed -n 's/^Default: //p' "$STMP/ncz-remote-access.templates" 2>/dev/null)" "telnet, failsafe"

# preseed off: dialog still shown (interactive confirm) but defaulted off;
# accepting records off. (Cmdline, not preseed, is what makes a run unattended —
# same contract as the per-service Remote access screen.)
newdb ira-pre
sel >/dev/null
pre ncz_remote_access off
ans ncz/installer-remote-access false
ans ncz/remote-access "telnet, failsafe"
sel --prompt >/dev/null
chk "selector: preseed off recorded" "$(ira_rec)" "off"
chk "selector: preseed off defaults the toggle to false" \
    "$(sed -n 's/^Default: //p' "$STMP/ncz-installer-remote-access.templates" 2>/dev/null)" "false"

# cmdline off: unattended, no dialog, record off
newdb ira-cmd "priority=critical ncz_remote_access=off"
sel >/dev/null
sel --prompt >/dev/null
chk "selector: cmdline off recorded" "$(ira_rec)" "off"
chk "selector: cmdline off asks no toggle dialog" "$(asked ncz/installer-remote-access)" "0"

# non-prompt run asks nothing
newdb ira-noprompt
sel >/dev/null
chk "selector: non-prompt run asks no toggle dialog" "$(asked ncz/installer-remote-access)" "0"

# ---- 8. preseed key is registered + documented ------------------------------
chk "preseed-known-keys lists ncz_remote_access" \
    "$(grep -c '^ncz_remote_access' "$ROOT/build/preseed-known-keys.txt")" "1"
chk "preseed.cfg documents the toggle" \
    "$(grep -c 'd-i ncz_remote_access string' "$ROOT/preseed/preseed.cfg")" "1"
chk "README documents ncz_remote_access boot parameter" \
    "$(grep -c 'ncz_remote_access=' "$ROOT/README.md" >/dev/null && echo yes || echo no)" "yes"
chk "REMOTE-ACCESS.md documents the installer toggle" \
    "$(grep -c 'ncz_remote_access' "$ROOT/docs/REMOTE-ACCESS.md" >/dev/null && echo yes || echo no)" "yes"

echo "installer remote-access toggle tests: $pass passed, $fail failed"
[ "$fail" -eq 0 ]