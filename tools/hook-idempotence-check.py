#!/usr/bin/env python3
"""Write a TSV of two-pass hook results to stdout using offline fake roots."""

import argparse
import csv
import hashlib
import os
from pathlib import Path
import re
import shutil
import stat
import subprocess
import sys
import tempfile


REPO = Path(__file__).resolve().parents[1]
PAYLOAD = "usr/local/lib/cix-installer"
SCHEMAS = "usr/share/glib-2.0/schemas"
SESSION = "opt/singularity/share/glib-2.0/schemas"
SYSTEM = "etc/systemd/system"
# Each fixture names a write that must actually occur. A skipped branch or
# missing payload cannot qualify as a successful two-pass measurement.
FIXTURES = {
    "15-mesa-sky1-pin": "etc/apt/preferences.d/99-sky1-mesa26.pref",
    "21-flatpak-arch-filter": "usr/local/share/ncz-os/flatpak/flathub-aarch64.filter",
    "23-base-apt-sources": "etc/apt/sources.list.d/ncz-base.sources",
    "23-locale-env": "etc/environment.d/50-locale.conf",
    "31-remote-access": "usr/lib/systemd/user/ncz-wayvnc.service",
    "33-network": "etc/NetworkManager/conf.d",
    "34-fstab": "etc/fstab",
    "34-firewall": "etc/nftables.conf",
    "35-fstrim-fix": f"{SYSTEM}/fstrim.service.d/no-vfat.conf",
    "35-ssh": "etc/ssh/sshd_config.d/10-ncz.conf",
    "40-claude-code": "var/lib/ncz/claude-code.pending",
    "44-rtc-sync": f"{SYSTEM}/ncz-rtc-sync.service",
    "48-server-variant": "etc/ncz/console.conf",
    "50-update-manager": "usr/bin/ncz-update-manager",
    "51-ncz-tour-slides": "usr/local/bin/ncz-first-login-tour",
    "56-icon-theme": "usr/share/icons/NCZ/index.theme",
    "57-qotd": "usr/share/ncz/cosmic-quotes",
    "61-chromium-icon": "usr/share/pixmaps/chromium-ncz-sky1.png",
    "61-ncz-console-saver": f"{SYSTEM}/ncz-console-saver.service",
    "62-cygnus-screensaver-default": f"{SCHEMAS}/99-ncz-cygnus-screensaver.gschema.override",
    "63-ncz-idle-lock-order": f"{SESSION}/99-ncz-idle-lock-order.gschema.override",
    "64-ncz-lock-saver-plan": f"{SESSION}/99-ncz-lock-saver-plan.gschema.override",
    "65-ncz-titlebar-buttons": f"{SESSION}/99-ncz-titlebar.gschema.override",
    "66-ncz-lite-profile": "usr/bin/ncz-profile",
    "67-ncz-resume-modeset": "usr/lib/systemd/system-sleep/ncz-resume-modeset",
    "84-vpu-mpv": "etc/mpv/mpv.conf",
    "84-vpu-vaapi": "etc/environment.d/60-ncz-vaapi.conf",
    "93-zram-swap": "etc/systemd/zram-generator.conf",
    "96-setuid-audit": "usr/bin/sudo",
    "98-gpu-health": f"{SYSTEM}/ncz-gpu-health.service",
}
# Offline-only fixtures for command-only hooks. The first pass must reach
# this recorded boundary. These records are kept outside the tree comparison.
CALLS = {
    "05-time-sync": "curl -fsSI",
    "13-firmware-bom": "apt-get install",
    "27-net-caps": "setcap ",
    "32-quadlet-shim": "podman --version",
    "92-apparmor-enable": "systemctl enable",
}
NEEDS = {
    "image package pool and real dpkg transactions": (
        "10-amd64-kernel 10-our-kernel 12-sky1-firmware 19-sinty-nm 20-desktop "
        "25-cix-proprietary 47-llm-stack 52-vivaldi 53-chrome 59-desktop-curate "
        "59-ncz-screensavers-pkg 79-dkms-prep 91-dbus-broker 94-dracut-config"
    ),
    "built image payload, runtime assets and package integration": (
        "16-mesa-gpu-2613 26-gpu-default-mali "
        "45-wallpaper-rotator 49-artist-pack-browser 55-greeter 58-screensaver-shader "
        "83-vpu-ffmpeg 89-npu-embed-server"
    ),
    "release snapshot and apt source transition": "24-apt-sources",
    "installer answers or initialized local identity": (
        "22-locale-gen 36-telemetry 37-failsafe-access 37-ntp-hostname 46-ncz-cli 50-brand"
    ),
    "pinned downloads, installed language runtime or wheel payload": (
        "46-python311 47-embedkit 88-noe-umd-venv"
    ),
    "selected disk layout, mounted ESP or EFI variables": (
        "44-apple-vbt-spoof 70-bootloader 72-rescue-partition"
    ),
    "target kernel, drivers or physical device state": (
        "54-gpu-accel 55-t2-firmware 56-t2-dkms 58-boot-hygiene "
        "64-t2-power-cap 80-npu 81-vpu 82-mali-gpu 83-panthor-gpu "
        "85-power-perf-mode 86-cix-dkms-register 87-mpam-cache-partition"
    ),
    "Sky1 arm64-only tmpfiles default (/etc/tmpfiles.d/ncz-cpu-performance.conf) and live target state": "90-ncz-cpu-performance",
    "installer orchestration and target diagnostics": "99-diagnostics run-all",
}
NEED_BY_HOOK = {hook: reason for reason, hooks in NEEDS.items() for hook in hooks.split()}

