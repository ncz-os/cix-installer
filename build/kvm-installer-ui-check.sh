#!/bin/bash
# kvm-installer-ui-check.sh IMAGE ARCH WORKDIR -- boot the installer image under KVM as shipped (NO preset answers for the
# hostname/components prompts), answer the dialogs, and assert on what the operator SEES:
#   * the NCZ dialogs appear in the operator's order, branded (product, release, codename in the frame title) and with the arch/build line
#   * no [diag] / [ncz ...] chatter, no credential text, no "<ERR>", no askfirst prompt on the UI terminal
#   * the console is never blank after the component dialog (a progress bar or dialog stays up)
# Both architectures are judged from the SAME text channel: the UART that d-i's newt draws on. arm64 gets it from
# auto=true (d-i picks ttyAMA0); amd64 gets it because the TEST COPY's Install entry carries console=ttyS0,115200
# (boot-screens.py --serial-console), which is what finally closes the 2026-10-17 gap: amd64 used to be sampled from
# the framebuffer only, so it could not read a dialog title, its order, the Choices/Choices-C swap, or the erase
# review. The amd64 framebuffer checks (continuity + distinct frames) run on a second boot that keeps the shipped
# console=tty0: with the UART as /dev/console d-i never draws on the monitor.
# Needs pyte: NCZ_PYTE_PYTHON (default ~/pyte-venv/bin/python, else python3 with pyte). A missing pyte FAILS the gate.
set -uo pipefail
HERE="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
IMG="${1:?image}"; ARCH="${2:?arch}"; WORK="${3:?workdir}"
# The KVM gate invokes this under ncz_sudo (as root); $WORK/ui-check/* would be
# root-owned and undeletable by the build user. Hand it back on every exit path
# (cleanup only -- install the trap before the first mkdir below). 2026-10-11.
. "$HERE/lib/priv.sh" 2>/dev/null || true
if declare -F ncz_trap_chown_back >/dev/null 2>&1; then ncz_trap_chown_back "$WORK"; fi
PY="${NCZ_PYTE_PYTHON:-$HOME/pyte-venv/bin/python}"; [ -x "$PY" ] || PY=python3
"$PY" -c 'import pyte' 2>/dev/null || { echo "UI CHECK FAIL: pyte is not installed for $PY (python3 -m venv ~/pyte-venv && ~/pyte-venv/bin/pip install pyte)" >&2; exit 1; }
# ncz_ui_check_runs_tcg <host uname -m> <guest uname -m style arch>: true when the UI/boot harnesses will run tcg.
# kvm only for a NATIVE guest on x86_64, or on an aarch64 host with 4 KiB pages (O6N); an arm64 build host (16 KiB) is tcg.
ncz_ui_check_runs_tcg() {
    [ "$1" = "$2" ] || return 0
    [ "$1" = x86_64 ] && return 1
    [ "$1" = aarch64 ] && [ "${NCZ_PAGESIZE:-$(getconf PAGESIZE 2>/dev/null)}" = 4096 ] && return 1
    return 0
}
SECS="${NCZ_UI_CHECK_SECS:-200}"
TCG_SCALE=1
FB_SCALE=1
# Cross-arch tcg is ~10-50x slower than kvm: with the KVM-tuned 200 s window
# the installer never reaches the component dialog (2026-11-12 05:1xZ run:
# 8 states in 204 s, "the component dialog was never reached/answered").
# Scale the capture budget when the host cannot serve this guest under kvm.
if [ -z "${NCZ_UI_CHECK_SECS:-}" ]; then
    _h="$(uname -m)"
    # ARCH is amd64/arm64 (Go-style) while uname -m is x86_64/aarch64; accept
    # both spellings and never guess: an unknown ARCH must NOT silently scale
    # a native-kvm run (review finding 1).
    case "${ARCH:-}" in
        amd64|x86_64)  _g=x86_64 ;;
        arm64|aarch64) _g=aarch64 ;;
        *) echo "[kvm-gate] WARN: ARCH='${ARCH:-}' unknown; not scaling capture budget" >&2; _g="$_h" ;;
    esac
    # The harnesses (boot-screens.py / boot-timeline.py _accel_cpu) grant kvm ONLY to an x86_64 host serving an
    # x86_64 guest; every other pairing -- cross-arch AND an aarch64 host serving the arm64 guest (an arm64 build host) -- runs
    # tcg. The scale must follow the accel actually used, not arch equality (2026-11-13: arm64 desktop UI check
    # failed with 431-497 s "blank console" states at SECS=200, MAX_BLANK=12 under tcg).
    if ncz_ui_check_runs_tcg "$_h" "$_g"; then
        # Budget math (review finding 2): the 05:1xZ tcg evidence run produced
        # one state per ~25 s and was still pre-component-dialog at 204 s; the
        # full dialog walk to "Installing the base system" is ~2/3 of the
        # observed 47-min tcg install (~30 min) + margin -> 2400 s = 200 s x 12.
        SECS=$((SECS * 12))
        TCG_SCALE=12
        # FB redraw gaps measured 8-13 s under tcg vs 3-8 s on kvm (the uart path runs ~12x slower, the fb
        # path only ~3-4x); scale the fb redraw bound separately, see the fb check below.
        FB_SCALE=4
        echo "[kvm-gate] tcg capture budget: SECS=$SECS (host $_h, guest $_g)" >&2
    fi
