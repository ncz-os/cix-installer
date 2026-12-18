#!/bin/sh
# component-selector.sh — NCZ installer interactive COMPONENT SELECTOR.
# Invoked from preseed/early_command (see preseed.cfg), before
# disk-fs-chooser.sh, so the rescue-partition choice is available when
# disk-fs-chooser.sh builds its partman recipe.
#
# WHY a custom chooser (same reasoning as the two existing choosers): the install
# medium boots d-i at priority=critical so finish-install auto-reboots cleanly. At
# critical priority EVERY d-i native question is auto-answered silently. The
# only thing that IS shown is a question explicitly db_input'd at CRITICAL
# priority. So we register our own cdebconf `multiselect` template and
# db_input it at CRITICAL, which forces a real on-screen prompt even under
# the critical threshold.
#
# WHAT IT TOGGLES (three opt-OUT toggles; default = all selected = today's
# behaviour, so an operator who accepts the prompt unchanged gets exactly
# what the previous installer shipped):
#
#   desktop             — Singularity desktop overlay (desktop.squashfs) +
#                         desktop-only post-install hooks (greeter, brand,
#                         boot-splash, Vivaldi, Chrome, wallpaper rotator,
#                         etc.). OFF = console-only system, default rEFInd
#                         entry retargeted at cixmini-console.
#   mgmt-container      — ncz-recovery systemd-nspawn container (38-recovery-
#                         container.sh). OFF = no recovery tier installed.
#   rescue-partition    — 4096 MB NCZRESCUE ext4 partition (72-rescue-partition.sh).
#                         OFF = partman recipe drops the rescue stanza (root
#                         partition becomes p2; total 2-partition recipe).
#                         TOUCHES PARTITIONING — disk-fs-chooser.sh reads
#                         /tmp/ncz-components and reuses its fail-closed
#                         pattern (verify pin before wipe, exact recipe match).
#
# Internal compatibility tokens:
#   browsers and wallpaper-rotator are not shown to the operator. They are
#   automatically enabled when desktop is enabled, and disabled when desktop is
#   disabled, so existing post-install hook gates can keep reading their
#   COMPONENTS_<name> bits.
#
# NOTHING SELECTED is an answer, not a missing one (2026-10-13, Macmini5,1 report:
# the operator unticked every visible item and got the full install). The record
# then holds the single token `none`, which matches no component in any
# consumer's ",<list>," test. An empty record is never written.
#
# Persistence: one answer, written once per boot by this script, in this order:
#   /var/lib/ncz-components/COMPONENTS  — the authoritative d-i record
#                                         (ramdisk, outside /tmp, survives partman)
#   /tmp/ncz-components                 — byte-identical mirror, consumed by disk-fs-chooser.sh
#                                         (partman/early_command, d-i env)
#                                         and extract-rootfs.sh
#                                         (partman/late_command, d-i env).
#   /target/usr/local/lib/cix-installer/COMPONENTS
#                                       — consumed by post-install hooks
#                                         (run-all.sh, 70-bootloader.sh) that
#                                         run inside the chroot.
# Both empty / both carry the full list: an operator who accepts the default
# ("all selected") is bit-identical to a pre-component-selector install.
#
# SAFETY DOCTRINE: this script is NOT destructive on its own — it only writes
# the record. The destructive peers (disk-fs-chooser.sh for rescue-partition,
# the debootstrap stub for the desktop overlay, run-all.sh for the hooks) each
# re-read it. On an INTERACTIVE install the --prompt run never substitutes the
# default for the operator's answer: if the dialog cannot be shown or completed
# it prints a FATAL line on the console and exits non-zero, and
# partman/early_command stops the install before any disk is touched. Every
# answer and every failure is also sent to syslog (tag ncz-components), which d-i
# copies to /var/log/installer/syslog on the target.
#
# TEST/UNATTENDED override: kernel cmdline `ncz_components=desktop,mgmt-container,...`
# (comma-separated, matching the multiselect answer format) skips the prompt
# entirely (`ncz_components=none` = no optional component). There is NO prompt timeout any more: the prompt is synchronous
# (see the prompt block for why the old 90s poll-and-kill design corrupted
# the cdebconf protocol stream and wedged every metal install); headless
# runs MUST pass ncz_components=. Legacy explicit browsers/wallpaper-rotator tokens are accepted
# harmlessly, but desktop remains the source of truth for both. Empty + absent
# override → prompt is shown. This is how the KVM install gate and any other
# unattended pipeline runs without a human present.
set +e

. "${NCZ_CONFMODULE:-/usr/share/debconf/confmodule}" 2>/dev/null || . /usr/lib/cdebconf/confmodule 2>/dev/null || true
# ONCE PER BOOT: a completed --prompt run leaves $NCZ_TMP/.ncz-components-done; any later run (partman restarted,
# early_command replayed) keeps the saved $NCZ_TMP/ncz-components answer and never shows the dialog again.
NCZ_TMP="${NCZ_TMP:-/tmp}"
DONE="$NCZ_TMP/.ncz-components-done"
NCZ_COMP_STATE="${NCZ_COMP_STATE:-/var/lib/ncz-components}"
NCZ_TARGET="${NCZ_TARGET:-/target}"
# shared NCZ dialog look (brand in the frame title, arch + build on the last body line); optional, never fatal
for _ncz_u in "${NCZ_UI_SH:-}" /ncz/ncz-ui.sh /cdrom/ncz-payload/ncz-ui.sh "$(dirname "$0")/ncz-ui.sh"; do
    [ -n "$_ncz_u" ] && [ -r "$_ncz_u" ] && . "$_ncz_u" && break