RETIRED = {
    "11-fix-cixmini-boot": "no-op stub; boot refresh is installed by the kernel package dependency (packaging/ncz-boot-refresh/refresh)",
    "22-display-fix": "moved to package ncz-boot-fixes: packaging/ncz-boot-fixes/root/usr/lib/systemd/system/cix-detect-display.service",
    "38-recovery-container": "moved to package ncz-boot-fixes: packaging/ncz-boot-fixes/root/usr/lib/systemd/system/ncz-recovery-init.service",
    "39-usb-gpt-autofix": "moved to package ncz-boot-fixes: packaging/ncz-boot-fixes/root/usr/lib/ncz/ncz-usb-gpt-autofix.sh",
    "41-usb2-rescan": "moved to package ncz-boot-fixes: packaging/ncz-boot-fixes/root/usr/lib/systemd/system/ncz-usb2-rescan.service",
    "43-hw-quirks": "moved to package ncz-boot-fixes: packaging/ncz-boot-fixes/root/usr/lib/udev/rules.d/70-r8169-eee-off.rules",
    "60-boot-splash": "moved to package ncz-boot-fixes: packaging/ncz-boot-fixes/root/usr/lib/systemd/system/singularity-boot-splash.service",
    "85-power-perf-mode": "moved to package ncz-boot-fixes: packaging/ncz-boot-fixes/root/usr/lib/systemd/system/ncz-perf-activity.service",
    "95-console-font-autosize": "moved to package ncz-boot-fixes: packaging/ncz-boot-fixes/root/usr/lib/systemd/system/ncz-console-font-autosize.service",
    "97-firstboot-report": "moved to package ncz-boot-fixes: packaging/ncz-boot-fixes/root/usr/lib/systemd/system/ncz-firstboot-report.service",
}