fi
# NCZ_UI_CHECK_VARIANT=server judges a Magnetar Server medium (the KVM gate's server set): no component dialog,
# "Magnetar Server" in every dialog title, "Cygnus" nowhere on screen, and the review screen promises no desktop.
# NCZ_UI_CHECK_PROFILE drives only the "Choose an install profile" walk (PROFILE_WALK); it is never the variant
# default, so a server-profile run on a desktop/converged medium stays on the desktop judge.
VARIANT="${NCZ_UI_CHECK_VARIANT:-desktop}"
case "$VARIANT" in desktop|server) ;; *) echo "UI CHECK FAIL: NCZ_UI_CHECK_VARIANT must be desktop or server, got '$VARIANT'" >&2; exit 2 ;; esac
PROFILE_WALK="${NCZ_UI_CHECK_PROFILE:-}"
case "$PROFILE_WALK" in ""|desktop|server) ;; *) echo "UI CHECK FAIL: NCZ_UI_CHECK_PROFILE must be desktop or server, got '$PROFILE_WALK'" >&2; exit 2 ;; esac
rm -rf "$WORK"; mkdir -p "$WORK"
# The operator-required chooser order (preseed.cfg partman/early_command, 2026-10-06): region, username,
# password, password confirm, components, then the target disk, root filesystem and erase confirmation;
# the hostname is automatic. --ask-disk drops the ncz_disk/ncz_fs preset so the real disk dialogs are walked.
# --answer sends a rule's keys once, when its screen matches, so every rule must be a dialog that really appears;
# a dialog that is skipped (or reaches an answer key the wrong one) stalls the capture and fails the sequence.
# The HARDWARE SUMMARY note (preseed/hw-summary.sh) follows the password confirm on an interactive install:
# Continue it, and require it in the sequence so a summary that silently stops appearing is caught too.
# Rule 0 must stay the component dialog (T_ANS below). The password is a throwaway for this capture only.
# The ERASE confirmation defaults to No and its Yes/No buttons have no keyboard accelerator. cdebconf's newt
# boolean adds the components as [Go Back] [text] [Yes] [No] with focus on No, and newt moves focus with
# Up/Left (previous) and Down/Right (next) WITHOUT wrapping, so Down on the last button does nothing and the
# Enter that follows answers No (2026-10-26, Preview4 arm64: the chooser aborted, nothing was written).
# Left then Enter selects Yes; Enter alone answers No and the install stops at the chooser.
ANS=(--answer 'optional components=\r' --answer 'select your REGION=\r' --answer 'choose a USERNAME=\r'
     --answer 'choose a PASSWORD=nczuicheck\r' --answer 'type the same PASSWORD=nczuicheck\r'
     --answer 'HARDWARE SUMMARY=\r'
     --answer 'remote access=\r'
     --answer 'select the TARGET DISK=\r' --answer 'root \(/\) filesystem=\r'
     --answer "${NCZ_UI_CHECK_ERASE_RX:-ERASE and install}=${NCZ_UI_CHECK_ERASE_KEYS:-\x1b[D\r}")
