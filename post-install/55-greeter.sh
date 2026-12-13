#!/bin/bash
# 55-greeter.sh — NCZ-OS 26.10 SHIP greeter: greetd + NATIVE singularity-greeter.
#
# ZERO-COMPROMISE NATIVE STACK (supersedes regreet). The greeter is the upstream
# singularity-greeter (github.com/singularityos-lab/singularity-greeter): a raw
# Wayland wlr-layer-shell client that renders through the shared singularity-
# loginui Cairo library — the SAME pixels as singularity-lockscreen, the session
# splash and singularity-boot-splash. It ships INSIDE the /opt/singularity
# payload (20-desktop extracts it), runs on the SAME /opt/singularity labwc as
# the desktop session, and accelerates on the CIX Mali GLES blob (libmali) via
# ncz-gpu-env. NO regreet, NO GTK greeter, NO GTK_USE_PORTAL/dead-bus hacks.
#
# Branding: os-release carries LOGO=ncz-os-<codename> (derived in 50-brand.sh),
# so the greeter (and boot-splash) look up
# /usr/share/{pixmaps,icons/.../apps}/ncz-os-<codename>.png for the OS mark (the
# approved Cygnus wordmark as of 26.10); the login backdrop
# is the Cygnus greeter backdrop dropped at the greeter fallback path
# /usr/share/backgrounds/singularity/default.png. auth is standard Unix password
# (the greeter only switches to PIN when os-release ID starts "sinty"; ours=ncz).
#
# 20-desktop.sh installs the greeter runtime (payload) + the ncz-singularity-
# greeter wrapper (sources ncz-gpu-env, execs /opt/singularity/bin/labwc on the
# greeter config below). THIS hook writes the greetd config, the greeter labwc
# config, the NCZ branding assets, and the _greetd-owned log dir.
#
# RUNS INSIDE CHROOT (build-squashfs-layers.sh desktop loop).
set +e

echo "[55] greetd + NATIVE singularity-greeter (wlr-layer-shell + loginui, Mali)"

VARIANT=desktop
[ -f /usr/local/lib/cix-installer/BUILD_VARIANT ] && \
    VARIANT=$(tr -d ' \t\r\n' < /usr/local/lib/cix-installer/BUILD_VARIANT)
case "$VARIANT" in
    server|headless)
        echo "[55] BUILD_VARIANT=$VARIANT — headless SKU; skipping greeter"
        exit 0
        ;;
esac

ASSETS=/usr/local/lib/cix-installer/assets/branding
# The dedicated greeter backdrop (NOT a desktop wallpaper — see the
# fallback-path comment below for why the name says backdrop, not wall).
BACKDROP_SRC=$ASSETS/greeter/cygnus/greeter-backdrop-1920x1080.png

install -d -m0755 /etc/greetd

# The logo file NAME must match os-release LOGO (written by 50-brand.sh), which
# is derived from the release codename.
RELEASE_FILE=/usr/local/lib/cix-installer/RELEASE
[ -s "$RELEASE_FILE" ] || RELEASE_FILE=/etc/cix-installer/RELEASE
# shellcheck disable=SC1090
[ -s "$RELEASE_FILE" ] && . "$RELEASE_FILE"
LOGO_NAME="ncz-os-$(printf '%s' "${NCZ_RELEASE_CODENAME:-Cygnus}" | tr '[:upper:]' '[:lower:]')"

# --- NCZ OS logo (os-release LOGO=$LOGO_NAME -> $LOGO_NAME.png search path) ---
# singularity-greeter/boot-splash try_logo_file() search: pixmaps + hicolor apps.
# Ship the approved Cygnus wordmark. Fall back (in order) to the legacy 256px
# ncz.png, then to converting the lockup -- so a missing Cygnus asset installs
# the older mark instead of aborting.
CYGNUS_LOGO="$ASSETS/greeter/cygnus/ncz-os-cygnus-logo.png"
LOGO_PNG=""
if [ -f "$CYGNUS_LOGO" ]; then
    LOGO_PNG="$CYGNUS_LOGO"
elif [ -f "$ASSETS/logo/ncz.png" ]; then
    LOGO_PNG="$ASSETS/logo/ncz.png"
    echo "[55] WARN: Cygnus logo absent ($CYGNUS_LOGO) — falling back to ncz.png" >&2
elif command -v magick >/dev/null 2>&1; then
    magick "$ASSETS/logo/ncz-icon.jpg" -resize 256x256 /tmp/ncz.png 2>/dev/null && LOGO_PNG=/tmp/ncz.png
elif command -v convert >/dev/null 2>&1; then
    convert "$ASSETS/logo/ncz-icon.jpg" -resize 256x256 /tmp/ncz.png 2>/dev/null && LOGO_PNG=/tmp/ncz.png
fi
if [ -n "$LOGO_PNG" ] && [ -f "$LOGO_PNG" ]; then
    install -d -m0755 /usr/share/pixmaps /usr/share/icons/hicolor/256x256/apps
    install -m0644 "$LOGO_PNG" "/usr/share/pixmaps/$LOGO_NAME.png"
    install -m0644 "$LOGO_PNG" "/usr/share/icons/hicolor/256x256/apps/$LOGO_NAME.png"
    # Also populate the legacy ncz.png name so anything still keyed to it resolves.
    install -m0644 "$LOGO_PNG" /usr/share/pixmaps/ncz.png
    install -m0644 "$LOGO_PNG" /usr/share/icons/hicolor/256x256/apps/ncz.png
    echo "[55] NCZ OS logo installed ($LOGO_NAME.png -> pixmaps + hicolor/256x256/apps)"
else
    echo "[55] WARN: ncz logo asset missing — greeter/boot-splash fall back to emblem-singularity" >&2
fi

# --- square Cygnus mark for icon-theme lookups (MINOR-006) --------------------
# The LOGO name has two kinds of consumer. The greeter and both splashes look
# for a FILE, scalable svg first, then /usr/share/pixmaps, and only then
# hicolor/256x256 -- so they keep finding the wordmark installed in pixmaps
# above. GTK icon-theme lookups (the Singularity About page) read the SIZED
# hicolor directories, where the 696x52 wordmark was squeezed into a square.
# Give those lookups the square mark at every size, including 256x256, which
# replaces the wordmark copy there. Never install it as scalable/apps/*.svg:
# the greeter checks that path first and would lose its wordmark.
MARK_DIR="$ASSETS/logo/cygnus-mark"
if [ -f "$MARK_DIR/256.png" ]; then
    for size in 48 64 96 128 192 256; do
        [ -f "$MARK_DIR/$size.png" ] || continue
        install -d -m0755 "/usr/share/icons/hicolor/${size}x${size}/apps"
        install -m0644 "$MARK_DIR/$size.png" "/usr/share/icons/hicolor/${size}x${size}/apps/$LOGO_NAME.png"
    done
    if [ -f /usr/share/icons/hicolor/icon-theme.cache ] && command -v gtk-update-icon-cache >/dev/null 2>&1; then
        gtk-update-icon-cache -f /usr/share/icons/hicolor >/dev/null 2>&1 \
            || echo "[55] WARN: gtk-update-icon-cache failed for hicolor" >&2
    fi
    echo "[55] square Cygnus mark installed ($LOGO_NAME.png -> hicolor 48..256 apps)"
else
    echo "[55] WARN: Cygnus mark absent ($MARK_DIR) — the About page shows the wordmark" >&2
fi

# --- greeter fallback background = Cygnus greeter backdrop ------------------
# singularity-greeter background priority: per-user AccountsService Background ->
# dev.sinty.desktop uri (current user only) -> fallback file. At the greeter no
# real user is current, so the fallback file is the login backdrop. The greeter
# downscales it to 960 px and box-blurs it twice, so this is a dedicated no-text
# image darkened (branding/cygnus/tools/make-greeter-backdrop.py) to keep white
# UI text >= 4.5:1 after that blur -- not a desktop wallpaper.
if [ -f "$BACKDROP_SRC" ]; then
    install -d -m0755 /usr/share/backgrounds/singularity
    cp -f "$BACKDROP_SRC" /usr/share/backgrounds/singularity/default.png
    echo "[55] greeter backdrop -> Cygnus (/usr/share/backgrounds/singularity/default.png)"
else
    echo "[55] WARN: Cygnus greeter backdrop absent ($BACKDROP_SRC) — greeter uses singularity default backdrop" >&2