done
command -v ncz_ui_brand >/dev/null 2>&1 || { ncz_ui_brand() { echo "NCZ-OS"; }; ncz_ui_id() { echo ""; }; ncz_ui_step() { echo "[${1}/8] "; }; }

# MAGNETAR SERVER: a server medium (its ncz-payload/ carries ncz-fetch-payload.manifest;
# post-install/lib/ncz-brand.sh) has no desktop layer and no optional-component dialog.
# Its record is fixed: the rescue partition, which the documented server menu
# (Console + Rescue Partition) needs, and nothing else -- exactly what the server KVM
# gate installs with ncz_components=rescue-partition. Every consumer below
# (disk-fs-chooser.sh, the debootstrap stub, late.sh's BUILD_VARIANT/COMPONENTS_*
# bits, run-all.sh) reads the same record it reads for that gate run.
NCZ_SERVER_COMPONENTS="rescue-partition"
NCZ_COMP_VARIANT=desktop
if command -v ncz_ui_variant >/dev/null 2>&1; then
    NCZ_COMP_VARIANT=$(ncz_ui_variant)
else
    for _ncz_md in "${NCZ_MEDIA_DIR:-}" /cdrom/ncz-payload /hd-media/ncz-payload /media/cdrom/ncz-payload /run/live/medium/ncz-payload; do
        [ -n "$_ncz_md" ] || continue
        # The explicit marker names the variant and wins: a self-contained server medium has no
        # fetch manifest, and an ONLINE DESKTOP medium has one but says MEDIUM_VARIANT=desktop
        # (it must still offer the desktop component dialog).
        if [ -r "$_ncz_md/MEDIUM_VARIANT" ]; then
            case "$(tr -d ' \t\r\n' < "$_ncz_md/MEDIUM_VARIANT" 2>/dev/null)" in
                server) NCZ_COMP_VARIANT=server; break ;;
                desktop) NCZ_COMP_VARIANT=desktop; break ;;
            esac
        fi
        # Legacy: an online server medium without a marker is identified by its fetch manifest.
        [ -f "$_ncz_md/ncz-fetch-payload.manifest" ] && { NCZ_COMP_VARIANT=server; break; }
    done
fi

log() {
    echo "[ncz components] $*"
    # Audit trail: d-i's syslogd keeps this and copies it to /var/log/installer/syslog on the target.
    command -v "${NCZ_LOGGER:-logger}" >/dev/null 2>&1 && "${NCZ_LOGGER:-logger}" -t ncz-components -- "$*" 2>/dev/null
    # Progress chatter goes to VT3 (and the serial diag console); VT1/console is the
    # newt UI and raw lines written over it corrupt the screen. Failures stay visible.
    case "$*" in
        ABORT*|FATAL*|ERROR*) _vs="/dev/console /dev/tty1 /dev/tty3" ;;
        *) _vs="/dev/tty3" ;;
    esac
    for _v in $_vs; do
        echo "[ncz components] $*" > "$_v" 2>/dev/null || true
    done
}

# profile detection for defaults
_PROFILE_STATE_SH="${NCZ_PROFILE_STATE_SH:-$(dirname "$0")/profile-state.sh}"
[ -r "$_PROFILE_STATE_SH" ] && . "$_PROFILE_STATE_SH" || true
_NCZ_PROFILE=$(ncz_get_profile 2>/dev/null || echo desktop)
# --- curated candidate list -------------------------------------------------
# Order here is the order shown in the multiselect AND the unique stencil for
# the comma-separated answer / cmdline override. Add a name here + wire it
# into the consumers (disk-fs-chooser.sh for rescue-partition, extract-rootfs.
# sh for desktop, run-all.sh for hooks) and the toggle is real.
COMPONENTS="\
mgmt-container:ncz-recovery management container (nspawn)\
|rescue-partition:4 GiB NCZRESCUE partition (rescue rootfs + kernel)"

