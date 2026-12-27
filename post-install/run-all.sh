#!/bin/bash
# run-all.sh — orchestrate the numbered post-install hooks.
#
# Invoked from preseed late_command via in-target. Runs in chroot
# context against the freshly-installed Debian forky rootfs.
#
# 2026-05-03 — TWO-PHASE FAIL-TOLERANT PATTERN:
#
# Phase 1: required hooks (kernel install). MUST succeed or the
#          system is unbootable. set -e applies here.
# Phase 2: optional hooks (desktop, boot-splash, branding,
#          ssh, claude-code, cix proprietary, quadlet shim). Each
#          hook runs in isolation; failures get logged + recorded
#          but DON'T abort.
# Phase 3: bootloader hook (70-bootloader.sh). Runs ALWAYS via the
#          EXIT trap, even if Phase 2 had failures. Without this,
#          earlier r6/r7 installs left systems with stale loader
#          entries from prior installs because run-all.sh aborted
#          before 70-bootloader could clean+rewrite.
#
# Hook output is logged to /var/log/cix-install/<hook>.log on the
# target so a successful boot can show "what was done" — useful
# for demo + debugging.

LOGDIR=${NCZ_LOGDIR:-/var/log/cix-install}
HOOK_DIR=${NCZ_HOOK_DIR:-/usr/local/lib/cix-installer/post-install}
mkdir -p "$LOGDIR"
cd "$HOOK_DIR" || exit 1

record_hook_timing() {
    local end
    end=$(date +%s 2>/dev/null) || return 0
    { printf '%s\t%s\t%s\t%s\t%s\n' "$1" "$2" "$end" "$((end - $2))" "$3" \
        >> "$LOGDIR/timing.tsv"; } 2>/dev/null || true
}

# Every hook that shells out to apt inherits this. Without it debconf tries
# Dialog, then Readline, then Teletype, fails all three inside the d-i chroot,
# and emits three "debconf: unable to initialize frontend" lines per package —
# hundreds of lines of noise across the desktop layer that bury the warnings
# that actually matter (this is how the missing-curl and missing-timesyncd
# failures went unnoticed until the 2026-08-02 log audit). Individual hooks
# that already set it explicitly are unaffected.
export DEBIAN_FRONTEND=noninteractive
export DEBIAN_PRIORITY=critical
# Track failures across phases for end-of-run summary.
FAILED_HOOKS=""
CRITICAL_HOOK_FAILURES=""
# These hooks own the minimum release contract: boot-to-login, native
# networking, and a populated rescue partition. They still run in the
# fail-tolerant phase so the bootloader/diagnostics always execute, but a
# failure is propagated to d-i after those recovery affordances are written.
# 61-ncz-console-saver is REQUIRED on the server variant (see its own FATAL
# on missing assets and docs/platform-inventory.tsv), but it is NOT an
# optional hook: it lives in REQUIRED_HOOKS. It is listed here only for
# semantic completeness -- the grep on an optional-hook name never sees it --
# and is never dispatched through lib/bounded-run.sh. Do not move it back
# into MACHINE_HOOKS_RE (build/check-hook-registration.sh enforces single
# registration).
CRITICAL_OPTIONAL_HOOKS_RE='^(23-base-apt-sources|20-desktop|19-sinty-nm|55-greeter|72-rescue-partition|61-ncz-console-saver)\.sh$'
# 2026-09-28 arm64 ship-critical expansion: on arm64, a failure of
# 12-sky1-firmware (no VPU codecs / DSP fw / Mali CSF) or 25-cix-proprietary
# (no GPU userland, no NPU DKMS) is just as un-shippable as a missing greeter.
# Both hooks used to degrade to a WARN that the install carried forward, and
# the result was a black-screen or inoperable-NPU shipped artifact. amd64
# keeps CRITICAL_OPTIONAL_HOOKS_RE unchanged (same regex bytes).
#
# 2026-10-28: 80-npu joins the arm64 critical set. It installs the MS-R1 NPU
# ACPI SSDT and now VERIFIES the initrd actually carries it (an uncompressed
# newc archive naming kernel/firmware/acpi/ssdt-npucre.aml). The MS-R1 shipped
# twice with "only 0 of 3 NPU cores usable - disabling NPU" because that hook
# only warned: the table was never compiled by the build, so the hook installed
# its modules and initramfs hooks and had nothing to inject. A board that needs
# the override and does not get it is not shippable -- the NPU is the reason
# the SKU exists. On a Radxa O6/O6N the decision is 'skip', the hook never
# takes this path, and the regex is irrelevant.
INSTALLER_META=/usr/local/lib/cix-installer
_NCZ_SYSTEM_ARCH="${NCZ_TARGET_ARCH:-}"
if [ -z "$_NCZ_SYSTEM_ARCH" ] && [ -r "$INSTALLER_META/BUILD_ARCH" ]; then
    _NCZ_SYSTEM_ARCH=$(tr -d '[:space:]' < "$INSTALLER_META/BUILD_ARCH")
fi
_NCZ_SYSTEM_ARCH="${_NCZ_SYSTEM_ARCH:-$(dpkg --print-architecture 2>/dev/null || true)}"
case "$_NCZ_SYSTEM_ARCH" in
    arm64)
        CRITICAL_OPTIONAL_HOOKS_RE='^(23-base-apt-sources|20-desktop|19-sinty-nm|55-greeter|72-rescue-partition|12-sky1-firmware|25-cix-proprietary|80-npu)\.sh$'
        ;;
    amd64|"")
        # amd64: leave CRITICAL_OPTIONAL_HOOKS_RE untouched. Empty detection
        # falls into the same branch -- the project's amd64 build hosts are
        # the canonical default, so we err on the side of NOT arm64-gating
        # anything unless we positively know we are on arm64.
        ;;
esac
# Phase 1 must complete before the EXIT trap is allowed to touch the ESP.
REQUIRED_PHASE_OK=0
# r156: baked-image mode — generic hooks already ran at build time; run
# ONLY machine-specific hooks at install (fstab/rescue/bootloader/diag).
# NCZ_BAKED: an explicitly set env value (0/1) wins over marker detection —
# fixture hermeticity, the same class of seam as NCZ_COMP_FILE below. Without
# it, a test harness running the real run-all.sh against synthetic hooks on a
# baked-marked build host silently inherits NCZ_BAKED=1 and the baked filter
# drops every fixture hook (measured: build/test-platform-lint.sh run-all cases
# ran only the always-run specials). Marker detection runs only when unset.
if [ -z "${NCZ_BAKED+set}" ]; then
    NCZ_BAKED=0
    [ -f /usr/local/lib/cix-installer/BAKED ] && NCZ_BAKED=1
    [ -f /etc/ncz-baked ] && NCZ_BAKED=1   # survives late.sh rm -rf of cix-installer
