#!/bin/sh
# ncz-ui.sh -- shared look of every NCZ d-i dialog (arm64 and amd64). Sourced by the helpers; POSIX sh (busybox ash).
#
#   ncz_ui_brand   "NCZ-OS 26.10 Cygnus"           (dialog frame titles; "NCZ-OS 26.10 Magnetar Server" on a server medium)
#   ncz_ui_title   "[n/8] NCZ-OS 26.10 Cygnus - ..." | "Magnetar Server - Step n of 7: ..." (dialog titles)
#   ncz_ui_variant "desktop" | "server"            (which medium this is; post-install/lib/ncz-brand.sh)
#   ncz_ui_id      "arm64 (Sky1) | build 7e1d9c2 | diagnostics login: root / rescue"  (last line of every dialog body)
#   ncz_ui_diag_login  "diagnostics login: root / rescue" (empty when ncz_diag=0), also in the boot banner
#
# The identity comes from the payload on the install medium (RELEASE, BUILD_VERSION, BUILD_ARCH); when a file is
# missing the plain product name and `uname -m` are used, so a dialog is never blank. Output is ASCII on purpose:
# the newt frontend runs in the C locale in early d-i and an em dash rendered "<ERR>" and cut the title.
# NCZ_UI_PAYLOAD overrides the payload directory (tests).

_ncz_ui_dir() {
    for _d in "${NCZ_UI_PAYLOAD:-}" /cdrom/ncz-payload /hd-media/ncz-payload /media/cdrom/ncz-payload /run/live/medium/ncz-payload; do
        [ -n "$_d" ] && [ -r "$_d/BUILD_VERSION" ] && { echo "$_d"; return 0; }
    done
    return 1
}

_ncz_ui_field() {   # file key -> value of KEY="value" (quotes stripped)
    [ -r "$1" ] || return 0
    # `read` returns non-zero on a final line with no trailing newline, so a
    # truncated/tampered file would silently lose that field. Consume the
    # partial line too (|| [ -n "$_l" ]) rather than dropping it.
    while IFS= read -r _l || [ -n "$_l" ]; do
        case "$_l" in "$2="*) _v=${_l#*=}; _v=${_v#\"}; _v=${_v%\"}; echo "$_v"; return 0 ;; esac
    done < "$1"
}

# ncz_ui_brand -- the product identity in every dialog frame title.
#
# AUTHORITATIVE FIRST (S1-1). The release identity must come from the build's
# own release.conf, which build/iso/patch-initrd-t2-kernel.py bakes into the
# initrd as /ncz/RELEASE at the same moment it bakes /preseed.cfg -- gated so a
# build whose release.conf is unreadable FAILS rather than shipping a stale
# identity. The medium's /ncz-payload/RELEASE (release.conf verbatim, staged by
# build/iso/write-usb-image.py) is the FALLBACK only: on a medium written from
# an older tree while the initrd was baked fresh (or a tampered/stale medium
# copy) the baked identity still wins, so the retired name can never reach the
# installer dialogs. The payload directory remains the source for build metadata
# (BUILD_VERSION / BUILD_ARCH, see ncz_ui_id below).
#
# Search order:
#   /ncz/RELEASE                       baked from release.conf (authoritative)
#   <payload dir>/RELEASE              install medium (fallback)
# NCZ_UI_RELEASE overrides the authoritative file (tests).
_ncz_ui_release_files() {
    [ -n "${NCZ_UI_RELEASE:-}" ] && printf '%s\n' "${NCZ_UI_RELEASE}"
    printf '%s\n' /ncz/RELEASE
    _dir=$(_ncz_ui_dir) && printf '%s\n' "$_dir/RELEASE"
}

