#!/bin/bash
# Checks the persistent remote access command's defaults and status contract.
set -euo pipefail
unset SSH_CONNECTION SSH_CLIENT SSH_TTY
ROOT=$(cd "$(dirname "$0")/.." && pwd)
TOOL="$ROOT/post-install/ncz-remote-access"
W="$ROOT/.remote-access-test.$$"
mkdir -p "$W/etc/ncz"
trap 'rm -rf "$W"' EXIT
run() { env -u SSH_CONNECTION -u SSH_CLIENT -u SSH_TTY NCZ_REMOTE_ACCESS_TEST=1 NCZ_REMOTE_ACCESS_ROOT="$W" sh "$TOOL" "$@"; }
set +e
out=$(run status); rc=$?
set -e
[ "$rc" = 0 ] || { echo "default status returned $rc" >&2; exit 1; }
for s in telnet ssh failsafe; do printf '%s\n' "$out" | grep -q "^$s=on " || { echo "missing default $s state" >&2; exit 1; }; done
printf 'telnet=off\nssh=on\nfailsafe=off\n' > "$W/etc/ncz/remote-access.conf"
set +e
out=$(run status); rc=$?
set -e
[ "$rc" = 3 ] || { echo "off status returned $rc" >&2; exit 1; }
printf '%s\n' "$out" | grep -q '^telnet=off ' || { echo 'telnet off not reported' >&2; exit 1; }
printf '%s\n' "$out" | grep -q '^failsafe=off ' || { echo 'failsafe off not reported' >&2; exit 1; }