# A Magnetar Server medium shows no component dialog and titles its steps "Magnetar Server - Step n of 7: <action>"
# (preseed/ncz-ui.sh ncz_ui_title): rule 0 is the country dialog there. An --answer rule for a dialog that never
# appears would stall the capture, so the server rules are the server's own words.
SRV_SEQ=("Choose your country" "Choose a user name" "Choose a password" "Type the password again" "What we found"
         "Choose the disk to ERASE" "Choose the file system" "Erase disk and install")
if [ "$VARIANT" = server ]; then
    ANS=(--answer 'Choose your country=\r' --answer 'Choose a user name=\r'
         --answer 'Choose a password=nczuicheck\r' --answer 'Type the password again=nczuicheck\r'
         --answer 'What we found=\r'
         --answer 'Choose the disk to ERASE=\r' --answer 'Choose the file system=\r'
         --answer "${NCZ_UI_CHECK_ERASE_RX:-Erase disk and install}=${NCZ_UI_CHECK_ERASE_KEYS:-\x1b[D\r}")
fi
if [ -n "$PROFILE_WALK" ]; then
    _profile_keys="\r"
    [ "$PROFILE_WALK" = server ] && _profile_keys="\x1b[B\r"
    if [ "$VARIANT" = server ]; then
        # A server-variant converged medium keeps its own server dialogs; the
        # profile dialog is prepended (and SRV_SEQ gains it so the walk is
        # required from the first screen).
        ANS=(--answer "Choose an install profile=$_profile_keys" "${ANS[@]}")
        SRV_SEQ=("Choose an install profile" "${SRV_SEQ[@]}")
    else
        # Converged desktop media combine filesystem and install method and omit
        # the disk selector when the virtual machine has one eligible target.
        # They keep the HARDWARE SUMMARY note (preseed/hw-summary.sh): it follows
        # the password confirmation on every interactive install, and the 11-29
        # converged amd64 run stalled on it because this walk had no rule to
        # continue it. "partitioning method" stands where "select the TARGET DISK"
        # and "root (/) filesystem" would be on a disk-selector medium.
        ANS=(--answer "Choose an install profile=$_profile_keys" --answer 'select your REGION=\r' --answer 'choose a USERNAME=\r'
             --answer 'choose a PASSWORD=nczuicheck\r' --answer 'type the same PASSWORD=nczuicheck\r'
             --answer 'HARDWARE SUMMARY=\r'
             --answer 'optional components=\r' --answer 'remote access=\r' --answer 'partitioning method=\r'
             --answer "${NCZ_UI_CHECK_ERASE_RX:-ERASE and install}=${NCZ_UI_CHECK_ERASE_KEYS:-\x1b[D\r}")
    fi
