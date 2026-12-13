#!/bin/bash
# pam-systemd-user.sh -- put the user-manager PAM service where Debian's libpam looks.
#
# systemd (262.x in Debian testing) ships its user-manager stack only as
# /usr/lib/pam.d/systemd-user. Debian's libpam0g 1.7.0-x does read that file, but it logs
#   PAM (systemd-user) /usr/lib/pam.d is not supported on this system; see
#   /usr/share/doc/libpam0g/Debian-PAM-MiniPolicy.gz
# on every user-manager start (twice per login: the greeter user and the real user), and nothing
# provides /etc/pam.d/systemd-user. Measured 2026-11-30 in a debian:testing container: with only the
# vendor file the message appears and the vendor stack still runs; with /etc/pam.d/systemd-user
# linked to it the message is gone and the same stack runs. So this is log noise, not a functional
# bug, and the link keeps following the package (a copy would go stale).
#
# ncz_link_systemd_user_pam [ROOT]   ROOT defaults to the running system ("") and exists for tests.
# An existing /etc/pam.d/systemd-user (admin file or an earlier link) is never replaced.
ncz_link_systemd_user_pam() {
    local root="${1:-}"
    local vendor="$root/usr/lib/pam.d/systemd-user" etc="$root/etc/pam.d/systemd-user"
    [ -f "$vendor" ] || return 0
    if [ -e "$etc" ] || [ -L "$etc" ]; then return 0; fi
    mkdir -p "$root/etc/pam.d" && ln -s /usr/lib/pam.d/systemd-user "$etc"
}