fi
# r184: the CIX proprietary userland + NPU-userspace hooks were NEVER running on
# a fresh baked install — they're not in build-squashfs-layers.sh BASE_HOOKS (so
# not baked into base.squashfs) and the baked-mode filter below only whitelisted
# fstab/rescue. Result: no cix SDK, no /opt/python3.11, no /opt/ncz/embed-venv,
# no libnoe → NPU dark from Python (confirmed absent on the MS-R1 test board r180). These hooks
# are machine-AGNOSTIC userspace that only need the staged medium assets (not the
# hardware), and running them at install-time (rather than baking) avoids the
# base.squashfs rebuild + the LAYER-COHERENCE delta-rebuild trap (25 changes the
# dpkg package set; baking it would force rebuilding every role delta). The
# assets they read are on the medium and union-synced into /target by late.sh:
#   25-cix-proprietary → cix userland + stages libnoe.so + libnoe/NOE_Engine
#                        cp311/cp312 wheels to /usr/share/cix/{lib,pypi}
#                        (assets/cix-debs/cix-noe-umd_*, on the medium)
#   46-python311       → relocatable CPython 3.11 at /opt/python3.11 + uv
#                        (assets/python311, on the medium) — the libnoe wheel only
#                        ships cp311/cp312 .so, so a 3.11 venv is REQUIRED (the
#                        system python is 3.14 and cannot import libnoe)
#   47-embedkit        → /opt/ncz/embed-venv (py3.11) + installs the libnoe wheel;
#                        ship-critical libnoe import smoke. Ordered AFTER 25+46.
#   80-npu             → validated armchina_npu.ko (ARCH_V3 fix) → updates/ for
#                        a kernel with a staged overlay (assets/kernel/modules-overlay,
#                        on the medium) + the MS-R1 ACPI SSDT (idempotent, see below).
#   81-vpu             → validated amvx.ko (vb2 q->lock fix) → updates/ for a
#                        kernel with a staged overlay (assets/kernel/modules-overlay)
# Hooks run in sorted order → 25, 34-fstab, 46, 47, 72-rescue, 80, 81 (deps
# satisfied: 25+46 both precede 47).
#
# r187.1: 80-npu WAS deliberately excluded here (comment used to say adding it
# would double-run the SSDT/KMD install already done by preseed/late.sh's
# ncz_npu_install_time) — but that pre-chroot install-time path turned out to
# be unreliable: on the MS-R1 test board r187, late.sh's FIX B silently failed to write
# armchina_npu.ko to /target/usr/lib/modules/$KVER/updates/ for the NEXT kernel
# (no error, no log line — likely an environment quirk of running against
# /target from OUTSIDE chroot during d-i, before the target filesystem is
# fully assembled), while the near-identical 81-vpu.sh call for amvx.ko — same
# overlay mechanism, same install -D pattern, but running INSIDE chroot via
# run-all.sh — succeeded every time. Root cause of the "unidentified hardware
# version number: 5" / no /dev/aipu failure on a fresh install, even with the
# ARCH_V3 kernel-config fix (053b5ce) and the overlay file itself both correct
# and present. Fix: run 80-npu here too, in the same reliable chroot context
# that already works for VPU. Its SSDT step is idempotent (checks the initrd's
# leading CPIO magic bytes and skips if late.sh already prepended it), so
# running both is safe — it will not double-inject.
#   26-gpu-default-open → REQUIRED after 25: 25 installs the CIX proprietary
#                        GPU userland (cix-gpu-umd libmali/libgbm/libEGL under
#                        /opt/cixgpu-*), whose ld.so.conf.d entries SHADOW Mesa.
#                        libmali is built for the mali_kbase KMD, but this image
#                        runs in-tree panthor -> "No mali devices found" and the
#                        broken CIX libgbm makes native Panfrost GL fail, so Mesa
#                        falls back to zink-over-panvk reporting only GL 2.1.
#                        26 demotes the CIX ld paths + dead Vulkan ICD/WSI layer,
#                        restoring native Panfrost OpenGL 3.1 (verified on MS-R1 test-board metal
#                        2026-07-04). WITHOUT this, baked installs shipped zink-2.1
#                        and GL screensavers/apps mis-rendered. Runs right after 25.
# r204: the DESKTOP + branding + session hooks below were MISSING from this
# list, so on a --mode full d-i install (which writes /etc/ncz-baked ->
# NCZ_BAKED=1, build-iso-di.sh) the Phase-2 baked filter dropped them and
# 20-desktop.sh never ran -> ncz-singularity-desktop never apt-installed from
# the offline pool -> a booted system with NO Singularity, no greeter, no
# branding. --mode full ships a BASE rootfs (desktop is NOT baked in; comment
# build-iso-di.sh:527), so these are genuinely per-install machine hooks and
# MUST run even under the baked flag. All are variant-aware (self-skip on the
# server SKU), so adding them is a no-op for server installs.
# r262 (2026-08-18): NINE MORE HOOKS WERE MISSING FROM THIS LIST, and the
# consequences were shipping. Same failure as the r204 note above, which is the
# point: this is an ALLOWLIST, so every hook added to post-install/ is silently
# dropped from baked installs until somebody remembers to edit this regex.
# Nobody remembers.
#
# Measured on O6N running a v8 baked install (/etc/ncz-baked present, so
# NCZ_BAKED=1), by diffing the hooks on disk against the two lists:
#
#   12-sky1-firmware   dropped from REQUIRED by the baked filter below
#   15-mesa-sky1-pin   16-mesa-gpu-2613    23-base-apt-sources
#   27-net-caps        32-quadlet-shim     33-network
#   39-usb-gpt-autofix 44-rtc-sync
#
# Two were confirmed broken ON THE BOARD, not merely absent from a list:
#   - 12-sky1-firmware never ran, so /lib/firmware held ZERO *.fwb while the
#     16 blobs sat staged and unused in the installer asset tree. The VPU
#     could not decode or encode anything. Copying the firmware by hand and
#     reloading amvx made H.264 decode, H.264 encode and HEVC encode all work
#     immediately -- the hardware and driver were always fine.
#   - 44-rtc-sync never ran, so hwclock was absent and the RTC stayed at the
#     2024 firmware default. Every fresh flash booted ~2 years in the past.
#
# Neither produced a single line in /var/log/cix-install/ -- there is no log
# for a hook that was never invoked, which is exactly why this went unnoticed
# across multiple ISO revisions.
# 2026-10-06: and again. 61-chromium-icon (the Cygnus Chromium launcher icon,
# added 2026-10-04) was put on hooks.list.sky1-arm64 but not here, so every
# --mode full Sky1 install dropped it and kept the package's orange 26.7-codename
# icon. Measured on O6N and MS-R1 (diag image 5830d91b): the orphan audit below
# printed "ORPHAN: 61-chromium-icon.sh" into /var/log/cix-installer-late.log and
# no 61-chromium-icon.log exists. build/test-run-all-baked-allowlist.sh now runs
# this file in baked mode against every hook on both hooks.list files and fails
# on any ORPHAN, so the next omission fails `make` instead of shipping.
# 2026-11-30: same omission again. 91-ncz-sinty-scheduler was added to
# hooks.list.amd64 and docs/platform-inventory.tsv but NOT here, so every baked
# amd64 install dropped it: /etc/ncz/performance.conf was never written and the
# scheduler preference stayed unset. build/check-hook-registration.sh reported
# "ORPHAN 91-ncz-sinty-scheduler" and build/test-run-all-baked-allowlist.sh
# reported "baked mode orphans: 91-ncz-sinty-scheduler.sh". The hook is
# self-gating (desktop variant only, 7.4 kernel only, and it installs nothing
# where the kernel carries no sinty_scheduler module), so listing it here is the
# whole fix: it exits 0 without touching anything elsewhere. The hook is mixed
# (amd64+arm64), so the same entry now carries it on BOTH platform lists; it
# decides the rest itself.
MACHINE_HOOKS_RE="^(10-amd64-kernel|11-fix-cixmini-boot|12-sky1-firmware|13-firmware-bom|15-mesa-sky1-pin|16-mesa-gpu-2613|19-sinty-nm|20-desktop|21-flatpak-arch-filter|22-locale-gen|23-base-apt-sources|23-locale-env|24-apt-sources|25-cix-proprietary|26-gpu-default-mali|27-net-caps|31-remote-access|32-quadlet-shim|33-network|34-firewall|34-fstab|35-fstrim-fix|35-ssh|36-telemetry|37-failsafe-access|37-ntp-hostname|40-claude-code|44-apple-vbt-spoof|44-rtc-sync|45-wallpaper-rotator|46-ncz-cli|46-python311|47-embedkit|47-llm-stack|48-server-variant|49-artist-pack-browser|49-flavour-marker|50-brand|50-update-manager|51-ncz-tour-slides|52-vivaldi|53-chrome|54-gpu-accel|55-greeter|55-t2-firmware|56-icon-theme|56-t2-dkms|57-qotd|58-screensaver-shader|58-boot-hygiene|59-desktop-curate|59-ncz-screensavers-pkg|61-chromium-icon|62-cygnus-screensaver-default|63-ncz-idle-lock-order|64-ncz-lock-saver-plan|64-t2-power-cap|65-ncz-titlebar-buttons|66-ncz-lite-profile|67-ncz-resume-modeset|72-rescue-partition|79-dkms-prep|80-npu|81-vpu|82-mali-gpu|83-panthor-gpu|83-vpu-ffmpeg|84-vpu-mpv|84-vpu-vaapi|86-cix-dkms-register|87-mpam-cache-partition|88-noe-umd-venv|89-npu-embed-server|90-ncz-cpu-performance|91-dbus-broker|91-ncz-sinty-scheduler|92-apparmor-enable|93-zram-swap|94-dracut-config|96-setuid-audit|98-gpu-health)\.sh$"
# 61-ncz-console-saver (Magnetar server console saver, B3 04:40Z order) is
# deliberately NOT in the optional MACHINE_HOOKS_RE list above: its contract
# is server-variant MANDATORY (docs/platform-inventory.tsv; the hook's own
# FATAL on missing assets is the enforcement), so it runs through the
# REQUIRED_HOOKS / ship-critical path below, not through lib/bounded-run.sh.
# The baked filter trims REQUIRED_HOOKS to the kernel hooks, but this hook
# must survive that trim too: on a baked server image it is the mandatory
# console-saver install, and the same v11 failure mode applies (trimmed from
# REQUIRED, excluded from OPT_HOOKS, left in NO list, never runs).
# Desktop behaviour is preserved by the hook's own BUILD_VARIANT guard
# (it exits 0 immediately on desktop; assets are not staged on desktop
# media), so adding it to REQUIRED_HOOKS does not affect desktop installs.
# build/test-console-saver-wiring.sh pins this classification;
# build/check-hook-registration.sh requires it to live in exactly one list.


