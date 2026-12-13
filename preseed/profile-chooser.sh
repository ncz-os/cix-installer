#!/bin/sh
# Record the selected installer profile. Converged media set MEDIUM_VARIANT=converged;
# legacy media retain their fixed profile and never add an operator prompt.
set +e
. "${NCZ_CONFMODULE:-/usr/share/debconf/confmodule}" 2>/dev/null || . /usr/lib/cdebconf/confmodule 2>/dev/null || true
NCZ_TMP="${NCZ_TMP:-/tmp}"
STATE="${NCZ_PROFILE_FILE:-$NCZ_TMP/ncz-profile}"
PERSIST="${NCZ_PROFILE_STATE:-/var/lib/ncz-profile/PROFILE}"
DONE="$NCZ_TMP/.ncz-profile-done"
mkdir -p "$(dirname "$STATE")" 2>/dev/null
for _ui in "${NCZ_UI_SH:-}" /ncz/ncz-ui.sh /cdrom/ncz-payload/ncz-ui.sh "$(dirname "$0")/ncz-ui.sh"; do
    [ -n "$_ui" ] && [ -r "$_ui" ] && { . "$_ui"; break; }
done

TEMPLATE="${NCZ_PROFILE_TEMPLATE:-$NCZ_TMP/profile-chooser.templates}"
command -v ncz_ui_id >/dev/null 2>&1 || ncz_ui_id() { echo ""; }
_profile_brand="$(command -v ncz_ui_unified_brand >/dev/null 2>&1 && ncz_ui_unified_brand || { command -v ncz_ui_brand >/dev/null 2>&1 && ncz_ui_brand || echo NCZ-OS; })"
cat > "$TEMPLATE" <<TPL
Template: ncz/profile-title
Type: title
Description: $_profile_brand - Choose an install profile

Template: ncz/profile
Type: select
Choices: Desktop, Server
Choices-C: desktop, server
Default: desktop
Description: $_profile_brand - Choose an install profile
 Select Desktop for the graphical workstation profile, or Server for the console profile.
 .
 $(ncz_ui_id)
TPL
debconf-loadtemplate ncz-profile "$TEMPLATE" >/dev/null 2>&1 || { echo "[ncz profile] FATAL: cannot load profile choices"; exit 1; }

medium_mode() {
    for _d in "${NCZ_MEDIA_DIR:-}" "${NCZ_UI_PAYLOAD:-}" /cdrom/ncz-payload /hd-media/ncz-payload /media/cdrom/ncz-payload /run/live/medium/ncz-payload; do
        [ -n "$_d" ] || continue
        if [ -r "$_d/MEDIUM_VARIANT" ]; then
            _v=$(tr -d ' \t\r\n' < "$_d/MEDIUM_VARIANT" 2>/dev/null)
            case "$_v" in desktop|server|converged) printf '%s\n' "$_v"; return ;; esac
        fi
        [ -f "$_d/ncz-fetch-payload.manifest" ] && { printf '%s\n' server; return; }
    done
    case "${NCZ_VARIANT:-}" in desktop|server) printf '%s\n' "$NCZ_VARIANT" ;; *) printf '%s\n' desktop ;; esac
}
log() { echo "[ncz profile] $*"; }
write_profile() {
    case "$1" in desktop|server) ;; *) log "FATAL: profile value is invalid"; return 1 ;; esac
    printf '%s\n' "$1" > "$STATE" || return 1
    printf '%s\n' "$1" > "$NCZ_TMP/ncz-profile" 2>/dev/null || return 1
    mkdir -p "$(dirname "$PERSIST")" 2>/dev/null && printf '%s\n' "$1" > "$PERSIST" 2>/dev/null || return 1
    touch "$DONE" 2>/dev/null
    db_set ncz/profile "$1" >/dev/null 2>&1 || true
    return 0
}

MODE=$(medium_mode)
if [ "$MODE" != converged ]; then
    # The variant name is the implicit profile on today's single-profile media.
    write_profile "$MODE"
    exit $?
fi

CMD=$(cat "${NCZ_CMDLINE:-/proc/cmdline}" 2>/dev/null)
OVR=""
OVR_SET=0
for tok in $CMD; do case "$tok" in ncz_profile=*) OVR_SET=1; OVR="${tok#ncz_profile=}" ;; esac; done
if [ "$OVR_SET" = 1 ]; then
    case "$OVR" in desktop|server) write_profile "$OVR"; exit $? ;; *) log "FATAL: ncz_profile must be desktop or server"; exit 1 ;; esac
fi
_unattended=0
_comp=
for tok in $CMD; do
    case "$tok" in
        ncz_unattended=1) _unattended=1 ;;
        ncz_components=*) _comp="${tok#ncz_components=}" ;;
    esac
done
# An explicit component answer is not an unattended flag: with desktop in it the
# operator chose the desktop profile themselves and should still get the dialog
# (or keep their saved choice). Only answers that exclude desktop (plus
# ncz_unattended=1) suppress the prompt and default to desktop.
case ",$_comp," in
    *",desktop,"*) : ;;
    ",,") : ;;
    *) _unattended=1 ;;
esac
if [ "$_unattended" = 1 ]; then write_profile desktop; exit $?; fi
if [ -r "$STATE" ] && [ -f "$DONE" ]; then
    IFS= read -r SAVED < "$STATE" || :
    case "$SAVED" in desktop|server) exit 0 ;; esac
fi
[ "${1:-}" = --prompt ] || exit 0

db_settitle ncz/profile-title
# Bound the answer-retry path: if the seen flag cannot be cleared, db_input
# can keep returning 30 forever; stop after this many attempts and fail loudly
# rather than spin.
PROFILE_RETRY_CAP=5
_profile_retry=0
while :; do
    # db_input returns 30 when the question is already seen/answered and will
    # not be asked again; that is NOT a display failure, so clear the seen flag
    # and ask again. Any other non-zero return means the dialog could not be
    # drawn at all.
    if db_input critical ncz/profile; then
        :
    else
        _inp_rc=$?
        if [ "$_inp_rc" = 30 ]; then
            _profile_retry=$((_profile_retry + 1))
            if [ "$_profile_retry" -ge "$PROFILE_RETRY_CAP" ]; then
                log "FATAL: ncz/profile question could not be re-asked after $_profile_retry attempts"; exit 1
            fi
            db_fset ncz/profile seen false 2>/dev/null || true
            continue
        fi
        log "FATAL: profile dialog cannot be shown"; exit 1
    fi
    db_go
    _go_rc=$?
    case "$_go_rc" in
        0) break ;;
        # 30 = <Back>: cdebconf marks the question seen after it was shown once,
        # so clear seen before redrawing or the next db_input is skipped.
        30) db_fset ncz/profile seen false 2>/dev/null || true; continue ;;
        *) log "FATAL: profile dialog was not completed"; exit 1 ;;
    esac
done
db_get ncz/profile || { log "FATAL: profile answer is unavailable"; exit 1; }
case "$RET" in desktop|server) write_profile "$RET" ;; *) log "FATAL: profile answer is invalid"; exit 1 ;; esac