COMMANDS = (
    "bash env awk sed grep cat cut head tail tr sort uniq wc xargs find install "
    "mkdir chmod chown cp mv rm ln readlink basename dirname realpath stat touch "
    "cmp diff mktemp ls sleep timeout flock tee gzip sha256sum glib-compile-schemas "
    "id getent seq test expr rmdir which"
).split()
STUBS = (
    "systemctl dpkg dpkg-query apt-get apt-cache apt-config efibootmgr timedatectl "
    "hwclock locale-gen update-locale systemd-detect-virt modprobe udevadm logger "
    "setcap flatpak podman nft hostnamectl dconf gtk-update-icon-cache "
    "update-initramfs dracut depmod ldconfig mount umount curl wget npm date debconf-set-selections findmnt blkid lsblk"
).split()
STUB = r'''#!/bin/bash
cmd=${0##*/}
# Deadline polling can read the clock a variable number of times.
if [ "$cmd:$*" != 'date:+%s' ]; then
    printf '%s %s\n' "$cmd" "$*" >> /run/calls
fi
case "$cmd:$*" in
  dpkg:--print-architecture) echo "$NCZ_TARGET_ARCH" ;;
  date:*+%Y) echo "${FIXTURE_YEAR:-2026}" ;;
  date:*Iseconds) echo "${FIXTURE_YEAR:-2026}-01-01T00:00:00+00:00" ;;
  date:*) echo 1767225600 ;;
  dpkg:-s\ *) echo 'Status: install ok installed' ;;
  dpkg-query:*) echo 'install ok installed' ;;
  findmnt:*SOURCE*) printf '/dev/root-fixture /\n/dev/esp-fixture /boot/efi\n' ;;
  findmnt:*FSTYPE*) printf 'ext4 /\nvfat /boot/efi\n' ;;
  blkid:*/dev/root-fixture) echo '00000000-0000-4000-8000-000000000001' ;;
  blkid:*/dev/esp-fixture) echo '0000-0001' ;;
  lsblk:*) echo 'disk-fixture' ;;
  podman:*) echo 'podman version 5.4.2' ;;
  flatpak:remote-ls*) echo aarch64 ;;
  apt-get:install*usb-recovery*) exit 1 ;;
  systemctl:is-active*|systemctl:is-enabled*) exit 1 ;;
  curl:*|wget:*|npm:*|mount:*|umount:*) exit 1 ;;
esac
'''
BWRAP = shutil.which("bwrap")


def put(root, name, contents, mode=0o644):
    path = root / name
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(contents)
    path.chmod(mode)


def runtime(root):
    """Install only the commands and libraries the fixtures can execute."""
    for command in COMMANDS:
        source = shutil.which(command)
        if not source:
            raise SystemExit(f"Missing fixture command {command}")
        target = root / "usr/bin" / command
        target.parent.mkdir(parents=True, exist_ok=True)
        shutil.copy2(source, target)
        ldd = subprocess.run(["ldd", source], capture_output=True, text=True)
        for library in re.findall(r"(?:=>\s+|^\s*)(/\S+)\s+\(", ldd.stdout, re.M):
            target = root / library.lstrip("/")
            if not target.exists():
                target.parent.mkdir(parents=True, exist_ok=True)
                shutil.copy2(library, target)
    (root / "bin").symlink_to("usr/bin")
    (root / "usr/sbin").symlink_to("bin")
    (root / "sbin").symlink_to("usr/bin")
    (root / "usr/bin/sh").symlink_to("bash")
    (root / "usr/bin/uname").write_text(STUB + "echo 6.1-fixture\n")
    (root / "usr/bin/uname").chmod(0o755)
    for command in STUBS:
        put(root, f"usr/bin/{command}", STUB, 0o755)