# r55+: surface progress on /dev/tty3 (the d-i log VT — Alt+F3 during install)
# so users can watch hooks tick by instead of staring at d-i's stuck dialog.
# Best-effort: if tty3 isn't writable (post-reboot, or unusual context),
# falls back silently.
TTY=${NCZ_TTY:-/dev/tty3}
tty_msg() {
    printf '[%s] %s\n' "$(date -u +%H:%M:%S)" "$*" >"$TTY" 2>/dev/null || true
}
# r141: install the per-package apt-get progress shim ahead of PATH.
NCZ_SHIM=${NCZ_APT_SHIM_DIR:-/tmp/ncz-apt-shim}; mkdir -p "$NCZ_SHIM" "$LOGDIR" 2>/dev/null || true
SHIMSRC="$(dirname "$0")/apt-progress-shim"
if [ "${NCZ_DISABLE_APT_SHIM:-0}" != 1 ] && [ -f "$SHIMSRC" ]; then
    cp "$SHIMSRC" "$NCZ_SHIM/apt-get"
    chmod 0755 "$NCZ_SHIM/apt-get"
    export PATH="$NCZ_SHIM:$PATH"
    tty_msg "per-package apt progress shim active (Alt+F3)"
fi
# GPU / DKMS driver steps get a named label, a live sub-status fed from the
# DKMS build log, and a reserved progress-bar weight
# (lib/gpu-progress.sh, docs/GPU-INSTALL-PROGRESS.md). An older payload
# without the library keeps the previous behavior.
if [ -r "$HOOK_DIR/lib/gpu-progress.sh" ]; then
    # shellcheck source=lib/gpu-progress.sh
    . "$HOOK_DIR/lib/gpu-progress.sh"
else
    ncz_gpu_step_profile() { return 1; }
    ncz_gpu_hook_weight() { echo 1; }
    ncz_gpu_watch_begin() { NCZ_GPU_MON_PID=""; }
    ncz_gpu_watch_end() { :; }
fi

# Build the execution plan once. This is the authoritative list used both for
# execution and progress reporting; late.sh must not try to reconstruct it from
# every numbered script in the directory.
PHASE0_HOOKS=$(ls 0[0-9]-*.sh 2>/dev/null | sort || true)
REQUIRED_HOOKS=$(ls [0-9][0-9]-*.sh 2>/dev/null | sort | \
    grep -E '^(10-our-kernel|10-amd64-kernel|11-fix-cixmini-boot|12-sky1-firmware|33-network|61-ncz-console-saver)\.sh$' || true)
if [ "$NCZ_BAKED" = 1 ]; then
    # 12-sky1-firmware and 33-network MUST SURVIVE THE BAKED FILTER.
    #
    # They are excluded from OPT_HOOKS by the grep -vE below (they are REQUIRED,
    # not optional), so if the baked filter also drops them from REQUIRED they
    # land in NO list at all and never run. Adding them to MACHINE_HOOKS_RE
    # does nothing, because that regex only filters OPT_HOOKS -- which already
    # excluded them. That is exactly what happened: measured on O6N running
    # v10, the orphan audit reported
    #
    #     ORPHAN: 12-sky1-firmware.sh
    #     ORPHAN: 33-network.sh
    #
    # and /lib/firmware held zero *.fwb, so the VPU could not decode or encode.
    #
    # Neither is baked into the rootfs: 12 copies Sky1 firmware out of the
    # installer asset tree into /lib/firmware, and 33 writes per-machine
    # network config. Both are genuinely per-install work and must run under
    # --mode full like any other machine hook.
    REQUIRED_HOOKS=$(printf '%s\n' $REQUIRED_HOOKS | \
        grep -E '^(10-our-kernel|10-amd64-kernel|11-fix-cixmini-boot|61-ncz-console-saver)\.sh$' || true)
fi
# 12-sky1-firmware and 33-network are NOT excluded here any more.
#
# They used to be excluded because they were REQUIRED. Under NCZ_BAKED the
# required list is trimmed to the kernel hooks, so excluding them here left
# them in NO list at all and they never ran -- /lib/firmware held zero *.fwb
# and the VPU could not decode.
#
# The obvious repair, promoting them back into the baked REQUIRED list, was
# WORSE and shipped in v11: the required phase is fatal, and 33-network exits 1
# by design on this SKU (see its own header -- it requires NetworkManager,
# which 19-sinty-nm.sh PURGES in favour of sinty-nmd). Every v11 install died
# with "33-network.sh FAILED rc=1 -- install aborts" at the finish-install
# step. Measured on O6N 2026-08-18.
#
# Correct placement is the FAIL-TOLERANT phase: they are per-machine work that
# must run, but neither should be able to abort an otherwise good install.
# MACHINE_HOOKS_RE already lists both.
OPT_HOOKS=$(ls [0-9][0-9]-*.sh 2>/dev/null | sort | \
    grep -vE '^(0[0-9]|10-our-kernel|10-amd64-kernel|11-fix-cixmini-boot|70-bootloader|99-diagnostics)\.sh$' || true)
if [ "$NCZ_BAKED" = 1 ]; then
    OPT_HOOKS=$(printf '%s\n' $OPT_HOOKS | grep -E "$MACHINE_HOOKS_RE" || true)
fi
# Platform hook list (docs/PLATFORM-SPLIT-DESIGN.md).
#
# Every hook used to run on every platform and self-gate. That is how a Sky1
# hook (36-telemetry) enabled serial-getty@ttyAMA0 on amd64 and hung boot.
# post-install/hooks.list.<platform> (generated from docs/platform-inventory.tsv
# by build/gen-hooks-lists.sh) now names the hooks that belong to a platform.
# When a list is present, a hook that is NOT on it is skipped, and each skip is
# logged with its reason. This only ever REMOVES hooks from the plan; it never
# adds one, and the baked/component filters above and below still apply.
# No list on disk (older payloads, build-iso.sh) or an unknown architecture
# means the previous behavior: every hook is a candidate.
#   NCZ_PLATFORM      explicit platform override (sky1-arm64 | amd64)
#   NCZ_HOOKS_LIST    explicit list file override
#   NCZ_HOOKS_LIST=none  disable the list (escape hatch)
PLATFORM="${NCZ_PLATFORM:-}"
if [ -z "$PLATFORM" ]; then
    case "$_NCZ_SYSTEM_ARCH" in
        arm64|aarch64) PLATFORM=sky1-arm64 ;;
        amd64|x86_64)  PLATFORM=amd64 ;;
        *)             PLATFORM= ;;
    esac
