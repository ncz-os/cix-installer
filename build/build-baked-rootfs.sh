#!/bin/bash
# build-baked-rootfs.sh — FULL BAKE: run the generic post-install hooks at BUILD
# time inside an arm64 chroot (network works, runs once, fails early), producing
# a fully-configured rootfs. The installer then only extracts this + runs the
# machine-specific hooks (fstab, bootloader, rescue, user). Replaces the fragile
# 30-hook in-chroot-at-install model.
#
# Runs natively on a build host of the target arch (a cross-arch host needs
# qemu-user-static + binfmt). Output: a baked rootfs.tar.zst.
set -uo pipefail
ROOT="${ROOT:-$HOME/cix-installer-build/cix-installer}"

# Never hardcode the base suite. release.conf is the single source of truth --
# a hardcoded "resolute" here is how a Forky tree ends up building a Ubuntu
# mirror and silently combining the two.
_RC="${ROOT:-$(cd "$(dirname "$0")/.." && pwd)}/release.conf"
if [ -r "$_RC" ]; then . "$_RC"; else
  echo "ERROR: $_RC not readable -- refusing to guess the base distro" >&2; exit 1
fi
# shellcheck source=lib/mirror-apt-opts.sh
. "$ROOT/build/lib/mirror-apt-opts.sh"
: "${NCZ_BASE_CODENAME:?release.conf did not define NCZ_BASE_CODENAME}"

BASE="${BASE:-$ROOT/assets/rootfs/rootfs-$NCZ_BASE_CODENAME-arm64.tar.zst}"
VARIANT="${VARIANT:-desktop}"
NCZ_TARGET_ARCH="${NCZ_TARGET_ARCH:-$(dpkg --print-architecture)}"
WORK="${WORK:-/tmp/ncz-bake}"
OUT="${OUT:-$ROOT/assets/rootfs/rootfs-$NCZ_BASE_CODENAME-arm64-baked.tar.zst}"
CHROOT="$WORK/chroot"
LOGDIR="$WORK/logs"

# Kernel default policy gate (design rule 2026-09-30). Mirrors the
# gate at the top of build/build-installer-image.sh and build_base() in
# build/build-squashfs-layers.sh; this script also bakes the chroot that
# later carries the default-kernel sidecar at $CHROOT/usr/local/lib/cix-
# installer/KVER_NEXT, so refusing here closes the chroot path too.
case "$NCZ_TARGET_ARCH" in aarch64) NCZ_TARGET_ARCH=arm64 ;; x86_64) NCZ_TARGET_ARCH=amd64 ;; esac
if [ -x "$ROOT/build/verify-kernel-default-policy.sh" ]; then
    "$ROOT/build/verify-kernel-default-policy.sh" --root "$ROOT" --arch "$NCZ_TARGET_ARCH" \
      || { echo "[build-baked-rootfs] FATAL: kernel default policy failed -- refusing to bake" >&2; exit 1; }
fi

# Hooks to BAKE at build time (generic: drivers, desktop, branding,
# apt-config). Machine-specific hooks stay at install: 09-diag-account (user),
# 33-network, 34-fstab (disk UUIDs), 37-failsafe, 38-recovery, 48-server-variant,
# 70-bootloader (ESP), 72-rescue-partition, 99-diagnostics, hostname/user-setup.
BAKE_HOOKS="10-our-kernel 12-sky1-firmware 15-mesa-sky1-pin 16-mesa-gpu-2613 \
20-desktop 22-display-fix 25-cix-proprietary 26-gpu-default-open 27-net-caps \
31-remote-access 32-quadlet-shim 35-fstrim-fix 35-ssh 36-telemetry \
39-usb-gpt-autofix 40-claude-code 45-wallpaper-rotator 46-ncz-cli 46-python311 \
47-embedkit 47-llm-stack 50-brand 56-icon-theme 60-boot-splash \
80-npu 92-buildkite-apt"

log(){ echo "[bake $(date +%H:%M:%S)] $*"; }
cleanup(){ for m in dev/pts dev proc sys run; do umount -lf "$CHROOT/$m" 2>/dev/null; done; }
trap cleanup EXIT

