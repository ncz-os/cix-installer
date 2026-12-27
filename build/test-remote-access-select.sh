#!/bin/bash
# test-remote-access-select.sh -- the installer's remote access boxes (ssh / telnet / failsafe).
#
# Runs the REAL scripts against a file-backed stand-in for cdebconf and a sandboxed /target:
#   1. preseed/component-selector.sh --prompt   the boxes on the components screen and their record (REMOTE_ACCESS)
#   2. preseed/late.sh                          cmdline / record / preseed -> /target/etc/ncz/remote-access.conf
#   3. post-install/35-ssh.sh, 36-telemetry.sh, 37-failsafe-access.sh   each honours on/off
# Defaults stay all-on; a missing or invalid value means on. NOT a real install and NOT a KVM gate.
set -uo pipefail
HERE="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
ROOT="$(cd "$HERE/.." && pwd)"
PRE="$ROOT/preseed"
PI="$ROOT/post-install"
W="$(mktemp -d "${TMPDIR:-/tmp}/remote-access-select.XXXXXX")"
trap 'rm -rf "$W"' EXIT
PASS=0; FAILS=0
ok()    { echo "ok   $1"; PASS=$((PASS+1)); }
bad()   { echo "FAIL $1"; FAILS=$((FAILS+1)); }
check() { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1: got '$2' want '$3'"; fi; }

# ---------------------------------------------------------------- fake cdebconf (same contract as test-component-selection.sh)
cat > "$W/confmodule" <<'EOF'
_k() { printf '%s' "$1" | tr '/' '%'; }
db_exists() { [ -e "$FDB/q/$(_k "$1")" ]; }
db_set() { db_exists "$1" || return 10; printf '%s' "$2" > "$FDB/v/$(_k "$1")"; return 0; }
db_get() { RET=""; db_exists "$1" || return 10; RET=$(cat "$FDB/v/$(_k "$1")" 2>/dev/null); return 0; }
db_fset() { db_exists "$1" || return 10; [ "$2" = seen ] && printf '%s' "$3" > "$FDB/s/$(_k "$1")"; return 0; }
db_settitle() { return 0; }
db_input() {
    [ -e "$FDB/noinput" ] && return 1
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
mkdir -p "$W/bin"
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
# debconf-get: preseeded d-i values live in $FDB/pre/<key>
cat > "$W/bin/debconf-get" <<'EOF'
#!/bin/sh
cat "$FDB/pre/$1" 2>/dev/null
EOF
chmod +x "$W/bin/"*
mkdir -p "$W/pci"   # no NVIDIA

newdb() {   # tag [cmdline]
    T=$1; FDB="$W/db.$T"; STMP="$W/tmp.$T"; STATE="$W/state.$T"; TGT="$W/target.$T"
    rm -rf "$FDB" "$STMP" "$STATE" "$TGT"; mkdir -p "$FDB/q" "$FDB/v" "$FDB/s" "$FDB/ans" "$FDB/tpl" "$FDB/pre" "$STMP" "$TGT/etc/ncz"
    : > "$FDB/inputs"; : > "$FDB/pending"
    printf '%s\n' "${2:-BOOT_IMAGE=/install.amd/vmlinuz auto=true priority=critical}" > "$W/cmdline.$T"; export FDB
}
ans()   { printf '%s' "$2" > "$FDB/ans/$(printf '%s' "$1" | tr '/' '%')"; }
pre()   { printf '%s' "$2" > "$FDB/pre/$1"; }
asked() { grep -cx "$1" "$FDB/inputs" 2>/dev/null || true; }
sel()   {
    PATH="$W/bin:$PATH" NCZ_CONFMODULE="$W/confmodule" NCZ_CMDLINE="$W/cmdline.$T" NCZ_TMP="$STMP" NCZ_COMP_STATE="$STATE" \
        NCZ_TARGET="$TGT" NCZ_LOGGER="$W/bin/logger" NCZ_UNAME_M=x86_64 NCZ_PCI_DEVICES="$W/pci" NCZ_UI_SH=/nonexistent NCZ_PROFILE_FILE=/nonexistent NCZ_MEDIA_DIR="${MEDIA:-}" \
        sh "$PRE/component-selector.sh" "$@" >> "$W/log.$T" 2>&1
    echo $?
}
rec() { tr '\n' ' ' < "$STATE/REMOTE_ACCESS" 2>/dev/null | sed 's/ $//'; }

# ---------------------------------------------------------------- 1. the boxes
echo "== 1. three boxes on the components screen, no screen of their own"
tpl()   { sed -n "s/^$1: //p" "$FDB/tpl/ncz-components.templates" 2>/dev/null; }
comps() { cat "$STATE/COMPONENTS" 2>/dev/null; }
newdb a
sel >/dev/null; check "non-prompt early_command asks nothing" "$(wc -l < "$FDB/inputs" | tr -d ' ')" 0
check "desktop, Enter: exit 0" "$(sel --prompt)" 0
check "desktop: one screen only, the components screen" "$(cat "$FDB/inputs")" "ncz/components"
check "desktop: boxes offered" "$(tpl Choices-C)" "mgmt-container, rescue-partition, ssh, telnet, failsafe"
check "desktop: every box ticked by default" "$(tpl Default)" "mgmt-container, rescue-partition, ssh, telnet, failsafe"
check "one label per box (no stray comma in a label)" "$(tpl Choices | awk -F', ' '{print NF}')" 5
check "longest label fits an 80-column dialog" "$(tpl Choices | sed 's/, /\n/g' | awk 'length>60' | wc -l | tr -d ' ')" 0
grep -q 'plain text' "$FDB/tpl/ncz-components.templates" && grep -q 'shared network' "$FDB/tpl/ncz-components.templates" && ok "the screen says telnet and failsafe are plain text" || bad "plain text warning missing"
# cdebconf newt on a 23-row console (80x24 less the screen status line) shows text and boxes together only when
# text lines + boxes + 5 <= 18; past that it hides boxes or puts the text on a page of its own. The text wraps at 69.
fits() {
    python3 - "$FDB/tpl/ncz-components.templates" "$1" <<PY
import sys, textwrap
t = open(sys.argv[1]).read().split("\n")
boxes = len([x for x in next(l for l in t if l.startswith("Choices: ")).split(": ", 1)[1].split(", ") if x])
i = next(k for k, l in enumerate(t) if l.startswith("Description: "))
paras, cur = [], []
for l in t[i + 1:]:
    if not l.startswith(" "):
        break
    if l.strip() == ".":
        paras.append(cur); cur = []
    else:
        cur.append(l.strip())
cur = [sys.argv[2]]   # the identity line, at its longest
paras += [cur, [t[i].split(": ", 1)[1]]]
n = sum(len(textwrap.wrap(" ".join(p), 69)) for p in paras) + len(paras) - 1
print("fits" if n + boxes + 5 <= 18 else "too tall: %d text lines, %d boxes" % (n, boxes))
PY
}
check "text and boxes fit one 80x24 console screen" "$(fits "arm64 (Sky1) | build 0123456789 | diagnostics login: root / set by ncz_diag_pw")" fits
check "desktop, Enter: record all on" "$(rec)" "ssh=on telnet=on failsafe=on"
check "desktop, Enter: tmp mirror matches" "$(tr '\n' ' ' < "$STMP/ncz-remote-access" | sed 's/ $//')" "ssh=on telnet=on failsafe=on"
check "the boxes never enter the component record" "$(comps)" "mgmt-container,rescue-partition"
check "re-run (partman restart) asks nothing more" "$(sel --prompt >/dev/null; wc -l < "$FDB/inputs" | tr -d ' ')" 1
check "re-run keeps the answer" "$(rec)" "ssh=on telnet=on failsafe=on"

newdb b; sel >/dev/null; ans ncz/components "mgmt-container, rescue-partition, ssh, failsafe"; sel --prompt >/dev/null
check "unticking telnet records telnet=off" "$(rec)" "ssh=on telnet=off failsafe=on"
newdb c; sel >/dev/null; ans ncz/components "telnet"; sel --prompt >/dev/null
check "only telnet ticked: record" "$(rec)" "ssh=off telnet=on failsafe=off"
check "only telnet ticked: no component" "$(comps)" "none"
newdb d; sel >/dev/null; ans ncz/components ""; sel --prompt >/dev/null
check "everything unticked is a real answer: all off" "$(rec)" "ssh=off telnet=off failsafe=off"
check "everything unticked: no component" "$(comps)" "none"
newdb e; sel >/dev/null; pre ncz_telnet off; pre ncz_ssh on; sel --prompt >/dev/null
check "preseeded telnet=off starts unticked" "$(tpl Default)" "mgmt-container, rescue-partition, ssh, failsafe"

export NCZ_VARIANT=server
newdb s; sel >/dev/null; sel --prompt >/dev/null
check "server profile: the same boxes are offered" "$(tpl Choices-C)" "mgmt-container, rescue-partition, ssh, telnet, failsafe"
check "server profile: failsafe and the container start unticked" "$(tpl Default)" "rescue-partition, ssh, telnet"
check "server profile, Enter: record" "$(rec)" "ssh=on telnet=on failsafe=off"
newdb s2; sel >/dev/null; ans ncz/components "rescue-partition, failsafe"; sel --prompt >/dev/null
check "server profile: failsafe can be ticked" "$(rec)" "ssh=off telnet=off failsafe=on"
unset NCZ_VARIANT

mkdir -p "$W/srvmedia"; echo server > "$W/srvmedia/MEDIUM_VARIANT"
newdb m; MEDIA="$W/srvmedia" sel >/dev/null
check "server-only medium: components fixed before the question" "$(comps)" "rescue-partition"
check "server-only medium: exit 0" "$(MEDIA="$W/srvmedia" sel --prompt)" 0
check "server-only medium: only the three boxes" "$(tpl Choices-C)" "ssh, telnet, failsafe"
check "server-only medium: defaults" "$(tpl Default)" "ssh, telnet"
check "server-only medium: components unchanged" "$(comps)" "rescue-partition"
check "server-only medium, Enter: record" "$(rec)" "ssh=on telnet=on failsafe=off"

for kv in "ncz_telnet=off:mgmt-container, rescue-partition, ssh, failsafe" "ncz_remote_access=off:mgmt-container, rescue-partition, telnet, failsafe"; do
    newdb f "priority=critical ${kv%%:*}"; sel >/dev/null; sel --prompt >/dev/null
    check "cmdline ${kv%%:*}: the box it decides is not offered" "$(tpl Choices-C)" "${kv#*:}"
done
boxes_with() { sel --prompt >/dev/null; tpl Choices-C | grep -q 'ssh' && echo ssh || echo no-ssh; }
newdb r1; sel >/dev/null; mkdir -p "$STATE"; echo off > "$STATE/INSTALLER_REMOTE_ACCESS"
check "saved toggle record off: no ssh box (late.sh keeps ssh off)" "$(boxes_with)" no-ssh
newdb r2; sel >/dev/null; mkdir -p "$STATE"; echo on > "$STATE/INSTALLER_REMOTE_ACCESS"; pre ncz_remote_access off
check "saved toggle record on beats preseed off, as in late.sh" "$(boxes_with)" ssh
newdb r3; sel >/dev/null; pre ncz_remote_access false
check "preseed accepts only on/off, as in late.sh: ssh box stays" "$(boxes_with)" ssh
newdb g "priority=critical ncz_components=rescue-partition"; sel >/dev/null; sel --prompt >/dev/null
check "unattended ncz_components=: no screen" "$(wc -l < "$FDB/inputs" | tr -d ' ')" 0
[ -e "$STATE/REMOTE_ACCESS" ] && bad "unattended ncz_components= wrote a remote access record" || ok "unattended ncz_components= never changes remote access"
newdb h; sel >/dev/null; : > "$FDB/noinput"; rc=$(sel --prompt)
[ "$rc" != 0 ] && [ ! -e "$STATE/REMOTE_ACCESS" ] && ok "screen cannot be shown: the install stops, nothing recorded" || bad "screen cannot be shown: rc=$rc"
newdb w; sel >/dev/null; mkdir -p "$STATE/REMOTE_ACCESS/x"; ans ncz/components "ssh"; mkdir -p "$STATE/REMOTE_ACCESS.new"; rc=$(sel --prompt)
[ "$rc" = 4 ] && [ ! -e "$STMP/.ncz-components-done" ] && ok "answer cannot be recorded: the install stops" || bad "answer cannot be recorded: rc=$rc"
grep -rqE '(Template:|db_[a-z]+( +critical)?) +ncz/remote-access' "$PRE" && bad "a separate remote access question is still there" || ok "no separate remote access question"
grep -q 'remote access=' "$ROOT/build/kvm-installer-ui-check.sh" && bad "the UI check still waits for a separate screen" || ok "the UI check does not wait for a separate screen"

# ---------------------------------------------------------------- 2. late.sh -> remote-access.conf
echo "== 2. late.sh writes /etc/ncz/remote-access.conf"
extract_late() { awk '/^_ncz_telnet=on _ncz_ssh=on _ncz_failsafe=on$/{f=1} f{print} /remote access persisted/{exit}' "$PRE/late.sh"; }
extract_late > "$W/late-block.sh"
[ -s "$W/late-block.sh" ] || bad "could not extract the late.sh remote access block"
late() {   # tag cmdline [record-text] [preseed ssh telnet failsafe]; prints conf as one line
    newdb "late$1" "$2"
    [ -n "${3:-}" ] && { mkdir -p "$W/rec.$1"; printf '%s\n' "$3" > "$W/rec.$1/REMOTE_ACCESS"; }
    [ -n "${4:-}" ] && pre ncz_ssh "$4"; [ -n "${5:-}" ] && pre ncz_telnet "$5"; [ -n "${6:-}" ] && pre ncz_failsafe "$6"
    rm -f "$W/tmp-ra.$1"
    sed -e "s#/proc/cmdline#$W/cmdline.late$1#g" -e "s#/var/lib/ncz-components/REMOTE_ACCESS#$W/rec.$1/REMOTE_ACCESS#g" \
        -e "s#/tmp/ncz-remote-access#$W/none.$1#g" -e "s#/target/#$TGT/#g" "$W/late-block.sh" > "$W/late.$1.sh"
    PATH="$W/bin:$PATH" bash "$W/late.$1.sh" >/dev/null 2>&1
    tr '\n' ' ' < "$TGT/etc/ncz/remote-access.conf" | sed 's/ $//'
}
check "no input: all on (today's behaviour)" "$(late 1 'quiet')" "telnet=on ssh=on failsafe=on"
check "dialog record applies" "$(late 2 'quiet' $'ssh=off\ntelnet=off\nfailsafe=on')" "telnet=off ssh=off failsafe=on"
check "cmdline beats the dialog record" "$(late 3 'ncz_telnet=on ncz_ssh=off' $'ssh=on\ntelnet=off\nfailsafe=off')" "telnet=on ssh=off failsafe=off"
check "unattended cmdline keys: ssh/telnet/failsafe" "$(late 4 'ncz_ssh=off ncz_telnet=off ncz_failsafe=off')" "telnet=off ssh=off failsafe=off"
check "invalid cmdline value ignored -> on" "$(late 5 'ncz_ssh=maybe ncz_telnet=0')" "telnet=on ssh=on failsafe=on"
check "invalid record value -> on" "$(late 6 'quiet' $'ssh=yes\ntelnet=off\nfailsafe=')" "telnet=off ssh=on failsafe=on"
check "d-i preseed value applies without cmdline/record" "$(late 7 'quiet' '' off on off)" "telnet=on ssh=off failsafe=off"
check "record beats preseed" "$(late 8 'quiet' $'ssh=on\ntelnet=on\nfailsafe=on' off off off)" "telnet=on ssh=on failsafe=on"
check "invalid preseed -> on" "$(late 9 'quiet' '' 1 x '')" "telnet=on ssh=on failsafe=on"
marker() { [ -e "$W/target.late$1/etc/cix-installer/FAILSAFE_SELECTED" ] && echo yes || echo no; }
late m1 quiet $'ssh=on\ntelnet=on\nfailsafe=on' >/dev/null;  check "failsafe ticked: marked for install" "$(marker m1)" yes
late m2 quiet $'ssh=on\ntelnet=on\nfailsafe=off' >/dev/null; check "failsafe unticked: not marked" "$(marker m2)" no
late m3 quiet >/dev/null;                                     check "no answer (unattended): not marked" "$(marker m3)" no
late m4 ncz_failsafe=off $'failsafe=on' >/dev/null;           check "cmdline off beats a ticked box: not marked" "$(marker m4)" no
late m5 ncz_failsafe=on >/dev/null;                           check "cmdline on: marked for install" "$(marker m5)" yes
late m6 "ncz_failsafe=on ncz_failsafe=off" >/dev/null;        check "last cmdline value off: not marked" "$(marker m6)" no
late m7 quiet '' on on on >/dev/null;                         check "preseed on alone (always shipped): not marked" "$(marker m7)" no
late 10 quiet >/dev/null
mode=$(ls -l "$W/target.late10/etc/ncz/remote-access.conf" | cut -c1-10)
check "conf mode 0600" "$mode" "-rw-------"
grep -q 'if \[ "\$_ncz_telnet" = off \]; then' "$PRE/late.sh" && ok "late.sh baked-mode telnet enable is gated on telnet=off" || bad "late.sh r178 telnet enable is not gated"
grep -q '^d-i ncz_failsafe string on$' "$PRE/preseed.cfg" && grep -qx ncz_failsafe "$ROOT/build/preseed-known-keys.txt" && ok "preseed ncz_failsafe key declared and allow-listed" || bad "ncz_failsafe key missing from preseed.cfg / known keys"

# ---------------------------------------------------------------- 3. hooks honour the conf
echo "== 3. hooks honour /etc/ncz/remote-access.conf"
cat > "$W/bin/systemctl" <<'EOF'
#!/bin/sh
echo "systemctl $*" >> "$HOOKLOG"; exit 0
EOF
cat > "$W/bin/apt-get" <<'EOF'
#!/bin/sh
echo "apt-get $*" >> "$HOOKLOG"; exit 0
EOF
cat > "$W/bin/timeout" <<'EOF'
#!/bin/sh
shift; "$@"
EOF
cat > "$W/bin/dpkg" <<'EOF'
#!/bin/sh
exit 1
EOF
chmod +x "$W/bin/"*
hooksb() { mkdir -p "$W/hroot/etc/ncz" "$W/hroot/etc/systemd/system"; : > "$W/hook.log"; printf 'telnet 	stream	tcp	nowait	root	/usr/sbin/telnetd	telnetd\n' > "$W/hroot/etc/inetd.conf"; }
conf() { mkdir -p "$W/hroot/etc/ncz"; if [ -n "${1:-}" ]; then printf '%s\n' "$1" > "$W/hroot/etc/ncz/remote-access.conf"; else rm -f "$W/hroot/etc/ncz/remote-access.conf"; fi; }
rhook() {   # name script-body-file ; runs with / paths redirected
    sed -e "s#/etc/#$W/hroot/etc/#g" -e "s#/usr/local/lib/cix-installer#$W/none#g" "$2" > "$W/$1.run.sh"
    HOOKLOG="$W/hook.log" PATH="$W/bin:$PATH" bash "$W/$1.run.sh" >/dev/null 2>&1
}
# 35-ssh: choice parser + the off branch
awk '/^_ncz_ssh_choice=on$/{f=1} f{print} f&&/^fi$/{exit}' "$PI/35-ssh.sh" > "$W/p35.sh"
awk '/^if \[ "\$_ncz_ssh_choice" = off \]; then$/{f=1} f{print} f&&/^fi$/{exit}' "$PI/35-ssh.sh" > "$W/o35.sh"
[ -s "$W/p35.sh" ] && [ -s "$W/o35.sh" ] || bad "could not extract 35-ssh blocks"
h35() { hooksb; conf "$1"; { cat "$W/p35.sh"; cat "$W/o35.sh"; } > "$W/h35.sh"; rhook h35 "$W/h35.sh"; grep -c 'disable --now ssh.service ssh.socket' "$W/hook.log"; }
check "35-ssh ssh=off disables ssh.service + ssh.socket" "$(h35 'ssh=off')" 1
check "35-ssh ssh=on leaves ssh enabled" "$(h35 'ssh=on')" 0
check "35-ssh no conf = on" "$(h35 '')" 0
check "35-ssh invalid value = on" "$(h35 'ssh=banana')" 0
# 37-failsafe: early exit when off
awk '/^_ncz_fs_choice=on$/{f=1} f{print} f&&/^    exit 0$/{g=1} g&&/^fi$/{exit}' "$PI/37-failsafe-access.sh" > "$W/b37.sh"
[ -s "$W/b37.sh" ] || bad "could not extract 37-failsafe block"
h37() { hooksb; conf "$1"; { cat "$W/b37.sh"; echo 'echo CONTINUED >> "$HOOKLOG"'; } > "$W/h37.sh"; rhook h37 "$W/h37.sh"; if grep -q CONTINUED "$W/hook.log"; then echo on; else echo off; fi; }
check "37-failsafe failsafe=off stops before staging :2323" "$(h37 'failsafe=off')" off
check "37-failsafe failsafe=off masks the unit" "$(grep -c 'mask ncz-failsafe.service' "$W/hook.log")" 1
check "37-failsafe failsafe=on continues" "$(h37 'failsafe=on')" on
check "37-failsafe no conf = on" "$(h37 '')" on
check "37-failsafe invalid = on" "$(h37 'failsafe=2')" on
# 36-telemetry: telnet block
awk '/^_ncz_telnet_choice=on$/{f=1} /^# Allow root login over telnet pts/{exit} f{print}' "$PI/36-telemetry.sh" > "$W/b36.sh"
[ -s "$W/b36.sh" ] || bad "could not extract 36-telemetry telnet block"
h36() {   # conf -> "<apt-installed-telnetd> <inetd-telnet-line-active> <busybox-socket-written>"
    hooksb; conf "$1"; rm -f "$W/hroot/etc/systemd/system/telnetd.socket"
    sed -e 's#/etc/inetd.conf#'"$W"'/hroot/etc/inetd.conf#g' -e 's#/etc/ncz/#'"$W"'/hroot/etc/ncz/#g' -e 's#/etc/systemd/#'"$W"'/hroot/etc/systemd/#g' \
        -e 's#/usr/local/lib/cix-installer#'"$W"'/none#g' "$W/b36.sh" > "$W/h36.sh"
    HOOKLOG="$W/hook.log" PATH="$W/bin:$PATH" bash "$W/h36.sh" >/dev/null 2>&1
    a=$(grep -c 'apt-get.*inetutils-telnetd' "$W/hook.log")
    l=$(grep -cE '^telnet[[:space:]]' "$W/hroot/etc/inetd.conf")
    s=0; [ -e "$W/hroot/etc/systemd/system/telnetd.socket" ] && s=1
    echo "$a $l $s"
}
check "36-telemetry telnet=off: no install, inetd line disabled, no socket" "$(h36 'telnet=off')" "0 0 0"
check "36-telemetry telnet=off disables the services" "$(grep -c 'disable --now telnetd.socket openbsd-inetd' "$W/hook.log")" 1
check "36-telemetry telnet=on: installs and enables (stubbed)" "$(h36 'telnet=on' | cut -c1)" 1
check "36-telemetry no conf = on" "$(h36 '' | cut -c1)" 1
check "36-telemetry invalid value = on" "$(h36 'telnet=sometimes' | cut -c1)" 1

# run-all: 37 runs with the container, or with the failsafe box alone
awk '/^if \[ "\$_CMGMT" = 0 \]/{f=1} f{print} f&&/^fi$/{exit}' "$PI/run-all.sh" > "$W/bra.sh"
[ -s "$W/bra.sh" ] || bad "could not extract the run-all.sh container filter"
ra() { printf '_tty_skip() { :; }\n_CMGMT=%s\nOPT_HOOKS="36-telemetry.sh 37-failsafe-access.sh"\n%s\n' "$1" "$(grep '^_SKIP_MGMT_RE=' "$PI/run-all.sh")" > "$W/ra.sh"
    cat "$W/bra.sh" >> "$W/ra.sh"; echo 'echo $OPT_HOOKS' >> "$W/ra.sh"; NCZ_FAILSAFE_SELECTED="$2" bash "$W/ra.sh"; }
: > "$W/fsmark"
check "run-all: container off, failsafe ticked: the console is installed" "$(ra 0 "$W/fsmark")" "36-telemetry.sh 37-failsafe-access.sh"
check "run-all: container off, failsafe not ticked: skipped" "$(ra 0 "$W/none")" "36-telemetry.sh"
check "run-all: container on: installed as before" "$(ra 1 "$W/none")" "36-telemetry.sh 37-failsafe-access.sh"

# ---------------------------------------------------------------- 4. scope guards
echo "== 4. scope"
grep -q 'telnetd' "$ROOT/build/build-rescue-rootfs.sh" && ! grep -q 'remote-access.conf' "$ROOT/build/build-rescue-rootfs.sh" \
    && ok "rescue rootfs keeps its own telnet (recovery tool), not governed by remote-access.conf" || bad "rescue rootfs unexpectedly reads remote-access.conf"
grep -qE "^build/test-remote-access-select\.sh$(printf '\t')" "$ROOT/docs/platform-inventory.tsv" && ok "test is in platform-inventory.tsv" || bad "test missing from platform-inventory.tsv"

echo "remote access selection tests: $PASS passed, $FAILS failed"
[ "$FAILS" = 0 ]
