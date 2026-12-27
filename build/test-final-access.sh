#!/bin/bash
set -eu
cd "$(dirname "$0")/.."
w=$(mktemp -d)
trap 'rm -rf "$w"' EXIT
mkdir -p "$w/etc"
printf 'telnet stream tcp\n' > "$w/etc/inetd.conf"
source <(sed -n '/^ncz_final_access() {/,/^}/p' preseed/late.sh | sed "s|/target|$w|g")
chroot() {
    case "$3" in
        disable)
            if [ "$4" = ncz-failsafe.service ]; then echo disabled > "$w/fs"
            else echo disabled > "$w/ssh"; fi ;;
        enable) echo enabled > "$w/ssh" ;;
        is-enabled) case "$4" in ssh.service) cat "$w/ssh" ;; ncz-failsafe.service) cat "$w/fs" ;; ssh.socket) echo "$socket" ;; openbsd-inetd.service) echo enabled ;; *) return 4 ;; esac ;;
    esac
}
_ncz_ssh=off _ncz_telnet=off _ncz_failsafe=off socket=disabled
echo enabled > "$w/ssh"
echo enabled > "$w/fs"
ncz_final_access
grep -qx 'ssh=off' "$w/etc/ncz/remote-access.verified"
if grep -q '^telnet ' "$w/etc/inetd.conf"; then exit 1; fi
socket=enabled
if ncz_final_access; then exit 1; fi
_ncz_ssh=on
ncz_final_access
if grep -q 'systemctl enable ssh' post-install/48-server-variant.sh; then exit 1; fi
_ncz_telnet=on
if ncz_final_access; then exit 1; fi
echo 'telnet stream tcp' > "$w/etc/inetd.conf"
ncz_final_access
grep -q 'ncz_ssh=off ncz_telnet=off ncz_failsafe=off' build/kvm-install-gate-gpt.sh