case "$NCZ_TARGET_ARCH" in
    arm64|amd64) ;;
    *) echo "FATAL: unsupported NCZ_TARGET_ARCH=$NCZ_TARGET_ARCH" >&2; exit 1 ;;
esac

log "FULL BAKE start — variant=$VARIANT target_arch=$NCZ_TARGET_ARCH base=$BASE"
sudo rm -rf "$WORK"; mkdir -p "$CHROOT" "$LOGDIR"

log "extract base rootfs ($(du -h "$BASE"|cut -f1))..."
sudo tar -I 'zstd -d' -xpf "$BASE" -C "$CHROOT" || { log "FATAL extract"; exit 1; }

log "stage qemu + network + hooks + assets into chroot"
sudo cp /usr/bin/qemu-aarch64-static "$CHROOT/usr/bin/"
sudo cp /etc/resolv.conf "$CHROOT/etc/resolv.conf"
sudo mkdir -p "$CHROOT/usr/local/lib/cix-installer"
sudo cp -a "$ROOT/post-install" "$CHROOT/usr/local/lib/cix-installer/"
sudo mkdir -p "$CHROOT/usr/local/lib/cix-installer/manifests"
sudo cp -a "$ROOT/manifests/." "$CHROOT/usr/local/lib/cix-installer/manifests/" 2>/dev/null || true
# Screensaver version floor: 59-ncz-screensavers-pkg sources it from the
# target's own tree at install time. This script has no set -e, so guard
# explicitly -- a checkout missing the floor file is a broken checkout and
# must not silently bake an image whose mandatory-install hook FATALs later.
[ -f "$ROOT/build/screensavers-version.env" ] || { log "FATAL: $ROOT/build/screensavers-version.env missing (screensaver version floor)"; exit 1; }
sudo mkdir -p "$CHROOT/usr/local/lib/cix-installer/build"
sudo cp "$ROOT/build/screensavers-version.env" "$CHROOT/usr/local/lib/cix-installer/build/"
sudo mkdir -p "$CHROOT/usr/local/lib/cix-installer/assets"
for _d in cix-debs kernel rescue refind branding models python311 gpu mgmt diag npu wallpaper dracut initramfs embedkit; do
  [ -d "$ROOT/assets/$_d" ] && sudo cp -a "$ROOT/assets/$_d" "$CHROOT/usr/local/lib/cix-installer/assets/" 2>/dev/null || true
done   # deliberately EXCLUDES assets/rootfs (base tarballs + baked output)
[ -f "$ROOT/assets/ncz-cli.sh" ] && sudo cp -a "$ROOT/assets/ncz-cli.sh" "$CHROOT/usr/local/lib/cix-installer/assets/" 2>/dev/null || true
# stage install-time-hook binaries that live OUTSIDE assets/ in the repo so the
# baked image is self-contained (70-bootloader needs refind_aa64.efi in /target).
sudo mkdir -p "$CHROOT/usr/local/lib/cix-installer/assets/refind"
[ -f "$ROOT/build/refind-bin/refind_aa64.efi" ] && sudo cp "$ROOT/build/refind-bin/refind_aa64.efi" "$CHROOT/usr/local/lib/cix-installer/assets/refind/" || true
printf '%s' "$VARIANT" | sudo tee "$CHROOT/usr/local/lib/cix-installer/BUILD_VARIANT" >/dev/null
printf '%s' "$NCZ_TARGET_ARCH" | sudo tee "$CHROOT/usr/local/lib/cix-installer/BUILD_ARCH" >/dev/null
# stage kernel-version sidecar so 10-our-kernel finds it (the image build
# stages this for the installer; the bake must too).
KM="$CHROOT/usr/local/lib/cix-installer"
[ -f "$KM/assets/kernel/mainline/KVER" ] && sudo cp "$KM/assets/kernel/mainline/KVER" "$KM/KVER_NEXT"

for m in proc sys dev dev/pts run; do sudo mkdir -p "$CHROOT/$m"; done
sudo mount -t proc proc "$CHROOT/proc"
sudo mount -t sysfs sys "$CHROOT/sys"
sudo mount --bind /dev "$CHROOT/dev"
sudo mount --bind /dev/pts "$CHROOT/dev/pts"
sudo mount -t tmpfs tmpfs "$CHROOT/run"

