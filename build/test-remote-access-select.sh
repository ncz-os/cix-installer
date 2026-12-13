#!/bin/bash
# test-remote-access-select.sh -- the installer's Remote access selection (ssh / telnet / failsafe).
#
# Runs the REAL scripts against a file-backed stand-in for cdebconf and a sandboxed /target:
#   1. preseed/component-selector.sh --prompt   the dialog and its record (REMOTE_ACCESS)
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
    [ -e "$FDB/noinput-ra" ] && [ "$2" = ncz/remote-access ] && return 1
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
        NCZ_TARGET="$TGT" NCZ_LOGGER="$W/bin/logger" NCZ_UNAME_M=x86_64 NCZ_PCI_DEVICES="$W/pci" NCZ_UI_SH=/nonexistent \
        sh "$PRE/component-selector.sh" "$@" >> "$W/log.$T" 2>&1
    echo $?
}
rec() { tr '\n' ' ' < "$STATE/REMOTE_ACCESS" 2>/dev/null | sed 's/ $//'; }

# ---------------------------------------------------------------- 1. the dialog
echo "== 1. Remote access dialog"
newdb a
sel >/dev/null; check "non-prompt early_command asks nothing" "$(asked ncz/remote-access)" 0
check "accept defaults: exit 0" "$(sel --prompt)" 0
check "dialog shown once" "$(asked ncz/remote-access)" 1
T1="$FDB/tpl/ncz-remote-access.templates"
grep -q '^Default: ssh, telnet, failsafe$' "$T1" && ok "default = all three ticked (unchanged behaviour)" || bad "default not all-on: $(grep '^Default' "$T1")"
grep -q '^Choices-C: ssh, telnet, failsafe$' "$T1" && ok "tokens ssh, telnet, failsafe" || bad "Choices-C wrong"
n=$(grep '^Choices:' "$T1" | sed 's/^Choices: //' | awk -F', ' '{print NF}')
check "three labels (no stray comma inside a label)" "$n" 3
grep -qi 'plain.\?text' "$T1" && grep -q 'shared or untrusted networks' "$T1" && ok "dialog says telnet is plaintext and to turn it off on shared networks" || bad "plaintext warning missing"
check "accepted defaults record all on" "$(rec)" "ssh=on telnet=on failsafe=on"
check "tmp mirror matches" "$(tr '\n' ' ' < "$STMP/ncz-remote-access" | sed 's/ $//')" "ssh=on telnet=on failsafe=on"
check "re-run (partman restart) asks nothing more" "$(sel --prompt >/dev/null; asked ncz/remote-access)" 1

newdb b; sel >/dev/null; ans ncz/remote-access "ssh, failsafe"; sel --prompt >/dev/null
check "unticking telnet records telnet=off" "$(rec)" "ssh=on telnet=off failsafe=on"
newdb c; sel >/dev/null; ans ncz/remote-access "telnet"; sel --prompt >/dev/null
check "ssh and failsafe unticked" "$(rec)" "ssh=off telnet=on failsafe=off"
newdb d; sel >/dev/null; ans ncz/remote-access ""; sel --prompt >/dev/null
check "everything unticked is a real answer: all off" "$(rec)" "ssh=off telnet=off failsafe=off"
newdb e; sel >/dev/null; pre ncz_telnet off; pre ncz_ssh on; sel --prompt >/dev/null
grep -q '^Default: ssh, failsafe$' "$FDB/tpl/ncz-remote-access.templates" && ok "a preseeded telnet=off shows unticked by default" || bad "preseed not reflected in dialog default"
newdb f "priority=critical ncz_telnet=off"; sel >/dev/null; sel --prompt >/dev/null
check "cmdline ncz_telnet= (unattended): no dialog" "$(asked ncz/remote-access)" 0
[ -e "$STATE/REMOTE_ACCESS" ] && bad "unattended run wrote a record" || ok "unattended run writes no record"
newdb g "priority=critical ncz_components=rescue-partition"; sel >/dev/null; sel --prompt >/dev/null
check "ncz_components= (unattended): no remote dialog" "$(asked ncz/remote-access)" 0
newdb h; sel >/dev/null; : > "$FDB/noinput-ra"; check "dialog cannot be shown: install is not stopped" "$(sel --prompt)" 0
[ -e "$STATE/REMOTE_ACCESS" ] && bad "record written though dialog failed" || ok "failed dialog writes no record (defaults all on apply)"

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

# ---------------------------------------------------------------- 4. scope guards
echo "== 4. scope"
grep -q 'telnetd' "$ROOT/build/build-rescue-rootfs.sh" && ! grep -q 'remote-access.conf' "$ROOT/build/build-rescue-rootfs.sh" \
    && ok "rescue rootfs keeps its own telnet (recovery tool), not governed by remote-access.conf" || bad "rescue rootfs unexpectedly reads remote-access.conf"
grep -qE "^build/test-remote-access-select\.sh$(printf '\t')" "$ROOT/docs/platform-inventory.tsv" && ok "test is in platform-inventory.tsv" || bad "test missing from platform-inventory.tsv"

echo "remote access selection tests: $PASS passed, $FAILS failed"
[ "$FAILS" = 0 ]
