# kvm-gate-profile-lib.sh -- the install PROFILE expectations of the KVM
# install gate (build/kvm-install-gate-gpt.sh).
#
# Sourced by the gate AND by build/test-kvm-gate-profile.sh, so the decision
# logic is one copy under test: the test asserts the SAME table the gate
# runs, not a copy of it.
#
# A converged medium (MEDIUM_VARIANT=converged) offers the operator a profile
# choice before anything else: desktop (a graphical workstation) or server (a
# console system). The choice reaches the installer through the
# ncz_profile= kernel-cmdline seam (preseed/profile-chooser.sh reads it), and
# the gate drives it with NCZ_GATE_PROFILE=desktop|server.
#
# The table below is the whole contract:
#
#   profile  layers                                          first boot
#   desktop  base.squashfs + the desktop layer set           graphical.target
#            (desktop.squashfs, desktop-hotfix.squashfs,
#             desktop.overlay-manifest)
#   server   base.squashfs + the server layer set            multi-user.target
#            (ncz-assets-<arch>.tar.gz, ncz-pool-<arch>.tar.gz)
#
#   desktop  REQUIRES a greeter, the desktop layer and PROFILE=desktop
#   server   FORBIDS a greeter, the desktop layer and any desktop package,
#            and REQUIRES PROFILE=server
#
# NCZ_GATE_PROFILE unset = the legacy single-profile media: it wrote no
# PROFILE record and carries no profile layers, so the gate asserts nothing
# about a profile.

# ncz_gate_profile_layers PROFILE ARCH [PAYLOAD_DIR] prints the expected files.
ncz_gate_profile_layers() {
    local profile="${1:-}" arch="${2:-}"
    case "$profile" in
        desktop)
            printf 'base.squashfs desktop.squashfs desktop.overlay-manifest'
            if [ -n "${3:-}" ] && [ -f "$3/desktop-hotfix.squashfs" ]; then
                printf ' desktop-hotfix.squashfs desktop-hotfix.overlay-manifest'
            fi
            printf '\n' ;;
        server)
            printf 'base.squashfs ncz-assets-%s.tar.gz ncz-pool-%s.tar.gz\n' "$arch" "$arch" ;;
        *) printf '\n' ;;
    esac
}

# ncz_gate_profile_first_boot PROFILE -> the systemd target the profile's
# first boot must reach.
ncz_gate_profile_first_boot() {
    case "${1:-}" in
        desktop) printf 'graphical.target\n' ;;
        server)  printf 'multi-user.target\n' ;;
        *)       printf '\n' ;;
    esac
}

# Compare the guest's verified-file evidence with the original release pins.
# Unknown files, wrong digests and missing files each fail the profile gate.
ncz_gate_profile_fetched() {
    local pins="$1" transcript="$2"
    [ -s "$pins" ] && [ -s "$transcript" ] || return 1
    awk 'NR == FNR {
             if ($0 !~ /^#/ && NF == 4) { want[$1] = "sha256=" $2; n++ }
             next
         }
         $1 == "[FETCH]" && $3 == "verified" {
             if (!($2 in want) || $4 != want[$2]) bad = 1
             seen[$2] = 1
         }
         END {
             for (file in want) if (!(file in seen)) bad = 1
             exit (!n || bad)
         }' "$pins" "$transcript"
}

# ncz_gate_profile_wants_greeter PROFILE -> 0 when the profile must carry a
# greeter, 1 when it must NOT. An unknown profile returns 2 (no claim), so
# an unknown profile can never pass a greeter check by accident.
ncz_gate_profile_wants_greeter() {
    case "${1:-}" in
        desktop) printf '0\n' ;;
        server)  printf '1\n' ;;
        *)       printf '2\n' ;;
    esac
}

# ncz_gate_profile_wants_desktop_layer PROFILE -> 0 when the profile must
# carry the desktop layer, 1 when it must NOT, 2 for an unknown profile.
ncz_gate_profile_wants_desktop_layer() {
    case "${1:-}" in
        desktop) printf '0\n' ;;
        server)  printf '1\n' ;;
        *)       printf '2\n' ;;
    esac
}

# ncz_gate_profile_forbids_desktop_packages PROFILE -> 0 when the profile may
# carry desktop packages, 1 when it must NOT, 2 for an unknown profile.
ncz_gate_profile_forbids_desktop_packages() {
    case "${1:-}" in
        desktop) printf '0\n' ;;
        server)  printf '1\n' ;;
        *)       printf '2\n' ;;
    esac
}

# ncz_gate_profile_cmdline_value PROFILE -> the value the gate puts on the
# kernel cmdline as ncz_profile=, i.e. what preseed/profile-chooser.sh
# reads. Empty for an unknown profile.
ncz_gate_profile_cmdline_value() {
    case "${1:-}" in
        desktop|server) printf '%s\n' "$1" ;;
        *)              printf '\n' ;;
    esac
}