# Set up apt sources (Debian forky, the pinned snapshot) + update BEFORE the hooks so the first
# hook (10-our-kernel) can apt-get install initramfs-tools etc. The base rootfs
# ships no usable sources; 20-desktop set them up itself but runs after kernel.
log "configure apt sources in chroot ($NCZ_BASE_MIRROR) + update"
# The base tarball ships no usable sources. A pinned snapshot Release is
# expired once Valid-Until passes, so the deb line must carry
# NCZ_BASE_MIRROR_APT_OPTS (empty when unpinned). Write the file from this
# shell rather than an inner heredoc, and surface apt-get update failures
# (E:/W: lines) instead of a WARN that lets later hooks fail with no cause.
sudo mkdir -p "$CHROOT/etc/apt"
ncz_require_debian_forky "$NCZ_BASE_CODENAME" "$NCZ_BASE_MIRROR" "${NCZ_BASE_NAME:-}" || exit 1
ncz_mirror_sources_list "$NCZ_BASE_MIRROR" "$NCZ_BASE_CODENAME" "$NCZ_BASE_COMPONENTS" "" "" "" \
    | sudo tee "$CHROOT/etc/apt/sources.list" >/dev/null
# ncz_apt_update_or_die prints the E:/W: lines and exits 1. The previous
# form only WARNed, and the hooks then failed with no cause.
ncz_apt_update_or_die "$LOGDIR/00-apt-setup.log" "bake chroot" \
    sudo chroot "$CHROOT" /usr/bin/env DEBIAN_FRONTEND=noninteractive apt-get update

# review: block daemon starts during bake (postinst scripts try systemctl start)
printf '#!/bin/sh\nexit 101\n' | sudo tee "$CHROOT/usr/sbin/policy-rc.d" >/dev/null
sudo chmod 0755 "$CHROOT/usr/sbin/policy-rc.d"

log "run BAKE hooks in chroot..."
FAILED=""
for h in $BAKE_HOOKS; do
  f="$CHROOT/usr/local/lib/cix-installer/post-install/$h.sh"
  [ -f "$f" ] || { log "  skip $h (absent)"; continue; }
  log "  -> $h"
  sudo chroot "$CHROOT" /bin/bash -c \
    "cd /usr/local/lib/cix-installer/post-install && DEBIAN_FRONTEND=noninteractive bash ./$h.sh" \
    > "$LOGDIR/$h.log" 2>&1
  rc=$?
  if [ "$rc" -eq 0 ]; then log "     ok"; else log "     FAILED rc=$rc (see $LOGDIR/$h.log)"; FAILED="$FAILED $h"; fi
done

# review: a failed REQUIRED hook must NOT produce a shippable image.
for req in 10-our-kernel 12-sky1-firmware 33-network ; do
  case " $FAILED " in *" $req "*) log "ABORT: required hook $req failed; not packing"; exit 2 ;; esac
done
# review: disable needrestart kernel hints so no apt/dpkg transaction prompts
# the pending-kernel-upgrade note (baked kernel != running kernel).
sudo mkdir -p "$CHROOT/etc/needrestart/conf.d"
printf '$nrconf{kernelhints} = 0;\n' | sudo tee "$CHROOT/etc/needrestart/conf.d/99-baked-rootfs.conf" >/dev/null

# MINOR-001 gate: the baked rootfs carries the /etc/os-release, /etc/issue and
# /etc/issue.net that 50-brand.sh generated from the RELEASE it read. For BOTH
# variants (VARIANT is the env knob build-baked-rootfs.sh is invoked with) the
# generated strings must carry the CURRENT identity from release.conf -- no
# retired codename (Maximilian, Reinhardt), no empty product label, and a
# variant label matching the BUILD_VARIANT stamped above (desktop -> Desktop,
# server -> Server). A failing gate aborts the bake: a shippable image must
# not carry a stale console banner.
if [ -x "$ROOT/build/check-release-identity-gate.sh" ]; then
    log "release-identity gate on the baked rootfs (variant=$VARIANT)"
    "$ROOT/build/check-release-identity-gate.sh" baked "$CHROOT" \
      || { log "FATAL: release-identity gate failed on the baked rootfs -- not packing"; exit 1; }