fi
HOOKS_LIST="${NCZ_HOOKS_LIST:-}"
# An explicit NCZ_HOOKS_LIST is an operator override. Only a bare filename
# (no path separators) is resolved inside $HOOK_DIR (the legacy convention).
# A path containing '/' — absolute or relative — is used verbatim and is never
# silently rewritten, so an operator-intended path is not mis-interpreted.
case "$HOOKS_LIST" in
    */*) : ;;   # path: leave exactly as supplied
    *)   if [ -n "$HOOKS_LIST" ] && [ ! -e "$HOOKS_LIST" ] && [ -e "$HOOK_DIR/$HOOKS_LIST" ]; then
             HOOKS_LIST="$HOOK_DIR/$HOOKS_LIST"
         fi ;;
esac
if [ -z "$HOOKS_LIST" ] && [ -n "$PLATFORM" ]; then
    if   [ -f "$HOOK_DIR/hooks.list.$PLATFORM" ]; then HOOKS_LIST="$HOOK_DIR/hooks.list.$PLATFORM"
    elif [ -f "$HOOK_DIR/hooks.list" ];            then HOOKS_LIST="$HOOK_DIR/hooks.list"
    fi
fi
[ "$HOOKS_LIST" = none ] && HOOKS_LIST=""
_PLAT_SKIPPED=""
# A valid list must be an ordinary, readable file with at least one non-comment,
# non-blank hook entry. If it is missing, unreadable, a directory, or empty, fall
# back to legacy (run every hook) — never run zero hooks, and never treat a
# directory named like the list as a list.
if [ -n "$HOOKS_LIST" ] && { [ ! -f "$HOOKS_LIST" ] || [ ! -r "$HOOKS_LIST" ] || ! grep -qvE '^[[:space:]]*(#|$)' "$HOOKS_LIST"; }; then
    echo "[cix-installer] WARNING: hooks list $HOOKS_LIST is not a readable, non-empty file; running every hook (legacy behavior)"
    HOOKS_LIST=""
fi
if [ -n "$HOOKS_LIST" ]; then
    _LISTED=$(grep -vE '^[[:space:]]*(#|$)' "$HOOKS_LIST" | awk '{print $1}')
    _platform_filter() {   # stdin: hook names, stdout: those on the list
        local h
        while IFS= read -r h; do
            [ -n "$h" ] || continue
            if printf '%s\n' "$_LISTED" | grep -qxF -- "$h"; then
                printf '%s\n' "$h"
            fi
        done
    }
    PHASE0_HOOKS=$(printf '%s\n' $PHASE0_HOOKS | _platform_filter)
    REQUIRED_HOOKS=$(printf '%s\n' $REQUIRED_HOOKS | _platform_filter)
    OPT_HOOKS=$(printf '%s\n' $OPT_HOOKS | _platform_filter)
    # The three filters above ran in subshells; recompute the skip set here.
    _PLAT_SKIPPED=$(ls [0-9][0-9]-*.sh 2>/dev/null | sort | \
        grep -vE '^(70-bootloader|99-diagnostics)\.sh$' | \
        while IFS= read -r h; do printf '%s\n' "$_LISTED" | grep -qxF -- "$h" || printf '%s\n' "$h"; done || true)
    _PLAT_SKIP_RE=""
    if [ -n "$_PLAT_SKIPPED" ]; then
        _PLAT_SKIP_RE="^($(printf '%s\n' $_PLAT_SKIPPED | sed 's/\.sh$//' | paste -sd'|' -))\.sh$"
        _n=$(printf '%s\n' $_PLAT_SKIPPED | awk 'NF{n++} END{print n+0}')
        echo "[cix-installer] platform=$PLATFORM hooks.list=$HOOKS_LIST: skipping $_n hook(s) that belong to another platform (not on the list):"
        printf '%s\n' $_PLAT_SKIPPED | sed 's/^/[cix-installer]   PLATFORM-SKIP: /'
    else
        echo "[cix-installer] platform=$PLATFORM hooks.list=$HOOKS_LIST: every on-disk hook is listed"
    fi
    # A listed hook that is not on disk is a payload/inventory mismatch: say so.
    for _lh in $_LISTED; do
        [ -e "$HOOK_DIR/$_lh" ] || echo "[cix-installer] WARNING: $_lh is on $HOOKS_LIST but missing from $HOOK_DIR"
    done
else
    echo "[cix-installer] no platform hooks list (platform=${PLATFORM:-unknown}); running every hook (legacy behavior)"
fi
# r303: install-time component toggle (see preseed/component-selector.sh). The
# chooser writes one-bit-per-toggle files at /usr/local/lib/cix-installer/
# COMPONENTS_<name> (0 or 1) AND a single comma-separated COMPONENTS file. This
# block skips hooks whose component was toggled OFF. The mapping is explicit
# (not regex-derived) so the relationship between a toggle and its hooks is
# readable in one place. Lines that map a hook to a toggle that no chooser
# currently writes are inert (no skipping).
# NCZ_COMP_FILE overrides the record location (fixture hermeticity: without it,
# build/test-run-all-baked-allowlist.sh silently inherited the build host's
# COMPONENTS record and the component-skip filters dropped hooks the fixture
# expected to run).
if [ -n "${NCZ_COMP_FILE:-}" ]; then
    COMP_FILE="$NCZ_COMP_FILE"
else
    COMP_FILE=/usr/local/lib/cix-installer/COMPONENTS
    [ -r "$COMP_FILE" ] || COMP_FILE=/etc/cix-installer/COMPONENTS
    [ -r "$COMP_FILE" ] || COMP_FILE=/var/lib/cix-components/COMPONENTS
fi
# profile detection for desktop gating
_PROFILE=""
for _pf in "${NCZ_TMP:-/tmp}/ncz-profile" /etc/cix-installer/PROFILE /target/etc/cix-installer/PROFILE; do
    [ -r "$_pf" ] && _PROFILE=$(tr -d ' \t\r\n' < "$_pf" 2>/dev/null) && break
done
if [ -z "$_PROFILE" ]; then
    _PROFILE="${NCZ_VARIANT:-}"
fi
if [ "$_PROFILE" != "desktop" ] && [ "$_PROFILE" != "server" ]; then
    _PROFILE="desktop"
fi
_CDESKTO=1; _CBRW=1; _CMGMT=1; _CRESC=1; _CWP=1
if [ "$_PROFILE" != "desktop" ]; then
    _CDESKTO=0
    _CBRW=0
    _CWP=0
fi
if [ -r "$COMP_FILE" ]; then
    _ck=$(tr -d ' \t\r\n' < "$COMP_FILE" 2>/dev/null || true)
    # desktop token is legacy; profile is authoritative, so do not override _CDESKTO here
    # browsers and wallpaper are desktop-only, profile is authoritative
    case ",$_ck," in *",mgmt-container,"*)     :;; *) _CMGMT=0;; esac
    case ",$_ck," in *",rescue-partition,"*)   :;; *) _CRESC=0;; esac
else
    # NOT a benign default. Until r309 the component-selector wrote its record
    # to /target during preseed/early_command, before partman had mounted the
    # real root there, so the record was destroyed and this branch ran on every
    # install -- silently re-enabling every component the operator had just
    # deselected (measured on the MS-R1 test board, 2026-08-22: full desktop installed after
    # desktop+browsers were explicitly unticked). Be loud: a missing record is
    # a defect in the install pipeline, not an operator choice.
    echo "  WARNING: no COMPONENTS record found (checked /usr/local/lib/cix-installer," >&2
    echo "           /etc/cix-installer, /var/lib/cix-components) -- assuming ALL" >&2
    echo "           components enabled. If the operator deselected anything at" >&2
    echo "           install time, that selection has been LOST." >&2
fi
# When desktop is OFF, skip the desktop-only hooks (anything that touches
# /opt/singularity, greetd, labwc, or the wallpaper stack). The browsers
# toggle only does anything when desktop is ON; OFF+desktop is the only
# browser-skip path the user explicitly asked for.
# DESKTOP_FILTER: drop desktop-only hooks when desktop is OFF.
# NOTE: 95-console-font-autosize.sh is deliberately NOT in this list. It sizes
# the TEXT CONSOLE font to the panel (ter-132n on 2160p), which matters MOST on
# a console-only install -- skipping it there left 8x16 text on a 4K display.
# It was in the skip list until 2026-08-22, harmless only because the component
# selection was being lost and desktop was therefore never actually OFF.
# 84-vpu-mpv / 84-vpu-vaapi: video playback (mpv/VA-API) is a desktop workload.
# 85-power-perf-mode: tunes the desktop power/perf profile (it is the one
# hook in this list with a hardware-flavoured name — the tuning it applies
# only makes sense with a desktop session).
_SKIP_DESKTOP_RE='^(20-desktop|45-wallpaper-rotator|49-artist-pack-browser|52-vivaldi|53-chrome|55-greeter|56-icon-theme|57-qotd|59-desktop-curate|84-vpu-mpv|84-vpu-vaapi)\.sh$'
# 54-gpu-accel and 55-t2-firmware are deliberately NOT in this list: GPU
# compute (ROCm/CUDA/OpenVINO) and WiFi/BT firmware are not desktop-specific
# concerns (a headless/console install with a discrete GPU still wants
# compute drivers; networking firmware isn't gated on desktop apps) — each
# hook already has its own correct BUILD_VARIANT=server|headless check for
# the real SKU distinction. Only the install-time desktop COMPONENT toggle
# is what this regex gates, a separate concept from BUILD_VARIANT.
# 49-artist-pack-browser IS in this list: it is desktop-only (Singularity
# Desktop settings UI), so it is correctly skipped when desktop is OFF.
# 89-npu-embed-server REMOVED from this list (2026-10-28): an OpenAI-compatible
# /v1/embeddings service on the Zhouyi NPU is a SERVER workload, not a desktop
# one -- an arm64 server with a working NPU is exactly what should serve
# embeddings to MNEMOS, and gating it on the desktop toggle meant a server
# install shipped a working NPU with nothing using it. The hook keeps its own
# arm64 arch gate and no-ops elsewhere, so removing it here is safe on amd64.
# 50-brand.sh is NOT in this list: it writes the release identity for both
# variants (os-release, lsb-release, /etc/issue, motd: "Desktop" or "Server"),
# and a console install without it had no NCZ-OS /etc/issue (2026-10-14 KVM
# gate, every option off).
# Per-toggle skips (work whether desktop is ON or OFF).
_SKIP_BROWSERS_RE='^(52-vivaldi|53-chrome)\.sh$'
# The one hook tied to the ncz-recovery management container option: the static
# busybox console on :2323 (37). The container itself is gated by the packaged
# units (ncz-recovery-selected). Without the option the console is installed only
# when it was chosen on its own (FAILSAFE_SELECTED, below).
_SKIP_MGMT_RE='^(37-failsafe-access)\.sh$'
_SKIP_RESCUE_RE='^(72-rescue-partition)\.sh$'
_SKIP_WALLPAPER_RE='^(45-wallpaper-rotator)\.sh$'
# Audit every per-component skip so the install log records what was dropped
# (and a board-week-later audit can find it). MAX_RETENTION=mirror.
_tty_skip() { printf '[%s] %s\n' "$(date -u +%H:%M:%S)" "$*" >"$TTY" 2>/dev/null || true; }
if [ "$_CDESKTO" = 0 ] && [ -n "$OPT_HOOKS" ]; then
    _drop=$(printf '%s\n' $OPT_HOOKS | grep -E "$_SKIP_DESKTOP_RE" || true)
    if [ -n "$_drop" ]; then
        _tty_skip "component-selector: desktop OFF — skipping:$_drop"
        OPT_HOOKS=$(printf '%s\n' $OPT_HOOKS | grep -vE "$_SKIP_DESKTOP_RE" || true)
    fi
fi
if [ "$_CBRW" = 0 ] && [ -n "$OPT_HOOKS" ]; then
    _drop=$(printf '%s\n' $OPT_HOOKS | grep -E "$_SKIP_BROWSERS_RE" || true)
    if [ -n "$_drop" ]; then
        _tty_skip "component-selector: browsers OFF — skipping:$_drop"
        OPT_HOOKS=$(printf '%s\n' $OPT_HOOKS | grep -vE "$_SKIP_BROWSERS_RE" || true)
    fi
fi
# The failsafe box in the installer selects the console without the container
# (preseed/late.sh writes the marker).
if [ "$_CMGMT" = 0 ] && [ ! -e "${NCZ_FAILSAFE_SELECTED:-/etc/cix-installer/FAILSAFE_SELECTED}" ] && [ -n "$OPT_HOOKS" ]; then
    _drop=$(printf '%s\n' $OPT_HOOKS | grep -E "$_SKIP_MGMT_RE" || true)
    if [ -n "$_drop" ]; then
        _tty_skip "component-selector: mgmt-container OFF — skipping:$_drop"
        OPT_HOOKS=$(printf '%s\n' $OPT_HOOKS | grep -vE "$_SKIP_MGMT_RE" || true)
    fi
fi
if [ "$_CRESC" = 0 ] && [ -n "$OPT_HOOKS" ]; then
    _drop=$(printf '%s\n' $OPT_HOOKS | grep -E "$_SKIP_RESCUE_RE" || true)
    if [ -n "$_drop" ]; then
        _tty_skip "component-selector: rescue-partition OFF — skipping:$_drop"
        OPT_HOOKS=$(printf '%s\n' $OPT_HOOKS | grep -vE "$_SKIP_RESCUE_RE" || true)
    fi
fi
if [ "$_CWP" = 0 ] && [ -n "$OPT_HOOKS" ]; then
    _drop=$(printf '%s\n' $OPT_HOOKS | grep -E "$_SKIP_WALLPAPER_RE" || true)
    if [ -n "$_drop" ]; then
        _tty_skip "component-selector: wallpaper-rotator OFF — skipping:$_drop"
        OPT_HOOKS=$(printf '%s\n' $OPT_HOOKS | grep -vE "$_SKIP_WALLPAPER_RE" || true)
    fi
fi
# AUDIT: name every hook that exists on disk but is in NO list.
#
# The lists above are allowlists, so a dropped hook is invisible: it produces
# no log, no warning and no progress tick, and the install reports success.
# That is how 12-sky1-firmware and 44-rtc-sync shipped dead through several
# ISO revisions. Enumerate the gap explicitly at plan time so the next one is
# caught by reading the install log rather than by auditing a board weeks
# later.
_planned=$(printf '%s\n%s\n%s\n' "$PHASE0_HOOKS" "$REQUIRED_HOOKS" "$OPT_HOOKS" | sort -u)
_ondisk=$(ls [0-9][0-9]-*.sh 2>/dev/null | sort -u)
# Component-selector skips (r303) are NOT orphans — they're the operator
# explicitly opting OUT of a toggle. The five skip regexes must be remembered
# here exactly as written in the toggle block above.
_SKIP_ALL_RE="${_SKIP_DESKTOP_RE}|${_SKIP_BROWSERS_RE}|${_SKIP_MGMT_RE}|${_SKIP_RESCUE_RE}|${_SKIP_WALLPAPER_RE}"
# A hook dropped by the platform hooks.list (already logged as PLATFORM-SKIP
# above) is NOT an orphan — it was deliberately excluded for this platform.
# _PLAT_SKIP_RE is populated from the hooks.list skip set when a list is active
# and empty otherwise, so the exclusion below is a no-op in legacy mode.
_PLAT_SKIP_ALL_RE="^(70-bootloader|99-diagnostics)\.sh$"
[ -n "${_PLAT_SKIP_RE:-}" ] && _PLAT_SKIP_ALL_RE="$_PLAT_SKIP_ALL_RE|$_PLAT_SKIP_RE"
_orphans=$(comm -13 <(printf '%s\n' $_planned | sort -u) \
                    <(printf '%s\n' $_ondisk | sort -u) \
           | grep -vE "$_PLAT_SKIP_ALL_RE" \
           | grep -vE "$_SKIP_ALL_RE" || true)
if [ -n "$_orphans" ]; then
    echo "[cix-installer] WARNING: hooks present on disk but in NO execution list (NCZ_BAKED=${NCZ_BAKED:-0}):"
    printf '%s\n' $_orphans | sed 's/^/[cix-installer]   ORPHAN: /'
    echo "[cix-installer]   These will NOT run. Add them to MACHINE_HOOKS_RE or the REQUIRED list."
fi

PHASE0_TOTAL=$(printf '%s\n' $PHASE0_HOOKS | awk 'NF { n++ } END { print n+0 }')
REQUIRED_TOTAL=$(printf '%s\n' $REQUIRED_HOOKS | awk 'NF { n++ } END { print n+0 }')
TOTAL_OPT=$(printf '%s\n' $OPT_HOOKS | awk 'NF { n++ } END { print n+0 }')
TOTAL_HOOKS=$((PHASE0_TOTAL + REQUIRED_TOTAL + TOTAL_OPT))
[ -f 70-bootloader.sh ] && TOTAL_HOOKS=$((TOTAL_HOOKS + 1))
[ -f 99-diagnostics.sh ] && TOTAL_HOOKS=$((TOTAL_HOOKS + 1))

# Structured progress protocol consumed by preseed/late.sh and also retained as
# a post-boot audit trail. The state file is replaced atomically so the renderer
# never observes a partially-written record.
#
# started|updated|event|phase|index|total|hook|percent|rc|detail
PROGRESS_STATE="$LOGDIR/progress.state"
PROGRESS_LOG="$LOGDIR/progress.tsv"
PROGRESS_INDEX=0
PROGRESS_PHASE=plan
PROGRESS_HOOK=run-all
PROGRESS_STARTED=$(date +%s)
: > "$PROGRESS_LOG"
progress_clean() {
    printf '%s' "$*" | tr '|\t\r\n' '     ' | cut -c1-180
}
progress_emit() {
    local event="${1:-INFO}" detail="${2:-}" percent="${3:-}" rc="${4:-}"
    local now tmp record
    now=$(date +%s)
    detail=$(progress_clean "$detail")
    record="${PROGRESS_STARTED}|${now}|${event}|${PROGRESS_PHASE}|${PROGRESS_INDEX}|${TOTAL_HOOKS}|${PROGRESS_HOOK}|${percent}|${rc}|${detail}"
    tmp="${PROGRESS_STATE}.tmp.$$"
    if printf '%s\n' "$record" > "$tmp" 2>/dev/null; then
        mv -f "$tmp" "$PROGRESS_STATE" 2>/dev/null || true
    fi
    printf '%s\n' "$record" >> "$PROGRESS_LOG" 2>/dev/null || true
}
progress_start() {
    local phase="$1" hook="$2" detail="${3:-Running $2}"
    PROGRESS_INDEX=$((PROGRESS_INDEX + 1))
    PROGRESS_PHASE="$phase"
    PROGRESS_HOOK="$hook"
    PROGRESS_STARTED=$(date +%s)
    export NCZ_PROGRESS_FILE="$PROGRESS_STATE"
    export NCZ_PROGRESS_LOG="$PROGRESS_LOG"
    export NCZ_PROGRESS_PHASE="$PROGRESS_PHASE"
    export NCZ_PROGRESS_INDEX="$PROGRESS_INDEX"
    export NCZ_PROGRESS_TOTAL="$TOTAL_HOOKS"
    export NCZ_PROGRESS_HOOK="$PROGRESS_HOOK"
    export NCZ_PROGRESS_STARTED="$PROGRESS_STARTED"
    progress_emit START "$detail"
}
progress_finish() {
    progress_emit "${1:-DONE}" "${2:-}" "" "${3:-0}"
}
# Plan weights for the bar: one row per scheduled step, in execution order
# (index|hook|weight). late.sh spreads its owned bar units by weight instead
# of one equal slot per hook, so a 15-minute driver build gets room to tick.
# Missing or inconsistent plan -> late.sh falls back to equal slots.
PROGRESS_PLAN="$LOGDIR/progress.plan"
{
    _pi=0
    for _ph in $PHASE0_HOOKS $REQUIRED_HOOKS $OPT_HOOKS; do
        _pi=$((_pi + 1)); printf '%s|%s|%s\n' "$_pi" "$_ph" "$(_NCZ_SYSTEM_ARCH="$_NCZ_SYSTEM_ARCH" ncz_gpu_hook_weight "$_ph")"
    done
    for _ph in 70-bootloader.sh 99-diagnostics.sh; do
        [ -f "$_ph" ] || continue
        _pi=$((_pi + 1)); printf '%s|%s|1\n' "$_pi" "$_ph"
    done
} > "$PROGRESS_PLAN.tmp.$$" 2>/dev/null && mv -f "$PROGRESS_PLAN.tmp.$$" "$PROGRESS_PLAN" 2>/dev/null || true
progress_emit PLAN "Post-install plan: $TOTAL_HOOKS scheduled steps"

tty_msg "==== run-all.sh: post-install hooks starting ===="

# EXIT trap: run 70-bootloader.sh only after Phase 1 required hooks have
# completed. It is invoked directly, not through the failure-tracking
# machinery, since this trap fires after any earlier `exit` or `set -e`
# propagation.
finalize_bootloader() {
    ORIGINAL_RC=$?
    # The trap may run while Phase 1's `set -euo pipefail` is active.
    # Keep finalization best-effort so bootloader failure cannot skip
    # the diagnostics hook.
    set +e
    # The final bootloader run is authoritative: no install-in-progress deferral.
    rm -f "${NCZ_INSTALL_MARK:-/usr/local/lib/cix-installer/INSTALL_IN_PROGRESS}"
    BOOTLOADER_RC=0
    if [ -w /boot/efi ]; then
        { echo "TRAP ORIGINAL_RC=$ORIGINAL_RC REQUIRED_PHASE_OK=${REQUIRED_PHASE_OK:-unset}"; echo "TRAP 70bl=$([ -f "$HOOK_DIR/70-bootloader.sh" ] && echo YES || echo NO)"; } \
            >> /boot/efi/ncz-debug.txt 2>/dev/null || true
    fi
    if [ "$ORIGINAL_RC" -ne 0 ] && [ "${REQUIRED_PHASE_OK:-0}" != "1" ]; then
        if [ -f "$HOOK_DIR/70-bootloader.sh" ]; then
            progress_start bootloader 70-bootloader.sh "Skipping bootloader after required-step failure"
            progress_finish SKIP "Required install step failed; bootloader was not modified" "$ORIGINAL_RC"
        fi
        echo ""
        echo "============================================================"
        echo "[cix-installer] EXIT trap -> required phase failed; skipping bootloader"
        echo "============================================================"
        echo "[cix-installer] 70-bootloader.sh skipped so a failed required hook cannot wipe the ESP"
    elif [ -f "$HOOK_DIR/70-bootloader.sh" ]; then
        progress_start bootloader 70-bootloader.sh "Installing the bootloader"
        echo ""
        echo "============================================================"
        echo "[cix-installer] EXIT trap → finalizing bootloader"
        echo "============================================================"
        # Flush package writes before creating the boot entry.
        rm -f /etc/dpkg/dpkg.cfg.d/ncz-install-unsafe-io
        sync
        HOOK_START=$(date +%s 2>/dev/null || echo 0)
        bash "$HOOK_DIR/70-bootloader.sh" \
            2>&1 | tee "$LOGDIR/70-bootloader.log"
        BOOTLOADER_RC=${PIPESTATUS[0]}
        record_hook_timing 70-bootloader.sh "$HOOK_START" "$BOOTLOADER_RC"
        if [ "$BOOTLOADER_RC" -ne 0 ]; then
            progress_finish FAIL "Bootloader installation failed" "$BOOTLOADER_RC"
            tty_msg "  ✗ 70-bootloader.sh FAILED rc=$BOOTLOADER_RC — log: /var/log/cix-install/70-bootloader.log"
            echo "[cix-installer] CRITICAL: 70-bootloader.sh failed rc=$BOOTLOADER_RC"
            echo "[cix-installer] System will likely fail to boot — see $LOGDIR/70-bootloader.log"
        else
            progress_finish DONE "Bootloader installed" 0
        fi
    fi
    # Run 99-diagnostics AFTER bootloader, so it captures the final
    # /boot/efi/loader/ state (loader.conf, entries, vmlinuz-* layout).
    if [ -f "$HOOK_DIR/99-diagnostics.sh" ]; then
        progress_start diagnostics 99-diagnostics.sh "Collecting final diagnostics"
        echo ""
        echo "============================================================"
        echo "[cix-installer] EXIT trap → final diagnostics dump"
        echo "============================================================"
        HOOK_START=$(date +%s 2>/dev/null || echo 0)
        bash "$HOOK_DIR/99-diagnostics.sh" \
            2>&1 | tee "$LOGDIR/99-diagnostics.log"
        DIAGNOSTICS_RC=${PIPESTATUS[0]}
        record_hook_timing 99-diagnostics.sh "$HOOK_START" "$DIAGNOSTICS_RC"
        if [ "$DIAGNOSTICS_RC" -ne 0 ]; then
            progress_finish WARN "Final diagnostics reported errors" "$DIAGNOSTICS_RC"
            echo "[cix-installer] WARN: 99-diagnostics.sh hit errors rc=$DIAGNOSTICS_RC"
        else
            progress_finish DONE "Final diagnostics collected" 0
        fi
    fi
    if [ -n "$FAILED_HOOKS" ]; then
        echo ""
        echo "[cix-installer] hooks that failed: $FAILED_HOOKS"
        echo "  bootloader + diagnostics still ran — system should boot"
        echo "  to default kernel; logs available at /var/log/cix-install/"
    fi
    # review A2 CRITICAL #1 fix: propagate bootloader failure to late_command
    # so d-i marks install as failed if bootloader didn't install. Without
    # this, late_command "succeeds" with no working bootloader and user
    # boots to nothing.
    if [ "$BOOTLOADER_RC" -ne 0 ]; then
        progress_emit FAIL "Post-install failed: bootloader rc=$BOOTLOADER_RC" "" "$BOOTLOADER_RC"
        exit "$BOOTLOADER_RC"
    fi
    if [ -n "$CRITICAL_HOOK_FAILURES" ]; then
        progress_emit FAIL "Ship-critical post-install hooks failed:$CRITICAL_HOOK_FAILURES" "" 1
        echo "[cix-installer] FATAL: ship-critical hooks failed:$CRITICAL_HOOK_FAILURES"
        exit 1
    fi
    # r149: optional (Phase 2) hook failures must NOT abort the install — the
    # system is fully installed + bootable; only a failed REQUIRED phase or a
    # bootloader failure is fatal. (Was: bare `exit $ORIGINAL_RC` propagated a
    # leftover non-zero from a network-dependent optional hook -> d-i
    # preseed/command_failed.)
    if [ "$ORIGINAL_RC" -ne 0 ] && [ "${REQUIRED_PHASE_OK:-0}" != "1" ]; then
        progress_emit FAIL "Post-install failed in a required step" "" "$ORIGINAL_RC"
        exit "$ORIGINAL_RC"
    fi
    if [ -n "$FAILED_HOOKS" ]; then
        progress_emit COMPLETE "Completed with optional-step warnings:$FAILED_HOOKS" "" 0
    else
        progress_emit COMPLETE "Post-install completed successfully" "" 0
    fi
    exit 0
}
trap finalize_bootloader EXIT

# Package refreshes wait while the installer is preparing the target.
# finalize_bootloader clears the marker before installing ncz-boot-install.
NCZ_INSTALL_MARK=/usr/local/lib/cix-installer/INSTALL_IN_PROGRESS
cat /proc/sys/kernel/random/boot_id > "$NCZ_INSTALL_MARK" 2>/dev/null || rm -f "$NCZ_INSTALL_MARK"

# Phase 0: diagnostic affordance hooks (set +e) — run BEFORE Phase 1.
# Anything that "must exist before the install can fail" goes here:
# failures are logged but never block the install. Today's only member is
# 05-time-sync.sh (a wrong clock breaks HTTPS apt for every later hook);
# the hook set is dynamic — `ls 0[0-9]-*.sh` — so any newly staged 0X-*
# affordance (for example the retired 09-diag-account.sh, which created a
# break-glass diag account during the r75/r76 shakedown and now lives
# disabled in assets/dev/) joins Phase 0 automatically.
#
# Review-found bug 2026-05-07: on r78-take2, the diag account was missing
# from installed system because 09-diag-account.sh was in Phase 2
# alphabetic sort and the install never reached Phase 2 — 10-our-kernel.sh
# had already aborted run-all.sh. Phase 0 fixes that.
set +e
tty_msg "Phase 0: diag affordance hooks (run BEFORE required kernel install)"
for hook in $PHASE0_HOOKS; do
    LOG="$LOGDIR/${hook%.sh}.log"
    HOOK_START=$(date +%s)
    progress_start diagnostic "$hook" "Preparing diagnostic access: ${hook%.sh}"
    tty_msg "  → $hook (diag, non-blocking)"
    echo ""
    echo "============================================================"
    echo "[cix-installer] [PHASE0] running $hook → $LOG"
    echo "============================================================"
    # review r78 audit MEDIUM (2026-05-07): pipefail is not enabled
    # until Phase 1, so `if bash | tee ...` checks tee's exit code, not
    # the hook's — hook syntax errors get reported as ✓ success on
    # tty3. Mirror Phase 2's PIPESTATUS pattern instead.
    bash ./"$hook" 2>&1 | tee "$LOG"
    rc=${PIPESTATUS[0]}
    record_hook_timing "$hook" "$HOOK_START" "$rc"
    HOOK_DUR=$(( $(date +%s) - HOOK_START ))
    if [ "$rc" -eq 0 ]; then
        progress_finish DONE "Diagnostic preparation complete (${HOOK_DUR}s)" 0
        tty_msg "  ✓ $hook done (${HOOK_DUR}s)"
    else
        progress_finish WARN "Diagnostic preparation warning (${HOOK_DUR}s)" "$rc"
        tty_msg "  ⚠ $hook rc=$rc (${HOOK_DUR}s, continuing — Phase 0 is non-blocking)"
        echo "[cix-installer] [PHASE0] WARN: $hook exited rc=$rc — install continues"
    fi
done

# Phase 1: required hooks (set -e)
set -euo pipefail
# r193.1 (found on the MS-R1 test board, 2026-07-06): a baked image used to skip Phase 1
# ENTIRELY, on the assumption the kernel/firmware/network are all already
# present from the bake. True for firmware/network, but the kernel-apt fix
# (10-our-kernel.sh) needs to run even on a baked image -- otherwise dpkg
# never learns the kernel is installed (baked images pre-date that fix, or
# even ones built after it still need the *install* to register the
# package, since the bake only wrote files to the squashfs, not a dpkg
# database entry) and `apt upgrade` has nothing it thinks needs upgrading,
# exactly the bug this whole fix exists to close. 12-sky1-firmware.sh and
# 33-network.sh remain genuinely bake-safe to skip.
if [ "$NCZ_BAKED" = 1 ]; then
    tty_msg "Phase 1: baked image — firmware/network skipped, kernel dpkg-tracking still required"
else
    tty_msg "Phase 1: required hooks (kernel + sky1-firmware + network)"
fi
for hook in $REQUIRED_HOOKS; do
    LOG="$LOGDIR/${hook%.sh}.log"
    HOOK_START=$(date +%s)
    progress_start required "$hook" "Installing required component: ${hook%.sh}"
    tty_msg "  → $hook (required)"
    echo ""
    echo "============================================================"
    echo "[cix-installer] [REQUIRED] running $hook → $LOG"
    echo "============================================================"
    set +e
    bash ./"$hook" 2>&1 | tee "$LOG"
    rc=${PIPESTATUS[0]}
    record_hook_timing "$hook" "$HOOK_START" "$rc"
    set -e
    if [ "$rc" -ne 0 ]; then
        HOOK_DUR=$(( $(date +%s) - HOOK_START ))
        progress_finish FAIL "Required component failed (${HOOK_DUR}s)" "$rc"
        tty_msg "  ✗ $hook FAILED rc=$rc — install aborts"
        echo "[cix-installer] FATAL on $hook rc=$rc — install cannot continue"
        # The EXIT trap will skip the bootloader because Phase 1 did
        # not complete. Preserve the required hook rc.
        exit "$rc"
    fi
    HOOK_DUR=$(( $(date +%s) - HOOK_START ))
    progress_finish DONE "Required component complete (${HOOK_DUR}s)" 0
    tty_msg "  ✓ $hook done (${HOOK_DUR}s)"
done
REQUIRED_PHASE_OK=1

# Phase 2: optional hooks. Failures logged but don't abort.
#
# Watchdog (2026-10-06, the GU502LV laptop): an optional hook that hangs must not hang
# the install. 54-gpu-accel.sh sat for 30+ minutes with `lspci` in D state
# on a GPU whose runtime suspend had oopsed; with `bash hook | tee` nothing
# could ever end it. Each optional hook now runs under ncz_bounded_run
# (lib/bounded-run.sh): own session, output to its log file (streamed to this
# console), and after NCZ_OPT_HOOK_TIMEOUT seconds (default 7200, above the
# longest legitimate hook: 54's CUDA install is itself bounded at 5400 s) it
# is killed by exact PGID, logged as "timed out, continuing", and counted as
# a failed hook (rc 124) -- ship-critical hooks still fail the install after
# the bootloader and diagnostics run. Phase 0/1 and the EXIT-trap hooks are
# unchanged: a required hook must finish.
set +e
NCZ_HOOK_WATCHDOG=0
if [ -r "$HOOK_DIR/lib/bounded-run.sh" ]; then
    # shellcheck source=post-install/lib/bounded-run.sh
    . "$HOOK_DIR/lib/bounded-run.sh" && NCZ_HOOK_WATCHDOG=1
fi
[ "$NCZ_HOOK_WATCHDOG" = 1 ] || echo "[cix-installer] WARN: lib/bounded-run.sh missing; optional hooks run without a watchdog"
NCZ_OPT_HOOK_TIMEOUT=${NCZ_OPT_HOOK_TIMEOUT:-7200}
tty_msg "Phase 2: optional hooks (desktop + brand + ssh + ...)"
if [ "$NCZ_BAKED" = 1 ]; then
    tty_msg "Phase 2: baked image — running only machine-specific hooks: $OPT_HOOKS"
fi
IDX=0
for hook in $OPT_HOOKS; do
    IDX=$((IDX + 1))
    LOG="$LOGDIR/${hook%.sh}.log"
    HOOK_START=$(date +%s)
    _gpu_step=0; _gpu_label=""; _gpu_short=""; _gpu_watch=0
    if ncz_gpu_step_profile "$hook" 2>/dev/null; then
        _gpu_step=1; _gpu_label="$NCZ_GPU_LABEL"; _gpu_short="$NCZ_GPU_SHORT"; _gpu_watch="$NCZ_GPU_WATCH"
    fi
    progress_start optional "$hook" "${_gpu_label:-Installing optional component: ${hook%.sh}}"
    tty_msg "  → [$IDX/$TOTAL_OPT] $hook"
    [ "$_gpu_step" = 1 ] && tty_msg "    $_gpu_label"
    echo ""
    echo "============================================================"
    echo "[cix-installer] [OPTIONAL $IDX/$TOTAL_OPT] running $hook → $LOG"
    [ "$_gpu_step" = 1 ] && echo "[cix-installer] GPU step: $_gpu_label (live status: $LOGDIR/gpu-progress.log)"
    echo "============================================================"
    [ "$_gpu_step" = 1 ] && ncz_gpu_watch_begin "$hook" "$LOGDIR"
    if [ "$NCZ_HOOK_WATCHDOG" = 1 ]; then
        NCZ_BOUNDED_STREAM=1 ncz_bounded_run "$NCZ_OPT_HOOK_TIMEOUT" "cix-installer $hook" "$LOG" bash ./"$hook"
        rc=$?
    else
        bash ./"$hook" 2>&1 | tee "$LOG"
        rc=${PIPESTATUS[0]}
    fi
    record_hook_timing "$hook" "$HOOK_START" "$rc"
    HOOK_DUR=$(( $(date +%s) - HOOK_START ))
    _gpu_summary=""
    if [ "$_gpu_step" = 1 ]; then
        _gpu_summary=$(ncz_gpu_watch_end "$hook" "$LOGDIR")
        echo "[cix-installer] GPU step $hook rc=$rc after ${HOOK_DUR}s${_gpu_summary:+: $_gpu_summary}"
        [ -n "$_gpu_summary" ] && tty_msg "    $_gpu_short: $_gpu_summary"
    fi
    if [ "$NCZ_HOOK_WATCHDOG" = 1 ] && [ "${NCZ_BOUNDED_TIMED_OUT:-0}" = 1 ]; then
        echo "[cix-installer] $hook timed out after ${NCZ_OPT_HOOK_TIMEOUT}s, continuing" | tee -a "$LOG"
        tty_msg "  ✗ [$IDX/$TOTAL_OPT] $hook timed out after ${NCZ_OPT_HOOK_TIMEOUT}s — continuing"
    fi
    if [ "$rc" -ne 0 ]; then
        progress_finish WARN "Optional component warning (${HOOK_DUR}s)${_gpu_summary:+ - $_gpu_summary}" "$rc"
        tty_msg "  ✗ [$IDX/$TOTAL_OPT] $hook FAILED rc=$rc (${HOOK_DUR}s) — continuing"
        echo "[cix-installer] $hook FAILED rc=$rc — continuing (bootloader still writes)"
        FAILED_HOOKS="$FAILED_HOOKS $hook"
        if printf '%s\n' "$hook" | grep -Eq "$CRITICAL_OPTIONAL_HOOKS_RE"; then
            CRITICAL_HOOK_FAILURES="$CRITICAL_HOOK_FAILURES $hook"
            echo "[cix-installer] $hook is ship-critical; d-i will fail after bootloader + diagnostics"
        fi
    else
        if [ "$_gpu_step" = 1 ] && [ "$_gpu_watch" != 1 ]; then
            progress_finish DONE "$_gpu_label" 0
        elif [ "$_gpu_step" = 1 ]; then
            progress_finish DONE "$_gpu_short: done in ${HOOK_DUR}s${_gpu_summary:+ - $_gpu_summary}" 0
        else
            progress_finish DONE "Optional component complete (${HOOK_DUR}s)" 0
        fi
        tty_msg "  ✓ [$IDX/$TOTAL_OPT] $hook done (${HOOK_DUR}s)"
    fi
done

echo ""
echo "============================================================"
if [ -z "$FAILED_HOOKS" ]; then
    echo "[cix-installer] all optional hooks completed cleanly"
    tty_msg "Phase 2 complete: all optional hooks OK"
else
    echo "[cix-installer] some optional hooks failed: $FAILED_HOOKS"
    tty_msg "Phase 2 done with failures:$FAILED_HOOKS"
fi
echo "  → bootloader runs via EXIT trap next, then reboot"
echo "============================================================"
tty_msg "Phase 3: bootloader (EXIT trap)"
# EXIT trap fires after this — bootloader runs there