ncz_ui_brand() {
    _rv=""; _rc=""
    for _f in $(_ncz_ui_release_files); do
        [ -r "$_f" ] || continue
        _rv=$(_ncz_ui_field "$_f" NCZ_RELEASE_VERSION)
        _rc=$(_ncz_ui_field "$_f" NCZ_RELEASE_CODENAME)
        [ -n "$_rv$_rc" ] && break
    done
    _ncz_lbl="NCZ-OS${_rv:+ $_rv}${_rc:+ $_rc}"
    # A Magnetar Server medium names its edition instead of the desktop
    # codename (post-install/lib/ncz-brand.sh); a desktop medium prints the
    # line above unchanged.
    if [ "$(ncz_ui_variant)" = server ] && _ncz_ui_brand_lib; then
        _ncz_lbl=$(ncz_brand_label server "$_ncz_lbl" NCZ-OS "$_rv")
    fi
    echo "$_ncz_lbl"
}

# ncz_ui_unified_brand -- on-screen identity for the converged profile chooser.
ncz_ui_unified_brand() {
    ncz_ui_brand
}

# _ncz_ui_brand_lib -- source the medium's post-install/lib/ncz-brand.sh, the one
# place that names the server edition. NCZ_BRAND_SH overrides (tests). Returns 1
# when it cannot be found.
_ncz_ui_brand_lib() {
    command -v ncz_brand_label >/dev/null 2>&1 && return 0
    _ncz_bdir=$(_ncz_ui_dir) || _ncz_bdir=""
    for _ncz_bl in "${NCZ_BRAND_SH:-}" \
                   "${NCZ_MEDIA_DIR:+$NCZ_MEDIA_DIR/post-install/lib/ncz-brand.sh}" \
                   "${_ncz_bdir:+$_ncz_bdir/post-install/lib/ncz-brand.sh}"; do
        [ -n "$_ncz_bl" ] && [ -r "$_ncz_bl" ] && . "$_ncz_bl" && return 0
    done
    return 1
}

# ncz_ui_variant -- "server" when the install medium is a Magnetar Server medium
# (its ncz-payload/ carries ncz-fetch-payload.manifest), else "desktop". Read from
# the medium, which partman/early_command has mounted (NCZ_MEDIA_DIR) before the
# first operator-facing dialog. NCZ_UI_VARIANT=server|desktop overrides (tests).
ncz_ui_variant() {
    case "${NCZ_UI_VARIANT:-}" in server|desktop) echo "$NCZ_UI_VARIANT"; return 0 ;; esac
    _ncz_vdir=$(_ncz_ui_dir) || _ncz_vdir=""
    if _ncz_ui_brand_lib; then
        ncz_brand_medium_variant "${NCZ_MEDIA_DIR:-}" "$_ncz_vdir"
        return 0
    fi
    # No helper on the medium: the same marker tests, so a server medium never
    # falls back to the desktop flow just because a file is missing. The fetch
    # manifest exists only on an online server medium; a SELF-CONTAINED server
    # medium (no manifest) identifies itself with MEDIUM_VARIANT=server.
    for _ncz_vd in "${NCZ_MEDIA_DIR:-}" "$_ncz_vdir"; do
        [ -n "$_ncz_vd" ] || continue
        # The marker wins (an online DESKTOP medium also carries the manifest).
        if [ -r "$_ncz_vd/MEDIUM_VARIANT" ]; then
            case "$(tr -d ' \t\r\n' < "$_ncz_vd/MEDIUM_VARIANT" 2>/dev/null)" in
                server) echo server; return 0 ;;
                desktop) echo desktop; return 0 ;;
            esac
        fi
        [ -f "$_ncz_vd/ncz-fetch-payload.manifest" ] && { echo server; return 0; }
    done
    echo desktop
}

# The installer diagnostics login (preseed/diag-console.sh, network-console) is the documented
# rescue-partition login, root / rescue (docs/RECOVERY-LOGINS.md). It exists only in the installer
# environment and is shown on every console while the installer runs. ncz_diag_pw=<pw> on the boot
# line replaces it (the value is then not shown); ncz_diag=0 turns diagnostics off.
NCZ_DIAG_LOGIN_DEFAULT=rescue
ncz_ui_diag_login() {
    _ncz_cl=$(cat "${NCZ_UI_CMDLINE:-/proc/cmdline}" 2>/dev/null)
    _ncz_dg=""; _ncz_pw=""
    for _t in $_ncz_cl; do
        case "$_t" in ncz_diag=*) _ncz_dg=${_t#ncz_diag=} ;; ncz_diag_pw=*) _ncz_pw=set ;; esac
    done
    case "$_ncz_dg" in 0|off|no|false|disable|disabled) return 0 ;; esac
    if [ -n "$_ncz_pw" ]; then echo "diagnostics login: root / set by ncz_diag_pw"
    else echo "diagnostics login: root / $NCZ_DIAG_LOGIN_DEFAULT"; fi
}