# Optional NVIDIA driver + CUDA toolkit component. HIDDEN unless the installer
# sees an NVIDIA display controller (PCI vendor 0x10de, class 0x03xx) in sysfs;
# default ON when shown. It downloads from NVIDIA's apt repo (network needed;
# post-install/54-gpu-accel.sh defers to first boot when offline), so it is not
# baked into the image. Skipping it only skips the NVIDIA driver/CUDA; the machine
# still boots and displays with nouveau.
_HAS_NV=0
# amd64 only: post-install/54-gpu-accel.sh (the only consumer) is amd64-only, so offering the option on an arm64
# machine with an NVIDIA PCIe card would be a no-op the operator cannot see.
case "${NCZ_UNAME_M:-$(uname -m 2>/dev/null)}" in x86_64|amd64) _NV_ARCH_OK=1 ;; *) _NV_ARCH_OK=0 ;; esac
for _d in $([ "$_NV_ARCH_OK" = 1 ] && echo "${NCZ_PCI_DEVICES:-/sys/bus/pci/devices}"/*); do
    [ -r "$_d/vendor" ] && [ -r "$_d/class" ] || continue
    case "$(cat "$_d/vendor" 2>/dev/null)" in 0x10de) ;; *) continue ;; esac
    case "$(cat "$_d/class" 2>/dev/null)" in 0x03*) _HAS_NV=1; break ;; esac
done
if [ "$_HAS_NV" = 1 ]; then
    COMPONENTS="$COMPONENTS|cuda:NVIDIA driver + CUDA toolkit (downloaded during install; needs network)"
fi

INTERNAL_COMPONENTS="desktop browsers mgmt-container rescue-partition wallpaper-rotator cuda"

# Validate a token against the full internal set (posix sh + grep -qx).
component_is_valid() {
    _want="$1"
    case " $INTERNAL_COMPONENTS " in *" $_want "*) return 0 ;; *) return 1 ;; esac
}

# --- read cmdline override --------------------------------------------------
CMD=$(cat "${NCZ_CMDLINE:-/proc/cmdline}" 2>/dev/null)
OVR=""
for tok in $CMD; do
    case "$tok" in
        ncz_components=*) OVR="${tok#ncz_components=}" ;;
        ncz_components_timeout=*) : ;; # deprecated no-op (2026-08-24): the poll-and-kill timeout WAS the wedge bug; see prompt block below
    esac
done
# A server medium has no desktop: desktop and its companions are dropped from an
# override (nothing left = the server record, never a prompt).
if [ "$NCZ_COMP_VARIANT" = server ] && [ -n "$OVR" ]; then
    _srv_ovr=""
    _ov_old=$IFS; IFS=','
    for _tok in $OVR; do
        _tok=$(echo "$_tok" | tr -d ' \t')
        case "$_tok" in
            "") ;;
            desktop|browsers|wallpaper-rotator)
                log "WARNING: ncz_components=$_tok: a Magnetar Server medium has no desktop -- dropping" ;;
            *) [ -z "$_srv_ovr" ] && _srv_ovr="$_tok" || _srv_ovr="$_srv_ovr,$_tok" ;;
        esac
    done
    IFS=$_ov_old
    OVR="${_srv_ovr:-$NCZ_SERVER_COMPONENTS}"
fi

# --- build the question -----------------------------------------------------
# The full candidate set is the default answer (opt-OUT: today's behaviour).
# That keeps a prompt the operator just hits OK on bit-identical to a pre-
# component-selector install.
#
# Choices-C: carries the component tokens (desktop, mgmt-container, ...): it
# is the value list, so db_get returns tokens and Default: matches it, which
# is what leaves every box ticked. Choices: carries the descriptions the
# operator reads next to each checkbox (cdebconf's newt frontend labels a
# checkbox from Choices:, and shows "<token> <ERR>" when a token has no
# label, the O6N 2026-09-26 photograph). Same layout as region-chooser.sh.
# 2026-10-17 a T2 test laptop: the two lines were swapped, so Default: matched no
# value (every box unticked) and a ticked box came back as its description,
# which parsed as "none".
_DEFAULT=""
_OFFERED=""
_CHOICES_C=""
_oldifs=$IFS; IFS='|'
for line in $COMPONENTS; do
    code=${line%%:*}; desc=${line#*:}
    [ -z "$_DEFAULT" ] && _DEFAULT="$code" || _DEFAULT="$_DEFAULT, $code"
    [ -z "$_OFFERED" ] && _OFFERED="$code" || _OFFERED="$_OFFERED, $code"
    [ -z "$_CHOICES_C" ] && _CHOICES_C="$desc" || _CHOICES_C="$_CHOICES_C, $desc"
done
IFS=$_oldifs
# mgmt-container defaults ON for Desktop, OFF for Server
if [ "$_NCZ_PROFILE" = server ]; then
    # robustly remove mgmt-container from comma-separated list
    _DEFAULT=$(printf '%s' "$_DEFAULT" | awk -F',' '{
      out=""; first=1;
      for(i=1;i<=NF;i++){
        gsub(/^ *| *$/,"",$i);
        if($i=="mgmt-container") continue;
        if(first){out=$i; first=0} else {out=out", "$i}
      }
      print out
    }')
fi

# Validate the cmdline override tokens (drop unknown ones, with a warning).
# Operator expectation: an unattended override list is a STRICT SUBSET of
# the known internal set; misspelled tokens are NOT silently dropped-but-applied.
# browsers/wallpaper-rotator are INTERNAL companions of desktop (they ride
# along with it in the UI and are auto-derived from it below); an override
# that asks for them WITHOUT desktop would silently install browsers on a
# console-only system, so that combination is rejected here.
_OVR_FILTERED=""
_OVR_HAS_DESKTOP=0
if [ -n "$OVR" ]; then
    _ov_old=$IFS; IFS=','
    for _tok in $OVR; do
        _tok=$(echo "$_tok" | tr -d ' \t')
        [ -z "$_tok" ] && continue
        [ "$_tok" = desktop ] && _OVR_HAS_DESKTOP=1
    done
    IFS=$_ov_old
fi
if [ -n "$OVR" ]; then
    _ov_old=$IFS; IFS=','
    for _tok in $OVR; do
        _tok=$(echo "$_tok" | tr -d ' \t')
        [ -z "$_tok" ] && continue
        if { [ "$_tok" = browsers ] || [ "$_tok" = wallpaper-rotator ]; } \
           && [ "$_OVR_HAS_DESKTOP" = 0 ]; then
            log "WARNING: ncz_components=$_tok requires desktop — dropping (pass desktop,mgmt-container,... to keep it)"
            continue
        fi
        if [ "$_tok" = none ] || component_is_valid "$_tok"; then
            [ -z "$_OVR_FILTERED" ] && _OVR_FILTERED="$_tok" || _OVR_FILTERED="$_OVR_FILTERED, $_tok"
        else
            log "WARNING: ncz_components=$_tok is not a known component — dropping"
        fi
    done
    IFS=$_ov_old
fi

CHOSEN=""
_SAVED=""
[ -e "$DONE" ] && _SAVED=$(tr -d ' \t\r\n' < "$NCZ_COMP_STATE/COMPONENTS" 2>/dev/null)
[ -e "$DONE" ] && [ -z "$_SAVED" ] && _SAVED=$(tr -d ' \t\r\n' < "$NCZ_TMP/ncz-components" 2>/dev/null)
if [ -n "$_OVR_FILTERED" ]; then
    CHOSEN="$_OVR_FILTERED"
    log "cmdline override: components = $CHOSEN"
elif [ -n "$_SAVED" ]; then
    CHOSEN="$_SAVED"
    log "already answered this boot: keeping components = $CHOSEN (no dialog)"
elif [ "$NCZ_COMP_VARIANT" = server ]; then
    CHOSEN="$NCZ_SERVER_COMPONENTS"
    log "Magnetar Server medium: no component dialog; components = $CHOSEN"
else
    if [ -n "$OVR" ]; then
        # override was present but resolved to empty (all tokens unknown) —
        # fall back to the prompt so the operator can recover
        log "cmdline ncz_components= had no valid tokens — falling back to prompt"
    fi
    cat > "$NCZ_TMP/ncz-components.templates" <<TPL
Template: ncz/components
Type: multiselect
Choices-C: ${_OFFERED}
Choices: ${_CHOICES_C}
Default: ${_DEFAULT}
Description: $(ncz_ui_step 5)$(ncz_ui_brand) - optional components
 Untick to skip an optional component. Enter accepts the defaults, which
 install everything. Untick all of them for a minimal console system.
 .
 $(ncz_ui_id)
TPL
    # ------------------------------------------------------------------
    # SYNCHRONOUS FOREGROUND prompt — 2026-08-24 root-cause fix for the
    # metal 'Internal error! Cannot find "ok" in menu.' installer wedge.
    #
    # The previous implementation ran this prompt in a BACKGROUND subshell
    # ('( ... ) &') polled for up to 90s and then killed. That can never
    # work, and it broke EVERY metal install since it landed (2026-08-20):
    #
    #   * POSIX: in a non-interactive shell without job control, a
    #     backgrounded command gets its stdin redirected from /dev/null.
    #     In this postinst context stdin IS the cdebconf reply pipe, so
    #     the subshell could not read a single protocol reply — while its
    #     COMMANDS still reached cdebconf on the inherited fd3. Proven by
    #     fd forensics in the QEMU repro: subshell fd0 -> /dev/null,
    #     fd3 -> the live confmodule command pipe.
    #   * cdebconf's channel is ONE strictly synchronous stream shared by
    #     the whole d-i process tree. Each of the subshell's commands
    #     (SET, FSET, SETTITLE, INPUT, ...) therefore queued one reply
    #     that nobody read. Every later confmodule read — the rest of the
    #     file-preseed postinst, then main-menu itself — got the reply
    #     meant for an EARLIER command. main-menu's GET of
    #     debian-installer/main-menu read a stale "0 ok", took the literal
    #     string "ok" as the chosen menu entry, logged
    #         Internal error! Cannot find "ok" in menu.
    #     and exited: blank blue screen, install wedged forever.
    #   * The old rc=99 "could not be shown" log line was busybox ash
    #     dying on confmodule's 'return ""' after reading EOF — the rc
    #     file was never written. The 90s kill path would have done the
    #     same damage on any run that got that far.
    #
    # Measured live on metal (MS-R1 test board, 2026-08-24, /proc + questions.dat
    # forensics) and reproduced + fd-traced under QEMU on the same
    # unattended cmdline. The KVM install gate never caught it because
    # the gate injects ncz_components= and so never walks this branch.
    #
    # The fix: prompt SYNCHRONOUSLY IN THE FOREGROUND, exactly like the
    # carrier-detection db_set above (safe since 2026-07-17) and like
    # disk-fs-chooser.sh — foreground children inherit the REAL reply
    # pipe and consume every reply they cause. No timeout: any timeout
    # that kills a confmodule client mid-transaction re-creates the bug.
    # Unattended/headless runs must pass ncz_components=<list> on the
    # kernel cmdline (the KVM install gate already does), which skips
    # this prompt entirely.
    # ------------------------------------------------------------------
    # The dialog is DEFERRED to just before partitioning (partman/early_command runs this script again with --prompt).
    # Shown here, in the first early_command, it was followed by 15-20 s of silent d-i steps (cdrom-detect, the media
    # preseed reload, localechooser, load-cdrom, ethdetect) with an empty blue console on both arches; now the
    # questions come in one block right before the install progress bars start. Until then NOTHING is recorded: the
    # old placeholder "everything" record looked exactly like an answer to every consumer.
    if [ "${1:-}" != "--prompt" ]; then
        log "interactive install: the component dialog is shown right before partitioning (nothing recorded yet)"
        exit 0
    fi
    log "showing component prompt (synchronous; unattended runs preseed ncz_components= on the cmdline)"
    if ! debconf-loadtemplate ncz "$NCZ_TMP/ncz-components.templates" 2>/dev/null; then
        log "FATAL: could not load the component dialog template; refusing to guess the operator's components"
        exit 3
    fi
    _answered=0
    _try=0
    while [ "$_try" -lt 3 ] && [ "$_answered" = 0 ]; do
        _try=$((_try + 1))
        db_set      ncz/components "$_DEFAULT" 2>/dev/null || true
        db_fset     ncz/components seen false 2>/dev/null || true
        db_settitle ncz/components 2>/dev/null || true
        if db_input critical ncz/components; then
            if db_go; then
                if db_get ncz/components; then
                    CHOSEN="$RET"
                    _raw="$RET"
                    _answered=1
                else
                    log "WARNING: db_get ncz/components failed (attempt $_try)"
                fi
            else
                # Go Back / Escape: there is nothing to go back to here; ask again.
                log "component dialog backed out (attempt $_try); asking again"
            fi
        else
            log "WARNING: component dialog could not be shown (db_input attempt $_try)"
        fi
    done
    if [ "$_answered" != 1 ]; then
        log "FATAL: the component dialog was not answered after $_try attempts; stopping before partitioning instead of installing every component"
        exit 2
    fi
    # Every box unticked is a real answer: no optional component.
    [ -n "$(printf '%s' "$CHOSEN" | tr -d ' \t\r\n,')" ] || CHOSEN=none
    log "component prompt answered: [$CHOSEN] (debconf value: [$_raw])"
fi

# Normalise: dedupe, drop blanks, drop unknowns (defence in depth — anyone
# hand-setting the file bypasses the template). `none` and an all-dropped list
# both mean no optional component; the 2026-10-13 Macmini5,1 install lost an
# all-unticked answer to an "empty -> everything" fallback here.
_normalise() {
    _in="$1"
    _out=""
    _norm_old=$IFS; IFS=','
    for _tok in $_in; do
        _tok=$(echo "$_tok" | tr -d ' \t')
        [ -z "$_tok" ] && continue
        component_is_valid "$_tok" || continue
        # Join with a BARE comma. The old ", " join silently broke every
        # has_component() match after the first token (",$CHOSEN," contained
        # ", browsers," which never matches the *,browsers,* pattern), so the
        # per-component COMPONENTS_<name> bits were written 0 for everything
        # except the first selected component.
        case ",$(printf '%s' "$_out" | tr -d ' \t')," in *,"$_tok",*) : ;; *) [ -z "$_out" ] && _out="$_tok" || _out="$_out,$_tok" ;; esac
    done
    IFS=$_norm_old
    echo "$_out"
}
CHOSEN=$( _normalise "$CHOSEN" )

# On converged media the profile owns the desktop compatibility bits used
# by late.sh and the installed hooks. Preserve every independent option.
if command -v ncz_ui_converged >/dev/null 2>&1 && ncz_ui_converged; then
    _options=""
    _oldifs=$IFS; IFS=','
    for _tok in $CHOSEN; do
        case "$_tok" in desktop|browsers|wallpaper-rotator|none) continue ;; esac
        _options="${_options:+$_options,}$_tok"
    done
    IFS=$_oldifs
    if [ "$_NCZ_PROFILE" = desktop ]; then
        CHOSEN="desktop${_options:+,$_options}"
    else
        CHOSEN="${_options:-none}"
    fi
fi

# Normalised operator record (see _normalise): the single source of truth for
# what gets installed. Boolean presence helpers consumed by the post-install
# peers.
has_component() {
    # replays the same comma-token match as _normalise. Whitespace-tolerant on
    # purpose: CHOSEN may arrive from debconf (", " separated) or from a
    # hand-edited file, and a space must never silently turn a selected
    # component into an unselected one.
    _want="$1"
    _hc=$(printf '%s' "$CHOSEN" | tr -d ' \t')
    case ",$_hc," in *,"$_want",*) return 0 ;; *) return 1 ;; esac
}

# S1-3: PRESERVE the operator's list. The reassembly used to rebuild CHOSEN
# from the WANT_* booleans alone, which meant any token the operator's record
# carried but the rebuild did not know about was silently dropped, and the
# browsers/wallpaper-rotator companions were re-added whenever desktop was on
# EVEN IF the operator had explicitly deselected them. The normalised token
# list is now authoritative: we keep it verbatim and only ADD the desktop
# companions that are absent (they ride along with desktop by contract; see the
# "Internal compatibility tokens" note above). A component the operator
# deselected is never reintroduced.
#
# browsers/wallpaper-rotator are added, never removed, by this step:
#   * desktop selected, companions absent  -> added (legacy ride-along)
#   * desktop selected, companions present -> kept once (no duplicate)
#   * desktop absent                       -> companions dropped (they are
#     desktop-only; the cmdline override path already rejects them without
#     desktop, and the dialog never offers them, so a record carrying them
#     without desktop is a hand-edited artefact we must not act on)
if has_component desktop; then
    _add_browsers=1; has_component browsers           && _add_browsers=0
    _add_wallpaper=1; has_component wallpaper-rotator && _add_wallpaper=0
    if [ "$_add_browsers" = 1 ] || [ "$_add_wallpaper" = 1 ]; then
        # append the missing companion(s) right after the desktop token so the
        # desktop group stays contiguous; fall back to appending at the end.
        _new=""; _oldifs=$IFS; IFS=','
        for _tok in $CHOSEN; do
            if [ "$_tok" = desktop ]; then
                [ "$_add_browsers" = 1 ]  && _tok="desktop,browsers"
                [ "$_add_wallpaper" = 1 ] && _tok="$_tok,wallpaper-rotator"
            fi
            [ -z "$_new" ] && _new="$_tok" || _new="$_new,$_tok"
        done
        IFS=$_oldifs
        CHOSEN="$_new"
    fi
else
    # desktop off: leave the operator's list alone (a stray browsers/
    # wallpaper-rotator would already have been rejected upstream); this is a
    # no-op guard so the "desktop off" case is explicit.
    :
fi

WANT_DESKTOP=0;           has_component desktop           && WANT_DESKTOP=1
WANT_MGMT=0;              has_component mgmt-container    && WANT_MGMT=1
WANT_RESCUE_PART=0;       has_component rescue-partition  && WANT_RESCUE_PART=1
WANT_CUDA=0;              has_component cuda              && WANT_CUDA=1
WANT_BROWSERS=0;          has_component browsers          && WANT_BROWSERS=1
WANT_WALLPAPER=0;         has_component wallpaper-rotator && WANT_WALLPAPER=1

# `none` (or an all-dropped list) means no optional component; an empty record
# is never written.
CHOSEN=$( _normalise "$CHOSEN" )
[ -n "$CHOSEN" ] || CHOSEN=none

log "SELECTED COMPONENTS: $CHOSEN"
log "  desktop=$WANT_DESKTOP  browsers=$WANT_BROWSERS  mgmt-container=$WANT_MGMT  rescue-partition=$WANT_RESCUE_PART  wallpaper-rotator=$WANT_WALLPAPER  cuda=$WANT_CUDA"

# --- persist ------------------------------------------------------------------
# 1. d-i env. The authoritative record first, then the /tmp mirror that
#    disk-fs-chooser.sh, the debootstrap stub and late.sh read first. Both carry
#    the same value; the --prompt run marks the boot answered only after both
#    were written, so a re-run reuses this answer and never asks or defaults.
_ncz_write() {   # file value: write via a temp file + mv so a reader never sees a half-written record
    printf '%s\n' "$2" > "$1.new" 2>/dev/null && mv -f "$1.new" "$1" 2>/dev/null
}
mkdir -p "$NCZ_COMP_STATE" 2>/dev/null || true
_wrote=1
_ncz_write "$NCZ_COMP_STATE/COMPONENTS" "$CHOSEN" || _wrote=0
_ncz_write "$NCZ_TMP/ncz-components" "$CHOSEN" || _wrote=0
if [ "$_wrote" != 1 ]; then
    log "FATAL: could not record components=$CHOSEN in $NCZ_COMP_STATE/COMPONENTS and $NCZ_TMP/ncz-components"
    exit 4
fi
[ "${1:-}" = "--prompt" ] && : > "$DONE"

# --- installer remote-access toggle -------------------------------------------
# ONE switch for remote access WHILE THE INSTALLER RUNS: SSH into the live
# installer and the diagnostic telnet (preseed/diag-console.sh reads the record
# written here on every respawn tick). An explicit off also forces SSH off on
# the installed system (preseed/late.sh). Default on = today's behaviour.
# Precedence: kernel cmdline ncz_remote_access=, then the interactive answer,
# then a d-i preseed value (d-i ncz_remote_access), then on. A preseed value
# pre-answers the question, so no dialog is shown for it. The record is only
# written for an EXPLICIT answer; with no answer anywhere, no record exists and
# every consumer applies its default (on), exactly as before.
NCZ_IRA_REC="$NCZ_COMP_STATE/INSTALLER_REMOTE_ACCESS"
NCZ_IRA_TMP="$NCZ_TMP/ncz-installer-remote-access"
_ira_cmd=""
_ira_unattended=0
for _tok in $CMD; do
    case "$_tok" in ncz_remote_access=*) _ira_cmd=${_tok#ncz_remote_access=} ;; esac
    case "$_tok" in ncz_remote_access=*|ncz_ssh=*|ncz_telnet=*|ncz_failsafe=*|ncz_components=*) _ira_unattended=1 ;; esac
done
case "$_ira_cmd" in
    0|off|no|false|disable|disabled) _ira_cmd=off ;;
    1|on|yes|true|enable|enabled)    _ira_cmd=on ;;
    *) _ira_cmd="" ;;
esac
_ira_pre=$(debconf-get ncz_remote_access 2>/dev/null | tr -d ' \t\r')
case "$_ira_pre" in on|off) ;; *) _ira_pre="" ;; esac
_ira_val=""
if [ -n "$_ira_cmd" ]; then
    _ira_val=$_ira_cmd
    log "installer remote access: $_ira_val (kernel cmdline)"
elif [ "${1:-}" = "--prompt" ] && [ "$_ira_unattended" = 0 ] && [ ! -s "$NCZ_IRA_REC" ]; then
    _ira_def=true
    [ "$_ira_pre" = off ] && _ira_def=false
    cat > "$NCZ_TMP/ncz-installer-remote-access.templates" <<TPL
Template: ncz/installer-remote-access
Type: boolean
Default: ${_ira_def}
Description: $(ncz_ui_step 5)$(ncz_ui_brand) - installer remote access
 Allow remote access to the installer while it runs: SSH login and the
 diagnostic telnet console, on the local network only. Turning this off
 also turns SSH off on the installed system. The local console and the
 installer's local diagnostics keep working either way.
 .
 $(ncz_ui_id)
TPL
    _ira_ok=0
    if debconf-loadtemplate ncz "$NCZ_TMP/ncz-installer-remote-access.templates" 2>/dev/null; then
        _try=0
        while [ "$_try" -lt 3 ] && [ "$_ira_ok" = 0 ]; do
            _try=$((_try + 1))
            db_set      ncz/installer-remote-access "$_ira_def" 2>/dev/null || true
            db_fset     ncz/installer-remote-access seen false 2>/dev/null || true
            db_settitle ncz/installer-remote-access 2>/dev/null || true
            if db_input critical ncz/installer-remote-access && db_go && db_get ncz/installer-remote-access; then
                case "$RET" in
                    true)  _ira_val=on;  _ira_ok=1 ;;
                    false) _ira_val=off; _ira_ok=1 ;;
                esac
            fi
        done
    fi
    if [ "$_ira_ok" != 1 ]; then
        log "WARNING: installer remote-access dialog was not answered; default (on) applies"
    fi
elif [ -n "$_ira_pre" ]; then
    _ira_val=$_ira_pre
    log "installer remote access: $_ira_val (preseed)"
fi
if [ -n "$_ira_val" ]; then
    if _ncz_write "$NCZ_IRA_REC" "$_ira_val"; then
        _ncz_write "$NCZ_IRA_TMP" "$_ira_val" || true
    else
        log "WARNING: could not record the installer remote-access answer; default (on) applies"
    fi
fi
# Effective toggle for the per-service screen below: this run's answer, or the
# record a previous run wrote (partman restart re-runs this script).
_ira_effective=$_ira_val
if [ -z "$_ira_effective" ] && [ -r "$NCZ_IRA_REC" ]; then
    _ira_effective=$(tr -d ' \t\r\n' < "$NCZ_IRA_REC" 2>/dev/null)
fi

# --- remote access selection ------------------------------------------------
# A second, independent multiselect (ssh / telnet / failsafe), kept apart from
# ncz_components so an unattended `ncz_components=` list never changes remote
# access: the record is only written here, and only on an interactive --prompt
# run. Default = all three ticked = today's behaviour. Precedence in late.sh:
# kernel cmdline ncz_ssh= / ncz_telnet= / ncz_failsafe=, then this record, then
# the d-i preseed value, then on. The rescue partition keeps its own telnet.
NCZ_RA_REC="$NCZ_COMP_STATE/REMOTE_ACCESS"
_ra_unattended=0
for _tok in $CMD; do
    case "$_tok" in ncz_ssh=*|ncz_telnet=*|ncz_failsafe=*|ncz_components=*) _ra_unattended=1 ;; esac
done
if [ "${1:-}" = "--prompt" ] && [ "$_ra_unattended" = 0 ] && [ ! -s "$NCZ_RA_REC" ]; then
    _ra_def=""
    for _k in ssh telnet failsafe; do
        _v=$(debconf-get "ncz_$_k" 2>/dev/null | tr -d ' \t\r')
        case "$_v" in off) ;; *) _ra_def="${_ra_def:+$_ra_def, }$_k" ;; esac
    done
    # The installer remote-access toggle governs SSH end to end: when it is off,
    # SSH starts unticked here, and late.sh keeps it off on the installed system
    # even if it is ticked again (an explicit ncz_ssh= cmdline value still wins).
    if [ "$_ira_effective" = off ]; then
        _ra_new=""
        _ira_oldifs=$IFS; IFS=','
        for _k in $_ra_def; do
            _k=$(printf '%s' "$_k" | tr -d ' \t')
            [ "$_k" = ssh ] && continue
            [ -n "$_k" ] && _ra_new="${_ra_new:+$_ra_new, }$_k"
        done
        IFS=$_ira_oldifs
        _ra_def=$_ra_new
    fi
    cat > "$NCZ_TMP/ncz-remote-access.templates" <<TPL
Template: ncz/remote-access
Type: multiselect
Choices-C: ssh, telnet, failsafe
Choices: SSH on port 22 (encrypted login), Telnet on port 23 (PLAINTEXT - untick on shared networks), Failsafe console on port 2323 (plaintext break-glass)
Default: ${_ra_def}
Description: $(ncz_ui_step 5)$(ncz_ui_brand) - remote access
 Tick the ways this system can be reached over the network. Enter keeps
 all three on. Telnet and the failsafe console send passwords in plain
 text: turn them off on shared or untrusted networks. You can change this
 later with: sudo ncz-remote-access. The rescue partition keeps its own
 telnet console, as a recovery tool. SSH also follows the installer
 remote-access toggle: when that is off, SSH stays off here too.
 .
 $(ncz_ui_id)
TPL
    _ra_ok=0
    if debconf-loadtemplate ncz "$NCZ_TMP/ncz-remote-access.templates" 2>/dev/null; then
        _try=0
        while [ "$_try" -lt 3 ] && [ "$_ra_ok" = 0 ]; do
            _try=$((_try + 1))
            db_set      ncz/remote-access "$_ra_def" 2>/dev/null || true
            db_fset     ncz/remote-access seen false 2>/dev/null || true
            db_settitle ncz/remote-access 2>/dev/null || true
            if db_input critical ncz/remote-access && db_go && db_get ncz/remote-access; then
                _ra_raw="$RET"; _ra_ok=1
            fi
        done
    fi
    if [ "$_ra_ok" = 1 ]; then
        _ra_t=$(printf '%s' "$_ra_raw" | tr -d ' \t')
        _ra_out=""
        for _k in ssh telnet failsafe; do
            case ",$_ra_t," in *,"$_k",*) _v=on ;; *) _v=off ;; esac
            _ra_out="${_ra_out}${_k}=${_v}
"
        done
        if _ncz_write "$NCZ_RA_REC" "$(printf '%s' "$_ra_out")"; then
            _ncz_write "$NCZ_TMP/ncz-remote-access" "$(printf '%s' "$_ra_out")" || true
            log "remote access answered: $(printf '%s' "$_ra_out" | tr '\n' ' ')"
        else
            log "WARNING: could not record the remote access answer; defaults (all on) apply"
        fi
    else
        log "WARNING: remote access dialog was not answered; defaults (all on) apply"
    fi
fi

# 2. in-chroot (consumed by post-install/70-bootloader.sh and
#    post-install/run-all.sh, both run inside the target). Both paths
#    survive late.sh's `rm -rf /target/usr/local/lib/cix-installer` + `cp -a`
#    that runs in preseed/late_command and would otherwise wipe this file:
#   - /target/etc/cix-installer/   — late.sh WRITES to it but never wipes it
#   - /target/var/lib/cix-components   — outside the cix-installer tree
#     entirely, so survives any future refactor of late.sh's copy logic.
# The single source of truth is the COMMA-SEPARATED LIST; the per-toggle
# COMPONENTS_<name> files are convenience copies for consumers that just
# want one bit.
COMP_DST_DIR="$NCZ_TARGET/etc/cix-installer"
[ -d "$COMP_DST_DIR" ] || mkdir -p "$COMP_DST_DIR" 2>/dev/null || true
ALT_DST_DIR="$NCZ_TARGET/var/lib/cix-components"
[ -d "$ALT_DST_DIR" ] || mkdir -p "$ALT_DST_DIR" 2>/dev/null || true
if [ -d "$COMP_DST_DIR" ] || [ -d "$ALT_DST_DIR" ]; then
    if [ -d "$COMP_DST_DIR" ]; then
        echo "$CHOSEN" > "$COMP_DST_DIR/COMPONENTS" 2>/dev/null || true
        for _bit in desktop browsers mgmt-container rescue-partition wallpaper-rotator cuda; do
            _v=0; has_component "$_bit" && _v=1
            echo "$_v" > "$COMP_DST_DIR/COMPONENTS_$_bit" 2>/dev/null || true
        done
    fi
    if [ -d "$ALT_DST_DIR" ]; then
        echo "$CHOSEN" > "$ALT_DST_DIR/COMPONENTS" 2>/dev/null || true
    fi
fi

log "chooser complete: components=$CHOSEN"
exit 0