fi
# The Install menuentry of a test copy's refind.conf. The console checks below read ONLY this entry: the shipped
# Rescue entry carries console=ttyS0 by design, so a whole-file grep refused every real image (and would pass a
# test copy whose Install entry lost its UART).
install_entry() { awk '/^menuentry "NCZ-OS Installer -- Install" \{/{f=1} f && /^\}/{f=0} f' "$1" 2>/dev/null; }
if [ "$ARCH" = amd64 ]; then
    # amd64 has no UART on the shipped entries (by design: console=tty0 only, see preseed/diag-console.sh), so the
    # TEST COPY gets console=ttyS0,115200 appended to its Install entry and d-i's newt draws the same dialogs there.
    # The test copy's ESP also carries a small first-stage preseed hook (boot-screens.py --serial-console) that
    # re-applies only the medium's own preseed/early_command: without it the shipped helper farm (diag console,
    # disk chooser) writes progress text over the UART dialog while newt draws and the screen text is mixed noise.
    # The shipped image is never modified -- only WORK/screens-test.img.
    "$PY" "$HERE/boot-screens.py" "$IMG" "$WORK" --arch "$ARCH" --interactive --secs "$SECS" --every 30 \
        --serial-console --ask-disk "${ANS[@]}" \
        > "$WORK/harness.log" 2>&1 \
        || { echo "UI CHECK FAIL: the capture harness failed (see $WORK/harness.log)" >&2; tail -5 "$WORK/harness.log" >&2; exit 1; }
    # The test channel is only as good as the copy that carried it: prove the booted test image (not the shipped
    # one) has both halves before judging anything the UART says.
    grep  'ncz_ui_check=1' "$WORK/rules.readback" 2>/dev/null >/dev/null \
        || { echo "UI CHECK FAIL (amd64): the test copy's ESP has no ncz_ui_check=1 preseed hook; the UART text cannot be trusted" >&2; exit 1; }
    install_entry "$WORK/refind.conf" | grep  'console=ttyS0,115200' >/dev/null \
        || { echo "UI CHECK FAIL (amd64): the test copy's Install entry has no console=ttyS0,115200; d-i never drew on the UART" >&2; exit 1; }
    # The MONITOR is judged on its own boot. With console=ttyS0 last, d-i's newt draws on the UART only and the
    # framebuffer stays on a static screen (2026-10-26, Preview4 amd64: no fb-states, 2 distinct frames), so the
    # serial boot cannot show what an operator sees. A second boot of a test copy that keeps the shipped Install
    # entry's console=tty0 answers on a timer exactly as the pre-serial check did, and the framebuffer continuity
    # and distinct-frame checks below read it.
    FBW="$WORK/fb"
    mkdir -p "$FBW"
    "$PY" "$HERE/boot-screens.py" "$IMG" "$FBW" --arch "$ARCH" --interactive --secs "$SECS" --enter-every 6 --enter-after 25 \
        > "$FBW/harness.log" 2>&1 \
        || { echo "UI CHECK FAIL: the framebuffer capture harness failed (see $FBW/harness.log)" >&2; tail -5 "$FBW/harness.log" >&2; exit 1; }
    if install_entry "$FBW/refind.conf" | grep  'console=ttyS0' >/dev/null; then
        echo "UI CHECK FAIL (amd64): the framebuffer boot's Install entry carries a UART console; the monitor would not show d-i" >&2; exit 1
    fi
else
    # arm64: auto=true already hands the UART to d-i; the interactive rules walk the same sequence.
    "$PY" "$HERE/boot-screens.py" "$IMG" "$WORK" --arch "$ARCH" --interactive --secs "$SECS" --every 30 \
        --ask-disk "${ANS[@]}" \
        > "$WORK/harness.log" 2>&1 \
        || { echo "UI CHECK FAIL: the capture harness failed (see $WORK/harness.log)" >&2; tail -5 "$WORK/harness.log" >&2; exit 1; }