fi

# --- greetd: run the native greeter wrapper on the active graphical VT --------
cat > /etc/greetd/config.toml <<'GREETD'
# NCZ-OS greetd — NATIVE singularity-greeter (wlr-layer-shell + loginui) on the
# /opt/singularity labwc, CIX Mali GLES. No regreet, no GTK greeter.
[terminal]
# Sky1's active framebuffer console is VT1.  Requesting VT7 leaves greetd's
# session worker blocked in VT_WAITACTIVE forever: no labwc or greeter process
# is ever exec'd, although Mali and DP have already initialized.  Keep greetd
# on VT1 and let it replace the autovt getty for the graphical login surface.
vt = 1

[default_session]
command = "/usr/local/bin/ncz-singularity-greeter"
user = "_greetd"
GREETD

# The production Sky1 kernel deliberately omits generic virtio/bochs DRM.
# In such a headless/KVM boot there is no DRM node for a Wayland compositor,
# so starting greetd can only crash-loop. Card numbering is not stable (the
# live O6 display has been card1), therefore test connectors rather than
# assuming /dev/dri/card0.
cat > /usr/local/bin/ncz-has-drm-output <<'DRMTEST'
#!/bin/sh
# Gate greetd on a display being present -- and, on Sky1/arm64 ONLY, LIT (an
# output whose status=connected AND enabled=enabled, i.e. a CRTC is actually
# scanning it out).
#
# On Sky1/trilin the console (or the KMS boot splash) enables the connector
# only after the DP link has trained; starting labwc before that is what
# produced the greeter-vs-connector race, so there the gate waits for the LIT
# state. On every other arch (i915/amdgpu/nvidia) the compositor keeps the
# labwc default and lights the output itself, so requiring a CRTC to already be
# scanning buys nothing and only risks a needless greetd delay on a console that
# never leaves a CRTC enabled -- the amd64 regression that arrived with the
# autoEnableOutputs=no change (2026-10-11). There a CONNECTED output is enough,
# the pre-2026-10-11 behaviour.
#
# amdgpu on T2 Macs (T2 Mac A) publishes its eDP connector ~7-9 s into
# userspace, after greetd's one-shot ExecCondition would already have skipped
# the greeter (measured 2026-10-10: condition 21:25:49, connector 21:25:50).
# The old cix-detect-display wait is arm64-only, so wait here, on every arch,
# up to 30 s.
#
# Fail-open: on arm64, if some output is connected but never reported enabled
# within a short grace window (a platform that does not light DRM from the
# console, or KVM/headless), still start the greeter -- a missing login screen
# is worse than the race, and the grace bound keeps the extra latency small.
case "$(uname -m)" in
    aarch64 | arm64) require_lit=1 ;;
    *) require_lit=0 ;;
esac
# Bounds: up to 120 iterations x 0.25 s = 30 s total (see the header note
# on the amdgpu/T2 eDP connector timing). On arm64 the LIT requirement
# carries an 8 s grace window: a connector that stays connected but is never
# reported enabled for 32 x 0.25 s gives up the wait and fails open.
try=0
conn_since=-1
while [ "$try" -lt 120 ]; do
    connected=0
    for status in /sys/class/drm/card*-*/status; do
        [ -f "$status" ] || continue
        [ "$(cat "$status" 2>/dev/null || true)" = connected ] || continue
        connected=1
        [ "$require_lit" = 1 ] || exit 0
        en=${status%/status}/enabled
        [ -f "$en" ] || continue
        [ "$(cat "$en" 2>/dev/null || true)" = enabled ] && exit 0
    done
    if [ "$require_lit" = 1 ] && [ "$connected" = 1 ]; then
        [ "$conn_since" -lt 0 ] && conn_since=$try
        if [ "$((try - conn_since))" -ge 32 ]; then
            logger -t ncz-greetd-drm "connected output not enabled after 8s; starting greeter anyway"
            exit 0
        fi
    fi
    try=$((try + 1))
    sleep 0.25
done
[ "$connected" = 1 ] && exit 0
exit 1
DRMTEST
chmod 0755 /usr/local/bin/ncz-has-drm-output