else
    log "FATAL: build/check-release-identity-gate.sh missing -- the MINOR-001 gate must run before pack"; exit 1
fi
log "clean chroot (apt cache, qemu, staging, logs)"
sudo chroot "$CHROOT" apt-get clean 2>/dev/null || true
sudo rm -f "$CHROOT/usr/bin/qemu-aarch64-static" "$CHROOT/usr/sbin/policy-rc.d"
# review (critical): reset cloned identity so every installed machine is unique.
sudo chroot "$CHROOT" /bin/sh -c '\
  rm -f /etc/ssh/ssh_host_*_key /etc/ssh/ssh_host_*_key.pub ; \
  : > /etc/machine-id ; rm -f /var/lib/dbus/machine-id ; \
  rm -f /var/lib/systemd/random-seed /var/lib/urandom/random-seed /var/lib/NetworkManager/secret_key ; \
  rm -rf /var/lib/dhcp/* /var/lib/NetworkManager/*.lease /tmp/* /var/tmp/* ; \
  find /var/log -type f -delete 2>/dev/null ; true'
# first-boot identity regen (ssh host keys regenerate via ssh-keygen -A; machine-id via systemd).
sudo mkdir -p "$CHROOT/usr/local/lib/ncz"
printf '#!/bin/sh\n[ -s /etc/machine-id ] || systemd-machine-id-setup\nssh-keygen -A 2>/dev/null\nsystemctl disable ncz-firstboot-identity.service 2>/dev/null\n' | sudo tee "$CHROOT/usr/local/lib/ncz/firstboot-identity.sh" >/dev/null
sudo chmod 0755 "$CHROOT/usr/local/lib/ncz/firstboot-identity.sh"
printf '[Unit]\nDescription=NCZ first-boot identity regen\nBefore=ssh.service\nConditionFirstBoot=yes\n[Service]\nType=oneshot\nExecStart=/usr/local/lib/ncz/firstboot-identity.sh\n[Install]\nWantedBy=multi-user.target\n' | sudo tee "$CHROOT/etc/systemd/system/ncz-firstboot-identity.service" >/dev/null
sudo chroot "$CHROOT" systemctl enable ncz-firstboot-identity.service 2>/dev/null || true
# drop the build-host resolver (installed system manages its own).
sudo rm -f "$CHROOT/etc/resolv.conf"
# PRESERVE machine-hook assets (70-bootloader needs assets/refind; 72-rescue needs rescue+kernel);
# drop only the bulky cix-debs already dpkg-installed at bake.
A="$CHROOT/usr/local/lib/cix-installer/assets"
for _g in cix-debs models python311 gpu mgmt npu wallpaper branding; do sudo rm -rf "$A/$_g" 2>/dev/null; done
# strip stale kernel backups, keep the active Image/KVER/modules for 72-rescue
sudo find "$A/kernel" -name "*.pre-*" -o -name "*.bak*" 2>/dev/null | sudo xargs -r rm -f 2>/dev/null || true
sudo rm -rf "$CHROOT/var/lib/apt/lists/"* "$CHROOT/tmp/"* 2>/dev/null
cleanup

# mark the rootfs as fully-baked so run-all.sh runs only machine-specific hooks at install.
echo "baked $(date -u +%Y-%m-%dT%H:%M:%SZ) by build-baked-rootfs.sh" | sudo tee "$CHROOT/usr/local/lib/cix-installer/BAKED" >/dev/null
echo "baked" | sudo tee "$CHROOT/etc/ncz-baked" >/dev/null   # survives late.sh rm -rf; run-all reads this

log "repack baked rootfs -> $OUT"
sudo tar -C "$CHROOT" -cpf - . | zstd -T0 -19 -o "$OUT" -f
log "DONE. baked=$(du -h "$OUT"|cut -f1)  FAILED_HOOKS:${FAILED:- none}"
[ -z "$FAILED" ]