# ncz_ui_step <n> -- "[n/TOTAL] " prefix for a dialog Description line, the
# persistent per-stage mark docs/INSTALLER-BOOT-UX.md names as not built
# ("a persistent stage list with per-stage marks"). This is debconf's own
# Description field, not a bespoke overlay -- every dialog already carries
# one line of brand text via ncz_ui_brand; this just numbers it. TOTAL is the
# count of real operator-facing screens in the actual partman/early_command
# sequence (preseed/preseed.cfg): region(1), username/password/confirm(3),
# components(1), disk/root-fs/erase-confirm(3) = 8. hostname-suggest.sh and
# locale-keyboard-chooser.sh are NOT in that sequence (hostname is automatic;
# locale-keyboard-chooser.sh is not invoked by early_command) so they are not
# numbered and do not count toward TOTAL.
NCZ_UI_TOTAL_STEPS=8
ncz_ui_converged() {
    _ncz_vdir=${NCZ_MEDIA_DIR:-$(_ncz_ui_dir)}
    [ -r "$_ncz_vdir/MEDIUM_VARIANT" ] && [ "$(tr -d ' \t\r\n' < "$_ncz_vdir/MEDIUM_VARIANT")" = converged ]
}
ncz_ui_step_total() {
    if ncz_ui_converged; then
        case "${NCZ_UI_DISK_COUNT:-1}" in *[!0-9]*|'') echo 8 ;; 1) echo 8 ;; *) echo 9 ;; esac
    else echo "$NCZ_UI_TOTAL_STEPS"; fi
}
ncz_ui_step() {
    _ncz_step=$1
    if ncz_ui_converged; then
        case "$_ncz_step" in 1|2|3|4|5|6|7|8) _ncz_step=$((_ncz_step + 1)) ;; esac
        # The converged profile chooser is step 1; disk selection is optional.
        [ "$_ncz_step" -eq 9 ] && [ "$(ncz_ui_step_total)" = 8 ] && _ncz_step=8
    fi
    echo "[${_ncz_step}/$(ncz_ui_step_total)] "
}