fi
# ONE text contract for BOTH architectures. --start-at "select your REGION" skips the bootloader's echo of the test
# kernel command line (on amd64 that line now carries the ncz_ui_check marker, which must not be read as a dialog).
#
# The --min-states floor is a TRUNCATION guard, not a cadence measurement: it only has to stay below the
# minimum the harness can produce when the install is genuinely fast. The harness writes one state per
# *stable* console screen (build/boot-screens.py pump(): a file lands when the screen has not changed for
# 2 s, or on every change), and each interactive dialog that the --answer rules fire on is stable for at
# least 3.5 s, so every answered dialog is captured; a capture is therefore >= the number of answered
# dialogs plus the boot/diag and the install-progress states that frame them. The floor's history:
#   * 4bf4bd1f (2026-09-30) set 20 -- with the full desktop package set the d-i base install alone was a
#     20-40 s steady progress dialog (serial-screens fixture arm64-d90ed961-full: 24 of 33 states) and the
#     captures measured 33-41 states.
#   * 2026-10-26 (Preview4, fix/p4-image-content-20261026) removed 13 desktop apps; the KVM gate's full
#    -option arm64 install now finishes in under ~100 s and its install phase draws a steady "Finishing
#     the installation" progress dialog that collapses to one or two states. The 8bf4e6e9 candidate then
#     captured 14 states with every content assertion green (all 9 required dialogs in order, the login
#     line, the branded headers, no chatter, no blank) and failed ONLY this floor -- and the UART kept
#     producing installer output until the harness' own SIGTERM, i.e. the capture was complete, the
#     install was faster. 2026-10-27 (job 01a17b13): the floor was re-based to 12: below the observed
#     14, below the 15 an all-dialogs-answered desktop run is structurally guaranteed to produce
#     (boot 2 + 5 NCZ dialogs + install 2 + post-install 1 minimum), and still above the 5 states of a
#     capture truncated right after the component dialog.
#   * 2026-10-27 r2 (this gate): the floor is a COUNT, so it says nothing about the capture's END
#     point, and --require-prompt-sequence only proves every dialog was reached at least once --
#     neither one can say the install actually ran. The truncation property is proven per cut
#     point on the fixture build/testdata/installer-screens/arm64-8bf4e6e9-14states (reconstructed
#     from the gate's recorded evidence: 16..138 s, 10 dialog titles in order): a capture cut
#     after the component dialog holds 5 states (floor 5 < 12: FAIL), a capture cut after the
#     erase confirmation holds 8 states (floor 8 < 12: FAIL), and only a capture that reached the
#     install progress holds >= 12. The second half of the guard is the end point, pinned here
#     with --last-state-matches: a complete run always ends inside the install progress phase
#     ("Installing the base system" / "Finishing the installation" -- the screen blanking at
#     shutdown ends stable-state emission), so a capture whose last state is the erase review
#     (truncated after the confirmation, before the install drew a stable state) fails that
#     check even when its state count beats the floor. build/test-installer-screens.sh holds the
#     per-cut-point assertions.
judge_text() {
    # On converged media the profile walk is a walk over the same judge: the
    # profile dialog is the FIRST dialog, before the region, so the walk must
    # start there or --start-at would slice it off. VARIANT stays the medium's
    # variant, so a server profile on a desktop medium is still judged desktop.
    #
    # --start-at gates --require-dialog (states before it are skipped) but NOT
    # --require-prompt-sequence (which scans every captured state in order), so
    # start at the profile dialog when it is walked and require it there; the
    # pre-region states are then all kept, including any dialog before it.
    _start="select your REGION"
    _seq=(--require-prompt-sequence "select your REGION" "choose a USERNAME" "choose a PASSWORD"
         "type the same PASSWORD" "HARDWARE SUMMARY" "optional components" "select the TARGET DISK"
         "root \(/\) filesystem" "ERASE and install")
    _profile_dialog=()
    if [ -n "$PROFILE_WALK" ]; then
        # Converged media also combine filesystem and install method and omit the
        # disk selector when the virtual machine has one eligible target: the
        # "partitioning method" dialog stands where "select the TARGET DISK" and
        # "root (/) filesystem" would be on a disk-selector medium.
        _start="Choose an install profile"
        _seq=(--require-prompt-sequence "Choose an install profile" "select your REGION"
              "choose a USERNAME" "choose a PASSWORD" "type the same PASSWORD" "HARDWARE SUMMARY"
              "optional components" "partitioning method" "ERASE and install")
    fi
    "$PY" "$HERE/check-installer-screens.py" "$WORK/serial-screens" --start-at "$_start" \
        --require-dialog "optional components" --require-dialog "select your REGION" \
        --require-dialog "choose a USERNAME" \
        "${_seq[@]}" \
        --require-header "NCZ-OS [0-9.]+ [A-Za-z]+" --min-states 12 --min-dialogs 5 \
        --last-state-matches "Installing the base system|Finishing the installation" \
        --require-login-line "diagnostics login: root / (set by ncz_diag_pw|\S{4,})" \
        --login-line-fallback "$WORK/serial0.log" \
        --expect-dialogs desktop
}
# Magnetar Server: the same sequence without the component dialog, and every dialog header names the edition.
# The server variant pins the same end point: its install phase draws the same d-i progress dialog,
# so the last captured state of a complete server run also carries it.
judge_text_server() {
    _srv_start="Choose your country"
    # On converged media the profile dialog is the FIRST dialog, before the
    # country prompt. --start-at gates --require-dialog, so starting at the
    # country would skip the profile dialog; on the walk, start at it and
    # require it there (SRV_SEQ already puts it first, see above).
    _profile_args=()
    if [ -n "$PROFILE_WALK" ]; then
        _srv_start="Choose an install profile"
        _profile_args=(--require-dialog "Choose an install profile")
    fi
    "$PY" "$HERE/check-installer-screens.py" "$WORK/serial-screens" --start-at "$_srv_start" \
        "${_profile_args[@]}" \
        --require-dialog "Choose your country" --require-dialog "Choose a user name" \
        --require-prompt-sequence "${SRV_SEQ[@]}" \
        --require-header "Magnetar Server" --min-states 12 --min-dialogs 5 \
        --last-state-matches "Installing the base system|Finishing the installation" \
        --require-login-line "diagnostics login: root / (set by ncz_diag_pw|\S{4,})" \
        --login-line-fallback "$WORK/serial0.log" \
        --expect-dialogs server
}
rc=0
if [ "$VARIANT" = server ] && [ -z "$PROFILE_WALK" ]; then
    judge_text_server || rc=1
    # What the operator reported on the first real server install (2026-10-26, cyclops): the desktop codename in
    # the dialogs and the desktop component selector. Judged on every captured screen, including the boot text before
    # the first dialog: the codename must not appear anywhere on the server path.
    _srv_screens=()
    for _s in "$WORK"/serial-screens/*.txt; do [ -f "$_s" ] && _srv_screens+=("$_s"); done
    if [ "${#_srv_screens[@]}" = 0 ]; then
        echo "UI CHECK FAIL: no installer screens were captured" >&2; rc=1
    else
        _hit=$(grep -l -- "Cygnus" "${_srv_screens[@]}" 2>/dev/null | head -3 | tr '\n' ' ')
        [ -z "$_hit" ] || { echo "UI CHECK FAIL: a Magnetar Server installer screen names the desktop codename 'Cygnus': $_hit" >&2; rc=1; }
        _hit=$(grep -lE -- "optional components|Full Singularity desktop" "${_srv_screens[@]}" 2>/dev/null | head -3 | tr '\n' ' ')
        [ -z "$_hit" ] || { echo "UI CHECK FAIL: the desktop component selector appeared on a Magnetar Server medium: $_hit" >&2; rc=1; }
        grep  -- "Magnetar Server - Step 1 of 7: Choose your country" "${_srv_screens[@]}" 2>/dev/null >/dev/null \
            || { echo "UI CHECK FAIL: the first server dialog is not titled 'Magnetar Server - Step 1 of 7: Choose your country'" >&2; rc=1; }
        grep -E -- "NCZ-OS [0-9.]+ Magnetar Server \|" "${_srv_screens[@]}" 2>/dev/null >/dev/null \
            || { echo "UI CHECK FAIL: no server dialog carries the full edition name 'NCZ-OS 26.10 Magnetar Server' on its id line" >&2; rc=1; }
    fi
    _ncz_rule0_missing="the region dialog (answer rule 0 on a server medium) was never reached/answered"
else
    judge_text || rc=1
    _ncz_rule0_missing="the component dialog was never reached/answered"
fi
T_ANS="$(sed -n 's/^t=\([0-9]*\)s rule 0 .*/\1/p' "$WORK/answers.log" | head -1)"
[ -n "$T_ANS" ] || { echo "UI CHECK FAIL: $_ncz_rule0_missing" >&2; exit 1; }
# --max-blank-secs 12 (x TCG_SCALE on tcg, like SECS: the 2026-11-12 ui-check3 TCG capture measured its
# redraw blanks at 37 s where the KVM captures measure ~3-8 s): after the erase confirmation the chooser's
# "erasing <disk>" progress bar is up for
# under the 2 s a state needs to be captured, so the one blank state before it measures ~8 s on this
# capture although the operator sees the progress bar (it is in serial0.log). A server medium has no component
# dialog; its screens are judged from the HARDWARE SUMMARY note, the dialog just before where that one stood.
_ncz_noblank="optional components"; [ "$VARIANT" = server ] && [ -z "$PROFILE_WALK" ] && _ncz_noblank="What we found"
# The same expectation as the text judge above: this call judges the SAME console capture,
# so it must not report "NOT VERIFIED" for a server run whose empty dialog sequence is the
# expected one (NG-NC-35).
_expect_variant="$VARIANT"; [ -n "$PROFILE_WALK" ] && _expect_variant=desktop
"$PY" "$HERE/check-installer-screens.py" "$WORK/serial-screens" --start-at "$_ncz_noblank" \
    --no-blank-after "$_ncz_noblank" --max-blank-secs $((12 * TCG_SCALE)) \
    --expect-dialogs "$_expect_variant" || rc=1
