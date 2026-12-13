#!/usr/bin/env python3
"""
build-refind-esp.py — Build a deterministic FAT ESP image carrying rEFInd,
the Debian Installer kernel + initrd, and an explicit refind.conf menu.

Layout produced (file paths inside the FAT ESP image):

    EFI/BOOT/BOOTX64.EFI                 (refind_x64.efi, renamed for fallback boot)
    EFI/BOOT/REFIND.CONF                 (explicit menu — no auto-scan reliance)
    EFI/BOOT/STARTUP.NSH                 (OVMF EFI Shell auto-launch hint)
    EFI/REFIND/REFIND-X64.EFI            (refind_x64.efi under arch-named path)
    EFI/REFIND/REFIND.CONF               (copy for the installed path)
    /linux                               (d-i kernel, embedded in the FAT image)
    /initrd.gz                           (d-i initrd, embedded in the FAT image)

The kernel + initrd live INSIDE this FAT image. rEFInd loads them via its
own EFI_SIMPLE_FILE_SYSTEM_PROTOCOL on the running volume — no ISO 9660
read is needed at boot, and no rEFInd filesystem driver has to bind the
optical disc. The ISO 9660 filesystem driver is NOT shipped from this
ESP, and no drivers_x64/ subdirectory is created here (see the long-form
comment in build_esp_dir for the rationale).

The d-i kernel and initrd are REQUIRED inputs. There is no fallback to
the ISO 9660 filesystem: a missing kernel or initrd is a fatal error
(see main()). Earlier revisions of this script emitted a refind.conf
with three enabled menu entries pointing at /linux and /initrd.gz
whether or not those files were present, and the rEFInd ISO 9660 driver
that would have allowed a fallback was deliberately removed. Shipping
a config that points at files that do not exist would let rEFInd boot
into a "loader not found" dead-end at runtime instead of failing the
build, which is exactly the kind of latent bug we want to catch at
compose time.

The ESP is built with mtools (mformat + mcopy): a flat file image,
deterministically populated from the rEFInd .deb payload. We omit the
``-F 32`` flag so mformat selects FAT12 / FAT16 based on the image
size, matching what Debian's own working netboot ISO does for a
similar-size El Torito EFI image.

Output: <out_dir>/esp.img  + <out_dir>/receipt.json
"""
from __future__ import annotations

import argparse
import hashlib
import json
import os
import shutil
import subprocess

# mtools prompts on stdin when it dislikes the FAT geometry it probes.
# A non-interactive build has nobody to answer, so mmd / mformat / mcopy
# block forever -- observed 2026-09-26 on both arches, stuck at
# "[5/6] building rEFInd ESP" at 0%% CPU with mmd hung in poll().
# Set it in os.environ so every mtools subprocess inherits it.
os.environ.setdefault("MTOOLS_SKIP_CHECK", "1")
import sys
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parent.parent.parent


def _read_release_conf() -> dict:
    """Minimal KEY="value" reader for release.conf -- not a shell
    source (this script has no other shell dependency), just enough to
    pull the real product identity for the boot-menu info line."""
    path = REPO_ROOT / "release.conf"
    out = {}
    if not path.is_file():
        return out
    import re
    for m in re.finditer(r'^([A-Z_]+)="([^"]*)"', path.read_text(), re.MULTILINE):
        out[m.group(1)] = m.group(2)
    return out


def theme_enabled() -> bool:
    """Whether the Cygnus rEFInd theme is staged into the installer ESP.

    NCZ_REFIND_THEME is read from the environment because the ESP builder is
    invoked from build/build-installer-image.sh (and ad-hoc by hand); the
    Makefile/release.conf do not carry it. Default is ON for 26.10 (Cygnus is
    the release's visual identity). The `0` path restores the pre-theme ESP
    byte-for-byte: no themes/ tree is written and refind.conf is the exact
    pre-change text. Anything other than an explicit "0" (the documented off
    switch) leaves the theme on.
    """
    return os.environ.get("NCZ_REFIND_THEME", "1").strip() != "0"


def theme_source_dir() -> Path:
    """The tracked Cygnus theme directory (assets/refind/cygnus/).

    Not extracted from a .deb: the theme is repo art, so there is no
    per-arch or per-extract variant to resolve -- both arches read the same
    tree.
    """
    return REPO_ROOT / "assets" / "refind" / "cygnus"


BRAND_LIB = REPO_ROOT / "post-install" / "lib" / "ncz-brand.sh"


def server_edition() -> str:
    """The server edition name, read from post-install/lib/ncz-brand.sh (the one
    place that spells it; the installer dialogs, late.sh, 50-brand.sh and the
    installed rEFInd menu source the same file). Fails loudly when absent: a
    Magnetar Server boot menu must never fall back to the desktop codename."""
    import re

    if not BRAND_LIB.is_file():
        raise SystemExit(f"FATAL: {BRAND_LIB} is missing; it names the server edition")
    m = re.search(
        r'^NCZ_SERVER_EDITION="([^"]+)"$',
        BRAND_LIB.read_text(encoding="utf-8"),
        re.MULTILINE,
    )
    if not m:
        raise SystemExit(f"FATAL: no NCZ_SERVER_EDITION in {BRAND_LIB}")
    return m.group(1)


def image_variant() -> str:
    """NCZ_VARIANT of this image build (build/build-installer-image.sh exports it;
    unset = desktop, the historical default)."""
    v = os.environ.get("NCZ_VARIANT", "desktop").strip().lower() or "desktop"
    if v not in ("desktop", "server", "converged"):
        raise SystemExit(f"NCZ_VARIANT must be desktop, server or converged, got {v!r}")
    return v


def build_info_line(arch: str) -> str:
    """Real, dynamic 'what build is this' text for the installer's own
    boot menu -- product/version/codename from release.conf, the real
    kernel-line versions this ISO stages (from assets/kernel/<arch>-*/KVER,
    if present), and today's real date. Shown as a disabled (visible,
    non-bootable) rEFInd menu entry since rEFInd has no header/footer
    text area outside of banners. The arm64/QEMU ESP stays text-only (its
    d-i UI runs on the UART); the amd64 installer ESP is in graphics mode
    with an explicit GOP resolution -- see the REFIND_CONF_TEXT_* templates
    below for why."""
    import datetime
    rel = _read_release_conf()
    product = rel.get("NCZ_PRODUCT_NAME", "NCZ-OS")
    version = rel.get("NCZ_RELEASE_VERSION", "")
    codename = rel.get("NCZ_RELEASE_CODENAME", "")
    build_date = datetime.date.today().isoformat()

    kver_bits = []
    # The staged channel directory names are arch-specific. Unified 7.3
    # (2026-10-05) retired the edge channel on both arches: arm64
    # carries assets/kernel/mainline only, amd64 carries
    # assets/kernel/amd64-stable only. The old f"{arch}-{line}" form looked
    # for arm64-stable/arm64-edge, which never exist.
    if arch == "amd64":
        channels = (("stable", "amd64-stable"),)
    else:
        channels = (("mainline", "mainline"),)
    for label, dirname in channels:
        kver_path = REPO_ROOT / "assets" / "kernel" / dirname / "KVER"
        if kver_path.is_file():
            kver_bits.append(f"{label} {kver_path.read_text().strip()}")
    kver_text = " / ".join(kver_bits) if kver_bits else "kernel line unknown"

    ident = f"{product} {version} {codename}".strip()
    if image_variant() == "server":
        # Magnetar Server medium: "NCZ-OS 26.10 Magnetar Server" (the edition in
        # the codename's place, never the codename). Desktop keeps the line above.
        ident = f"{product} {version} {server_edition()}".strip()
    return f"{ident} -- built {build_date} -- {kver_text}"