# ncz_disk_label <dev> -- one consistent disk identity used on EVERY installer
# page that names a disk (the hardware summary, the target-disk selector, the
# erase confirmation, the progress bar).
#
# The bare device path is NOT a safe identity: Linux nvme numbering can swap
# between boots (nvme0n1 / nvme1n1), so the operator is shown model, size,
# device and the last six characters of the serial.
#
#   <model> <size>GB  <dev>  serial <last-6 chars>
#
#   model:  /sys/block/<d>/device/model, cleaned (commas become spaces, spaces
#           collapsed, no tabs/newlines). "unknown model" when absent. Truncated
#           (never the device path or the serial tail) so the whole text stays
#           under 70 columns.
#   size:   /sys/block/<d>/size in 512-byte sectors -> integer GB. "?" when absent.
#   dev:    the path as given, unchanged.
#   serial: /sys/block/<d>/device/serial when present (NVMe has it; SATA disks
#           usually do not). The tail is the last 6 characters. The "serial ..."
#           part is OMITTED CLEANLY when there is no serial -- never printed empty.
#
# NCZ_SYSFS_ROOT overrides /sys for tests (it is used only here).
NCZ_SYSFS_ROOT="${NCZ_SYSFS_ROOT:-/sys}"
# The live value always wins: a caller that exports NCZ_SYSFS_ROOT (tests, or a
# later . ncz-ui.sh) must not be overridden by the value baked in at source time.
_ncz_sysfs_live="${NCZ_SYSFS_ROOT:-}"
ncz_disk_label() {
    # Re-read the live root on every call so an environment change made after
    # sourcing is honoured (the tests set NCZ_SYSFS_ROOT per fixture).
    NCZ_SYSFS_ROOT="${NCZ_SYSFS_ROOT:-$_ncz_sysfs_live}"
    _dl_dev="$1"
    _dl_base="${_dl_dev##*/}"
    # _dl_root is a PRIVATE copy: it is never named SYS, so it cannot be shadowed
    # by hw-summary.sh's global SYS="${NCZ_HW_SYS:-/sys}" assignment or by any
    # future `local SYS` inside the probe functions (dash/bash local is dynamic).
    _dl_root="${NCZ_SYSFS_ROOT:-/sys}"
    _dl_sys="$_dl_root/block/$_dl_base"
    # -- model (cleaned, truncated) --
    _dl_m=""
    if [ -r "$_dl_sys/device/model" ]; then
        _dl_m=$(tr -d '\t\r\n' < "$_dl_sys/device/model" 2>/dev/null)
        _dl_m=$(printf '%s' "$_dl_m" | sed 's/  */ /g; s/^ //; s/ $//; s/,/ /g')
    fi
    [ -n "$_dl_m" ] || _dl_m="unknown model"
    # -- size --
    _dl_s=""
    if [ -r "$_dl_sys/size" ]; then
        _dl_sz=$(cat "$_dl_sys/size" 2>/dev/null)
        case "$_dl_sz" in
            ''|*[!0-9]*) _dl_s="?" ;;
            *) _dl_s=$(awk -v s="$_dl_sz" 'BEGIN{printf "%.0f", s*512/1e9}') ;;
        esac
    else
        _dl_s="?"
    fi
    # -- serial (tail only; omit the part when absent) --
    # The tail is taken with cut, not ${var##*?????}: busybox ash does not
    # support '?' in shell pattern strips and treats them as literal '?'.
    _dl_ser=""
    if [ -r "$_dl_sys/device/serial" ]; then
        _dl_se=$(tr -d '\t\r\n' < "$_dl_sys/device/serial" 2>/dev/null)
        if [ -n "$_dl_se" ]; then
            # Last 6 characters: start at length-5 (or 1 for shorter serials).
            _dl_ln=$(printf '%s' "$_dl_se" | wc -c | tr -d ' ')
            _dl_st=$(($_dl_ln - 5))
            [ "$_dl_st" -lt 1 ] && _dl_st=1
            _dl_se=$(printf '%s' "$_dl_se" | cut -c"$_dl_st-")
            _dl_ser="serial $_dl_se"
        fi
    fi
    # -- assemble "<model> <size>GB <dev>" --
    _dl_core="$_dl_m $_dl_s GB $_dl_dev"
    # Truncate the MODEL (never the device path or the serial tail) so that
    # "core + optional '  serial tail'" stays under 70 columns:
    #   with serial:  len(core) + 2 + len(_dl_ser) <= 70
    #   without:      len(core) <= 70
    if [ -n "$_dl_ser" ]; then _dl_limit=$((70 - ${#_dl_ser} - 2)); else _dl_limit=70; fi
    if [ ${#_dl_core} -gt "$_dl_limit" ]; then
        # core is "<model> <size>GB <dev>". Shorten the model; keep the rest intact.
        # 4 = "  GB " separator + at least one model character.
        _dl_cut=$((${#_dl_core} - ${#_dl_s} - 4 - ${#_dl_dev} + 1))
        [ "$_dl_cut" -lt 1 ] && _dl_cut=1
        _dl_m=$(printf '%s' "$_dl_m" | cut -c1-"$_dl_cut")
        _dl_core="$_dl_m $_dl_s GB $_dl_dev"
        # If the size grew unexpectedly, trim the model again (still never the dev).
        _dl_left=$(($_dl_limit - ${#_dl_core}))
        if [ "$_dl_left" -lt 0 ]; then
            _dl_cut=$(( ${#_dl_m} + _dl_left - 1 ))
            [ "$_dl_cut" -lt 1 ] && _dl_cut=1
            _dl_m=$(printf '%s' "$_dl_m" | cut -c1-"$_dl_cut")
            _dl_core="$_dl_m $_dl_s GB $_dl_dev"
        fi
    fi
    if [ -n "$_dl_ser" ]; then
        printf '%s  %s\n' "$_dl_core" "$_dl_ser"
    else
        printf '%s\n' "$_dl_core"
    fi
}

# ncz_ui_title N DESKTOP_TEXT SERVER_ACTION -- one dialog title (debconf Description).
#   desktop medium: "[N/8] NCZ-OS 26.10 Cygnus - DESKTOP_TEXT", exactly the title the
#                   dialogs carried before (no step mark when N is empty)
#   server medium:  "Magnetar Server - Step n of 7: SERVER_ACTION". The full edition
#                   name ("NCZ-OS 26.10 Magnetar Server") is on the id line (ncz_ui_id),
#                   so the title fits d-i's ~61 columns. A server medium has no
#                   component dialog (step 5): disk / root fs / erase confirm are
#                   steps 5, 6 and 7 of 7. N empty: "Magnetar Server - SERVER_ACTION".
ncz_ui_title() {
    if ncz_ui_converged; then
        [ -n "$1" ] && echo "$(ncz_ui_step "$1")$(ncz_ui_unified_brand) - $2" || echo "$(ncz_ui_unified_brand) - $2"
        return 0
    fi
    if [ "$(ncz_ui_variant)" = server ] && _ncz_ui_brand_lib; then
        if [ -n "$1" ]; then
            _ncz_sn=$1
            [ "$_ncz_sn" -gt 5 ] 2>/dev/null && _ncz_sn=$((_ncz_sn - 1))
            echo "${NCZ_SERVER_EDITION} - Step ${_ncz_sn} of $((NCZ_UI_TOTAL_STEPS - 1)): $3"
        else
            echo "${NCZ_SERVER_EDITION} - $3"
        fi
        return 0
    fi
    if [ -n "$1" ]; then
        echo "$(ncz_ui_step "$1")$(ncz_ui_brand) - $2"
    else
        echo "$(ncz_ui_brand) - $2"
    fi
}

ncz_ui_id() {
    _arch=""; _bv=""
    if _dir=$(_ncz_ui_dir); then
        [ -r "$_dir/BUILD_ARCH" ] && read -r _arch < "$_dir/BUILD_ARCH"
        [ -r "$_dir/BUILD_VERSION" ] && read -r _bv < "$_dir/BUILD_VERSION"
    fi
    [ -n "$_arch" ] || case "$(uname -m 2>/dev/null)" in aarch64) _arch=arm64 ;; x86_64) _arch=amd64 ;; *) _arch=$(uname -m 2>/dev/null) ;; esac
    # Only label arm64 as Sky1 when the hardware actually matches: the Cix
    # Sky1 (CP8180) SoC reports itself in /proc/cpuinfo and its device-tree
    # compatible strings, the same probe 50-brand.sh's ncz-hw-brand uses.
    # Any other arm64 board keeps the plain arch name.
    case "$_arch" in
        arm64)
            # NCZ_UI_SKY1 is a test seam (build/test-ncz-ui.sh): it decides the
            # probe outcome instead of reading host hardware.
            case "${NCZ_UI_SKY1:-}" in
                1) _is_sky1=1 ;;
                0) _is_sky1=0 ;;
                *) if grep -qi 'sky1\|cp8180\|cix' /proc/cpuinfo \
                         /sys/firmware/devicetree/base/compatible 2>/dev/null; then
                        _is_sky1=1
                    else
                        _is_sky1=0
                    fi
                    ;;
            esac
            [ "$_is_sky1" = 1 ] && _arch="arm64 (Sky1)"
            ;;
    esac
    _dl=$(ncz_ui_diag_login)
    # A server medium's dialog titles carry only "Magnetar Server"; the full
    # edition name leads the id line instead.
    _ncz_idb=""
    [ "$(ncz_ui_variant)" = server ] && _ncz_idb="$(ncz_ui_brand) | "
    echo "${_ncz_idb}${_arch}${_bv:+ | build ${_bv##*-}}${_dl:+ | $_dl}"
}