def fixture(repo, root, hook):
    for directory in ("dev", "proc", "var/log/cix-install", "run/work", "etc/apt/apt.conf.d", "etc/default", "etc/ssh", SYSTEM,
                      "usr/local/sbin", "usr/share/icons",
                      "opt/singularity/share/singularity/tour", "boot", "lib/modules/6.1-fixture"):
        (root / directory).mkdir(parents=True, exist_ok=True)
    for child in ("assets", "post-install", "manifests"):
        (root / PAYLOAD / child).mkdir(parents=True, exist_ok=True)
    put(root, "dev/null", "")
    (root / "dev/fd").symlink_to("/proc/self/fd")
    put(root, "etc/passwd", "root:x:0:0:root:/root:/bin/bash\n")
    put(root, "etc/group", "root:x:0:\n")
    put(root, "etc/default/locale", "LANG=C.UTF-8\n")
    put(root, "etc/fstab", "# Fixture\n")
    put(root, f"{PAYLOAD}/BUILD_ARCH", architecture(hook) + "\n")
    variant = "server" if hook in {"48-server-variant", "61-ncz-console-saver"} else "desktop"
    put(root, f"{PAYLOAD}/BUILD_VARIANT", variant + "\n")
    put(root, f"{PAYLOAD}/MEDIUM_VARIANT", variant + "\n")
    put(root, f"{PAYLOAD}/KVER_NEXT", "6.1-fixture\n")
    put(root, "boot/config-6.1-fixture", "CONFIG_ZRAM=y\nCONFIG_CRYPTO_ZSTD=y\n")
    (root / SCHEMAS).mkdir(parents=True, exist_ok=True)
    shutil.copy(repo / "tools/fixtures/dev.ncz.screensaver.gschema.xml", root / SCHEMAS)
    for name, key in (
        ("dev.sinty.lockscreen", '<key name="idle-delay" type="u"><default>60</default></key>'),
        ("org.gnome.desktop.wm.preferences", '<key name="button-layout" type="s"><default>\':close\'</default></key>'),
    ):
        put(root, f"{SESSION}/{name}.gschema.xml",
            f'<schemalist><schema id="{name}" path="/fixture/">{key}</schema></schemalist>')
    if hook == "23-base-apt-sources":
        put(root, f"{PAYLOAD}/RELEASE",
            "NCZ_BASE_NAME=Debian\nNCZ_BASE_CODENAME=forky\n"
            "NCZ_RUNTIME_MIRROR=file:/fixture/archive\nNCZ_BASE_COMPONENTS=main\n")
        put(root, "usr/share/keyrings/debian-archive-keyring.gpg", "fixture\n")
    if hook == "84-vpu-vaapi":
        put(root, "usr/lib/aarch64-linux-gnu/dri/libcix_va_drv_video.so", "")
        put(root, "sys/class/drm/renderD128/device/uevent", "DRIVER=linlondp\n")
    if hook == "27-net-caps":
        put(root, "usr/bin/ping", "", 0o755)
    if hook == "64-ncz-lock-saver-plan":
        put(root, "opt/singularity/bin/singularity-lockscreen",
            "SINGULARITY_LOCK_RENDERER\n", 0o755)
        put(root, "usr/libexec/ncz-screensaver-feed", "", 0o755)
        put(root, f"{SESSION}/99-ncz-idle-lock-order.gschema.override",
            "[dev.sinty.lockscreen]\nidle-delay=360\n")
    if hook == "61-ncz-console-saver":
        staged = root / "cdrom/ncz-payload/assets/console-saver"
        source = repo / "assets/console-saver"
        shutil.copytree(source / "arm64", staged)
        for name in ("console-saver.conf", "ncz-console-saver.service", "README.md"):
            shutil.copy2(source / name, staged / name)
    if hook == "96-setuid-audit":
        put(root, "usr/bin/sudo", "", 0o755)


def snapshot(root):
    result = {}
    for path in sorted(root.rglob("*")):
        name = path.relative_to(root).as_posix()
        if name in {"dev/null", "run/calls"}:
            continue
        info = path.lstat()
        value = ""
        if path.is_symlink():
            value = os.readlink(path)
        elif stat.S_ISREG(info.st_mode):
            value = hashlib.sha256(path.read_bytes()).hexdigest()
        result[name] = (info.st_mode, info.st_uid, info.st_gid, value)
    return result


def architecture(hook):
    return "amd64" if hook in {"66-ncz-lite-profile", "67-ncz-resume-modeset"} else "arm64"


def run_hook(repo, root, hook):
    command = [BWRAP, "--unshare-all", "--die-with-parent", "--new-session",
               "--bind", str(root), "/", "--proc", "/proc", "--dev-bind", "/dev/null", "/dev/null",
               "--clearenv", "--setenv", "PATH", "/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin",
               "--setenv", "LC_ALL", "C", "--setenv", "TMPDIR", "/run/work",
               "--setenv", "NCZ_TARGET_ARCH", architecture(hook), "--chdir", "/"]
    if hook == "05-time-sync":
        command.extend(("--setenv", "FIXTURE_YEAR", "1970"))
    for child in ("assets", "post-install", "manifests"):
        command.extend(("--ro-bind", str(repo / child), f"/{PAYLOAD}/{child}"))
    command.extend(("/bin/bash", f"/{PAYLOAD}/post-install/{hook}.sh"))
    return subprocess.run(command, stdin=subprocess.DEVNULL, capture_output=True,
                          timeout=30, check=False)