def sanitize_build_id(build_id: str) -> str:
    """Return a token-safe build id (no whitespace, no double quote).

    The installer's early_command reads it back from /proc/cmdline with
    `case $t in ncz_rev=*)` and shows it in the boot banner; a value with a
    space or a quote would split the token or break the refind.conf options
    string, so both are stripped here.
    """
    return build_id.strip().replace(" ", "-").replace('"', "")


def options_with_build_id(options: str, build_id: str) -> str:
    """Append `ncz_rev=<build id>` to an installer kernel cmdline.

    2026-10-12 (unattended amd64 installer defect): the shipped amd64 image booted with
    no ncz_rev= on its installer cmdline, so preseed.cfg's
    ${NCZREV:-unknown} fell back to the literal "unknown" in the operator's
    boot banner. build/build-installer-image.sh now passes its BUILD_VERSION
    (e.g. 2026.10.12-07c0644) as --build-id, and every Install/Expert/Rescue
    entry carries it. When no id is supplied the token is omitted (a manual
    build-refind-esp.py run) rather than shipping a misleading empty value.
    """
    bid = sanitize_build_id(build_id)
    if not bid:
        # Normalise anyway: a caller-supplied options string with a trailing
        # space must never reach the EFI command line with a double space.
        return " ".join(options.split())
    return " ".join((options + " ncz_rev=" + bid).split())


def _git_build_id() -> str:
    """Fallback build id for a hand-run of this script: `<date>-<short sha>`.

    Production always passes --build-id from build/build-installer-image.sh
    (its BUILD_VERSION); this only keeps a manual run's banner meaningful.
    Returns "" when git is unavailable, in which case the ncz_rev token is
    omitted rather than shipped empty.
    """
    import datetime
    try:
        sha = subprocess.check_output(
            ["git", "-C", str(REPO_ROOT), "rev-parse", "--short", "HEAD"],
            text=True, stderr=subprocess.DEVNULL,
        ).strip()
    except Exception:
        return ""
    if not sha:
        return ""
    return f"{datetime.date.today().isoformat()}-{sha}"