mkdir -p "$W/bin"
cat > "$W/bin/ps" <<'EOF'
#!/bin/sh
exit 0
EOF
cat > "$W/bin/systemctl" <<'EOF'
#!/bin/sh
exit 0
EOF
printf '#!/bin/sh\necho apt-get "$@" >> "${APT_LOG:-/dev/null}"\nexit 0\n' > "$W/bin/apt-get"
chmod +x "$W/bin/ps" "$W/bin/systemctl" "$W/bin/apt-get"
PATH="$W/bin:$PATH" NCZ_REMOTE_ACCESS_TEST=1 NCZ_REMOTE_ACCESS_ROOT="$W" sh "$TOOL" ssh off
grep -q '^ssh=off$' "$W/etc/ncz/remote-access.conf"
sh -n "$TOOL"
# refusal when SSH_CONNECTION is set without --force
printf 'ssh=on\ntelnet=on\nfailsafe=on\n' > "$W/etc/ncz/remote-access.conf"
set +e
out=$(SSH_CONNECTION=1.2.3.4 NCZ_REMOTE_ACCESS_TEST=1 NCZ_REMOTE_ACCESS_ROOT="$W" sh "$TOOL" ssh off 2>&1)
rc=$?
set -e
[ "$rc" -ne 0 ] || { echo "ssh off should be refused over ssh" >&2; exit 1; }
printf '%s\n' "$out" | grep -q 'Refusing to disable SSH from a remote session; use --force' || { echo 'refusal message missing' >&2; exit 1; }
grep -q '^ssh=on$' "$W/etc/ncz/remote-access.conf" || { echo 'ssh was disabled despite refusal' >&2; exit 1; }
# --force allows it
set +e
out=$(SSH_CONNECTION=1.2.3.4 NCZ_REMOTE_ACCESS_TEST=1 NCZ_REMOTE_ACCESS_ROOT="$W" sh "$TOOL" --force ssh off 2>&1)
rc=$?
set -e
[ "$rc" = 0 ] || { echo "ssh off with --force failed" >&2; exit 1; }
grep -q '^ssh=off$' "$W/etc/ncz/remote-access.conf" || { echo 'ssh not disabled with --force' >&2; exit 1; }
# root override is for tests only
if NCZ_REMOTE_ACCESS_ROOT="$W" sh "$TOOL" status >/dev/null 2>&1; then echo "root override accepted outside tests" >&2; exit 1; fi
# failsafe off masks the unit; on unmasks it
cat > "$W/bin/systemctl" <<'EOF'
#!/bin/sh
echo "$*" >> "${SYSTEMCTL_LOG:?}"
case "$1" in cat) exit "${UNIT_PRESENT:-1}";; esac
exit 0
EOF
fs_out=$(SYSTEMCTL_LOG="$W/sc.log" PATH="$W/bin:$PATH" NCZ_REMOTE_ACCESS_TEST=1 NCZ_REMOTE_ACCESS_ROOT="$W" sh "$TOOL" failsafe off)
printf '%s\n' "$fs_out" | grep -q 'break-glass path' || { echo 'failsafe warning text not printed' >&2; exit 1; }
grep -q 'mask ncz-failsafe.service' "$W/sc.log" || { echo 'failsafe off did not mask the unit' >&2; exit 1; }
SYSTEMCTL_LOG="$W/sc.log" PATH="$W/bin:$PATH" NCZ_REMOTE_ACCESS_TEST=1 NCZ_REMOTE_ACCESS_ROOT="$W" sh "$TOOL" failsafe on >/dev/null
grep -q 'unmask ncz-failsafe.service' "$W/sc.log" || { echo 'failsafe on did not unmask the unit' >&2; exit 1; }
# telnet on with no service installed fails and leaves the recorded choice alone
printf 'telnet=off\nssh=on\nfailsafe=on\n' > "$W/etc/ncz/remote-access.conf"
if SYSTEMCTL_LOG="$W/sc.log" UNIT_PRESENT=1 PATH="$W/bin:$PATH" NCZ_REMOTE_ACCESS_TEST=1 NCZ_REMOTE_ACCESS_ROOT="$W" sh "$TOOL" telnet on >/dev/null 2>&1; then echo 'telnet on succeeded without a service' >&2; exit 1; fi
grep -q '^telnet=off$' "$W/etc/ncz/remote-access.conf" || { echo 'failed telnet on changed the recorded choice' >&2; exit 1; }
# off still masks and records when systemctl fails
printf '#!/bin/sh\nexit 1\n' > "$W/bin/systemctl.fail"
cp "$W/bin/systemctl" "$W/bin/systemctl.ok"; cp "$W/bin/systemctl.fail" "$W/bin/systemctl"
PATH="$W/bin:$PATH" NCZ_REMOTE_ACCESS_TEST=1 NCZ_REMOTE_ACCESS_ROOT="$W" sh "$TOOL" failsafe off >/dev/null 2>&1 || true
grep -q '^failsafe=off$' "$W/etc/ncz/remote-access.conf" || { echo 'failsafe off was not recorded when systemctl failed' >&2; exit 1; }
cp "$W/bin/systemctl.ok" "$W/bin/systemctl"
# conf parsing tolerates CRLF and trailing spaces
printf 'telnet=on\r\nssh=off \r\nfailsafe=on\n' > "$W/etc/ncz/remote-access.conf"
crlf_out=$(run status || true)
printf '%s\n' "$crlf_out" | grep -q '^ssh=off ' || { echo 'ssh=off with trailing space was read as on' >&2; exit 1; }
# telnet on starts exactly one listener when inetd is present
SYSTEMCTL_LOG="$W/sc2.log" UNIT_PRESENT=0 PATH="$W/bin:$PATH" NCZ_REMOTE_ACCESS_TEST=1 NCZ_REMOTE_ACCESS_ROOT="$W" sh "$TOOL" telnet on >/dev/null
[ "$(grep -c 'enable --now' "$W/sc2.log")" = 1 ] || { echo 'telnet on did not enable exactly one listener' >&2; exit 1; }
grep -q '^telnet=on$' "$W/etc/ncz/remote-access.conf" || { echo 'telnet on was not recorded' >&2; exit 1; }
# ssh on enables exactly one mechanism and disables the other (socket path)
printf 'telnet=on\nssh=off\nfailsafe=on\n' > "$W/etc/ncz/remote-access.conf"
: > "$W/sc3.log"
SYSTEMCTL_LOG="$W/sc3.log" PATH="$W/bin:$PATH" NCZ_REMOTE_ACCESS_TEST=1 NCZ_REMOTE_ACCESS_ROOT="$W" sh "$TOOL" ssh on >/dev/null
grep -q 'enable --now ssh.socket' "$W/sc3.log" || { echo 'ssh on did not enable ssh.socket' >&2; exit 1; }
grep -q 'disable --now ssh.service' "$W/sc3.log" || { echo 'ssh on did not disable ssh.service (dual listener)' >&2; exit 1; }
grep -q '^ssh=on$' "$W/etc/ncz/remote-access.conf" || { echo 'ssh on was not recorded' >&2; exit 1; }
# set_telnet preserves inetd.conf mode across the atomic rewrite
printf 'telnet\tstream\ttcp\tnowait\troot\t/usr/sbin/telnetd\n' > "$W/etc/inetd.conf"
chmod 0644 "$W/etc/inetd.conf"
PATH="$W/bin:$PATH" NCZ_REMOTE_ACCESS_TEST=1 NCZ_REMOTE_ACCESS_ROOT="$W" sh "$TOOL" telnet off >/dev/null 2>&1 || true
[ "$(stat -c '%a' "$W/etc/inetd.conf")" = 644 ] || { echo 'inetd.conf mode not preserved by atomic rewrite' >&2; exit 1; }
grep -q '^# ncz-disabled telnet' "$W/etc/inetd.conf" || { echo 'telnet off did not comment inetd.conf' >&2; exit 1; }
# concurrent writers must not clobber each other: the lock spans the whole
# read-modify-write+rename, so two keys set in parallel both survive.
# SYSTEMCTL_LOG is exported inside each subshell so the child `sh "$TOOL"`
# inherits it (a prefix assignment cannot precede a compound command).
printf 'telnet=on\nssh=on\nfailsafe=on\n' > "$W/etc/ncz/remote-access.conf"
( export SYSTEMCTL_LOG="$W/sc.log"; PATH="$W/bin:$PATH" NCZ_REMOTE_ACCESS_TEST=1 NCZ_REMOTE_ACCESS_ROOT="$W" sh "$TOOL" ssh off >/dev/null 2>&1 ) &
( export SYSTEMCTL_LOG="$W/sc.log"; PATH="$W/bin:$PATH" NCZ_REMOTE_ACCESS_TEST=1 NCZ_REMOTE_ACCESS_ROOT="$W" sh "$TOOL" failsafe off >/dev/null 2>&1 ) &
wait
grep -q '^ssh=off$' "$W/etc/ncz/remote-access.conf" || { echo 'concurrent ssh off was lost' >&2; exit 1; }
grep -q '^failsafe=off$' "$W/etc/ncz/remote-access.conf" || { echo 'concurrent failsafe off was lost' >&2; exit 1; }
grep -q '^telnet=on$' "$W/etc/ncz/remote-access.conf" || { echo 'untouched telnet key was clobbered' >&2; exit 1; }
[ "$(wc -l < "$W/etc/ncz/remote-access.conf")" = 3 ] || { echo 'config is never left partially written' >&2; exit 1; }
echo "remote access checks: 24 passed, 0 failed"