# The dialogs above are answered with Enter only (except the erase Yes), so the install must go ahead with the
# DEFAULTS. The erase review screen restates what was chosen: every optional component (a select/multiselect whose
# Choices-C holds labels instead of values loses the Default and returns labels, which parse as "none" -- the
# 2026-10-17 a T2 test laptop failure) and the rescue partition that comes with it. The d-i syslog does not reach the serial
# console, so this is judged from the captured screens.
_review_rx="ERASE and install"; [ "$VARIANT" = server ] && [ -z "$PROFILE_WALK" ] && _review_rx="Erase disk and install"
_review=$(grep -l "$_review_rx" "$WORK"/serial-screens/*.txt 2>/dev/null | head -1)
if [ -z "$_review" ]; then
    echo "UI CHECK FAIL: the erase review screen was never captured" >&2; rc=1
else
    # eb7bc5113: the title no longer carries the device; the body names the chosen disk by its one consistent label
    # (model, size, device). A review that does not say which disk it erases is the failure this guards.
    grep -E "CONTINUING ERASES EVERYTHING ON .*/dev/[a-z0-9]+" "$_review" >/dev/null \
        || { echo "UI CHECK FAIL: the erase review does not name the target disk (no 'CONTINUING ERASES EVERYTHING ON <label> /dev/...' line)" >&2; rc=1; }
    if [ "$VARIANT" = server ] && [ -z "$PROFILE_WALK" ]; then
        # The server record is fixed (preseed/component-selector.sh: rescue partition only), so the review lists no
        # components, and it must
        # state the network requirement before the erase.
        ! grep -E "Components:|Singularity" "$_review" >/dev/null \
            || { echo "UI CHECK FAIL: the Magnetar Server review lists desktop components: $(grep -oE 'Components:.*|.*Singularity.*' "$_review" | head -1)" >&2; rc=1; }
        grep  "downloads about 3 GB" "$_review" >/dev/null \
            || { echo "UI CHECK FAIL: the Magnetar Server review does not say the install downloads about 3 GB before the disk is erased" >&2; rc=1; }
    elif [ "$PROFILE_WALK" = server ]; then
        # The Server profile defaults management off and rescue on. Seeing
        # its defaults confirms that Down/Enter selected the second profile.
        grep -E 'Components: *rescue partition' "$_review" >/dev/null \
            || { echo "UI CHECK FAIL: Server profile defaults missing from erase review" >&2; rc=1; }
    else
        # The desktop is the profile, not a component (preseed/component-selector.sh offers only the management
        # container and the rescue partition), so the default review names both.
        grep -E "Components: *management container \+ rescue partition" "$_review" >/dev/null \
            || { echo "UI CHECK FAIL: Enter on the component dialog did not keep the defaults (management container + rescue partition): $(grep -o 'Components:.*' "$_review" | head -1)" >&2; rc=1; }
    fi
    grep  "Rescue partition: *yes" "$_review" >/dev/null \
        || { echo "UI CHECK FAIL: the default rescue partition was lost: $(grep -o 'Rescue partition:.*' "$_review" | head -1)" >&2; rc=1; }
fi
# Name the two ways the 2026-10-26 arm64 capture went wrong instead of leaving only their symptoms (a syslog
# window on the console, a short capture): the erase confirmation answered No, and the debconf frontend died.
if grep  "the operator did not confirm erasing" "$WORK/serial0.log" "$WORK"/serial-screens/*.txt 2>/dev/null >/dev/null; then
    echo "UI CHECK FAIL: the erase confirmation was answered No (the answer keys did not select Yes; see answers.log)" >&2; rc=1
fi
if grep -aq "lookup_directive: Assertion" "$WORK/serial0.log" 2>/dev/null; then
    echo "UI CHECK FAIL: the debconf frontend aborted (cdebconf lookup_directive assertion: a \${...} reached a displayed question)" >&2; rc=1
fi
if grep  "not in the candidate set" "$WORK"/serial-screens/*.txt 2>/dev/null >/dev/null; then
    echo "UI CHECK FAIL: the disk chooser rejected its own answer (Choices/Choices-C swapped?)" >&2; rc=1
fi
if [ "$ARCH" = amd64 ]; then
    # Still judged from the FIRST frame (the bootloader menu). The framebuffer is blank once, right after it, while
    # the kernel and the initrd load (5-9 s depending on the host); that blank RUN may last up to 20 s (x TCG_SCALE)
    # and slow hosts sample it as several states. Every later blank is a vanished UI unless it is a redraw shorter
    # than --max-blank-secs. This now guards a real claim: d-i draws on the UART, and the monitor must still show
    # the same UI.
    # --max-blank-secs 8 (x FB_SCALE on tcg, not x TCG_SCALE -- review 2026-11-12: do not widen the redraw bound
    # to cover the kernel-load gap, that is the boot-blank run's job): the 2026-11-12 gate's tcg fb capture
    # measured 8-13 s redraw gaps between dialog frames (kvm redraws are 3-8 s), so 8 x 4 = 32 s keeps a ~2.5x
    # margin over measured redraws while the defect this check exists for (a 14-25 s vanished UI) still fires:
    # 32 s under tcg, 8 s on kvm.
    # The fb-states/ capture holds the FRAMEBUFFER samples (a pixel-content signature per
    # state), not console text: it carries no dialog titles by construction, so the empty
    # sequence is the expected one (--expect-dialogs none). Judged with "desktop" it would
    # always fail, and without the expectation it always ended "NOT VERIFIED" (NG-NC-35).
    "$PY" "$HERE/check-installer-screens.py" "$FBW/fb-states" --no-blank-after "framebuffer" --max-blank-secs $((8 * FB_SCALE)) --boot-blank-max-secs $((20 * TCG_SCALE)) --expect-dialogs none 2>&1 | tee "$WORK/fb-check.out"; [ "${PIPESTATUS[0]}" = 0 ] || rc=1
    # proof the installer really progressed on the framebuffer (dialogs and progress bars): many distinct frames
    ndist=$(awk '{print $2}' "$FBW/fb-frames.txt" 2>/dev/null | sort -u | wc -l | tr -d ' ')
    [ "${ndist:-0}" -ge 8 ] || { echo "check-installer-screens: FAIL only ${ndist:-0} distinct framebuffer frames captured (dialogs and progress bars expected)" >&2; rc=1; }
fi
if [ $rc = 0 ]; then
    if [ "$VARIANT" = server ] && [ -z "$PROFILE_WALK" ]; then
        echo "UI CHECK PASS ($ARCH, Magnetar Server): every dialog names Magnetar Server, no Cygnus, no component dialog, no chatter, no blank console"
    else
        echo "UI CHECK PASS ($ARCH): dialogs branded, no chatter, no blank console after the component dialog"
    fi
else
    echo "UI CHECK FAIL ($ARCH)" >&2
fi
exit $rc