def sha256_file(path: Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as f:
        for chunk in iter(lambda: f.read(1024 * 1024), b""):
            h.update(chunk)
    return h.hexdigest()


def find_refind_extract(arch: str) -> Path:
    """Locate the extracted rEFInd .deb payload.

    amd64 -> prototype/work/refind-ar/refind-extract/usr/share/refind/refind
    arm64 -> prototype/work/refind-arm-ar/refind-extract/usr/share/refind/refind
    """
    if arch == "amd64":
        base = REPO_ROOT / "prototype" / "work" / "refind-ar" / "refind-extract" / "usr" / "share" / "refind" / "refind"
    elif arch == "arm64":
        base = REPO_ROOT / "prototype" / "work" / "refind-arm-ar" / "refind-extract" / "usr" / "share" / "refind" / "refind"
    else:
        raise ValueError(f"unsupported arch: {arch}")
    if not base.is_dir():
        # The tracked runtime rEFInd tree is already the source of truth used
        # by post-install/70-bootloader.sh on both architectures.  Requiring a
        # developer's untracked prototype/work extraction made the nominal
        # arm64 path impossible on a clean checkout even though the required
        # binary, icons and artwork were all committed.
        tracked = REPO_ROOT / "assets" / "refind"
        efi = tracked / ("refind_x64.efi" if arch == "amd64" else "refind_aa64.efi")
        if efi.is_file() and (tracked / "icons").is_dir():
            return tracked
        raise FileNotFoundError(
            f"rEFInd extract not found at {base}, and tracked fallback {tracked} "
            f"does not contain {efi.name} plus icons/"
        )
    return base


# The installer carries no BRLTTY (patch-initrd-t2-kernel.py removes brltty-udeb
# from the d-i initrd; docs/ACCESSIBILITY.md). No installer entry may pass a
# cmdline token containing "brltty": brltty-udeb's startup hook S37brltty runs
# `grep -q brltty /proc/cmdline` and STARTS brltty (driver autodetect) when it
# matches, and its udev helper treats the same substring as "do not start". The
# former ncz_no_brltty=1 token therefore started brltty on every boot of the
# Install/Expert entries (observed on a MacBookPro16,1 with no braille or
# USB-serial device attached: S37brltty started brltty, the console was clamped
# to 80 columns and the framebuffer frontend was disabled). Checked below.
BRLTTY_CMDLINE_FORBIDDEN = "brltty"

# Match the old builder's unattended DI_OPTS for the normal Install entry.
# auto=true makes d-i take its unattended path and apply the preseed early.
# Since 2026-10-08 the Install entry does NOT pass preseed/file=: preseed.cfg
# is loaded exactly ONCE, by d-i's own S30initrd-preseed from the initrd root
# (/preseed.cfg, baked by patch-initrd-t2-kernel.py). The old media fetch at
# /cdrom/ncz-payload/preseed.cfg made the file-preseed udeb load the same file
# a second time and re-run preseed/early_command; that duplicate cost 2 to
# 13.5 s before the first dialog and reset the NIC pick and hostname the first
# run had chosen. The preseed early_command still mounts the raw-GPT ext4 data
# partition at /cdrom before cdrom-detect, and the medium's apt/udeb pool is
# unchanged. The locale/keyboard component window file-preseed used to reopen
# is restored by the baked S61ncz-preseed-reenable startup hook. Expert remains
# the human/on-screen path (the old DI_OPTS_GFX): it deliberately omits
# auto=true because d-i's single-console preseeding path can select a firmware
# UART and make the installer disappear from the local display. Rescue is not
# an automatic/preseeded install either.
_PC_INSTALL_OPTIONS = " ".join((
    "auto=true priority=critical",
    "ipv6.disable=1 interface=auto",
    "netcfg/dhcp_timeout=120",
    "locale=en_US.UTF-8",
    "keyboard-configuration/layoutcode=us",
    "DEBIAN_FRONTEND=newt",
    "quiet loglevel=3",
    "vt.global_cursor_default=0 consoleblank=0 console=tty0",
))
_PC_EXPERT_OPTIONS = " ".join((
    "priority=low ipv6.disable=1 interface=auto",
    "netcfg/dhcp_timeout=120",
    "DEBIAN_FRONTEND=newt",
    "loglevel=4",
    "vt.global_cursor_default=0 consoleblank=0 console=tty0",
))
_PC_RESCUE_OPTIONS = (
    "rescue/enable=true ipv6.disable=1 interface=auto netcfg/dhcp_timeout=120 "
    "DEBIAN_FRONTEND=newt console=ttyS0,115200n8 console=tty0"
)

# amd64 only: nouveau.runpm=0 on every installer entry. On 7.3-rc5+ the
# installer kernel binds nouveau to Turing/Ampere dGPUs with no GSP-RM
# firmware; its runtime suspend then oopses in nvkm_gsp_gcx_ready() (NULL
# gsp->rm), the GPU stays in runtime_status "suspending", and any PCI config
# read blocks forever -- measured 2026-10-06 on the ASUS GU502LV test laptop (RTX
# 2060 Mobile 10de:1f15), where `lspci` in post-install/54-gpu-accel.sh hung
# the install for 30+ minutes. Upstream fix: 4d0e27041185 (drm-misc-fixes).
# Appended after the shared strings so the arm64 entries, which are derived
# from the shared strings below, never carry it.
AMD64_NOUVEAU_OPTIONS = "nouveau.runpm=0"
# amd64 Install/Expert only: nomodeset (2026-10-11). d-i is a text installer, so
# keep it on the firmware framebuffer instead of letting i915/amdgpu/nouveau
# modeset: on the HP OmniDesk test desktop (Arrow Lake i915 7d67, 4K HDMI) the installer ran
# without i915/mtl_dmc.bin, wedged the GT, and drew its dialogs in only the left
# third of the panel. The installed system is unaffected (its entries come from
# the refresh scripts, not from here). Rescue keeps full modeset for diagnosis.
AMD64_DI_DISPLAY_OPTIONS = "nomodeset"
AMD64_INSTALL_OPTIONS = (
    f"{_PC_INSTALL_OPTIONS} {AMD64_NOUVEAU_OPTIONS} {AMD64_DI_DISPLAY_OPTIONS}"
)
AMD64_EXPERT_OPTIONS = (
    f"{_PC_EXPERT_OPTIONS} {AMD64_NOUVEAU_OPTIONS} {AMD64_DI_DISPLAY_OPTIONS}"
)
AMD64_RESCUE_OPTIONS = f"{_PC_RESCUE_OPTIONS} {AMD64_NOUVEAU_OPTIONS}"

# The on-screen arm64 entries offer NO serial console at all.  Root-caused
# live on real O6N hardware via SSH into a broken boot (see the commit
# message): reopen-console enters its single-console preseeding path because
# "interface=auto" matches its own grep -qw auto /proc/cmdline test -- removing
# auto=true does NOT disable it -- and in that path it picks the console
# carrying the kernel C (CON_CONSDEV) flag.  On Sky1 the PL011 registers at
# ~0.9s, after tty0 at ~0.0001s, and the later registration takes CON_CONSDEV,
# so console= ORDER cannot change the outcome.  reopen-console then writes a
# single inittab entry for that UART and d-i never appears on the monitor.
# Offering no serial here leaves no device carrying C, so reopen-console falls
# through to its [ -c /dev/tty1 ] fallback and picks tty1 -- the screen.
# This is exactly why the pre-rEFInd GRUB ISOs worked: they named ttyAMA2,
# which does not exist on O6N, so no serial console ever registered.
# Serial tracing remains available on the Rescue entry and via diag-console.
#
# 2026-10-06 (serial diagnostics without a serial console=): the requirement
# was kernel output and a root shell on ttyAMA0 during the on-screen install.
# Re-adding console=ttyAMA0,115200 here is NOT the way to get it: both orders
# were tried on real O6N hardware and both moved d-i onto the UART --
# 0871d09f/65c91e3e had 'console=ttyAMA0,115200 console=tty0' (tty0 LAST) and
# 91060aca found /etc/inittab carrying 'ttyAMA0::respawn:/sbin/debian-installer'
# with the monitor blank; 91060aca's reverse order was disproven by 4f262f4c
# above.  preseed/diag-console.sh therefore provides the serial side itself,
# independent of /dev/console: it replays and follows /dev/kmsg onto ttyAMA0
# (every log level, from boot, so 'quiet loglevel=3' does not hide anything)
# and runs a busybox getty there, and only when reopen-console did not give
# the UART to d-i.  No earlycon either: without keep_bootcon the earlycon
# console is dropped when tty0 registers at ~0.0001s, so it would add nothing,
# and with keep_bootcon it is an unproven change to the O6N boot path (its
# UART is the ARMH0011 SBSA device; no SPCR line appears in the captured logs).
#
# sky1_pcie_native=off pcie_pnp_en (2026-10-06, O6N r199 on 7.3.0-rc6-sky1-ncz,
# serial capture saved from the HP OmniDesk test desktop): only sky1-pcie-cix.1 (NVMe, bus 90)
# probed.  All twelve ACPI PRP0001 fixed regulators fail at ~0.2386s ("probe
# with driver reg-fixed-voltage failed with error -12") because the 7.3 port
# dropped CIX patch 0028 "regulator: add acpi support", so
# reg_fixed_voltage_probe() returns -ENOMEM (fixed.c: if (!config) return
# -ENOMEM).  The native Sky1 PCIe devices then wait on them forever: "platform
# sky1-pcie-cix.2.auto: deferred probe pending: platform: supplier PRP0001:11
# not ready" (cix.3: PRP0001:10), so neither controller carrying the RTL8125
# NICs probes and d-i sees only lo.  fw_devlink=permissive would not help: the
# links are explicit device_link_add() calls from the Sky1 ACPI resource
# lookup, which the supplier check honours regardless of fw_devlink.  The real
# fix is a kernel rebuild (meta-cix fix/sky1-pcie-reg-fixed-defer-20261006).
# Until then the installer uses the installed system's own PCIe mode
# from ncz-boot-refresh. With sky1_pcie_native=off the
# native Sky1 PCIe platform devices are not created, so the firmware-created
# links have nothing to hold back and the standard ACPI PCIe host path takes
# over.  EXPERIMENT, unproven on 7.3.0-rc6 metal: confirm on the O6N.
SKY1_PCIE_ACPI_MODE = "sky1_pcie_native=off pcie_pnp_en"
SKY1_GFX_OPTIONS = (
    "console=tty0 efi=noruntime acpi=force "
    "arm-smmu-v3.disable_bypass=0 audit_backlog_limit=8192 clk_ignore_unused "
    "panic=30 nmi_watchdog=0 " + SKY1_PCIE_ACPI_MODE + " "
    "module_blacklist=typec_rts5453,rts5453,linlon_dp,trilin_dpsub"
)
# linlon_dp / trilin_dpsub are the Sky1 display-controller DRM drivers. The installer
# kernel has no simpledrm (CONFIG_DRM_SIMPLEDRM is not set) and draws on the firmware
# framebuffer (CONFIG_FB_EFI=y). Loading these modules mid-install (udev coldplug of the
# ACPI device CIXH50C0, or hw-detect after anna adds components) makes DRM take the
# display away from efifb: the panel is re-modeset and fbcon re-attaches, i.e. the screen
# goes blank and d-i is redrawn. The installer needs no accelerated display, so keep the
# firmware framebuffer for the whole install; the installed system's own boot entries
# (70-bootloader.sh) are unaffected and load them normally.
ARM64_INSTALL_OPTIONS = _PC_INSTALL_OPTIONS.rsplit(" console=tty0", 1)[0] + " " + SKY1_GFX_OPTIONS
ARM64_EXPERT_OPTIONS = _PC_EXPERT_OPTIONS.rsplit(" console=tty0", 1)[0] + " " + SKY1_GFX_OPTIONS
ARM64_RESCUE_OPTIONS = (
    "rescue/enable=true ipv6.disable=1 interface=auto netcfg/dhcp_timeout=120 "
    "DEBIAN_FRONTEND=newt consoleblank=0 console=tty0 console=ttyAMA0,115200 "
    "efi=noruntime acpi=force arm-smmu-v3.disable_bypass=0 "
    "audit_backlog_limit=8192 clk_ignore_unused keep_bootcon panic=30 "
    "nmi_watchdog=0 " + SKY1_PCIE_ACPI_MODE + " module_blacklist=typec_rts5453,rts5453"
)


REFIND_CONF_TEXT_TEMPLATE = """\
#
# refind.conf -- generated by build/iso/build-refind-esp.py
#
# Every entry is explicit; we do NOT rely on rEFInd's auto-scan because
# auto-scan would have rEFInd enumerate ISO 9660 contents, and on this
# image rEFInd has no ISO 9660 driver loaded (see build_esp_dir() for
# why). The loader/initrd paths below point at files INSIDE THIS FAT
# ESP IMAGE -- not at the ISO 9660 filesystem.
#
# Why no rEFInd filesystem driver is shipped from the El Torito ESP:
#
# On the real OVMF/qemu boot chain used to qualify this layout, loading
# the rEFInd ISO 9660 driver from the FAT El Torito boot image
# reproducibly caused a "Load Error while (re)opening our installation
# volume" failure at boot, dropping the operator to the EFI Internal
# Shell without ever reaching the kernel. The reproducible observation
# is the failure mode with the ISO 9660 driver specifically; we have
# not independently verified any other rEFInd filesystem driver (ext4,
# XFS, NTFS, HFS+, ...) on this image, so we do not claim that
# "BlockIo-claiming drivers in general" cause the failure -- just that
# the ISO 9660 driver did, and we did not test the others. The
# mitigation we observed to work on real OVMF is the same either way:
# do not ship any driver from this ESP, and put the kernel + initrd
# inside the FAT image so rEFInd reads them via its own SFS handle.
# rEFInd can still auto-load drivers from a drivers_x64/ directory
# under EFI/REFIND/ at install time on real hardware; we simply do not
# ship that directory here.
#
# timeout 3: 3s before default boot (graphical install) if no key press.
# scanfor manual: ignore auto-scanned disks; use only the explicit entries.
# textonly: keep output compatible with serial consoles and QEMU's default
#           headless mode -- graphical banners add boot time we don't need.
#

timeout 3
textonly
scanfor manual

menuentry "{info_line}" {{
    disabled
}}

menuentry "NCZ-OS Installer -- Install" {{
    loader /linux
    initrd /initrd.gz
    icon {icon}
    options "{install_options}"
}}

menuentry "NCZ-OS Installer -- Install (expert)" {{
    loader /linux
    initrd /initrd.gz
    icon {icon}
    options "{expert_options}"
}}

menuentry "NCZ-OS Installer -- Rescue mode" {{
    loader /linux
    initrd /initrd.gz
    icon {icon}
    options "{rescue_options}"
}}

menuentry "NCZ-OS Installer -- Reinstall (preserve installed system)" {{
    disabled
}}
{theme_include}"""


# arm64 netboot: same layout as amd64, EXCEPT the serial console. Sky1
# real hardware (O6N) exposes its debug UART as ttyAMA0 (PL011), not the
# 8250-style ttyS0 that amd64/T2 hardware uses -- confirmed both by the
# ncz-boot-refresh package and by a
# real O6N boot test on 2026-09-25: REFIND_CONF_TEXT_ARM64_TEMPLATE used to
# be a bare alias of the amd64 template (console=ttyS0,115200n8), so ttyS0
# never bound as a console on real Sky1 hardware -- the kernel booted fine
# (confirmed live on the local/HDMI console: real xHCI/PCIe/Sky1 hardware
# enumeration, netconsole started) but every byte of it silently went only
# to tty0, since ttyS0 doesn't exist on this board. The serial capture
# looked exactly like a hang/wedge until the local display was checked.
REFIND_CONF_TEXT_ARM64_TEMPLATE = REFIND_CONF_TEXT_TEMPLATE


# amd64 full-netinst: same layout as amd64 netboot. The d-i kernel and
# initrd surface at /linux and /initrd.gz in the ESP either way.
REFIND_CONF_TEXT_AMD64_FULL_TEMPLATE = REFIND_CONF_TEXT_TEMPLATE


# ---------------------------------------------------------------------------
# amd64 installer ESP: GRAPHICS mode, firmware-chosen GOP mode (`resolution max`).
#
# 2026-10-11 (HP OmniDesk d-i video regression). The amd64 installer ESP is
# PC-only: its Install/Expert entries use console=tty0 with NO serial
# console, so the rEFInd UI never has to be serial-friendly here (the arm64
# ESP keeps the text-only template above because its d-i UI runs on the
# UART). With the old shared `textonly` config rEFInd never called GOP
# SetMode and drew through the firmware's ConOut; the d-i kernel's efifb then
# inherited whatever mode the HP/Insyde firmware happened to leave programmed
# for the 4K HDMI sink -- a value that varies boot to boot. On the HP OmniDesk
# (Arrow Lake i915 8086:7d67, ViewSonic VP2488-4K, HDMI) that left BOTH
# rEFInd and d-i painting only the left third of the panel (a GOP-stride vs
# efifb-linelength mismatch). It is a firmware/rEFInd-level defect, not a
# kernel/i915 one -- it shows on the initial rEFInd screen.
#
# 2026-10-12 (T2 Mac unattended-install pause). The first HP OmniDesk fix pinned
# `resolution 1920 1080`. On BOTH T2 MacBooks the firmware GOP exposes exactly
# ONE mode (3584x2240), so `egSetScreenSize()` could not find the requested
# mode and fell into its unconditional failure branch:
#   "Error setting graphics mode 1920 x 1080; using default mode!
#    Available modes are: Mode 0: 3584 x 2240"
# followed by `PauseForKey()` -- a mandatory key press that breaks unattended
# installs. There is NO rEFInd 0.14.1 config option to suppress that pause:
# `libeg/screen.c egSetScreenSize()` calls `PauseForKey()` directly and no
# `log_level`/`hideui`/`scan_delay`/`timeout` setting reaches it. A fixed
# `W H` pair is therefore not acceptable -- not even "the HP OmniDesk mode", since
# the firmware GOP's mode list is itself sink/EDID-dependent (on the HP OmniDesk
# 2026-10-12 the GOP listed only up to 1024x768, so `resolution 1920 1080`
# would have paused there too).
#
# Fix: `resolution max`. rEFInd resolves "max" by QueryMode()-ing the modes the
# firmware actually exposes, then SetMode()-ing the largest of them
# (`libeg/screen.c egSetMaxResolution()`). That mode is guaranteed to exist, so
# egSetScreenSize() can never fall into the error/pause branch -- on a T2 Mac
# (single 3584x2240 mode) it selects that one mode; on a PC it selects the
# largest mode the firmware GOP reports. It still explicitly programs a real
# GOP mode before the kernel, which is what keeps the d-i framebuffer stride-
# consistent (the HP OmniDesk left-third fix). ncz-boot-refresh and
# docs/REFIND-THEME.md, which already use `resolution max` and explicitly
# reject pinning a resolution.
#
#   * use_graphics_for linux,grub -- keep the graphics GOP mode across the
#     handoff to the EFI-stub d-i kernel; otherwise rEFInd clears the screen
#     for its own boot-info display and the kernel can inherit a reset mode.
#   * icons/ MUST be shipped next to refind.conf: rEFInd prints "Icons
#     directory doesn't exist; setting textonly = TRUE!" and silently forces
#     text mode when it cannot find an icons directory, so deleting the
#     `textonly` line alone changes nothing. build_esp_dir() copies the
#     tracked assets/refind/icons tree into EFI/BOOT/icons and
#     EFI/REFIND/icons for amd64.
# ---------------------------------------------------------------------------
REFIND_CONF_TEXT_AMD64_GRAPHICS_TEMPLATE = """\
#
# refind.conf -- generated by build/iso/build-refind-esp.py
#
# Every entry is explicit; we do NOT rely on rEFInd's auto-scan because
# auto-scan would have rEFInd enumerate ISO 9660 contents, and on this
# image rEFInd has no ISO 9660 driver loaded (see build_esp_dir() for
# why). The loader/initrd paths below point at files INSIDE THIS FAT
# ESP IMAGE -- not at the ISO 9660 filesystem.
#
# timeout 3: 3s before default boot (Install) if no key press.
# scanfor manual: ignore auto-scanned disks; use only the explicit entries.
# use_graphics_for linux,grub: keep the graphics GOP mode across handoff to
#   the EFI-stub d-i kernel so efifb inherits the mode set here.
# resolution max: rEFInd QueryMode()s the firmware GOP and SetMode()s the
#   largest mode it reports. That mode always exists, so rEFInd can NEVER
#   print "Error setting graphics mode ... Hit any key to continue" and PAUSE
#   -- the T2 Mac defect with a pinned `resolution 1920 1080`. Do NOT pin a
#   `resolution W H` pair: a firmware whose GOP lacks that exact mode (a T2
#   Mac exposes only 3584x2240) fails the SetMode and pauses for a key,
#   breaking unattended installs. Do NOT use a single mode number (firmware-
#   specific index, same failure) or omit `resolution` (rEFInd then never
#   calls SetMode; the kernel inherits the firmware's boot-default mode, the
#   HP OmniDesk left-third bug). Do NOT add `textonly` here either -- same
#   inherited-mode problem. The icons/ tree next to this file is required:
#   without it rEFInd silently forces text mode ("Icons directory doesn't
#   exist; setting textonly = TRUE!").
#

timeout 3
use_graphics_for linux,grub
resolution max
scanfor manual

menuentry "{info_line}" {{
    disabled
}}

menuentry "NCZ-OS Installer -- Install" {{
    loader /linux
    initrd /initrd.gz
    icon {icon}
    options "{install_options}"
}}

menuentry "NCZ-OS Installer -- Install (expert)" {{
    loader /linux
    initrd /initrd.gz
    icon {icon}
    options "{expert_options}"
}}

menuentry "NCZ-OS Installer -- Rescue mode" {{
    loader /linux
    initrd /initrd.gz
    icon {icon}
    options "{rescue_options}"
}}

menuentry "NCZ-OS Installer -- Reinstall (preserve installed system)" {{
    disabled
}}
{theme_include}"""


def theme_include_block(enabled: bool) -> str:
    """Text substituted for ``{theme_include}`` at the end of every template.

    Disabled -> "" (the templates end with the Reinstall entry and a newline,
    exactly as before the theme existed, so NCZ_REFIND_THEME=0 is
    byte-identical output). Enabled -> the tracked refind.conf.snippet
    verbatim (a leading blank line plus the `include themes/cygnus/theme.conf`
    line), appended after the menu so rEFInd's last-wins parsing lets the
    theme's banner/banner_scale override anything generated above.

    The snippet is READ, not restated: assets/refind/cygnus/refind.conf.snippet
    is the one place the include line is spelled, shared with the installed-
    system refresh scripts' documented contract, and a missing or unreadable
    snippet is a fatal error rather than a silently unbranded ESP.
    """
    if not enabled:
        return ""
    snippet = theme_source_dir() / "refind.conf.snippet"
    if not snippet.is_file():
        raise FileNotFoundError(
            f"NCZ_REFIND_THEME is on but the theme snippet is missing: {snippet}"
        )
    text = snippet.read_text()
    if "include themes/cygnus/theme.conf" not in text:
        raise ValueError(
            f"{snippet} does not include themes/cygnus/theme.conf; the theme "
            f"would be staged but never loaded"
        )
    # The templates supply the newline before this block; the snippet carries
    # its own leading blank line, so it is appended as-is.
    return text if text.endswith("\n") else text + "\n"


# Files rEFInd's theme needs at runtime, relative to assets/refind/cygnus/.
# banner_scale fillscreen is WHY there is exactly one background (see
# theme.conf and docs/REFIND-THEME.md): rEFInd stretches it to whatever GOP
# mode `resolution max` selected, so a missing background would break the
# theme's whole design premise, not just its looks.
THEME_REQUIRED_FILES = (
    "theme.conf",
    "background-1920x1080.png",
    "selection_big.png",
    "selection_small.png",
    "os_ncz.png",
    "refind.conf.snippet",
)


# Where the theme lands inside the ESP, relative to each SelfDir. rEFInd
# resolves `banner`, `selection_big`/`selection_small` and `include` paths
# relative to its own directory (SelfDir), exactly like refind.conf itself,
# so the themes/cygnus/ tree MUST be written next to refind.conf at BOTH
# SelfDir candidates -- EFI/BOOT/ for the El Torito fallback launch and
# EFI/REFIND/ for the installed path.
THEME_ESP_DIR = Path("themes") / "cygnus"


# The branded entry icon every installer menuentry names. rEFInd's `icon` is
# resolved from the rEFInd install directory (SelfDir) unless the value starts
# with a slash, in which case it is absolute from the ESP root
# (docs/refind/configfile.html, the `icon` keyword; refind/main.c
# TokenizePath()). The absolute form is what this layout needs: the same
# refind.conf is written under BOTH SelfDir candidates (EFI/BOOT/ and
# EFI/REFIND/) but the theme -- and so os_ncz.png -- is only staged under
# EFI/BOOT/, so the relative "themes/cygnus/os_ncz.png" would resolve under
# EFI/REFIND/ to a file that does not exist and rEFInd would fall back to
# guessing the stock OS icon. The icon lives inside the theme tree, the same
# place the installed-system refresh keeps it (ncz-boot-refresh), so there is
# exactly one branded icon file on the ESP.
ENTRY_ICON = "/EFI/BOOT/" + THEME_ESP_DIR.as_posix() + "/os_ncz.png"


def entry_icon() -> str:
    """The `icon` value for the installer entries; fails closed when the
    tracked art is gone, so a build can never emit a refind.conf that names a
    file the ESP will not carry."""
    source = theme_source_dir() / "os_ncz.png"
    if not source.is_file():
        raise FileNotFoundError(
            f"installer entries need the branded rEFInd icon; missing: {source}"
        )
    return ENTRY_ICON


# OVMF's startup.nsh. When the firmware boots the EFI Internal Shell from
# the OVMF volume, it auto-runs startup.nsh if found on the boot device.
# We put one in EFI/BOOT/ so OVMF reads it and launches rEFInd. This
# also makes the image qualify under a stricter firmware that does not
# present "EFI Internal Shell" as the default — rEFInd's own loader will
# take over once it runs.
STARTUP_NSH = """\\
@echo -off
\\EFI\\BOOT\\bootx64.efi
\\EFI\\BOOT\\bootaa64.efi
"""


def assert_no_brltty_options(conf_text: str) -> None:
    """Refuse a refind.conf whose boot options name brltty (see
    BRLTTY_CMDLINE_FORBIDDEN): the substring alone starts brltty in d-i."""
    for line in conf_text.splitlines():
        stripped = line.strip()
        if stripped.startswith("options") and BRLTTY_CMDLINE_FORBIDDEN in stripped.lower():
            raise ValueError(
                f"refind.conf boot options contain {BRLTTY_CMDLINE_FORBIDDEN!r}, "
                f"which makes d-i start brltty: {stripped}"
            )


def build_esp_dir(esp_root: Path, refind_src: Path, arch: str,
                   d_i_kernel: Path, d_i_initrd: Path, info_line: str,
                   build_id: str = "", theme: bool | None = None) -> dict:
    """Materialize the EFI/ tree inside esp_root/, with the d-i kernel +
    initrd embedded at the FAT image root (/linux, /initrd.gz). The kernel
    and initrd are REQUIRED: we never want a refind.conf pointing at files
    that don't exist (the prior fallback-to-ISO9660 story is gone; this
    ESP no longer ships a filesystem driver, so a missing /linux or
    /initrd.gz would surface as a silent boot failure at runtime).

    `theme` stages the Cygnus rEFInd theme (see theme_enabled()); None means
    decide from NCZ_REFIND_THEME, and it applies to BOTH arches -- the arm64
    installer ESP is exactly the case that was left unbranded before.

    Returns a dict of file inventory (relative paths) for the receipt.
    """
    if theme is None:
        theme = theme_enabled()
    if not d_i_kernel.is_file():
        raise FileNotFoundError(
            f"required d-i kernel is missing or not a file: {d_i_kernel}"
        )
    if not d_i_initrd.is_file():
        raise FileNotFoundError(
            f"required d-i initrd is missing or not a file: {d_i_initrd}"
        )

    if esp_root.exists():
        shutil.rmtree(esp_root)
    esp_root.mkdir(parents=True)

    if arch == "amd64":
        efi_arch = "x64"
        # rEFInd binary name. Use the same lower-case name as upstream's
        # refind-cd-<ver>.iso: ``bootx64.efi``. EFI specifies case-insensitive
        # matching but matching upstream removes one class of edge cases with
        # strict firmwares and matches what an operator already expects.
        boot_loader = "bootx64.efi"
        refind_loader = "refind_x64.efi"
        # Graphics mode + an explicit lower-common-denominator GOP mode. See
        # REFIND_CONF_TEXT_AMD64_GRAPHICS_TEMPLATE for the HP OmniDesk rationale.
        conf_text = REFIND_CONF_TEXT_AMD64_GRAPHICS_TEMPLATE.format(
            info_line=info_line,
            icon=entry_icon(),
            theme_include=theme_include_block(theme),
            install_options=options_with_build_id(AMD64_INSTALL_OPTIONS, build_id),
            expert_options=options_with_build_id(AMD64_EXPERT_OPTIONS, build_id),
            rescue_options=options_with_build_id(AMD64_RESCUE_OPTIONS, build_id),
        )
        conf_basename = "refind.conf"
    else:  # arm64
        efi_arch = "aa64"
        boot_loader = "bootaa64.efi"
        refind_loader = "refind_aa64.efi"
        conf_text = REFIND_CONF_TEXT_ARM64_TEMPLATE.format(
            info_line=info_line,
            icon=entry_icon(),
            theme_include=theme_include_block(theme),
            install_options=options_with_build_id(ARM64_INSTALL_OPTIONS, build_id),
            expert_options=options_with_build_id(ARM64_EXPERT_OPTIONS, build_id),
            rescue_options=options_with_build_id(ARM64_RESCUE_OPTIONS, build_id),
        )
        conf_basename = "refind.conf"
    assert_no_brltty_options(conf_text)

    # Locate source files in the extracted .deb
    refind_efi_src = refind_src / f"refind_{efi_arch}.efi"

    if not refind_efi_src.is_file():
        raise FileNotFoundError(f"missing rEFInd EFI binary: {refind_efi_src}")

    boot_dir = esp_root / "EFI" / "BOOT"
    boot_dir.mkdir(parents=True)
    shutil.copy2(str(refind_efi_src), str(boot_dir / boot_loader))

    # Place refind's arch-named binary under EFI/REFIND/ for tools that
    # look there (e.g. `refind-install`, recovery flows).
    refind_dir = esp_root / "EFI" / "REFIND"
    refind_dir.mkdir()
    shutil.copy2(str(refind_efi_src), str(refind_dir / refind_loader))

    # Why we do NOT install a drivers_x64/ (or drivers_aa64/) subdirectory
    # in this El Torito boot layout:
    #
    # On the real OVMF/qemu boot chain used to qualify this layout, the
    # rEFInd ISO 9660 driver reproducibly caused a "Load Error while
    # (re)opening our installation volume" failure at boot, dropping the
    # operator to the EFI Internal Shell without ever reaching the
    # kernel. The reproducible observation is the failure mode with the
    # ISO 9660 driver specifically; we did not test other rEFInd
    # filesystem drivers (ext4, XFS, NTFS, HFS+, ...) so we do not
    # generalize the failure to "any BlockIo-claiming driver". The
    # mitigation that we observed to work on real OVMF is to not ship
    # any driver from this ESP and put the kernel + initrd inside the
    # FAT image so rEFInd reads them via its own
    # EFI_SIMPLE_FILE_SYSTEM_PROTOCOL. rEFInd can still auto-load
    # drivers from a drivers_x64/ directory under EFI/REFIND/ at install
    # time on real hardware; we simply do not ship that directory here.

    # Place refind.conf NEXT TO the running binary. rEFInd's
    # CONFIG_FILE_NAME ("refind.conf", case-insensitive on FAT) is
    # resolved relative to SelfDir -- the directory containing the
    # current rEFInd binary. When launched as EFI/BOOT/BOOTX64.EFI
    # (the El Torito fallback boot path), SelfDir is EFI/BOOT/. Putting
    # refind.conf only at EFI/REFIND/REFIND.CONF (the install path) is
    # incorrect for the El Torito boot and produces the message
    # "Configuration file 'refind.conf' missing!" at startup, followed
    # by rEFInd continuing with only its built-in tools menu. We write
    # the file at BOTH EFI/BOOT/ (correct for the fallback boot) AND
    # EFI/REFIND/ (correct for the installed path) so the same image
    # works in both contexts.
    (boot_dir / conf_basename).write_text(conf_text)
    (refind_dir / conf_basename.upper()).write_text(conf_text)

    # Cygnus theme (NCZ_REFIND_THEME, default on for 26.10). Same two SelfDir
    # candidates as refind.conf and icons/: rEFInd resolves the `include`,
    # `banner` and `selection_*` paths in theme.conf relative to the running
    # binary's directory, so a themes/cygnus/ tree at only one of the two
    # paths leaves the other launch unbranded (the El Torito fallback launch
    # uses EFI/BOOT/, the installed path uses EFI/REFIND/). The theme is
    # staged for arm64 as well as amd64: MINOR-004's defect was the amd64
    # installer ESP booting stock rEFInd, and the arm64 ESP reads the same
    # config on the same rEFInd with the same themes/ loading rules.
    if theme:
        theme_src = theme_source_dir()
        missing = [n for n in THEME_REQUIRED_FILES if not (theme_src / n).is_file()]
        if missing:
            raise FileNotFoundError(
                f"NCZ_REFIND_THEME is on but {theme_src} is incomplete; missing: "
                + ", ".join(missing)
            )
        for dest in (boot_dir / THEME_ESP_DIR, refind_dir / THEME_ESP_DIR):
            if dest.exists():
                shutil.rmtree(dest)
            dest.parent.mkdir(parents=True, exist_ok=True)
            shutil.copytree(str(theme_src), str(dest))
            # Fail closed if the copy did not land: without the icon file the
            # generated entries would name a path that is not on the ESP, and
            # rEFInd would fall back to the stock penguin.
            if not (dest / "os_ncz.png").is_file():
                raise FileNotFoundError(
                    f"the branded rEFInd icon was not copied into {dest}; "
                    "refusing to ship a refind.conf that names a missing file"
                )
    else:
        # The entries name the branded icon (ENTRY_ICON) in BOTH theme modes,
        # so with the theme tree off only that one file is staged -- at exactly
        # the path the `icon` lines resolve to. A refind.conf that names a file
        # the ESP does not carry would silently fall back to the stock penguin,
        # which is the defect this stage exists to prevent.
        icon_src = theme_source_dir() / "os_ncz.png"
        if not icon_src.is_file():
            raise FileNotFoundError(
                f"installer entries need the branded rEFInd icon; missing: {icon_src}"
            )
        icon_dest_dir = boot_dir / THEME_ESP_DIR
        icon_dest_dir.mkdir(parents=True, exist_ok=True)
        shutil.copy2(str(icon_src), str(icon_dest_dir / "os_ncz.png"))

    if arch == "amd64":
        # rEFInd silently forces text-only mode when it cannot find an icons
        # directory next to its binary ("Icons directory doesn't exist; setting
        # textonly = TRUE!"), which would make the graphics config above inert.
        # Ship the icons at both SelfDir candidates.
        icons_src = refind_src / "icons"
        if not (icons_src / "boot_linux.png").is_file():
            icons_src = REPO_ROOT / "assets" / "refind" / "icons"
        if not (icons_src / "boot_linux.png").is_file():
            raise FileNotFoundError(
                "amd64 installer ESP needs the rEFInd icons/ tree (rEFInd falls "
                "back to text-only without it); looked under "
                f"{refind_src / 'icons'} and "
                f"{REPO_ROOT / 'assets' / 'refind' / 'icons'}"
            )
        for dest in (boot_dir / "icons", refind_dir / "icons"):
            if dest.exists():
                shutil.rmtree(dest)
            shutil.copytree(str(icons_src), str(dest))

    # Place startup.nsh in EFI/BOOT so OVMF's "EFI Internal Shell" launches
    # rEFInd on first boot (a strict firmware without rEFInd written into
    # NVRAM boot entries needs an explicit launch).
    (boot_dir / "startup.nsh").write_text(STARTUP_NSH)

    # Place d-i payload (kernel + initrd) at the FAT image root. Loaded
    # via rEFInd's own EFI Simple File System protocol on the running
    # volume; no filesystem driver involved.
    shutil.copy2(str(d_i_kernel), str(esp_root / "linux"))
    shutil.copy2(str(d_i_initrd), str(esp_root / "initrd.gz"))
    payload_files = ["linux", "initrd.gz"]

    # mcopy copies modes 0644 by default but we chmod anyway for determinism.
    for root, dirs, files in os.walk(esp_root):
        for d in dirs:
            os.chmod(Path(root) / d, 0o755)
        for f in files:
            os.chmod(Path(root) / f, 0o644)

    inventory = sorted(
        str(p.relative_to(esp_root)) for p in esp_root.rglob("*") if p.is_file()
    )
    return {"inventory": inventory, "d_i_payload_files": payload_files}


def _required_esp_mib(esp_root: Path, requested_mib: int) -> int:
    """Grow the ESP so its contents fit, treating requested_mib as a floor.

    The size was a fixed --size-mib from the caller. When the amd64 d-i
    initrd reached 246.9 MiB the 256 MiB image overflowed and mcopy failed
    with "Disk full" (2026-09-26). A larger constant only defers that.

    FAT needs room past the payload for reserved sectors, both FAT copies
    and per-file cluster slack, and mformat picks the cluster size from the
    image size. 15% plus an 8 MiB floor covers that at the sizes we ship.
    """
    total = sum(f.stat().st_size for f in esp_root.rglob("*") if f.is_file())
    # mformat only knows FAT12/FAT16/FAT32, and 1 MiB (the smallest image it
    # will format usefully) is the floor. 15% + 8 MiB covers reserved
    # sectors, both FAT copies and per-file cluster slack. Content-sized by
    # default (requested_mib == 0) so the ESP is kernel + initrd + rEFInd and
    # nothing else -- see docs/MAGNETAR-SERVER-VARIANT.md.
    needed_bytes = int(total * 1.15) + 8 * 1024 * 1024
    needed_mib = -(-needed_bytes // (1024 * 1024))  # ceil
    return max(requested_mib, needed_mib, 1)


def make_fat_image_mtools(esp_root: Path, out_img: Path, size_mib: int = 4) -> dict:
    """Build a FAT image using mtools (mformat + mcopy). mtools is the
    portable, deterministic path: it writes a flat file directly and supports
    8.3 only (which is fine for our small file set).

    FAT type selection: we deliberately do NOT pass ``-F 32`` to mformat.
    With ``-F 32`` mformat forces FAT32, but FAT32's spec minimum size is
    ~32 MiB and a 4 MiB ``-F 32`` image was observed to fail to enumerate
    any bootable entry on real OVMF (BdsDxe "failed to load Boot0002 ...
    Not Found"). Without ``-F``, mformat picks FAT12 / FAT16 / FAT32
    based on the image size and matches what Debian's own working netboot
    ISO does for a similar-size El Torito EFI image (``file(1)`` reports
    ``FAT (12 bit)`` on their /boot/grub/efi.img).

    The ``-i`` option is required on macOS (and accepted everywhere) to
    point mtools at a flat image file instead of a drive letter."""
    mformat = shutil.which("mformat")
    mcopy = shutil.which("mcopy")
    mmd = shutil.which("mmd")
    if not (mformat and mcopy and mmd):
        raise RuntimeError("mtools (mformat/mcopy/mmd) is required on PATH")

    size_mib = _required_esp_mib(esp_root, size_mib)

    out_img.parent.mkdir(parents=True, exist_ok=True)
    if out_img.exists():
        out_img.unlink()

    # Create the flat image file
    with out_img.open("wb") as f:
        f.truncate(size_mib * 1024 * 1024)

    # Format with the selected FAT type (FAT12/16/32 chosen by mformat
    # based on image size; see docstring for why we do not force FAT32)
    # and a fixed-volume label. mformat derives the geometry from the
    # file size and picks FAT32 only when the image is large enough;
    # smaller images get FAT12 or FAT16, which is what we want for a
    # 64 MiB ESP carrying the kernel + initrd. We pin a numeric serial
    # (4 bytes) so the formatted image is reproducible.
    # The serial is a fixed 4-byte value so the FAT image is reproducible.
    # build/build-image.sh passes NCZ_REPRO_VFAT_SERIAL (derived from the build
    # pin); falling back to the long-standing constant keeps an ad-hoc run
    # byte-identical to every previous build.
    serial = os.environ.get("NCZ_REPRO_VFAT_SERIAL") or "0x4bcd8d9c"
    subprocess.run([
        mformat,
        "-i", str(out_img),   # image file (replaces the positional device arg)
        "-v", "REFIND",       # volume label
        "-N", serial,         # serial number (stable)
    ], check=True)

    # Recursive copy. mtools' -s flag preserves modes but does NOT
    # auto-create parent directories. Walk the source tree and copy file
    # by file, creating each parent directory with mmd. We pin the file
    # copy order (sorted by path) so the image is reproducible.
    for src_file in sorted(esp_root.rglob("*")):
        if not src_file.is_file():
            continue
        rel = src_file.relative_to(esp_root).as_posix()
        # Build the parent directory path with leading slash.
        parent_parts = src_file.relative_to(esp_root).parent.parts
        # Create each parent directory level if missing.
        cur = ""
        for part in parent_parts:
            cur = f"{cur}/{part}"
            # Repeated parents are expected while walking multiple files.
            # mmd prompts on /dev/tty for an existing directory unless its
            # primary-name clash policy is explicit; -D s makes that case a
            # non-interactive skip (exit 2, intentionally ignored here).
            subprocess.run([mmd, "-D", "s", "-i", str(out_img), f"::{cur}"],
                           check=False, capture_output=True)
        subprocess.run([
            mcopy, "-i", str(out_img), "-pQ",
            str(src_file), f"::{rel}",
        ], check=True)

    return {
        "tool": "mtools",
        "tool_version": subprocess.check_output(["mformat", "-V"], text=True).strip(),
        "image": str(out_img),
        "size_bytes": out_img.stat().st_size,
        "serial": serial,
    }


def main():
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--arch", required=True, choices=["amd64", "arm64"])
    ap.add_argument("--out-dir", required=True, type=Path)
    ap.add_argument("--size-mib", type=int, default=0,
                    help="ESP image FLOOR in MiB (default 0 = size the ESP to "
                         "its content). _required_esp_mib() still grows past "
                         "this if the staged kernel+initrd need the room; a "
                         "fixed 256 MiB floor wasted ~200 MiB on every image "
                         "whose initrd is small.")
    ap.add_argument("--keep-tree", action="store_true",
                    help="keep the intermediate EFI/ tree on disk")
    ap.add_argument("--d-i-kernel", required=True, type=Path,
                    help="path to a d-i kernel (linux) image; REQUIRED "
                         "(embedded in the FAT ESP so rEFInd reads it via "
                         "its own SFS protocol)")
    ap.add_argument("--d-i-initrd", required=True, type=Path,
                    help="path to a d-i initrd (initrd.gz) image; REQUIRED "
                         "(embedded in the FAT ESP so rEFInd reads it via "
                         "its own SFS protocol)")
    ap.add_argument("--build-id", default="",
                    help="installer build id (e.g. 2026.10.12-07c0644) stamped "
                         "into every menuentry's kernel cmdline as ncz_rev=, so "
                         "the installer boot banner shows which build booted. "
                         "build/build-installer-image.sh passes its "
                         "BUILD_VERSION here. Empty -> derive from git, else "
                         "omit the token (never ship a misleading empty value).")
    ap.add_argument("--refind-theme", dest="refind_theme",
                    choices=["1", "0"], default=None,
                    help="stage the Cygnus rEFInd theme into the installer ESP. "
                         "Default: NCZ_REFIND_THEME from the environment, else 1 "
                         "(on for the 26.10 release). 0 restores the pre-theme "
                         "ESP output: no themes/ tree, no include line.")
    args = ap.parse_args()

    build_id = args.build_id or _git_build_id()
    if args.refind_theme is None:
        refind_theme = theme_enabled()
    else:
        refind_theme = args.refind_theme == "1"
    refind_src = find_refind_extract(args.arch)
    esp_root = args.out_dir / "esp-tree"
    info_line = build_info_line(args.arch)
    build_info = build_esp_dir(
        esp_root,
        refind_src,
        args.arch,
        d_i_kernel=args.d_i_kernel,
        d_i_initrd=args.d_i_initrd,
        info_line=info_line,
        build_id=build_id,
        theme=refind_theme,
    )

    esp_img = args.out_dir / "esp.img"
    info = make_fat_image_mtools(esp_root, esp_img, args.size_mib)

    esp_img_sha = sha256_file(esp_img)
    esp_img_size = esp_img.stat().st_size

    refind_efi_path = refind_src / ("refind_x64.efi" if args.arch == "amd64" else "refind_aa64.efi")

    payload_sha = {
        "linux_sha256": sha256_file(args.d_i_kernel),
        "linux_size_bytes": args.d_i_kernel.stat().st_size,
        "initrd_sha256": sha256_file(args.d_i_initrd),
        "initrd_size_bytes": args.d_i_initrd.stat().st_size,
    }

    receipt = {
        "schema_version": "esp-receipt/v1",
        "arch": args.arch,
        "build_id": build_id,
        "esp_image": str(esp_img.relative_to(args.out_dir)),
        "esp_image_sha256": esp_img_sha,
        "esp_image_size_bytes": esp_img_size,
        "build_tool": info,
        "refind_efi_sha256": sha256_file(refind_efi_path),
        "esp_tree_inventory": build_info["inventory"],
        "d_i_payload_in_esp": build_info["d_i_payload_files"],
        "d_i_payload": payload_sha,
        "refind_theme": {
            "enabled": refind_theme,
            "env": "NCZ_REFIND_THEME",
            "dir": THEME_ESP_DIR.as_posix() if refind_theme else None,
            "files": list(THEME_REQUIRED_FILES) if refind_theme else [],
        },
    }
    (args.out_dir / "receipt.json").write_text(json.dumps(receipt, indent=2, sort_keys=True))
    print(f"ESP image: {esp_img}")
    print(f"  sha256:  {esp_img_sha}")
    print(f"  size:    {esp_img_size} bytes ({esp_img_size / 1024 / 1024:.2f} MiB)")
    print(f"  build:   {info['tool']} ({info.get('tool_version', '')})")
    print(f"  d-i payload embedded: {build_info['d_i_payload_files']}")
    print("  Cygnus theme: " + (
        f"staged at {THEME_ESP_DIR.as_posix()} (both SelfDir candidates)"
        if refind_theme else "off (stock rEFInd output)"))

    if not args.keep_tree:
        shutil.rmtree(esp_root)
    return 0


if __name__ == "__main__":
    sys.exit(main())
