#!/bin/sh
# shellcheck shell=busybox
# Sourced by the base installer and late_command.
ncz_install_unsafe_io() {
    local config="$1/etc/dpkg/dpkg.cfg.d/ncz-install-unsafe-io"
    local cmdline="${2:-/proc/cmdline}"
    if grep -Eq '(^|[[:space:]])ncz_unsafe_io=0([[:space:]]|$)' "$cmdline" 2>/dev/null ||
        [ "$(debconf-get ncz_unsafe_io 2>/dev/null)" = 0 ]; then
        rm -f "$config"
    else
        mkdir -p "${config%/*}" && printf '%s\n' force-unsafe-io > "$config"
    fi
}