# ncz_asset_names -- the entry names of a debugfs "ls -p" listing, one per
# line, without the trailing slash.
#
# debugfs's "ls -p" prints ONE LINE PER ENTRY, and the line is the full path
# of the entry: "/inode/mode/uid/gid/name/size/". A directory carries a
# trailing "/" (the last field is empty). The names are therefore the
# SECOND-TO-LAST field of the path, and the trailing slash has to go: a
# directory named "rescue" is listed as ".../rescue//" and a plain match for
# "rescue" would never find it.
#
# This is the same reading build/verify-installed-target.sh does (its
# lsnames()); the trailing slash is stripped there too.
ncz_asset_names() {
    awk -F/ 'NF>=6 && $6!="." && $6!=".." {
                n=$6; sub(/\/+$/, "", n); if (n != "") print n
            }'
}

# ncz_assets_present LISTFILE NAME... -> 0 when every NAME is in the listing,
# 1 otherwise. The listing is a file of debugfs "ls -p" lines.
ncz_assets_present() {
    local list="$1"; shift
    local want
    [ -s "$list" ] || return 1
    local names
    names="$(ncz_asset_names < "$list")"
    for want in "$@"; do
        printf '%s\n' "$names" | grep -qx -- "$want" || return 1
    done
    return 0
}

# ncz_gate_profile_valid PROFILE -> 0 when PROFILE is empty (the legacy
# single-profile media) or one of the known profiles.
ncz_gate_profile_valid() {
    case "${1:-}" in
        ""|desktop|server) return 0 ;;
        *) return 1 ;;
    esac
}

# ncz_installed_pkg_installed STATUS_FILE PACKAGE -- is PACKAGE installed?
#
# Reads dpkg's status file the way dpkg does: a stanza is a set of
# RFC822-ish fields separated by a BLANK line, and the field order inside a
# stanza is NOT guaranteed. So the whole file is read once and each stanza is
# parsed into its own Package/Status pair; a package counts as installed only
# when its Status field's STATE is exactly "installed" (the field is
# "<want> <error> <state>", e.g. "install ok installed"). A "config-files"
# or "not-installed" state is NOT installed, and a wanted-but-absent package
# is NOT installed either.
#
# Parsed in one awk pass (not a per-package pass): the file is read once, so
# the answer does not depend on how many packages are asked about, and a
# malformed stanza cannot leak a previous stanza's package name.
ncz_installed_pkg_installed() {
    local status_file="$1" pkg="$2"
    [ -s "$status_file" ] || return 1
    awk -v want="$pkg" '
        function flush(   st, n, f, state) {
            if (pk != "" && st != "") {
                # Status: <want> <error> <state>
                n = split(st, f, /[ \t]+/)
                state = (n >= 3) ? f[3] : ""
                if (pk == want && state == "installed") { found = 1 }
            }
            pk = ""; st = ""
        }
        /^[ \t]*$/            { flush(); next }
        /^Package:/           { flush(); pk = $2; next }
        /^Status:/            { st = $0; sub(/^Status:[ \t]*/, "", st); next }
        END                   { flush(); exit(found ? 0 : 1) }
    ' "$status_file"
}

# ncz_desktop_pkg_leak STATUS_FILE -> the desktop packages that ARE installed
# on the root, space separated (empty when there is no leak).
#
# The list is the one the server gate already proved on the Magnetar server
# root (post-install/20-desktop.sh installs exactly these for the desktop
# profile). The server profile skips that hook, so any of them on a server
# root is a profile leak.
ncz_desktop_pkg_leak() {
    local status_file="$1" p leak=""
    [ -s "$status_file" ] || return 1
    for p in greetd libgtk-4-1 xwayland swaybg fuzzel foot lightdm gdm3 \
             google-chrome-stable ncz-singularity-desktop; do
        if ncz_installed_pkg_installed "$status_file" "$p"; then
            leak="$leak $p"
        fi
    done
    printf '%s' "${leak# }"
    [ -n "${leak# }" ]
}

# ncz_boot_has_login_prompt LOG -- did the boot log show a console login
# prompt?
#
# The serial getty prints "<host> login:" and the login prompt is the LAST
# thing before the operator types. The match is anchored to the END of the
# line (the prompt has nothing after it) and the host part must look like a
# hostname, so a service message that merely contains the word "login" in the
# middle of a line cannot satisfy it.
ncz_boot_has_login_prompt() {
    local log="$1"
    [ -s "$log" ] || return 1
    grep -aqE '^[[:alnum:]][[:alnum:]._-]* login:[[:space:]]*$' "$log"
}