def measure(repo, base, root, hook):
    shutil.copytree(base, root, symlinks=True)
    fixture(repo, root, hook)
    before = snapshot(root)
    try:
        first = run_hook(repo, root, hook)
        after_first = snapshot(root)
        calls = root / "run/calls"
        first_calls = calls.read_text() if calls.exists() else ""
        second = run_hook(repo, root, hook)
        after_second = snapshot(root)
    except subprocess.TimeoutExpired:
        return "attempted", "-", "fixture timed out"
    if first.returncode or second.returncode:
        return "attempted", "-", f"fixture exits {first.returncode}/{second.returncode}"
    mark = FIXTURES.get(hook)
    if mark and after_first.get(mark) == before.get(mark):
        return "attempted", "-", f"fixture did not change /{mark}"
    if hook in CALLS and CALLS[hook] not in first_calls:
        return "attempted", "-", f"fixture did not reach {CALLS[hook].strip()}"
    effects = []
    if after_first != after_second:
        changed = sorted(path for path in after_first.keys() | after_second.keys()
                         if after_first.get(path) != after_second.get(path))
        effects.append("tree: " + ", ".join(changed))
    if first.stdout != second.stdout:
        effects.append("stdout")
    if first.stderr != second.stderr:
        effects.append("stderr")
    second_calls = calls.read_text()[len(first_calls):] if calls.exists() else ""
    if first_calls != second_calls:
        effects.append("stub calls")
    return "yes", "yes" if effects else "no", "; ".join(effects) or "offline fixture"


def hook_names(repo):
    with (repo / "docs/UPGRADE-HOOK-INVENTORY.tsv").open() as inventory:
        names = [row["hook_or_phase"] for row in csv.DictReader(inventory, delimiter="\t")]
    names.extend(sorted(str(hook.relative_to(repo))
                        for hook in (repo / "post-install").glob("*.sh*")
                        if str(hook.relative_to(repo)) not in names))
    return names


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--dry-run", action="store_true", help="list hooks and fixtures without running them")
    parser.add_argument("--repo", type=Path, default=REPO, help="repository root (default: script's repository)")
    args = parser.parse_args()
    repo = args.repo.resolve()
    names = hook_names(repo)
    for name in names:
        if (name.startswith("post-install/") and Path(name).stem not in RETIRED
                and not (repo / name).is_file()):
            parser.error(f"missing hook: {name}")
    if args.dry_run:
        for name in names:
            hook = Path(name).stem
            if hook in RETIRED:
                detail = RETIRED[hook]
            elif hook in FIXTURES:
                detail = "fixture: " + FIXTURES[hook]
            elif hook in CALLS:
                detail = "fixture call: " + CALLS[hook].strip()
            else:
                detail = "not run"
            print(f"{name}\t{detail}")
        return
    if not BWRAP:
        raise SystemExit("bubblewrap is required")
    with tempfile.TemporaryDirectory(prefix=".hook-idempotence-", dir=repo) as directory:
        work = Path(directory)
        base = work / "base"
        runtime(base)
        probe = subprocess.run([BWRAP, "--unshare-all", "--bind", str(base), "/", "--clearenv",
                                "/bin/bash", "-c", "exit 0"], check=False)
        if probe.returncode:
            raise SystemExit("bubblewrap namespaces are unavailable")
        writer = csv.writer(sys.stdout, delimiter="\t", lineterminator="\n")
        writer.writerow(("hook", "ran", "second_run_diff", "reason"))
        for name in names:
            hook = Path(name).stem
            if hook in RETIRED:
                result = "no", "-", RETIRED[hook]
            elif name.startswith("preseed/"):
                result = "no", "-", "requires a Debian Installer target and phase context"
            elif name.endswith(".disabled"):
                result = "no", "-", "disabled hook"
            elif hook in FIXTURES or hook in CALLS:
                root = work / "root"
                try:
                    result = measure(repo, base, root, hook)
                finally:
                    shutil.rmtree(root)
            else:
                reason = NEED_BY_HOOK.get(hook)
                if reason is None:
                    raise SystemExit(f"Missing fixture classification for {name}")
                result = "no", "-", reason
            writer.writerow((name, *result))


if __name__ == "__main__":
    main()