# The Sky1 USB recovery service returns once the kernel publishes a keyboard
# input node, but the usbhid function can finish binding a fraction later.  A
# wlroots/libinput backend started in that gap can miss its initial seat setup
# or feel laggy until the next device event.  Gate greetd on a *settled* event
# keyboard.  The bound is deliberately short and accepts non-USB keyboards for
# KVM/recovery use; USB keyboard boots require the usbhid property.
cat > /usr/local/bin/ncz-wait-input-ready <<'INPUTREADY'
#!/bin/sh
for try in 1 2 3 4 5 6 7 8 9 10; do
    for dev in /dev/input/by-id/*-event-kbd /dev/input/event*; do
        [ -c "$dev" ] || continue
        props=$(udevadm info --query=property --name="$dev" 2>/dev/null || true)
        printf '%s\n' "$props" | grep -qx 'ID_INPUT_KEYBOARD=1' || continue
        if printf '%s\n' "$props" | grep -qx 'ID_BUS=usb'; then
            printf '%s\n' "$props" | grep -qx 'ID_USB_DRIVER=usbhid' || continue
        fi
        udevadm settle --timeout=1 2>/dev/null || true
        logger -t ncz-greetd-input "settled keyboard ready: $dev"
        exit 0
    done
    sleep 0.1
done
logger -t ncz-greetd-input "no settled keyboard after 1s; starting greeter for recovery/KVM"
exit 0
INPUTREADY
chmod 0755 /usr/local/bin/ncz-wait-input-ready

install -d -m0755 /etc/systemd/system/greetd.service.d
cat > /etc/systemd/system/greetd.service.d/10-ncz-drm.conf <<'GREETDDRM'
[Unit]
# labwc needs at least one libinput device at creation; let USB recovery finish
# its bounded keyboard probe before starting the greeter.
After=ncz-usb2-rescan.service
Wants=ncz-usb2-rescan.service

[Service]
ExecCondition=/usr/local/bin/ncz-has-drm-output
ExecStartPre=/usr/local/bin/ncz-wait-input-ready
GREETDDRM

# --- DRM handoff: greetd starts only after the boot splash released DRM ------
# DELL Inspiron 5521 (Intel HD 4000), desktop 4971507b, 2026-10-27: the greeter
# ran for 16 h with the panel black. The KMS boot splash (singularity-boot-
# splash.service) still owned DRM master when greetd's labwc called drmSetMaster
# (seatd: "Could not make device fd drm master: Device or resource busy"); a
# wlroots compositor does not retry the master after losing that race, so it
# lived with a dead pipeline (every plane crtc=(null), fb=0) until a manual
# `systemctl restart greetd`, after which the pipeline came up instantly.
#
# Ordering contract: greetd is After= the splash unit. This cannot deadlock --
# the splash is a bounded oneshot (total DRM ownership <= 8 s, it must not wait
# on the greeter past that cap) and the splash does not order itself after
# greetd; the old greeter-ready marker is not in the dependency graph. A headless
# or splash-missing boot has nothing to wait on (unit absent => no dependency).
# The ncz-greeter-scanout gate below then verifies the pipeline is ACTUALLY
# scanning and restarts/falls back if not. Do not reorder this back into
# parallel with the splash.
cat > /etc/systemd/system/greetd.service.d/13-ncz-splash-handoff.conf <<'GREETDSPLASH'
[Unit]
# The KMS boot splash owns DRM master until it exits; its bounded cap (<= 8 s
# total) guarantees this wait terminates. Starting the compositor before the
# release makes it lose the drmSetMaster race and never recover.
After=singularity-boot-splash.service
GREETDSPLASH
echo "[55] greetd ordered After= singularity-boot-splash.service (deterministic DRM handoff)"

# The display-detect ordering is arm64 only. 22-display-fix.sh leaves
# cix-detect-display.service disabled on amd64, but a Wants= here pulled it in
# on every boot anyway (7.4 s in the boot blame on T2 Mac A, r201). Its own
# drop-in so the arch-neutral file above stays identical on both platforms.
_ncz_greeter_arch="${NCZ_TARGET_ARCH:-}"
[ -n "$_ncz_greeter_arch" ] || _ncz_greeter_arch=$(tr -d '[:space:]' < /usr/local/lib/cix-installer/BUILD_ARCH 2>/dev/null)
[ -n "$_ncz_greeter_arch" ] || _ncz_greeter_arch=$(dpkg --print-architecture 2>/dev/null || uname -m)
case "$_ncz_greeter_arch" in
    arm64|aarch64)
        cat > /etc/systemd/system/greetd.service.d/11-ncz-display-detect.conf <<'GREETDDISPLAY'
[Unit]
# arm64 only: let the display-detect oneshot settle the connector set first.
After=cix-detect-display.service
Wants=cix-detect-display.service
GREETDDISPLAY
        ;;
    *)
        rm -f /etc/systemd/system/greetd.service.d/11-ncz-display-detect.conf
        echo "[55] arch=$_ncz_greeter_arch: greetd does not order on the display-detect unit"
        ;;
esac
unset _ncz_greeter_arch

# --- console login when the greeter cannot start -----------------------------
# O6N 2026-10-26 (Preview4 desktop, Mali modules refused by the kernel): the
# greeter exited without a session five times, greetd hit its start limit and
# stayed failed, and the board showed two error lines and nothing else -- no
# login anywhere on the screen. getty@tty1 is not running on a graphical boot
# (the boot splash conflicts with it and greetd owns VT1), so nothing took
# over. When greetd fails for good, put a login on tty1 with a message that
# says why. Software rendering stays refused on a machine with a GPU; this is
# a text console, not a degraded desktop.
cat > /usr/local/sbin/ncz-greeter-fallback <<'FALLBACK'
#!/bin/sh
# ncz-greeter-fallback -- greetd.service OnFailure: text login on tty1.
TTY=${NCZ_FALLBACK_TTY:-/dev/tty1}
ISSUE=${NCZ_FALLBACK_ISSUE:-/etc/issue.d/90-ncz-greeter-failed.issue}
# Name a GPU cause only when ncz-gpu-env logged its refusal on this boot.
why=$(journalctl -b -t ncz-gpu-env -o cat --no-pager 2>/dev/null | grep 'REFUSED' | tail -1)
msg="
NCZ-OS: the graphical login could not start, so this is a text login.${why:+
GPU: $why}
After logging in: 'ncz-gpu-status --require-hardware' shows the GPU state,
'journalctl -b -u greetd' the greeter log, 'sudo systemctl restart greetd' retries.
"
# tty1 first and independently: the message must reach the screen even when
# /etc is not writable.
chvt 1 2>/dev/null || true
printf '%s\n' "$msg" > "$TTY" 2>/dev/null || true
{ printf '%s\n' "$msg" > "${ISSUE}.tmp" && mv -f "${ISSUE}.tmp" "$ISSUE"; } 2>/dev/null || rm -f "${ISSUE}.tmp" 2>/dev/null
logger -t ncz-greeter-fallback "greetd failed; starting a text login on tty1${why:+ ($why)}" 2>/dev/null || true
systemctl unmask getty@tty1.service 2>/dev/null || true
systemctl --no-block start getty@tty1.service 2>/dev/null \
    || { systemctl unmask getty@tty2.service 2>/dev/null || true
         systemctl --no-block start getty@tty2.service 2>/dev/null; } || true
FALLBACK
chmod 0755 /usr/local/sbin/ncz-greeter-fallback
install -d -m0755 /etc/issue.d
cat > /etc/systemd/system/ncz-greeter-fallback.service <<'FBUNIT'
[Unit]
Description=Text login on tty1 when the graphical greeter cannot start
# Started only by greetd.service OnFailure= (start limit hit, or a hard failure).

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/ncz-greeter-fallback
FBUNIT

# --- getty@tty1 must be GONE before greetd's session worker opens VT1 --------
# O6N Sky1, 2026-11-25 (2 of 2 boots without a delay, 6 of 6 with a
# 0.2 s delay): greetd's ExecStartPre stopped getty@tty1 with --no-block, so
# systemd returned before the stop had completed. greetd's session worker then
# opened the VT while the autovt getty was still going away and exited 1 within
# ~0.2 s (a defunct child, no labwc, no /run/singularity/greeter-ready). greetd
# has no restart of its own, so the screen stayed black on the splash frame
# forever.
#
# EVERY step here is bounded, including the stop itself: a plain `systemctl
# stop` waits out systemd's own stop timeout (90 s on a stuck getty) before the
# script ever reaches its wait loop, so the stop job is wrapped in `timeout`
# and the whole script has a hard wall-clock bound. The unit deliberately does
# NOT carry Conflicts=/After=getty@tty1.service: Conflicts= would make systemd
# STOP getty@tty1 as part of launching greetd (and After= would make greetd
# queue behind that stop job), turning the very job this script bounds into an
# unbounded precondition of greetd's start. The script's own bounded stop is
# the single owner of the getty teardown.
cat > /usr/local/sbin/ncz-greeter-wait-tty1 <<'WAITT'
#!/bin/sh
# ncz-greeter-wait-tty1 -- greetd ExecStartPre: make getty@tty1 inactive before
# greetd's session worker opens VT1. EVERY step is bounded so a stuck getty
# delays the greeter by seconds at most, never hangs the boot; the scanout gate
# below judges whatever state greetd actually reached.
#
# Budget: bounded stop <= NCZ_GREETER_GETTY_STOP_TIMEOUT_S (4 s) + 1 s kill
#         grace; settle wait <= 50 x 0.05 s (~2.5 s); the same again after the
#         SIGKILL. ~10 s worst case.
#
# exit 0: getty@tty1 is inactive (or was never active).
# exit 1: still active after the bound, even after a SIGKILL. That is a real
#   failure, not a "carry on anyway": greetd's ExecStartPre is run with the '-'
#   success prefix, so the greeter starts either way, but this status is logged
#   for the audit and the scanout gate below judges (and repairs) the result.
#   A getty still holding VT1 is exactly the 2026-11-25 race.
unit=getty@tty1.service
tries=${NCZ_GREETER_GETTY_WAIT_TRIES:-50}
poll=${NCZ_GREETER_GETTY_POLL:-0.05}
stop_timeout=${NCZ_GREETER_GETTY_STOP_TIMEOUT_S:-4}
# The OS root that `systemd-analyze verify` inspects (default /). It is the root
# of an operating-system tree, NOT a unit directory: --root expects a tree and
# searches <root>/etc/systemd/system and <root>/usr/lib/systemd/system beneath
# it, so passing a unit directory made it search
# /usr/lib/systemd/system/etc/systemd/system, find nothing, and report a SOUND
# ordering as uncheckable (a false cycle warning on every boot).
root=${NCZ_ROOT:-/}

# Some orderings would make the stop wait on a login whose getty itself waits
# on the graphical target: a deadlock that would delay greetd by its full
# TimeoutStartSec. The design keeps getty off the login path (it is not wanted
# by graphical.target), so an ACTUAL cycle is the surprising case and is what
# this warns about; it never changes the bounded stop below.
#
# `systemd-analyze verify`'s exit status alone cannot answer the question: it
# exits 0 in some versions even for a cyclic After= (they report a cycle as a
# warning and still succeed), and it exits nonzero for a tree it cannot
# evaluate at all (a missing ExecStart, an unreadable root). Mapping "nonzero"
# to "cycle" therefore warned on sound trees and missed real ones. The verdict
# comes from the diagnostic instead, with recursive-errors left off so an
# unrelated missing dependency cannot masquerade as an ordering problem:
#   0 clean         verify succeeded (and its output names no cycle)
#   1 cycle         the output names an ordering cycle
#   2 uncheckable   systemd-analyze is absent, or the output says neither
# The units are looked up BY NAME inside the tree: `--root` must point at an
# operating-system tree and a path or a unit directory is not a root. A
# misconfigured NCZ_ROOT is guarded against below: if $root names no unit
# directory at all, the check is uncheckable, never clean. Only systemd's two
# ordering-cycle phrases count as a cycle; a bare "cyclic" match is too broad
# (it would fire on "acyclic" or a path).
orders_cleanly() {  # orders_cleanly <unit-a> <unit-b> -> 0 clean / 1 cycle / 2 uncheckable
    command -v systemd-analyze >/dev/null 2>&1 || return 2
    # $root must be an OS tree root: it must contain at least one unit
    # directory systemd-analyze searches (<root>/etc/systemd/system and
    # <root>/usr/lib/systemd/system). A bare unit directory or an empty path
    # is not a root.
    [ -d "$root/etc/systemd/system" ] || [ -d "$root/usr/lib/systemd/system" ] \
        || return 2
    _oa=$(systemd-analyze verify --man=no --recursive-errors=no --root="$root" \
        "$1" "$2" 2>&1); _orc=$?
    case "$_oa" in
        *"ordering cycle"*|*"may cycle"*) return 1 ;;
    esac
    [ "$_orc" -eq 0 ] && return 0
    return 2
}
orders_cleanly getty@tty1.service greetd.service; _order=$?
case "$_order" in
    1) logger -t ncz-greeter-wait-tty1 "WARNING: getty@tty1 <-> greetd ordering may cycle; continuing (bounded wait)" 2>/dev/null || true ;;
    2) logger -t ncz-greeter-wait-tty1 "WARNING: getty@tty1 <-> greetd ordering could not be checked; continuing (bounded wait)" 2>/dev/null || true ;;
esac

# Inactive covers "not loaded", "stopped" and "never started".
inactive() {
    case "$(systemctl is-active "$unit" 2>/dev/null)" in
        inactive | failed | unknown | "") return 0 ;;
    esac
    return 1
}
wait_inactive() {
    _i=0
    while [ "$_i" -lt "$tries" ]; do
        inactive && return 0
        _i=$((_i + 1))
        sleep "$poll"
    done
    return 1
}
# Bounded synchronous stop: `timeout` returns at stop_timeout whether or not the
# stop job has completed, so a getty that does not answer SIGTERM cannot hold
# the boot for systemd's own (90 s) stop timeout. If the unit did not exist the
# stop is a no-op and is-active says so. (`timeout` is coreutils, present on
# every systemd image; without it, fall back to the non-blocking stop, which is
# itself bounded only by the wait_inactive loop below -- the boot is never
# held past that loop, but the stop job itself is not capped.)
if command -v timeout >/dev/null 2>&1; then
    timeout -k 1 "$stop_timeout" systemctl stop "$unit" >/dev/null 2>&1 || true
else
    # No coreutils `timeout`: the stop is issued non-blocking, so the wait below
    # (bounded by $tries x $poll) is the only bound on this branch.
    systemctl stop --no-block "$unit" >/dev/null 2>&1 || true
fi
wait_inactive && exit 0
# The bounded stop did not clear the getty (it ignores SIGTERM, or the job is
# wedged). Kill it: a text login on VT1 cannot coexist with the greeter anyway,
# and a dead getty is better than a session worker blocked on VT_WAITACTIVE.
logger -t ncz-greetd-getty "$unit still active after a bounded stop; killing it before starting the greeter" 2>/dev/null || true
systemctl kill -s SIGKILL "$unit" >/dev/null 2>&1 || true
wait_inactive && exit 0
# Still holding VT1: report it and let greetd start. The ExecStartPre is wired
# with the '-' success prefix (see the drop-in below), so this status is logged
# and audited, never a reason to abort greetd: a black screen with no greeter
# and no text login is strictly worse than a greeter that tries anyway, and the
# scanout gate that follows is what judges (and repairs) the result.
logger -t ncz-greetd-getty "$unit is still active after the bound; starting the greeter anyway (the scanout gate judges the result)" 2>/dev/null || true
exit 1
WAITT
chmod 0755 /usr/local/sbin/ncz-greeter-wait-tty1

cat > /etc/systemd/system/greetd.service.d/12-ncz-console-fallback.conf <<'GREETDFB'
[Unit]
# If greetd gives up (the greeter exited without a session until the start
# limit hit), hand tty1 to a text login: see ncz-greeter-fallback.
OnFailure=ncz-greeter-fallback.service
# Deliberately NO Conflicts=/After=getty@tty1.service. Conflicts= would ask
# systemd to stop getty@tty1 as part of launching greetd and After= would make
# greetd queue behind that stop job, so an unresponsive getty would hold
# greetd's start for systemd's own stop timeout -- exactly the unbounded wait
# the wait script exists to avoid. The getty stop is owned solely by
# ncz-greeter-wait-tty1 (bounded stop + bounded SIGKILL), and the scanout gate
# below judges the result.

[Service]
# A greeter that starts again (GPU fixed, restart, reboot) must not keep the
# old "could not start" message on the next text login, nor share VT1 with the
# text login the fallback started.
ExecStartPre=-/bin/rm -f /etc/issue.d/90-ncz-greeter-failed.issue
# The stop of getty@tty1 lives in the wait script and NOWHERE else: one bounded
# stop (timeout -k 1 4), a bounded wait, then a bounded SIGKILL if the getty
# ignores SIGTERM. A `systemctl stop` here as well would race the script's own
# stop for no benefit; Conflicts=/After=getty@tty1.service here would make
# greetd queue behind an unbounded stop job instead.
# The '-' prefix is deliberate: a getty that survives the bound must not fail
# this unit. Aborting ExecStartPre would replace the 2026-11-25 race with a
# guaranteed greetd start failure -- the worse of the two outcomes. The script
# logs the survivor and the scanout gate below judges the result.
ExecStartPre=-/usr/local/sbin/ncz-greeter-wait-tty1
StandardError=journal
GREETDFB
echo "[55] greetd drop-in: bounded getty@tty1 stop (single-owner wait script, no Conflicts/After)"

# --- scanout gate: a REAL greeter on a scanning pipeline, not a splash frame -
# Two failures share one symptom (panel black, login screen never appears) and
# this gate has to judge both:
#
#  * Sky1 2026-11-25: greetd's session worker exited 1 within ~0.2 s of
#    opening VT1 (it raced getty@tty1; the drop-in above now bounds that stop,
#    this gate is the check that it worked and the report when it did not).
#    The boot splash's frame was still on the CRTC, so the previous "some CRTC
#    is active" predicate passed VACUOUSLY: no greeter, no login, a black
#    screen that looks like a working pipeline.
#  * a Dell test laptop 2026-10-27: the compositor ran with every plane crtc=(null),
#    fb=0 for 16 h after losing the drmSetMaster race; a restart lit it.
#
# The predicate is therefore the greeter itself: labwc, started by
# ncz-singularity-greeter with the greeter config (-C /etc/greetd/...), and
# /run/singularity/greeter-ready, both within ~12 s of greetd starting, with no
# defunct greetd worker.
#
# Two more rules keep that predicate from misjudging the two cases the review
# round found:
#
#  * a SUCCESSFUL LOGIN is not a failure. The greeter is "-S
#    singularity-greeter": on authentication labwc exits and greetd starts the
#    user's session, so "no greeter labwc, no defunct worker" also describes
#    "the user is logging in". Walking to capture + greetd restart there would
#    kill a healthy session (and could end at the text fallback). Before a
#    failure is declared, an ESTABLISHED USER SESSION (a singularity shell or
#    labwc owned by a non-system uid, a logind session whose seat is active)
#    means the greeter did its job: pass, no restart.
#  * a LIT BUT DEAD PIPELINE is a failure. After a restart that brought labwc
#    and the marker back, the Dell test laptop case still has labwc running while every
#    plane is crtc=(null)/fb=0 for 16 h: the panel is black. A gate that stops
#    at "labwc + marker" calls that healthy. So the recovery also requires the
#    pipeline to be actually scanning; only when the DRM state is UNKNOWN (no
#    readable debugfs/sysfs at all, so nothing can be judged) does labwc + the
#    marker stand alone.
#
# The CRTC is never proof on its own (the splash frame is lit too), and it is
# never the whole predicate either (a lit-but-dead pipeline must fail).
#
# Outcomes (a oneshot, so nothing re-triggers it and it cannot loop):
#   greetd active, real greeter within ~12 s                -> pass, exit 0.
#   greetd active, no greeter, user session established      -> pass, exit 0.
#   greetd not active (headless / condition skipped, even
#       after the ~15 s settle)
#       no CRTC scanning                                     -> text login on tty1.
#       a CRTC still scanning (KVM splash/fbcon)              -> leave it.
#   greetd active but no real greeter (no labwc / no
#       greeter-ready / defunct worker) and no user session  -> capture
#       diagnostics into /var/log/ncz-greeter-debug/, restart greetd (at most
#       2 times), judge again (greeter OR user session); still dead -> the
#       existing text console path.
cat > /usr/local/sbin/ncz-greeter-scanout <<'SCANOUT'
#!/bin/sh
# ncz-greeter-scanout -- post-greetd greeter assertion. Run by
# ncz-greeter-scanout.service (After=greetd.service). See post-install/55-greeter.sh.
set -u

GREETER_READY=${NCZ_GREETER_READY:-/run/singularity/greeter-ready}
GREETER_CONFIG=${NCZ_GREETER_CONFIG:-/etc/greetd/singularity-labwc}
GREETER_WRAPPER=${NCZ_GREETER_WRAPPER:-ncz-singularity-greeter}
GREETER_LABWC=${NCZ_GREETER_LABWC:-labwc}
DEBUG_DIR=${NCZ_GREETER_DEBUG_DIR:-/var/log/ncz-greeter-debug}
PROC_ROOT=${NCZ_GREETER_PROC_ROOT:-/proc}
SYS_DRM=${NCZ_GREETER_SYS_DRM:-/sys/class/drm}
SYS_DRM_STATE=${NCZ_GREETER_SYS_DRM_STATE:-/sys/kernel/debug/dri}
SYS_TTY=${NCZ_GREETER_SYS_TTY:-/sys/class/tty}
LOGINCTL=${NCZ_GREETER_LOGINCTL:-loginctl}
# A "system" account (uid <= 999, root included, or >= 65534) never runs the
# user's desktop: only a real user can prove a login succeeded.
SYSTEM_UID_MAX=${NCZ_GREETER_UID_MAX:-999}
# The daemons whose journal this gate reads when it has to explain a failure.
GREETER_LOG=${NCZ_GREETER_LOG:-/var/log/singularity-greeter/greeter.log}
JOURNAL_UNITS='-u greetd.service -u getty@tty1.service -u seatd.service -u ncz-greeter-scanout.service'
RESTART_LOG=${NCZ_GREETER_RESTART_LOG:-/run/ncz-greeter-scanout.restarts}
# budget: 12 s per attempt (48 x 0.25 s), at most 2 restarts.
TRIES=${NCZ_GREETER_GATE_TRIES:-48}
MAX_RESTARTS=${NCZ_GREETER_GATE_RESTARTS:-2}
POLL=${NCZ_GREETER_GATE_POLL:-0.25}

greetd_active() { systemctl is-active --quiet greetd.service 2>/dev/null; }

# --- evidence predicates -----------------------------------------------------
# A process whose command line contains every argument (in one line of
# /proc/<pid>/cmdline, NUL -> space). Returns the pids on stdout.
pids_matching() {
    _out=""
    for _d in "$PROC_ROOT"/[0-9]*; do
        _pid=${_d#"$PROC_ROOT"/}
        [ -r "$_d/cmdline" ] || continue
        _cmd=$(tr '\0' ' ' < "$_d/cmdline" 2>/dev/null) || continue
        _hit=1
        for _want in "$@"; do
            case "$_cmd" in
                *"$_want"*) ;;
                *) _hit=0; break ;;
            esac
        done
        [ "$_hit" = 1 ] && _out="$_out $_pid"
    done
    [ -n "$_out" ] || return 1
    printf '%s\n' "${_out# }"
}

# /proc/<pid>/stat field 3 is the state. A defunct worker is a Z: the process
# exists, so a "labwc is running" grep that ignores state would lie.
pid_state() { sed 's/.*) //' "$PROC_ROOT/$1/stat" 2>/dev/null | cut -d' ' -f1; }
pid_ppid() { sed 's/.*) //' "$PROC_ROOT/$1/stat" 2>/dev/null | cut -d' ' -f2; }
pid_cmd() { tr '\0' ' ' < "$PROC_ROOT/$1/cmdline" 2>/dev/null; }

# 0 = the greeter's own labwc is running, none of it defunct.
greeter_labwc() {
    # 0 = a live (non-zombie) greeter compositor. The wrapper
    # (ncz-singularity-greeter) execs "labwc -C $GREETER_CONFIG -S
    # singularity-greeter", so that process carries the greeter config path in
    # its argv and is running labwc. Any labwc launched with the greeter config
    # counts, whoever started it -- what must not count is a labwc on someone
    # else's config (a user session) or a defunct one.
    for _pid in $(pids_matching "$GREETER_LABWC") $(pids_matching "$GREETER_WRAPPER"); do
        _argv=$(pid_cmd "$_pid") || continue
        case " $_argv " in
            *" $GREETER_CONFIG "* | *"/etc/greetd/"*) ;;
            *) continue ;;
        esac
        case "$_argv" in
            *"$GREETER_LABWC"* | *"$GREETER_WRAPPER"*) ;;
            *) continue ;;
        esac
        [ "$(pid_state "$_pid")" != Z ] && return 0
    done
    return 1
}

# The wrapper writes a timestamp token into the marker at the point labwc
# takes over, and never writes it if the session worker dies first. Require the
# file to exist AND be non-empty: an empty file (written before the exec) or an
# unreadable one is not proof that this session reached labwc.
greeter_ready() { [ -s "$GREETER_READY" ] && [ -r "$GREETER_READY" ]; }

# The greetd session worker: a direct child of greetd. One worker is forked per
# session start, so a child of greetd in state Z is the 2026-11-25 failure:
# greetd started the session once, the worker exited, and greetd waits for a
# session that will never come.
defunct_worker() {
    _g=$(pids_matching greetd) || return 1
    for _pid in $(pids_matching "$GREETER_WRAPPER") $(pids_matching "$GREETER_LABWC"); do
        [ "$(pid_state "$_pid")" = Z ] || continue
        _pp=$(pid_ppid "$_pid")
        case " $_g " in
            *" $_pp "*) return 0 ;;
        esac
    done
    # A worker whose argv does not name the greeter is still a child of greetd
    # in Z (greetd's session worker runs the session command, so normally the
    # first loop catches it; this covers a wrapper that could not exec).
    for _pid in $_g; do
        for pd in "$PROC_ROOT"/[0-9]*; do
            c=${pd#"$PROC_ROOT"/}
            [ -r "$pd/stat" ] || continue
            [ "$(pid_ppid "$c")" = "$_pid" ] || continue
            [ "$(pid_state "$c")" = Z ] && return 0
        done
    done
    return 1
}

# fallback evidence ONLY: an active CRTC on a connected card (the Dell test laptop and
# headless heuristics -- debugfs drm state, then the connector sysfs attrs).
crtc_active() {
    for st in "$SYS_DRM_STATE"/card[0-9]*.state; do
        # an unmatched glob leaves the literal pattern; skip it
        case "$st" in *card[0-9]*.state) continue ;; esac
        [ -r "$st" ] || continue
        if grep -A1 -qE '^crtc\[[0-9]+\]' "$st" 2>/dev/null \
           && grep -qE '^[[:space:]]*enable=1[[:space:]]+active=1' "$st" 2>/dev/null; then
            return 0
        fi
    done
    for e in "$SYS_DRM"/card[0-9]*-[0-9]/enabled; do
        [ -f "$e" ] || continue
        [ "$(cat "$e" 2>/dev/null)" = enabled ] \
            && [ "$(cat "${e%/enabled}/status" 2>/dev/null)" = connected ] \
            && return 0
    done
    return 1
}

# Is there ANY drm state to judge? 0 = yes (debugfs state file readable or a
# connector sysfs attr present). When nothing is readable the pipeline cannot
# be judged either way, and greeter_up is the whole evidence.
drm_state_readable() {
    for st in "$SYS_DRM_STATE"/card[0-9]*.state; do
        [ -r "$st" ] && return 0
    done
    for e in "$SYS_DRM"/card[0-9]*-[0-9]/enabled; do
        [ -f "$e" ] && return 0
    done
    return 1
}

# uid of a /proc/<pid> entry; /proc/<pid> is owned by the process's real uid.
pid_uid() { stat -c %u "$PROC_ROOT/$1" 2>/dev/null; }
is_user_uid() {
    case "$1" in ''|*[!0-9]*) return 1 ;; esac
    if [ "$1" -le "$SYSTEM_UID_MAX" ]; then return 1; fi
    [ "$1" -lt 65534 ]
}

# A user session the greeter handed over to: greetd's session command is the
# user's shell/session (not the greeter), so once authentication succeeds the
# greeter labwc is GONE by design and starting a new greeter is wrong.
#
# 0 = established. Evidence, any one of:
#  * a singularity session process (singularity / singularity-shell) owned by a
#    real user uid -- the desktop of the logged-in user;
#  * that user's labwc (no greeter config in its argv) -- the session
#    compositor;
#  * a logind session on an active seat of a user uid (covers a slower
#    compositor start right after authentication).
user_session_up() {
    _pids=""
    for _pid in $(pids_matching singularity) $(pids_matching "$GREETER_LABWC"); do
        case " $_pids " in *" $_pid "*) continue ;; esac
        _pids="$_pids $_pid"
        _argv=$(pid_cmd "$_pid") || continue
        # The greeter itself (its wrapper, its own labwc on the greeter
        # config) is not a user session, whoever started it.
        case "$_argv" in *"$GREETER_WRAPPER"*) continue ;; esac
        case " $_argv " in *"/etc/greetd/"*) continue ;; esac
        [ "$(pid_state "$_pid")" = Z ] && continue
        is_user_uid "$(pid_uid "$_pid")" && return 0
    done
    # logind: a session of a user uid whose seat is active. Best effort --
    # loginctl may be absent or unreadable, and that proves nothing either way.
    _sess=$("$LOGINCTL" list-sessions --no-legend 2>/dev/null \
            | awk -v max="$SYSTEM_UID_MAX" '$3 ~ /^[0-9]+$/ && $3 != 0 && $3 > max && $3 < 65534 {print $1}')
    for _s in $_sess; do
        [ "$("$LOGINCTL" show-session "$_s" -p Active --value 2>/dev/null)" = yes ] \
            && return 0
    done
    return 1
}

# The real predicate: the greeter's own compositor AND its ready marker, with
# no dead session worker behind greetd, AND -- once the DRM state can be read
# at all -- a pipeline that is actually scanning. labwc on a crtc=(null)/
# fb=0 pipeline is the Dell test laptop black screen, not a greeter.
greeter_up() {
    ! defunct_worker || return 1
    greeter_labwc || return 1
    greeter_ready || return 1
    # A readable DRM state that reports no scanning CRTC is a black panel, not
    # a greeter; an unreadable one can judge nothing, so labwc + the marker
    # stand alone.
    if drm_state_readable; then
        crtc_active || return 1
    fi
    return 0
}

# The gate's pass condition: the greeter is up, or the user already logged in.
greeter_ok() {
    user_session_up && return 0
    greeter_up
}

# wait: 0 = the greeter is up (or the user logged in), 1 = timeout. return,
# never exit: the caller still has to judge the outcome.
wait_greeter() {
    _n=0
    while [ "$_n" -lt "$TRIES" ]; do
        greeter_ok && return 0
        _n=$((_n + 1))
        sleep "$POLL"
    done
    return 1
}

# --- diagnostics: a failure must be readable after the fact ------------------
capture() {  # capture <tag>
    d="$DEBUG_DIR"
    { mkdir -p "$d" && [ -w "$d" ]; } 2>/dev/null || d=""
    if [ -z "$d" ]; then
        logger -t ncz-greeter-scanout "no writable $DEBUG_DIR; diagnostics go to the journal only" 2>/dev/null || true
        {
            echo "== ncz-greeter-scanout: capture $1 =="
            echo "-- processes (ps --forest with wchan)"
            ps -eo pid,ppid,user,state,wchan:32,etimes,args --forest 2>/dev/null \
                || ps -eo pid,ppid,user,state,args 2>/dev/null || true
            journalctl -b $JOURNAL_UNITS -n 120 --no-pager 2>/dev/null
        } | logger -t ncz-greeter-scanout 2>/dev/null || true
        return 0
    fi
    f="$d/$1.txt"
    {
        echo "== ncz-greeter-scanout diagnostics: $1 =="
        date -Is 2>/dev/null || true
        echo "-- boot / uptime"
        cat "$PROC_ROOT/uptime" 2>/dev/null || true
        echo "-- greetd.service state"
        systemctl status greetd.service --no-pager -l 2>/dev/null || true
        echo "-- processes (ps --forest with wchan)"
        ps -eo pid,ppid,user,state,wchan:32,etimes,args --forest 2>/dev/null \
            || ps -eo pid,ppid,user,state,args 2>/dev/null || true
        echo "-- greetd session worker (child / zombie state)"
        for pd in "$PROC_ROOT"/[0-9]*; do
            p=${pd#"$PROC_ROOT"/}
            c=$(pid_cmd "$p") || continue
            case "$c" in *greetd* | *labwc* | *"$GREETER_WRAPPER"*)
                echo "  pid=$p state=$(pid_state "$p") wchan=$(cat "$pd/wchan" 2>/dev/null) cmd=$c" ;;
            esac
        done
        echo "-- greeter-ready: $GREETER_READY"
        [ -e "$GREETER_READY" ] && echo "  present" || echo "  ABSENT"
        echo "-- greeter wrapper output ($GREETER_LOG tail)"
        tail -n 60 "$GREETER_LOG" 2>/dev/null || echo "  (missing)"
        echo "-- logind sessions (a user session means the login succeeded)"
        "$LOGINCTL" list-sessions --no-legend 2>/dev/null || echo "  (no loginctl)"
        echo "-- tty1 holder (fuser /dev/tty1)"
        fuser -v /dev/tty1 2>&1 || true
        echo "-- active VT"
        cat "$SYS_TTY/tty0/active" 2>/dev/null || echo "  (missing)"
        echo "-- DRM connectors + CRTC state"
        for s in "$SYS_DRM"/card[0-9]*-[0-9]/status; do
            [ -f "$s" ] && echo "  ${s%/status}: $(cat "$s" 2>/dev/null) $(cat "${s%/status}/enabled" 2>/dev/null)"
        done
        for st in "$SYS_DRM_STATE"/card[0-9]*.state; do
            [ -r "$st" ] && { echo "  == $st"; head -n 40 "$st" 2>/dev/null; }
        done
        echo "-- journal tail (greetd, greeter, getty@tty1, seatd, this gate)"
        journalctl -b $JOURNAL_UNITS -n 200 --no-pager 2>/dev/null || true
    } > "$f" 2>&1 || true
    # keep the directory small: the last 5 captures only.
    ls -1t "$d"/*.txt 2>/dev/null | tail -n +6 | while IFS= read -r old; do rm -f "$old"; done
    logger -t ncz-greeter-scanout "diagnostics captured: $f" 2>/dev/null || true
}

fallback() {  # fallback <reason>
    logger -t ncz-greeter-scanout "$1; falling back to the text login (ncz-greeter-fallback)" 2>/dev/null || true
    # VT1 must belong to the text login: leave no greetd between the fallback
    # and tty1 (the fallback starts getty@tty1, which greetd Conflicts= with).
    systemctl stop greetd.service 2>/dev/null || true
    systemctl start ncz-greeter-fallback.service 2>/dev/null && exit 0
    systemctl unmask getty@tty1.service 2>/dev/null || true
    if systemctl --no-block start getty@tty1.service 2>/dev/null; then
        logger -t ncz-greeter-scanout "text login started on tty1 (getty@tty1 unmasked)" 2>/dev/null || true
        exit 0
    fi
    systemctl unmask getty@tty2.service 2>/dev/null || true
    if systemctl --no-block start getty@tty2.service 2>/dev/null; then
        logger -t ncz-greeter-scanout "text login started on tty2 (tty1 unavailable)" 2>/dev/null || true
        exit 0
    fi
    logger -t ncz-greeter-scanout "could not start a text login on tty1 or tty2" 2>/dev/null || true
    exit 0
}

# (d) greetd not active: the boot may still be in the window between this
# unit's After= ordering and greetd reaching active, so wait briefly before
# judging. After that: a greeter that never came up must not leave the machine
# with no console at all (arm64 KVM boots have no Mali GPU, so greetd's DRM
# condition can skip it outright -- the 2026-10-27 gate found greetd=inactive
# AND getty-tty1=inactive on first boot: a black screen with no way in).
if ! greetd_active; then
    _waited=0
    while [ "$_waited" -lt 15 ]; do
        greetd_active && break
        sleep 1
        _waited=$((_waited + 1))
    done
fi
if ! greetd_active; then
    if crtc_active; then
        logger -t ncz-greeter-scanout "greetd is not active but a CRTC is scanning; leaving the pipeline alone" 2>/dev/null || true
        exit 0
    fi
    logger -t ncz-greeter-scanout "greetd is not active and no CRTC is scanning; starting a text login on tty1" 2>/dev/null || true
    fallback "greetd is not active"
fi

# (a) the greeter is actually up -- nothing to do.
if wait_greeter; then
    if user_session_up; then
        logger -t ncz-greeter-scanout "user session established (login succeeded); scanout gate passed" 2>/dev/null || true
    else
        logger -t ncz-greeter-scanout "greeter up (greeter labwc + greeter-ready on a scanning pipeline); scanout gate passed" 2>/dev/null || true
    fi
    exit 0
fi

# (b) greetd is up but there is no greeter. A defunct worker is a failure on
# its own (the 2026-11-25 signature), even if a stale CRTC or a leftover
# marker would otherwise look healthy.
#
# Never here because a login SUCCEEDED: on authentication the greeter labwc
# exits by design and greetd starts the user's session. user_session_up() is
# judged first, and a real user session means the greeter did its job -- walk
# away, no capture, no restart (a restart would tear that session down).
if user_session_up; then
    logger -t ncz-greeter-scanout "user session established after greeter exit (login succeeded); scanout gate passed" 2>/dev/null || true
    exit 0
fi
_why="no greeter labwc + greeter-ready within 12s"
defunct_worker && _why="greetd session worker is defunct (greeter exited without a session)"
if greeter_labwc && greeter_ready && drm_state_readable && ! crtc_active; then
    _why="greeter labwc is running but no CRTC is scanning (crtc=(null)/fb=0 pipeline)"
fi
logger -t ncz-greeter-scanout "greetd is active but $_why" 2>/dev/null || true
capture 00-boot-failure

# The restart budget is per BOOT, not per invocation: the gate hands VT1 to the
# text login when it gives up, and the fallback getty would otherwise let a
# stuck greeter bounce greetd forever. Persist the count in /run (cleared at
# boot). A full budget already spent means greetd was restarted by someone
# else in between; do not spend more.
_done=0
# Read the per-boot budget explicitly, never silently: a missing file is a
# fresh boot (0), but an UNREADABLE file that already spent the budget must not
# be treated as zero (that would let a broken-permission file spend the budget
# twice). If it is present but unreadable, log it and keep 0 (the write below
# will then fail loudly on its own `|| true`).
if [ -f "$RESTART_LOG" ]; then
    if [ ! -r "$RESTART_LOG" ]; then
        logger -t ncz-greeter-scanout "$RESTART_LOG is unreadable; treating the restart budget as spent is impossible, using 0 and relying on the write failure below" 2>/dev/null || true
    else
        { read -r _done < "$RESTART_LOG"; } 2>/dev/null || _done=0
    fi
fi
case "$_done" in ''|*[!0-9]*) _done=0 ;; esac
logger -t ncz-greeter-scanout "restart budget: $_done of $MAX_RESTARTS used on this boot" 2>/dev/null || true
while [ "$_done" -lt "$MAX_RESTARTS" ]; do
    _done=$((_done + 1))
    echo "$_done" > "$RESTART_LOG" 2>/dev/null || true
    _attempt=$_done
    logger -t ncz-greeter-scanout "restarting greetd (attempt $_attempt of $MAX_RESTARTS)" 2>/dev/null || true
    # A failed restart is not a greeter: do not judge (and do not log a
    # recovery) until systemd has actually started greetd again.
    systemctl restart greetd.service 2>/dev/null \
        || { logger -t ncz-greeter-scanout "greetd restart attempt $_attempt failed" 2>/dev/null || true
             capture "0${_attempt}-restart-failed"
             continue; }
    if wait_greeter; then
        if user_session_up; then
            logger -t ncz-greeter-scanout "user session established after greetd restart $_attempt; scanout gate recovered" 2>/dev/null || true
        else
            logger -t ncz-greeter-scanout "greeter up after greetd restart $_attempt; scanout gate recovered" 2>/dev/null || true
        fi
        exit 0
    fi
    logger -t ncz-greeter-scanout "still no greeter after restart $_attempt" 2>/dev/null || true
    capture "0${_attempt}-after-restart"
done

# (c) still no greeter after the bounded restarts: hand VT1 to the text login.
fallback "no real greeter after $_done greetd restart(s) this boot"
SCANOUT
chmod 0755 /usr/local/sbin/ncz-greeter-scanout
cat > /etc/systemd/system/ncz-greeter-scanout.service <<'SCANUNIT'
[Unit]
Description=Assert the greeter (labwc + greeter-ready on a scanning pipeline) or a user session came up after greetd starts
# After greetd so the gate judges a greeter that exists; no dependency BACK to
# greetd is allowed (the gate may restart it), so there is no ordering cycle.
After=greetd.service

[Service]
Type=oneshot
# The script's own budget is ~55 s worst case (15 s inactive settle + 12 s
# greeter wait + 2 x (restart + 12 s)), plus diagnostics.
TimeoutStartSec=90s
ExecStart=/usr/local/sbin/ncz-greeter-scanout
# Run even on a greetd that failed: the diagnosis is exactly what a
# start-limit-hit boot needs, and the fallback path is the same.
ExecStartPre=-/bin/mkdir -p /var/log/ncz-greeter-debug

[Install]
WantedBy=graphical.target
SCANUNIT
systemctl enable ncz-greeter-scanout.service 2>/dev/null || \
    ln -sf /etc/systemd/system/ncz-greeter-scanout.service \
        /etc/systemd/system/graphical.target.wants/ncz-greeter-scanout.service
# /var/log/ncz-greeter-debug holds one capture per failure, written by root at
# boot time; 0700 root keeps the greeter-user log paths out of it.
cat > /etc/tmpfiles.d/ncz-greeter-debug.conf <<'DEBUGTMPF'
d /var/log/ncz-greeter-debug 0700 root root -
DEBUGTMPF
install -d -m0700 /var/log/ncz-greeter-debug
echo "[55] ncz-greeter-scanout gate installed (real greeter labwc + greeter-ready on a scanning pipeline or a user session, diagnostics, 2 restarts, then text console)"

# --- greeter labwc config: greeter is Labwc's session client -----------------
install -d -m0755 /etc/greetd/singularity-labwc
# ncz-singularity-greeter invokes Labwc with `-S singularity-greeter`, making
# the compositor exit promptly after successful authentication. Do not launch a
# second greeter from autostart: it would hold Labwc open until greetd's
# five-second watchdog force-kills it and reveals a blank text VT.
cat > /etc/greetd/singularity-labwc/autostart <<'LABAUTO'
#!/bin/sh
# Greeter output mode: never 4K. The login screen is a blurred 960 px backdrop and a
# small card, so a 3840x2160 scanout buys nothing and is the heaviest path for the Mali
# swapchain (decision 2026-10-04). Pick 1920x1080 at 60 Hz on every connected
# output that offers it; outputs without it keep their own mode. Best effort: a failure
# here must never block the greeter, so every path exits 0.
#
# HiDPI (docs/HIDPI-SCALING.md): ncz-display-scale keeps the same never-above-1920x1200
# cap but chooses a mode with the panel's own aspect ratio (a 3072x1920 16:10 laptop
# panel gets 1920x1200, not a letterboxed 1920x1080) and applies the NCZ density
# policy scale for that mode. The fixed 1080p loop below is the fallback when the
# helper is missing or fails.
#
# ORDERING (fix/greeter-dp-handoff-20261011): on Sky1/arm64 ONLY the greeter
# rc.xml sets <core><autoEnableOutputs>no</core>, making this autostart the
# FIRST and ONLY commit that lights each output — labwc must not modeset a
# console-inherited CRTC first, because that disable->enable cycle is the DP
# AUX-engine wedge trigger on trilin Sky1 boards (MS-R1, Orange Pi 6 Plus). On
# every other architecture the rc.xml keeps the labwc default (autoEnable yes):
# there the compositor owns the first modeset and this autostart only adjusts an
# already-lit output's mode. Every wlr-randr call carries --on so a
# still-disabled output is enabled in the same commit; the helper skips any
# output already lit at a capped mode.
command -v wlr-randr >/dev/null 2>&1 || {
    echo "greeter: wlr-randr missing; outputs stay as the compositor left them" >&2
    exit 0
}
_scale=${NCZ_DISPLAY_SCALE_HELPER:-/usr/local/bin/ncz-display-scale}
if [ -x "$_scale" ] && "$_scale" greeter; then
    exit 0
fi
for out in $(wlr-randr 2>/dev/null | awk '/^[A-Za-z]/ {print $1}'); do
    wlr-randr --output "$out" --mode 1920x1080@60Hz --on >/dev/null 2>&1 \
        || wlr-randr --output "$out" --mode 1920x1080 --on >/dev/null 2>&1 \
        || wlr-randr --output "$out" --on >/dev/null 2>&1 || true
done
exit 0
LABAUTO
chmod 0755 /etc/greetd/singularity-labwc/autostart

# <autoEnableOutputs>no</autoEnableOutputs> is a Sky1/arm64-ONLY workaround and
# must not be written on any other arch. With the labwc default (yes) on amd64,
# labwc modesets each output to its preferred (4K) mode at startup and the
# autostart only adjusts the mode — harmless there. With =no on amd64, labwc
# instead tries to DISABLE the CRTC the console/KMS splash left enabled; that
# disable fails on i915 ("Failed to disable CRTC") and the greeter stays black
# (the GU502LV laptop RC2 325c9510, reported and live-tested 2026-10-11). On trilin Sky1
# (MS-R1, Orange Pi 6 Plus) the redundant disable+enable cycle is exactly what
# latches the DP AUX engine busy, so only there is =no written and the autostart
# becomes the single commit that lights each output at the capped mode.
# assets/display/ncz-greeter-rcxml is the single source of truth for the policy.
_ncz_rcxml_src=""
for _r in /cdrom/ncz-payload /usr/local/lib/cix-installer; do
    if [ -f "$_r/assets/display/ncz-greeter-rcxml" ]; then
        _ncz_rcxml_src="$_r/assets/display/ncz-greeter-rcxml"
        break
    fi
done
if [ -n "$_ncz_rcxml_src" ]; then
    # The helper derives the target arch itself (BUILD_ARCH / dpkg / uname).
    sh "$_ncz_rcxml_src" --out /etc/greetd/singularity-labwc/rc.xml ||
        echo "[55] WARN: ncz-greeter-rcxml failed" >&2
else
    # Defensive fallback (the asset ships in the same payload): the compositor
    # default is the universally safe choice — it can never black-screen a
    # greeter, whereas =no can on i915. Sky1 would lose its workaround, so log
    # loudly.
    echo "[55] WARN: assets/display/ncz-greeter-rcxml absent — writing compositor-default rc.xml" >&2
    cat > /etc/greetd/singularity-labwc/rc.xml <<'LABRC'
<?xml version="1.0"?>
<labwc_config>
  <core>
    <gap>0</gap>
    <!-- Labwc default: the compositor owns the first modeset. See
         post-install/55-greeter.sh. -->
  </core>
</labwc_config>
LABRC
fi
unset _ncz_rcxml_src

# Greeter pointer size: the SAME scale decision as the desktop session
# (ncz-display-scale policy_scale -> cursor_size, docs/HIDPI-SCALING.md), so
# the login screen's pointer is not a 24 px sliver on a HiDPI panel and then
# 36 px at the password prompt a second later. Best effort: no wlr-randr (or
# no helper) leaves the 1x baseline.
_greeter_cursor=24
if [ -x "${NCZ_DISPLAY_SCALE_HELPER:-/usr/local/bin/ncz-display-scale}" ]; then
    _gc=$("${NCZ_DISPLAY_SCALE_HELPER:-/usr/local/bin/ncz-display-scale}" cursor \
        </dev/null 2>/dev/null) || _gc=""
    case "$_gc" in
        ''|*[!0-9]*) ;;
        *) _greeter_cursor=$_gc ;;
    esac
fi
cat > /etc/greetd/singularity-labwc/environment <<LABENV
XCURSOR_THEME=Adwaita
XCURSOR_SIZE=$_greeter_cursor
LABENV
unset _gc _greeter_cursor

# --- _greetd-owned greeter log dir (tmpfiles + bake-time create) --------------
# The wrapper redirects labwc output here; _greetd cannot mkdir under /var/log at
# runtime, so pre-create it (tmpfiles re-asserts at boot). Wrapper also falls back
# to XDG_RUNTIME_DIR if this is ever missing.
cat > /etc/tmpfiles.d/ncz-singularity-greeter.conf <<'TMPF'
d /var/log/singularity-greeter 0755 _greetd _greetd -
TMPF
install -d -m0755 /var/log/singularity-greeter
id _greetd >/dev/null 2>&1 && chown _greetd:_greetd /var/log/singularity-greeter 2>/dev/null || true

# --- session list = Singularity only (greeter reads wayland-sessions) --------
# 20-desktop curated /usr/share/wayland-sessions to singularity.desktop and
# removed /usr/share/xsessions; nothing else to do here.

# --- _greetd must not be an EXPIRED account ---------------------------------
# The greetd package's account creation lands an expiry field of 1 in
# /etc/shadow (_greetd:!*:NNNNN:::::1:), i.e. expired on 1970-01-02 and expired
# forever regardless of the clock. PAM's account stage then refuses the greeter
# session and the machine boots to a BLACK SCREEN with the display stack fully
# up and DP connected:
#
#   pam_unix(greetd-greeter:account): account _greetd has expired
#   error: authentication error: pam_acct_mgmt: AUTH_ERR
#   greetd.service: Failed with result 'start-limit-hit'
#
# Confirmed shipping in the built desktop layer, so every install inherits it.
# Clear the expiry (-E -1) and make it idempotent.
if getent passwd _greetd >/dev/null 2>&1; then
    if command -v chage >/dev/null 2>&1; then
        chage -E -1 _greetd || echo "[55] WARN: could not clear _greetd account expiry"
    else
        # busybox/minimal image fallback: blank the 8th shadow field in place.
        sed -i -E 's/^(_greetd:[^:]*:[^:]*:[^:]*:[^:]*:[^:]*:[^:]*:)[^:]*:/\1:/' /etc/shadow
    fi
    echo "[55] _greetd account expiry cleared: $(getent shadow _greetd 2>/dev/null || grep '^_greetd' /etc/shadow)"
fi


# --- pam_systemd must be ACTIVE in common-session, or the greeter can NEVER
#     get an XDG_RUNTIME_DIR ------------------------------------------------
# libpam-systemd ships in this image (it's a normal apt dependency of greetd/
# systemd-logind usage), but the package being INSTALLED does not mean its PAM
# profile is ENABLED — /usr/share/pam-configs/systemd only gets spliced into
# /etc/pam.d/common-session via pam-auth-update, and nothing in this pipeline
# was ever calling it. Without that line, systemd-logind never creates
# /run/user/<uid> for the _greetd session, XDG_RUNTIME_DIR stays unset, and
# labwc refuses to start:
#
#   [ERROR] [../src/main.c:262] XDG_RUNTIME_DIR is unset
#   error: check_children: greeter exited without creating a session
#   greetd.service: Failed with result 'start-limit-hit'
#
# Same failure SHAPE as the _greetd account-expiry bug above (a PAM session
# gap -> silent crash-loop -> black screen with the display stack otherwise
# fully up) — confirmed live on O6N hardware 2026-09-15, root-caused via
# journalctl -b -u greetd + an empty /run/user/. --package enables just the
# profile(s) shipped by installed packages (systemd's), non-interactively;
# --force re-applies even if pam-auth-update thinks nothing changed, which
# matters here because a base image built once with the bug already recorded
# a (wrong) nothing to do state in its own PAM config state file.
if command -v pam-auth-update >/dev/null 2>&1; then
    DEBIAN_FRONTEND=noninteractive pam-auth-update --package --force         || echo '[55] WARN: pam-auth-update failed — greeter will XDG_RUNTIME_DIR-crash-loop'
    if grep -q pam_systemd.so /etc/pam.d/common-session 2>/dev/null; then
        echo '[55] pam_systemd active in common-session (XDG_RUNTIME_DIR will be set for _greetd)'
    else
        echo '[55] WARN: pam_systemd still absent from common-session after pam-auth-update — greeter WILL black-screen'
    fi
else
    echo '[55] WARN: pam-auth-update not present — cannot verify/enable pam_systemd, greeter may black-screen'
fi
echo "[55] greetd + native singularity-greeter wired: /etc/greetd/{config.toml,singularity-labwc/}, NCZ logo + Cygnus backdrop, _greetd log dir"
