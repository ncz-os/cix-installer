#!/usr/bin/env bash
# test-ensure-user.sh -- late.sh ncz_ensure_user: when d-i's user-setup left no regular account (the 2026-11-24
# hardware install: default name "ncz" collided with the image's system group), the operator's chosen account is
# created in the target from the chooser's stash, with the password on stdin only.
set -u
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LATE="$SCRIPT_DIR/../preseed/late.sh"
T="$(mktemp -d "${TMPDIR:-$SCRIPT_DIR}/.test-ensure-user.XXXXXX")"
trap 'rm -rf "$T"' EXIT
PASS=0; FAIL=0
ok() { echo "PASS: $1"; PASS=$((PASS + 1)); }
no() { echo "FAIL: $1"; FAIL=$((FAIL + 1)); }
awk '/^# NCZ-ENSURE-USER-BEGIN$/{f=1} f{print} /^# NCZ-ENSURE-USER-END$/{exit}' "$LATE" > "$T/fn.sh"
[ -s "$T/fn.sh" ] && ok "ncz_ensure_user extracted from late.sh" || { no "no NCZ-ENSURE-USER block in late.sh"; exit 1; }
. "$T/fn.sh"
mkdir -p "$T/bin"
# fake chroot: records the command and stdin; useradd appends a passwd row so a later check sees the account
cat > "$T/bin/chroot" <<'STUB'
#!/bin/sh
root=$1; shift
echo "$*" >> "$CHROOT_LOG"
case "$1" in
    useradd) for last; do :; done; echo "$last:x:1000:100::/home/$last:/bin/bash" >> "$root/etc/passwd" ;;
    chpasswd) cat > "$CHROOT_STDIN" ;;
esac
STUB
chmod +x "$T/bin/chroot"
export PATH="$T/bin:$PATH"
newt() { rm -rf "$T/t"; mkdir -p "$T/t/etc"; printf 'root:x:0:0::/root:/bin/bash\nsshd:x:100:65534::/run/sshd:/usr/sbin/nologin\n' > "$T/t/etc/passwd"
         printf 'root:x:0:\naudio:x:29:\nsudo:x:27:\nncz:x:987:\nusers:x:100:\n' > "$T/t/etc/group"; : > "$T/log"; : > "$T/stdin"; export CHROOT_LOG="$T/log" CHROOT_STDIN="$T/stdin"; }

newt; printf 'ncz\nPa55 w0rd!\n' > "$T/stash"
ncz_ensure_user "$T/t" "$T/stash" >/dev/null; rc=$?
[ "$rc" = 0 ] && grep -q '^useradd -m -s /bin/bash -g users -G audio,sudo -c ncz ncz$' "$T/log" \
    && ok "no regular account: created with primary group users and only the existing groups" || { no "account not created as expected (rc=$rc)"; cat "$T/log"; }
[ "$(cat "$T/stdin")" = 'ncz:Pa55 w0rd!' ] && ok "the password reaches chpasswd on stdin, exactly" || no "chpasswd stdin: $(cat "$T/stdin")"
grep -q 'Pa55' "$T/log" && no "the password appeared on a command line" || ok "the password never appears in a command line"
out="$(newt; printf 'ncz\nPa55 w0rd!\n' > "$T/stash"; ncz_ensure_user "$T/t" "$T/stash" 2>&1)"
printf '%s' "$out" | grep -q 'Pa55' && no "the password was logged" || ok "the password is never logged"

newt; printf 'ops\nsecret\n' > "$T/stash"; echo 'ops:x:1000:100::/home/ops:/bin/bash' >> "$T/t/etc/passwd"
ncz_ensure_user "$T/t" "$T/stash" >/dev/null
[ ! -s "$T/log" ] && ok "an existing regular account: nothing is done" || no "touched the target although an account exists"

newt; printf 'ops\n\n' > "$T/stash"
ncz_ensure_user "$T/t" "$T/stash" >/dev/null
grep -q '^useradd' "$T/log" && [ ! -s "$T/stdin" ] && ok "no password chosen: account created locked, chpasswd not run" || no "empty password handling"

newt; rm -f "$T/stash"
ncz_ensure_user "$T/t" "$T/stash" >/dev/null
[ ! -s "$T/log" ] && ok "no stash file: nothing is done" || no "acted without a stash"

newt; printf 'ops\nx\n' > "$T/stash"; sed -i.bak 's/1000:100/1/' "$T/t/etc/passwd" 2>/dev/null
echo 'svc:x:999:999::/var/lib/svc:/bin/bash' >> "$T/t/etc/passwd"
ncz_ensure_user "$T/t" "$T/stash" >/dev/null
grep -q '^useradd' "$T/log" && ok "a system account (uid < 1000) does not count as the operator's" || no "uid 999 treated as a regular account"
newt; printf 'ops\nx\n' > "$T/stash"; echo 'nol:x:1001:1001::/home/nol:/usr/sbin/nologin' >> "$T/t/etc/passwd"
ncz_ensure_user "$T/t" "$T/stash" >/dev/null
grep -q '^useradd' "$T/log" && ok "a nologin account is not a usable login (same filter as the greeter)" || no "nologin counted as usable"
echo "test-ensure-user: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
