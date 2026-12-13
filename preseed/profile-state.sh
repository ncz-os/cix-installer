#!/bin/sh
# Shared profile lookup for installer helpers.
ncz_get_profile() {
    if [ -n "${NCZ_PROFILE_FILE:-}" ]; then
        _ncz_profile_files="$NCZ_PROFILE_FILE"
    else
        _ncz_profile_files="${NCZ_TMP:-/tmp}/ncz-profile /etc/cix-installer/PROFILE /target/etc/cix-installer/PROFILE ${NCZ_PROFILE_STATE:-/var/lib/ncz-profile/PROFILE}"
    fi
    for _ncz_profile_file in $_ncz_profile_files; do
        [ -r "$_ncz_profile_file" ] || continue
        IFS= read -r _ncz_profile_value < "$_ncz_profile_file" || :
        case "$_ncz_profile_value" in desktop|server) printf '%s\n' "$_ncz_profile_value"; return 0 ;; esac
    done
    case "${NCZ_VARIANT:-}" in desktop|server) printf '%s\n' "$NCZ_VARIANT"; return 0 ;; esac
    printf '%s\n' desktop
}
