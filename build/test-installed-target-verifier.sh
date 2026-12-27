#!/bin/bash
# test-installed-target-verifier.sh -- prove build/verify-installed-target-arm64.sh
# in BOTH directions against a synthetic installed root (real ext4 image built
# rootlessly with mke2fs -d, read back through real debugfs). Needs mke2fs,
# debugfs, xz. A guard is only trusted once it has failed on purpose.
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# Identity fixtures track release.conf instead of pinning an old codename.
ROOT="$(cd "$HERE/.." && pwd)"
# shellcheck source=../release.conf
. "$ROOT/release.conf"
VERIFIER="$HERE/verify-installed-target.sh"
MKE2FS="$(command -v mke2fs || echo /usr/sbin/mke2fs)"
DEBUGFS="$(command -v debugfs || echo /sbin/debugfs)"
for t in "$MKE2FS" "$DEBUGFS"; do [ -x "$t" ] || { echo "SKIP: $t not available"; exit 0; }; done
command -v xz >/dev/null || { echo "SKIP: xz not available"; exit 0; }
# The healthy fixture installs the CURRENT ncz-screensavers floor from
# build/screensavers-version.env, so a floor bump does not leave this fixture
# stale (it did once: 0.8.9 installed but the floor required 0.8.12). SS_TOOOLD
# is one patch below the floor, for the below-floor case.
SS_FLOOR="$(sed -n 's/^NCZ_SCREENSAVERS_MIN_VERSION=//p' "$ROOT/build/screensavers-version.env" | tr -d '"' | tr -d '[:space:]')"
SS_FLOOR="${SS_FLOOR:-0.8.12}"
SS_TOOOLD="$(printf '%s' "$SS_FLOOR" | awk -F. '{ $NF = $NF - 1; print }' OFS=.)"

W="$(mktemp -d -t verifier-test.XXXXXX)"
trap 'rm -rf "$W"' EXIT
KVER=7.2.8-sky1-ncz
ACCT_HASH="$(openssl passwd -6 -salt gateSalt1 gatepw 2>/dev/null || echo '$6$gateSalt1$unavailable')"
PASS=0; FAILS=0

build_root() {   # $1 = root dir to populate with a healthy installed system
    local r="$1" f
    mkdir -p "$r/usr/lib/firmware/arm/mali/arch12.8" "$r/usr/lib/modules/$KVER/updates/dkms" \
             "$r/usr/lib/modules/$KVER/kernel/drivers/media/platform/cix" "$r/usr/src/aipu-6.2.0" \
             "$r/usr/sbin" "$r/usr/bin" "$r/var/lib/dpkg" "$r/usr/lib/aarch64-linux-gnu/dri"
    ln -s usr/lib "$r/lib"
    for f in av1dec avs2dec avsdec h264dec h264enc hevcdec hevcenc jpegdec jpegenc mpeg2dec mpeg4dec vc1dec vp8dec vp8enc vp9dec vp9enc; do
        echo fw > "$r/usr/lib/firmware/$f.fwb"
    done
    echo fw > "$r/usr/lib/firmware/dsp_fw.bin"
    echo fw > "$r/usr/lib/firmware/arm/mali/arch12.8/mali_csffw.bin"
    printf 'junk\0006.2.0\000AIPU KMD (v%%s) probe start...\000more' | xz -c > "$r/usr/lib/modules/$KVER/updates/dkms/aipu.ko.xz"
    printf 'amvx' | xz -c > "$r/usr/lib/modules/$KVER/kernel/drivers/media/platform/cix/amvx.ko.xz"
    printf 'updates/dkms/aipu.ko.xz:\nkernel/drivers/media/platform/cix/amvx.ko.xz:\n' > "$r/usr/lib/modules/$KVER/modules.dep"
    echo x > "$r/usr/src/aipu-6.2.0/dkms.conf"
    mkdir -p "$r/var/lib/dkms/aipu/6.2.0/$KVER"
    mkdir -p "$r/usr/local/lib/cix-installer" "$r/usr/lib/modules/7.3.0-rc3-sky1-ncz"
    mkdir -p "$r/usr/local/lib/cix-installer/assets/npu"
    cp "$ROOT/assets/npu/ssdt-npucre.asl" "$r/usr/local/lib/cix-installer/assets/npu/"
    printf 'SSDT' > "$r/usr/local/lib/cix-installer/assets/npu/ssdt-npucre.aml"
    printf '\nCIXH4010\nCIXH4010\nCIXH4010\n' >> "$r/usr/local/lib/cix-installer/assets/npu/ssdt-npucre.aml"
    mkdir -p "$r/boot"
    ln -s "vmlinuz-$KVER" "$r/boot/vmlinuz"
    printf 'x' > "$r/usr/lib/modules/7.3.0-rc3-sky1-ncz/modules.dep"   # older kernel must be ignored
    echo x > "$r/usr/sbin/dkms"; echo x > "$r/usr/bin/ffmpeg"
    printf 'ln -sf $_d /dev/video-cixdec0\nln -sf $_e /dev/video-cixenc0\n' > "$r/usr/bin/load-modules.sh"
    printf 'xx h264_v4l2m2m xx' > "$r/usr/lib/aarch64-linux-gnu/libavcodec.so.62.1.100"
    printf 'Package: google-chrome-stable\nStatus: install ok installed\n\nPackage: chromium-ncz-sky1\nStatus: install ok installed\n\n' > "$r/var/lib/dpkg/status"
    mkdir -p "$r/etc"; echo ncz-acrab-1717 > "$r/etc/hostname"
    printf '127.0.0.1\tlocalhost\n127.0.1.1\tncz-acrab-1717\n::1\t\tlocalhost ip6-localhost ip6-loopback\n' > "$r/etc/hosts"
    ln -sf ../run/systemd/resolve/stub-resolv.conf "$r/etc/resolv.conf"
    # bing wallpaper prefetch
    mkdir -p "$r/usr/local/bin" "$r/usr/lib/systemd/user" "$r/etc/systemd/user/timers.target.wants" "$r/opt/singularity/lib/singularity/plugins/wallpapers-bing"
    echo x > "$r/usr/local/bin/ncz-wallpaper-bing"
    ln -s ncz-wallpaper-bing "$r/usr/local/bin/singularity-wallpaper-bing"
    echo x > "$r/usr/local/bin/ncz-wallpaper-ocs"
    ln -s ncz-wallpaper-ocs "$r/usr/local/bin/singularity-wallpaper-ocs"
    for u in ncz-wallpaper-bing.service ncz-wallpaper-bing.timer ncz-wallpaper-bing-daily.timer; do echo x > "$r/usr/lib/systemd/user/$u"; done
    ln -s /usr/lib/systemd/user/ncz-wallpaper-bing.timer "$r/etc/systemd/user/timers.target.wants/ncz-wallpaper-bing.timer"
    ln -s /usr/lib/systemd/user/ncz-wallpaper-bing-daily.timer "$r/etc/systemd/user/timers.target.wants/ncz-wallpaper-bing-daily.timer"
    printf 'xx Bing Preferred Region xx' > "$r/opt/singularity/lib/singularity/plugins/wallpapers-bing/libwallpapers-bing.so"
    mkdir -p "$r/opt/singularity/lib/singularity/plugins/sensors"
    printf 'xx sensors_contrast_ensure_contrast xx' > "$r/opt/singularity/lib/singularity/plugins/sensors/libsensors.so"
    # release identity + final ldconfig (common to both architectures)
    mkdir -p "$r/usr/local/lib/cix-installer" "$r/etc/systemd/system/ldconfig.service.d"
    echo "${TEST_ARCH:-arm64}" > "$r/usr/local/lib/cix-installer/BUILD_ARCH"
    echo "2026.09.29-abcdef0" > "$r/usr/local/lib/cix-installer/BUILD_VERSION"
    printf 'NCZ_PRODUCT_NAME="%s"\nNCZ_RELEASE_VERSION="%s"\nNCZ_RELEASE_CODENAME="%s"\n' \
        "$NCZ_PRODUCT_NAME" "$NCZ_RELEASE_VERSION" "$NCZ_RELEASE_CODENAME" > "$r/usr/local/lib/cix-installer/RELEASE"
    printf '%s %s %s Desktop\n' "$NCZ_PRODUCT_NAME" "$NCZ_RELEASE_VERSION" "$NCZ_RELEASE_CODENAME" > "$r/etc/issue"
    printf '[Service]\nSuccessExitStatus=1\n' > "$r/etc/systemd/system/ldconfig.service.d/10-ncz-tolerate-race.conf"
    echo x > "$r/etc/ld.so.cache"; echo x > "$r/etc/.updated"
    # sshd: Include first, password login in the NCZ drop-in (as 35-ssh.sh / extract-rootfs.sh write it)
    mkdir -p "$r/etc/ssh/sshd_config.d"
    printf 'Include /etc/ssh/sshd_config.d/*.conf\nKbdInteractiveAuthentication no\nUsePAM yes\n' > "$r/etc/ssh/sshd_config"
    printf 'PasswordAuthentication yes\n' > "$r/etc/ssh/sshd_config.d/10-ncz-fleet.conf"
    # never-software-render pieces (common)
    mkdir -p "$r/usr/local/bin" "$r/usr/bin" "$r/etc/systemd/system/multi-user.target.wants" "$r/opt/singularity/bin"
    echo '#!/bin/sh' > "$r/usr/local/bin/ncz-gpu-hw-present"
    printf '#!/bin/sh\n# --require-hardware\n' > "$r/usr/bin/ncz-gpu-status"
    echo x > "$r/etc/systemd/system/ncz-gpu-health.service"; ln -s /etc/systemd/system/ncz-gpu-health.service "$r/etc/systemd/system/multi-user.target.wants/ncz-gpu-health.service"
    echo 'NCZ_ALLOW_SOFTWARE_FALLBACK' > "$r/usr/local/bin/ncz-gpu-env"
    echo 'hw_render_device_present() { :; }' > "$r/opt/singularity/bin/singularity-labwc-session"
    if [ "${TEST_ARCH:-arm64}" = arm64 ]; then
        mkdir -p "$r/opt/cixgpu-compat/share/glvnd/egl_vendor.d" "$r/etc/glvnd/egl_vendor.d"
        echo '{}' > "$r/opt/cixgpu-compat/share/glvnd/egl_vendor.d/40_cix.json"
        ln -s /opt/cixgpu-compat/share/glvnd/egl_vendor.d/40_cix.json "$r/etc/glvnd/egl_vendor.d/10_cix.json"
        # Serial login and the menu extracted from the ESP.
        mkdir -p "$r/etc/systemd/system/getty.target.wants" "$r/usr/local/sbin"
        ln -s /usr/lib/systemd/system/serial-getty@.service "$r/etc/systemd/system/getty.target.wants/serial-getty@ttyAMA0.service"
        printf '%s\n' 'use_graphics_for linux,grub' 'resolution max' 'menuentry "NCZ-OS" {' '    icon /EFI/BOOT/themes/cygnus/os_ncz.png' '    options "root=PARTUUID=abcd console=ttyAMA0,115200 console=tty0 sky1_pcie_native=off pcie_pnp_en"' '}' > "$r/refind.conf"
        . "$ROOT/build/lib/kernel-lines.sh"
        printf 'menuentry "NCZ-OS Rescue" {\n    loader /ncz/%s-%s-%s/vmlinuz\n    initrd /ncz/%s-%s-%s/initrd\n    icon /EFI/BOOT/themes/cygnus/os_ncz.png\n}\n' \
            "$(ncz_kl_recovery_kver arm64)" "$(printf 'c%.0s' $(seq 64))" "$(printf 'd%.0s' $(seq 64))" \
            "$(ncz_kl_recovery_kver arm64)" "$(printf 'c%.0s' $(seq 64))" "$(printf 'd%.0s' $(seq 64))" >> "$r/refind.conf"
        # Both Sky1 contract lines ship on every image (verify-installed-target.sh, arm64 kernel check).
        . "$ROOT/build/lib/kernel-lines.sh"
        local _akv
        for _akv in "$(ncz_kl_kver stable arm64)" "$(ncz_kl_kver next arm64)"; do
            mkdir -p "$r/usr/lib/modules/$_akv" "$r/boot"
            echo x > "$r/boot/vmlinuz-$_akv"; echo x > "$r/boot/initrd.img-$_akv"
        done
        # Sky1-only NCZ Chromium VPU tour slide (verifier section (ix)); the four
        # common slides are created below for both architectures.
        mkdir -p "$r/opt/singularity/share/singularity/tour"
        printf '[Slide]\nOrder=85\nTitle=x\nBody=x\nScene=launcher\n' > "$r/opt/singularity/share/singularity/tour/85-ncz-chromium-vpu.slide"
    fi
    # sudo
    printf 'Package: sudo\nStatus: install ok installed\n\n' >> "$r/var/lib/dpkg/status"
    mkdir -p "$r/usr/share/keyrings" "$r/etc/apt/sources.list.d"
    echo fixture > "$r/usr/share/keyrings/debian-archive-keyring.pgp"   # layout of debian-archive-keyring 2025.1
    ln -sf debian-archive-keyring.pgp "$r/usr/share/keyrings/debian-archive-keyring.gpg"
    cat > "$r/etc/apt/sources.list.d/ncz-base.sources" <<'APTBASE'
Types: deb
URIs: https://deb.debian.org/debian
Suites: forky
Components: main contrib non-free non-free-firmware
Signed-By: /usr/share/keyrings/debian-archive-keyring.gpg
APTBASE
    # NCZ/Debian apt separation (r201): pins, ONE enabled NCZ repo (R2 disabled), ncz-apt-policy installed
    mkdir -p "$r/etc/apt/preferences.d" "$r/etc/apt/sources.list.d"
    : > "$r/etc/apt/preferences.d/empty.pref"
    ( . "$ROOT/post-install/lib/kernel-purity.sh"; ncz_kernel_purity_pin_text > "$r/etc/apt/preferences.d/00-ncz-kernel-purity.pref"
      . "$ROOT/post-install/lib/apt-separation.sh"; ncz_apt_separation_pin_text > "$r/etc/apt/preferences.d/$NCZ_APT_PIN_NAME" )
    echo 'deb [signed-by=/x] https://packages.buildkite.com/ncz-os/ncz/any/ any main' > "$r/etc/apt/sources.list.d/ncz-os-apt-buildkite.list"
    echo 'deb [signed-by=/x] https://pub-d7b784e01679403d9c70fcd23fff5b96.r2.dev any main' > "$r/etc/apt/sources.list.d/ncz-os-apt-r2.list.disabled"
    printf 'Package: ncz-apt-policy\nStatus: install ok installed\nVersion: 1.0.1\n\n' >> "$r/var/lib/dpkg/status"
    for f in ncz-kernel-stable ncz-kernel-next ncz-t2-sleep; do
        [ "$f" != ncz-t2-sleep ] || [ "${TEST_ARCH:-arm64}" = amd64 ] || continue
        printf 'Package: %s\nStatus: install ok installed\nVersion: 1\n\n' "$f" >> "$r/var/lib/dpkg/status"
    done
    # network firmware packages named in manifests/net-firmware.tsv (13-firmware-bom)
    while IFS= read -r f; do
        printf 'Package: %s\nArchitecture: all\nStatus: install ok installed\n\n' "$f" >> "$r/var/lib/dpkg/status"
    done < <(awk -F'\t' '!/^[[:space:]]*(#|$)/ && NF==5 {print $3}' "$ROOT/manifests/net-firmware.tsv" | sort -u)
    # the rest of the firmware BOM + systemd-coredump (verifier (fw-bom) check)
    { grep -hvE '^[[:space:]]*(#|$)' "$ROOT/manifests/firmware.pkgs" | awk '{print $1}'; echo systemd-coredump; } | sort -u | while IFS= read -r f; do
        grep -q "^Package: $f\$" "$r/var/lib/dpkg/status" || printf 'Package: %s\nArchitecture: all\nStatus: install ok installed\n\n' "$f" >> "$r/var/lib/dpkg/status"
    done
    mkdir -p "$r/etc"; printf 'root:x:0:\nsudo:x:27:nczuser\n' > "$r/etc/group"
    # the installed ESP's graphics trees (menu-gfx): icons and the Cygnus theme next to refind.conf
    printf '%s\n' "::/EFI/BOOT/icons/boot_linux.png" "::/EFI/BOOT/themes/cygnus/theme.conf" "::/EFI/BOOT/themes/cygnus/background-1920x1080.png" "::/EFI/BOOT/themes/cygnus/os_ncz.png" > "$r/esp-ncz.list"
    # the operator's account (iv-a): a login shell, uid 1000, a real sha512 hash of the password "gatepw"
    printf 'root:x:0:0:root:/root:/bin/bash\nsshd:x:100:65534::/run/sshd:/usr/sbin/nologin\nnczuser:x:1000:1000:nczuser,,,:/home/nczuser:/bin/bash\n' > "$r/etc/passwd"
    printf 'root:*:20000:0:99999:7:::\nnczuser:%s:20000:0:99999:7:::\n' "$ACCT_HASH" > "$r/etc/shadow"
    # media stack: no VA driver, mpv on V4L2
    mkdir -p "$r/etc/mpv"
    echo 'hwdec=v4l2m2m-copy' > "$r/etc/mpv/mpv.conf"
    # Sky1 audio autoswitch
    mkdir -p "$r/usr/local/bin" "$r/etc/systemd/user/graphical-session.target.wants"
    printf "def hda_cards():\n    pass\ndef analog_device(c):\n    pass\n" > "$r/usr/local/bin/ncz-sky1-audio-autoswitch"
    echo x > "$r/etc/systemd/user/ncz-sky1-audio-autoswitch.service"
    echo x > "$r/usr/bin/pactl"
    ln -s /etc/systemd/user/ncz-sky1-audio-autoswitch.service "$r/etc/systemd/user/graphical-session.target.wants/ncz-sky1-audio-autoswitch.service"
    # ncz-screensavers
    mkdir -p "$r/usr/local/lib/cix-installer/manifests" "$r/usr/lib/ncz-screensavers" "$r/usr/libexec" "$r/usr/lib/systemd/user" \
             "$r/usr/share/glib-2.0/schemas" "$r/usr/share/ncz-screensavers" "$r/etc/systemd/user/graphical-session.target.wants" \
             "$r/usr/share/applications" "$r/usr/bin"
    echo ncz-screensavers > "$r/usr/local/lib/cix-installer/manifests/install-extra.pkgs"
    for n in $(seq 1 84); do echo x > "$r/usr/lib/ncz-screensavers/hack${n}_gles3"; done
    echo x > "$r/usr/bin/ncz-screensaver"
    echo x > "$r/usr/libexec/ncz-screensaver-idled"; echo x > "$r/usr/libexec/ncz-screensaver-run"
    # Real-shape 0.8.16 feed policy markers (verifier section (f4)). The test
    # never executes the feed; it only greps these text markers.
    cat > "$r/usr/libexec/ncz-screensaver-feed" <<'SSFEED'
"weak_lock_fps": WEAK_LOCK_FPS,
DEFAULT_LOCK_FPS = 30
DEFAULT_RENDER_DIV = 1
LFS_FLAG_PAUSE
DEFAULT_FREEZE_MODE = "prompt"
SSFEED
    mkdir -p "$r/usr/libexec/ncz-screensavers"; echo x > "$r/usr/libexec/ncz-screensavers/ncz-screensaver-calibrate"
    echo x > "$r/usr/lib/systemd/user/ncz-screensaver-idled.service"
    # Real-shape schema with the operator-mandated default saver (blackhole_gles3).
    # 84 hack binaries (the ship set) but only 74 catalogue rows: the catalogue is
    # the operator-visible set; the binaries also include helpers (smoke, transition).
    cat > "$r/usr/share/glib-2.0/schemas/dev.ncz.screensaver.gschema.xml" <<'GSCHEMA'
<?xml version="1.0" encoding="UTF-8"?>
<schemalist>
  <schema id="dev.ncz.screensaver" path="/dev/ncz/screensaver/">
    <key name="mode" type="s">
      <default>'one'</default>
    </key>
    <key name="hack-id" type="s">
      <default>'blackhole_gles3'</default>
    </key>
    <key name="hack-idle-delay" type="i">
      <default>300</default>
    </key>
    <key name="lock-delay" type="i">
      <default>60</default>
    </key>
  </schema>
</schemalist>
GSCHEMA
    # 74-row catalogue: tab-separated, 3 fields per row, Title always set.
    : > "$r/usr/share/ncz-screensavers/hacks.tsv"
    for n in $(seq 1 74); do
        printf 'hack%s_gles3\tTitle %s\tshort\n' "$n" "$n" >> "$r/usr/share/ncz-screensavers/hacks.tsv"
    done
    printf 'GSettings dev.ncz.screensaver blob' > "$r/usr/share/glib-2.0/schemas/gschemas.compiled"
    # The effective-default override 62-cygnus-screensaver-default.sh writes at
    # install time (the package schema default is mode='off' -- no animated
    # saver -- so this is what makes "default saver = blackhole" true).
    printf "[dev.ncz.screensaver]\nmode='one'\nhack-id='blackhole_gles3'\nblackhole-color-mode='cygnus'\n" \
        > "$r/usr/share/glib-2.0/schemas/99-ncz-cygnus-screensaver.gschema.override"
    # The idle-lock ordering override 63-ncz-idle-lock-order.sh writes at install
    # time (2026-10-11): the desktop lock (dev.sinty.lockscreen) must
    # fire strictly after the saver (hack-idle-delay 300 = lock 360), because
    # ext-session-lock-v1 is exclusive and a lock at/before the saver hides it.
    mkdir -p "$r/opt/singularity/share/glib-2.0/schemas"
    printf '[dev.sinty.lockscreen]\nidle-delay=360\n' \
        > "$r/opt/singularity/share/glib-2.0/schemas/99-ncz-idle-lock-order.gschema.override"
    # NCZ tour slides installed by 51-ncz-tour-slides.sh (verifier section (ix))
    mkdir -p "$r/opt/singularity/share/singularity/tour"
    for s in 55-ncz-wallpapers 56-ncz-online-wallpapers 65-ncz-screensavers 75-ncz-lock; do
        printf '[Slide]\nOrder=1\nTitle=x\nBody=x\nScene=settings\n' > "$r/opt/singularity/share/singularity/tour/$s.slide"
    done
    # NCZ first-login tour guard + autostart entry (verifier section (ixa))
    mkdir -p "$r/etc/xdg/autostart"
    printf '[Desktop Entry]\nType=Application\nExec=/usr/local/bin/ncz-first-login-tour show\nOnlyShowIn=Singularity;\n' \
        > "$r/etc/xdg/autostart/ncz-first-login-tour.desktop"
    printf '#!/bin/sh\n: "${XDG_STATE_HOME:-$HOME/.local/state}"\n' \
        > "$r/usr/local/bin/ncz-first-login-tour"
    printf '[dev.sinty.desktop]\nshow-tour=false\n' \
        > "$r/opt/singularity/share/glib-2.0/schemas/99-ncz-defaults.gschema.override"
    ln -s /usr/lib/systemd/user/ncz-screensaver-idled.service "$r/etc/systemd/user/graphical-session.target.wants/ncz-screensaver-idled.service"
    printf 'Package: ncz-screensavers\nStatus: install ok installed\nVersion: %s\n\n' "$SS_FLOOR" >> "$r/var/lib/dpkg/status"
    mkdir -p "$r/var/lib/dpkg/info"
    printf '/usr/bin/ncz-screensaver\n/usr/libexec/ncz-screensaver-idled\n' > "$r/var/lib/dpkg/info/ncz-screensavers.list"
    # install options: every option selected (record as component-selector.sh writes it),
    # the recovery container + failsafe console (mgmt-container), the rescue marker
    mkdir -p "$r/etc/cix-installer" "$r/etc/systemd/nspawn" "$r/opt/ncz-failsafe/bin"
    # 61-chromium-icon.sh: the animated browser icons (Chrome everywhere, NCZ Chromium on Sky1)
    mkdir -p "$r/usr/share/icons/hicolor/scalable/apps"
    echo iride > "$r/usr/share/icons/hicolor/scalable/apps/google-chrome.iride"
    echo iride > "$r/usr/share/icons/hicolor/scalable/apps/chromium-ncz-sky1.iride"
    echo 'desktop,browsers,wallpaper-rotator,mgmt-container,rescue-partition' > "$r/etc/cix-installer/COMPONENTS"
    echo '[Exec]' > "$r/etc/systemd/nspawn/ncz-recovery.nspawn"
    echo x > "$r/etc/systemd/system/ncz-failsafe.service"
    echo x > "$r/opt/ncz-failsafe/bin/busybox"
    # 72-rescue-partition.sh records the kernel the partition carries: the RECOVERY kernel of this arch
    . "$ROOT/build/lib/kernel-lines.sh"
    printf 'PARTUUID=0000-test\nKVER=%s\n' "$(ncz_kl_recovery_kver "${TEST_ARCH:-arm64}")" > "$r/usr/local/lib/cix-installer/RESCUE_READY"
    # The ncz-boot-fixes package ships the nspawn default under its own
    # /usr/share tree (packaging/ncz-boot-fixes/root/usr/lib/systemd/nspawn)
    # and links it into /etc in EVERY install (packaging/ncz-boot-fixes/
    # activate), so the payload is present whatever was selected.
    mkdir -p "$r/usr/share/ncz-boot-fixes/defaults/systemd/nspawn"
    echo '[Exec]' > "$r/usr/share/ncz-boot-fixes/defaults/systemd/nspawn/ncz-recovery.nspawn"
}

run_case() {   # $1 = name, $2 = expected rc (0|1), $3 = mutation function name or "", $4 = optional regex the output must contain
    local name="$1" want="$2" mut="$3" r="$W/root-$RANDOM" img out rc
    build_root "$r"
    [ -n "$mut" ] && "$mut" "$r"
    img="$W/img-$RANDOM"; truncate -s 16M "$img"
    "$MKE2FS" -q -t ext4 -d "$r" "$img" 2>/dev/null || { echo "FAIL  $name: mke2fs"; FAILS=$((FAILS+1)); return; }
    out="$(env ${CASE_ENV:-} VERIFY_REFIND_MENU="$r/refind.conf" VERIFY_ESP_LISTING="$r/esp-ncz.list" "$VERIFIER" "$img" "$DEBUGFS" "${TEST_ARCH:-arm64}" 2>&1)"; rc=$?
    if [ "$rc" = "$want" ] && [ -n "${4:-}" ] && ! printf '%s\n' "$out" | grep >/dev/null -- "$4"; then
        echo "FAIL  $name: rc=$rc but the output lacks /$4/"; printf '%s\n' "$out" | sed 's/^/      /'; FAILS=$((FAILS+1))
    elif [ "$rc" = "$want" ]; then echo "PASS  $name (rc=$rc)"; PASS=$((PASS+1));
    else echo "FAIL  $name: rc=$rc want=$want"; printf '%s\n' "$out" | sed 's/^/      /'; FAILS=$((FAILS+1)); fi
    rm -rf "$r" "$img"
}

# install options (verifier section (opt))
m_opt_strip_mgmt()   { rm -f "$1/etc/systemd/nspawn/ncz-recovery.nspawn" "$1/etc/systemd/system/ncz-failsafe.service"; rm -rf "$1/opt/ncz-failsafe"; }
m_opt_strip_rescue() { rm -f "$1/usr/local/lib/cix-installer/RESCUE_READY"; }
m_opt_desktop_only() { echo 'desktop,browsers,wallpaper-rotator' > "$1/etc/cix-installer/COMPONENTS"; m_opt_strip_mgmt "$1"; m_opt_strip_rescue "$1"; }
m_opt_desktop_mgmt() { echo 'desktop,browsers,wallpaper-rotator,mgmt-container' > "$1/etc/cix-installer/COMPONENTS"; m_opt_strip_rescue "$1"; }
m_opt_none() {   # every option off: no desktop layer, no browsers, no recovery tiers, no rescue partition
    echo none > "$1/etc/cix-installer/COMPONENTS"; m_opt_strip_mgmt "$1"; m_opt_strip_rescue "$1"
    rm -rf "$1/opt/singularity" "$1/etc/mpv" "$1/usr/local/bin/ncz-sky1-audio-autoswitch" "$1/usr/local/bin/ncz-wallpaper-bing" "$1/usr/local/bin/ncz-gpu-env"
    sed -i '/^Package: google-chrome-stable$/,+2d; /^Package: chromium-ncz-sky1$/,+2d; /^Package: systemd-coredump$/,+3d' "$1/var/lib/dpkg/status"
}
m_opt_none_failsafe()  { m_opt_none "$1"; mkdir -p "$1/opt/ncz-failsafe/bin"; echo x > "$1/opt/ncz-failsafe/bin/busybox"; echo x > "$1/etc/systemd/system/ncz-failsafe.service"; }
m_opt_none_fsbox()     { m_opt_none_failsafe "$1"; echo 1 > "$1/etc/cix-installer/FAILSAFE_SELECTED"; }
m_opt_none_fsbox_missing() { m_opt_none "$1"; echo 1 > "$1/etc/cix-installer/FAILSAFE_SELECTED"; }
m_opt_full_fsoff()     { mkdir -p "$1/etc/ncz"; printf 'telnet=on\nssh=on\nfailsafe=off\n' > "$1/etc/ncz/remote-access.conf"; }
m_opt_full_fsoff_masked() { m_opt_full_fsoff "$1"; m_opt_full_no_failsafe "$1"; ln -s /dev/null "$1/etc/systemd/system/ncz-failsafe.service"; }
m_opt_none_marker()    { m_opt_none "$1"; printf 'PARTUUID=0000-test\n' > "$1/usr/local/lib/cix-installer/RESCUE_READY"; }
m_opt_full_no_marker() { m_opt_strip_rescue "$1"; }
m_opt_full_no_failsafe() { rm -rf "$1/opt/ncz-failsafe" "$1/etc/systemd/system/ncz-failsafe.service"; }
m_opt_full_empty_marker() { echo 'stale' > "$1/usr/local/lib/cix-installer/RESCUE_READY"; }
m_opt_no_record() { rm -f "$1/etc/cix-installer/COMPONENTS"; m_opt_strip_mgmt "$1"; }
# --- the nspawn entry: package default vs. a real (selected) entry ------------
# The ncz-boot-fixes package links /etc/systemd/nspawn/ncz-recovery.nspawn to
# its own defaults in EVERY install, so the link is not a selection signal.
m_ns_pkg_default() {   # mgmt OFF, but the package default link is there
    echo 'desktop,browsers,wallpaper-rotator' > "$1/etc/cix-installer/COMPONENTS"
    m_opt_strip_mgmt "$1"
    m_opt_strip_rescue "$1"
    ln -s /usr/share/ncz-boot-fixes/defaults/systemd/nspawn/ncz-recovery.nspawn \
        "$1/etc/systemd/nspawn/ncz-recovery.nspawn"
}
m_ns_regular_no_mgmt() {   # mgmt OFF, but a REAL entry is there: a miss
    m_ns_pkg_default "$1"
    rm -f "$1/etc/systemd/nspawn/ncz-recovery.nspawn"
    echo '[Exec]' > "$1/etc/systemd/nspawn/ncz-recovery.nspawn"
}
m_ns_pkg_default_mgmt() {  # mgmt ON, the package default link (and its payload)
    echo 'desktop,browsers,wallpaper-rotator,mgmt-container' > "$1/etc/cix-installer/COMPONENTS"
    m_opt_strip_rescue "$1"
    rm -f "$1/etc/systemd/nspawn/ncz-recovery.nspawn"
    ln -s /usr/share/ncz-boot-fixes/defaults/systemd/nspawn/ncz-recovery.nspawn \
        "$1/etc/systemd/nspawn/ncz-recovery.nspawn"
}
m_ns_missing_mgmt() {      # mgmt ON, the entry is gone entirely: a miss
    echo 'desktop,browsers,wallpaper-rotator,mgmt-container' > "$1/etc/cix-installer/COMPONENTS"
    m_opt_strip_rescue "$1"
    rm -f "$1/etc/systemd/nspawn/ncz-recovery.nspawn"
}
m_ns_dangling_mgmt() {     # mgmt ON, the entry points at nothing: a miss
    m_ns_missing_mgmt "$1"
    ln -s /usr/local/lib/cix-installer/assets/mgmt/gone.nspawn \
        "$1/etc/systemd/nspawn/ncz-recovery.nspawn"
}
m_ns_pkg_default_no_payload() {  # mgmt ON, the default link with no payload: a miss
    m_ns_pkg_default_mgmt "$1"
    rm -f "$1/usr/share/ncz-boot-fixes/defaults/systemd/nspawn/ncz-recovery.nspawn"
}
# A RELATIVE link into the packaged defaults: the target is resolved against
# the directory that holds the link, so it is the package default too.
# The link sits in /etc/systemd/nspawn/, so /usr/share/... is three levels up.
m_ns_relative_pkg_default() {
    m_ns_pkg_default_mgmt "$1"
    rm -f "$1/etc/systemd/nspawn/ncz-recovery.nspawn"
    ln -s ../../../usr/share/ncz-boot-fixes/defaults/systemd/nspawn/ncz-recovery.nspawn \
        "$1/etc/systemd/nspawn/ncz-recovery.nspawn"
}
# A relative link to a missing payload: still a miss.
m_ns_relative_dangling() {
    m_ns_missing_mgmt "$1"
    ln -s ../../../../usr/local/lib/cix-installer/assets/mgmt/gone.nspawn \
        "$1/etc/systemd/nspawn/ncz-recovery.nspawn"
}

m_no_serial_getty() { rm -f "$1/etc/systemd/system/getty.target.wants/serial-getty@ttyAMA0.service"; }
m_refresh_no_acpi_pcie() { sed -i 's/sky1_pcie_native=off //' "$1/refind.conf"; }
m_refresh_serial_last() { sed -i 's/console=ttyAMA0,115200 console=tty0 /console=tty0 console=ttyAMA0,115200 /' "$1/refind.conf"; }
m_no_fwb()      { rm -f "$1/usr/lib/firmware/hevcenc.fwb"; }
m_no_dsp()      { rm -f "$1/usr/lib/firmware/dsp_fw.bin"; }
m_old_aipu()    { printf 'junk\0005.11.0\000AIPU KMD (v%%s) probe start...\000' | xz -c > "$1/usr/lib/modules/$KVER/updates/dkms/aipu.ko.xz"; }
m_no_aipu()     { rm -f "$1/usr/lib/modules/$KVER/updates/dkms/aipu.ko.xz"; printf 'kernel/drivers/media/platform/cix/amvx.ko.xz:\n' > "$1/usr/lib/modules/$KVER/modules.dep"; }
m_no_src()      { rm -rf "$1/usr/src/aipu-6.2.0"; }
m_no_dkmsstate() { rm -rf "$1/var/lib/dkms/aipu/6.2.0/$KVER"; }
m_no_dkms()     { rm -f "$1/usr/sbin/dkms"; }
m_no_amvx()     { printf 'updates/dkms/aipu.ko.xz:\n' > "$1/usr/lib/modules/$KVER/modules.dep"; }
m_no_chrome()   { printf 'Package: chromium-ncz-sky1\nStatus: install ok installed\n\n' > "$1/var/lib/dpkg/status"; }
m_half_chrome() { printf 'Package: google-chrome-stable\nStatus: deinstall ok config-files\n\nPackage: chromium-ncz-sky1\nStatus: install ok installed\n\n' > "$1/var/lib/dpkg/status"; }
m_no_v4l2m2m()  { printf 'plain' > "$1/usr/lib/aarch64-linux-gnu/libavcodec.so.62.1.100"; }
m_va_and_mpv_vaapi() { echo x > "$1/usr/lib/aarch64-linux-gnu/dri/libcix_va_drv_video.so"; echo 'hwdec=vaapi' > "$1/etc/mpv/mpv.conf"; }
m_no_encnode()  { echo 'ln -sf $_d /dev/video-cixdec0' > "$1/usr/bin/load-modules.sh"; }
m_no_mpv()      { echo 'vo=gpu' > "$1/etc/mpv/mpv.conf"; }
m_mpv_vaapi_no_driver() { echo 'hwdec=vaapi' > "$1/etc/mpv/mpv.conf"; }
m_ss_missing()  { sed -i '/^Package: ncz-screensavers$/,+3d' "$1/var/lib/dpkg/status"; }
m_ss_hacks()    { rm -f "$1"/usr/lib/ncz-screensavers/hack1*_gles3; }
m_ss_noidled()  { rm -f "$1/etc/systemd/user/graphical-session.target.wants/ncz-screensaver-idled.service"; }
m_ss_oldidle()  { ln -s /usr/lib/systemd/user/ncz-idle-manager.service "$1/etc/systemd/user/graphical-session.target.wants/ncz-idle-manager.service"; }
m_ss_schema()   { printf 'nothing' > "$1/usr/share/glib-2.0/schemas/gschemas.compiled"; }
# (f4) lock-saver feed policy mutations
m_ss_feed_missing() { rm -f "$1/usr/libexec/ncz-screensaver-feed"; }
m_ss_feed_no_v2() { sed -i '/DEFAULT_SAVER_POLICY_REV = 2/d; /weak_lock_fps/d' "$1/usr/libexec/ncz-screensaver-feed"; }
m_ss_feed_oldfeed() { sed -i 's/^DEFAULT_LOCK_FPS = 30$/DEFAULT_LOCK_FPS = 8/; s/^DEFAULT_RENDER_DIV = 1$/DEFAULT_RENDER_DIV = 2/' "$1/usr/libexec/ncz-screensaver-feed"; }
m_ss_feed_wrong_fps() { sed -i 's/^DEFAULT_LOCK_FPS = 30$/DEFAULT_LOCK_FPS = 15/' "$1/usr/libexec/ncz-screensaver-feed"; }
m_ss_feed_render_div2() { sed -i 's/^DEFAULT_RENDER_DIV = 1$/DEFAULT_RENDER_DIV = 2/' "$1/usr/libexec/ncz-screensaver-feed"; }
m_ss_feed_no_pause() { sed -i '/LFS_FLAG_PAUSE/d' "$1/usr/libexec/ncz-screensaver-feed"; }
m_ss_feed_wrong_freeze() { sed -i 's/^DEFAULT_FREEZE_MODE = "prompt"$/DEFAULT_FREEZE_MODE = "timer"/' "$1/usr/libexec/ncz-screensaver-feed"; }
# The Singularity plugin ships in a SEPARATE package (ncz-screensavers-plugin):
# a pinned deb on the install medium (post-install/lib/ncz-screensavers-plugin.lock).
# The verifier requires it when the image pins it (the pin in the target's
# installer tree, or VERIFY_EXPECT_SS_PLUGIN=1) or when it is installed.
m_ssp_installed_no_so()       { m_ssp_pkg "$1"; rm -f "$1/opt/singularity/lib/singularity/plugins/screensaver/libscreensaver.so"; }
m_ssp_installed_no_pluginfile() { m_ssp_pkg "$1"; rm -f "$1/opt/singularity/lib/singularity/plugins/screensaver/screensaver.plugin"; }
# the plugin file must carry the installed version and an icon the package installs
m_ssp_installed_stale_version() { m_ssp_pkg "$1"; sed -i 's/^Version=.*/Version=0.0.1/' "$1/opt/singularity/lib/singularity/plugins/screensaver/screensaver.plugin"; }
m_ssp_installed_no_icon()     { m_ssp_pkg "$1"; rm -f "$1/opt/singularity/share/icons/hicolor/scalable/apps/dev.ncz.screensaver.svg"; }
m_ssp_installed_nofiles()     { m_ssp_pkg "$1"; rm -f "$1"/opt/singularity/lib/singularity/plugins/screensaver/*; }
m_ss_ref()      { printf 'Package: ncz-screensavers-gtk4-reference\nStatus: install ok installed\nVersion: 0.7.1\n\n' >> "$1/var/lib/dpkg/status"; }
m_ss_launcher() { rm -f "$1/usr/bin/ncz-screensaver"; }
m_ss_unrequested() { : > "$1/usr/local/lib/cix-installer/manifests/install-extra.pkgs"; m_ss_missing "$1"; }
# catalogue rows below the 74-title floor
m_ss_short_catalogue() { : > "$1/usr/share/ncz-screensavers/hacks.tsv"; for n in 1 2 3 4 5; do printf 'hack%s_gles3\tTitle %s\tshort\n' "$n" "$n" >> "$1/usr/share/ncz-screensavers/hacks.tsv"; done; }
# installed version below the floor in build/screensavers-version.env
m_ss_tooold()      { sed -i "s/^Version: ${SS_FLOOR}\$/Version: ${SS_TOOOLD}/" "$1/var/lib/dpkg/status"; }
# 62-cygnus-screensaver-default did not write the effective-default override
m_ss_no_override() { rm -f "$1/usr/share/glib-2.0/schemas/99-ncz-cygnus-screensaver.gschema.override"; }
# hack-id default != blackhole_gles3 (rule "default saver = blackhole")
m_ss_no_blackhole_default() {
    cat > "$1/usr/share/glib-2.0/schemas/dev.ncz.screensaver.gschema.xml" <<'GSCHEMA'
<?xml version="1.0" encoding="UTF-8"?>
<schemalist>
  <schema id="dev.ncz.screensaver" path="/dev/ncz/screensaver/">
    <key name="mode" type="s">
      <default>'one'</default>
    </key>
    <key name="hack-id" type="s">
      <default>'hyprsaver_donut_gles3'</default>
    </key>
  </schema>
</schemalist>
GSCHEMA
}
# the pinned ncz-screensavers-plugin installed by hook 59 (.so + .plugin +
# default-enabled override come together) -- the complete plugin state.
SSP_PIN_VER="$(sed -n 's/^NCZ_SSPLUGIN_VERSION=//p' "$ROOT/post-install/lib/ncz-screensavers-plugin.lock")"
m_ssp_pin()  { mkdir -p "$1/usr/local/lib/cix-installer/post-install/lib"; cp "$ROOT/post-install/lib/ncz-screensavers-plugin.lock" "$1/usr/local/lib/cix-installer/post-install/lib/"; }
m_ssp_pinned_missing()     { m_ssp_pin "$1"; }
m_ssp_pinned_ok()          { m_ssp_pin "$1"; m_ssp_pkg "$1"; }
m_ssp_pinned_wrongver()    { m_ssp_pin "$1"; m_ssp_pkg "$1"; sed -i "s/^Version: $SSP_PIN_VER\$/Version: 0.3.1/" "$1/var/lib/dpkg/status"; }
m_ssp_pinned_no_override() { m_ssp_pin "$1"; m_ssp_pkg "$1"; rm -f "$1/opt/singularity/share/glib-2.0/schemas/99-zz-ncz-screensaver-plugin.gschema.override"; }
m_ssp_pinned_no_ss_entry() { m_ssp_pin "$1"; m_ssp_pkg "$1"; printf "enabled-plugins=['sensors']\n" > "$1/opt/singularity/share/glib-2.0/schemas/99-zz-ncz-screensaver-plugin.gschema.override"; }
m_amd64_ssp_pinned_ok()    { m_amd64_strip "$1"; m_ssp_pinned_ok "$1"; }
m_amd64_ssp_pinned_missing() { m_amd64_strip "$1"; m_ssp_pin "$1"; }
m_ssp_pkg() {
    printf 'Package: ncz-screensavers-plugin\nStatus: install ok installed\nVersion: %s\n\n' "$SSP_PIN_VER" >> "$1/var/lib/dpkg/status"
    mkdir -p "$1/opt/singularity/lib/singularity/plugins/screensaver" "$1/opt/singularity/share/glib-2.0/schemas"
    echo x > "$1/opt/singularity/lib/singularity/plugins/screensaver/libscreensaver.so"
    printf '[Plugin]\nModule=screensaver\nVersion=%s\nIcon=dev.ncz.screensaver\nX-Singularity-Category=lock\n' "$SSP_PIN_VER" \
        > "$1/opt/singularity/lib/singularity/plugins/screensaver/screensaver.plugin"
    mkdir -p "$1/opt/singularity/share/icons/hicolor/scalable/apps"
    echo '<svg/>' > "$1/opt/singularity/share/icons/hicolor/scalable/apps/dev.ncz.screensaver.svg"
    printf "enabled-plugins='screensaver'\n" > "$1/opt/singularity/share/glib-2.0/schemas/99-zz-ncz-screensaver-plugin.gschema.override"
    mkdir -p "$1/opt/singularity/bin"
    printf 'Plugins without a category\nScreensaver and Lock\n' > "$1/opt/singularity/bin/singularity-desktop"
}
# the lock category needs the row in the installed shell
m_ssp_installed_no_shell_row() { m_ssp_pin "$1"; m_ssp_pkg "$1"; printf 'Plugins without a category\n' > "$1/opt/singularity/bin/singularity-desktop"; }
m_ssp_installed_old_category() { m_ssp_installed_no_shell_row "$1"; sed -i 's/^X-Singularity-Category=.*/X-Singularity-Category=tools/' "$1/opt/singularity/lib/singularity/plugins/screensaver/screensaver.plugin"; }
# Stanza-scoped edits: from the Package line up to the blank line ending it,
# so the mutation holds whatever fields sit between Package and Status.
m_no_fw_mediatek() { sed -i '/^Package: firmware-mediatek$/,/^$/d' "$1/var/lib/dpkg/status"; }
m_half_fw_realtek() { sed -i '/^Package: firmware-realtek$/,/^$/s/install ok installed/deinstall ok config-files/' "$1/var/lib/dpkg/status"; }
m_amd64_strip_no_iwlwifi() { m_amd64_strip "$1"; sed -i '/^Package: firmware-iwlwifi$/,/^$/d' "$1/var/lib/dpkg/status"; }
# amd64 keeps the full firmware.pkgs BOM (firmware-ipw2x00 included), so a
# licence-preinst "install ok not-installed" must still fail there.
m_amd64_fw_notinst_ipw() { m_amd64_strip "$1"; sed -i '/^Package: firmware-ipw2x00$/,/^$/s/install ok installed/install ok not-installed/' "$1/var/lib/dpkg/status"; }
m_fw_notinst_ipw() { sed -i '/^Package: firmware-ipw2x00$/,/^$/s/install ok installed/install ok not-installed/' "$1/var/lib/dpkg/status"; }
m_no_coredump()    { sed -i '/^Package: systemd-coredump$/,/^$/d' "$1/var/lib/dpkg/status"; }
m_no_installed_list() { sed -i 's/install ok installed/deinstall ok config-files/' "$1/var/lib/dpkg/status"; }
m_no_sudo()     { sed -i '/^Package: sudo$/,+2d' "$1/var/lib/dpkg/status"; }
m_sudo_empty()  { printf 'root:x:0:\nsudo:x:27:\n' > "$1/etc/group"; }
m_aud_nodaemon() { rm -f "$1/usr/local/bin/ncz-sky1-audio-autoswitch"; }
m_aud_dponly()   { printf "# ncz_sky1_analog only in a comment\n" > "$1/usr/local/bin/ncz-sky1-audio-autoswitch"; }
m_aud_nounit()   { rm -f "$1/etc/systemd/user/ncz-sky1-audio-autoswitch.service"; }
m_aud_noenable() { rm -f "$1/etc/systemd/user/graphical-session.target.wants/ncz-sky1-audio-autoswitch.service"; }
m_aud_nopactl()  { rm -f "$1/usr/bin/pactl"; }
m_hn_setup()    { echo ncz-setup > "$1/etc/hostname"; }
m_hn_machex()   { echo ncz-20e7bc > "$1/etc/hostname"; }
m_hn_upper()    { echo NCZ-Acrab-1717 > "$1/etc/hostname"; }
m_rc_stubcopy() { rm -f "$1/etc/resolv.conf"; printf '# This is /run/systemd/resolve/stub-resolv.conf managed by man:systemd-resolved(8).\nnameserver 127.0.0.53\nsearch builder.example\n' > "$1/etc/resolv.conf"; }
m_rc_static()   { rm -f "$1/etc/resolv.conf"; printf '# install-time DNS\nnameserver 9.9.9.9\noptions timeout:2 attempts:3\n' > "$1/etc/resolv.conf"; }
m_rc_empty()    { rm -f "$1/etc/resolv.conf"; : > "$1/etc/resolv.conf"; }
m_rc_missing()  { rm -f "$1/etc/resolv.conf"; }
m_hosts_other() { printf '127.0.1.1\tbuilder.example builder\n' >> "$1/etc/hosts"; }
m_hosts_fqdn()  { printf '127.0.1.1\tncz-acrab-1717.localdomain ncz-acrab-1717\n' >> "$1/etc/hosts"; }
m_wp_nohelper() { rm -f "$1/usr/local/bin/ncz-wallpaper-bing"; }
m_wp_ocs_nohelper() { rm -f "$1/usr/local/bin/ncz-wallpaper-ocs"; }
m_wp_ocs_nolink() { rm -f "$1/usr/local/bin/singularity-wallpaper-ocs"; }
m_wp_nolink()   { rm -f "$1/usr/local/bin/singularity-wallpaper-bing"; }
m_wp_nounit()   { rm -f "$1/usr/lib/systemd/user/ncz-wallpaper-bing-daily.timer"; }
m_wp_noenable() { rm -f "$1/etc/systemd/user/timers.target.wants/ncz-wallpaper-bing.timer"; }
m_wp_stale()    { printf 'old plugin build' > "$1/opt/singularity/lib/singularity/plugins/wallpapers-bing/libwallpapers-bing.so"; }
m_wp_noplugin() { rm -f "$1/opt/singularity/lib/singularity/plugins/wallpapers-bing/libwallpapers-bing.so"; }
m_sens_stale()  { printf 'old sensors build' > "$1/opt/singularity/lib/singularity/plugins/sensors/libsensors.so"; }
m_sens_missing() { rm -f "$1/opt/singularity/lib/singularity/plugins/sensors/libsensors.so"; }
m_tour_slides_missing() { rm -f "$1/opt/singularity/share/singularity/tour/75-ncz-lock.slide"; }
m_tour_vpu_missing() { rm -f "$1/opt/singularity/share/singularity/tour/85-ncz-chromium-vpu.slide"; }
m_tour_entry_missing() { rm -f "$1/etc/xdg/autostart/ncz-first-login-tour.desktop"; }
m_tour_guard_missing() { rm -f "$1/usr/local/bin/ncz-first-login-tour"; }
m_tour_switch_on() { printf '[dev.sinty.desktop]\nshow-tour=true\n' > "$1/opt/singularity/share/glib-2.0/schemas/99-ncz-defaults.gschema.override"; }
# (sinty) the wiring check reads the IMAGE, never the host: a 7.4.x desktop default
# kernel carrying sinty_scheduler is wired only when /usr/libexec/sinty-schedd is
# present inside the evidence image. Both directions are asserted below, so a check
# that consults the host filesystem instead of the image fails one of them.
m_sinty_base() {
    mkdir -p "$1/usr/local/lib/cix-installer/assets/kernel"
    cat > "$1/usr/local/lib/cix-installer/assets/kernel/KERNEL-LINES" <<'EOF'
DEFAULT_LINE_desktop=line1
KVER_line1_arm64=7.4.0-test
EOF
    mkdir -p "$1/usr/lib/modules/7.4.0-test"
    printf 'sinty_scheduler.ko:\n' > "$1/usr/lib/modules/7.4.0-test/modules.dep"
    echo desktop > "$1/usr/local/lib/cix-installer/BUILD_VARIANT"
    rm -f "$1/usr/libexec/sinty-schedd"
}
m_sinty_daemon_missing() { m_sinty_base "$1"; }
m_sinty_daemon_present() {
    m_sinty_base "$1"
    mkdir -p "$1/usr/libexec"
    : > "$1/usr/libexec/sinty-schedd"
}
m_id_arch()     { echo arm64 > "$1/usr/local/lib/cix-installer/BUILD_ARCH"; }
m_id_release()  { echo 'NCZ_PRODUCT_NAME="Other"' > "$1/usr/local/lib/cix-installer/RELEASE"; }
m_apt_nopin()    { rm -f "$1/etc/apt/preferences.d/10-ncz-origin-separation.pref"; }
m_apt_tworepos() { mv "$1/etc/apt/sources.list.d/ncz-os-apt-r2.list.disabled" "$1/etc/apt/sources.list.d/ncz-os-apt-r2.list"; }
m_no_kernel_next() { sed -i '/^Package: ncz-kernel-next$/,/^$/d' "$1/var/lib/dpkg/status"; }
m_no_t2_sleep() { m_amd64_strip "$1"; sed -i '/^Package: ncz-t2-sleep$/,/^$/d' "$1/var/lib/dpkg/status"; }
m_apt_nopolicy() { sed -i '/^Package: ncz-apt-policy$/,/^$/d' "$1/var/lib/dpkg/status"; }
m_ld_dropin()   { rm -f "$1/etc/systemd/system/ldconfig.service.d/10-ncz-tolerate-race.conf"; }
m_ld_stamp()    { rm -f "$1/etc/.updated"; }
m_leak_getty()  { mkdir -p "$1/etc/systemd/system/getty.target.wants"; ln -s /lib/systemd/system/serial-getty@.service "$1/etc/systemd/system/getty.target.wants/serial-getty@ttyAMA0.service"; }
m_leak_perf()   { mkdir -p "$1/etc/systemd/system/graphical.target.wants"; ln -s /etc/systemd/system/ncz-performance-mode.service "$1/etc/systemd/system/graphical.target.wants/ncz-performance-mode.service"; }
m_leak_display() { mkdir -p "$1/etc/systemd/system/sysinit.target.wants"; ln -s /etc/systemd/system/cix-detect-display.service "$1/etc/systemd/system/sysinit.target.wants/cix-detect-display.service"; }
m_leak_dracut()  { mkdir -p "$1/etc/dracut.conf.d"; printf 'add_drivers+=" linlon-dp trilin-dpsub "\n' > "$1/etc/dracut.conf.d/10-ncz-sky1.conf"; }
m_amd64_strip() {   # what an x86 install does NOT have: everything Sky1
    rm -rf "$1/usr/lib/firmware" "$1/usr/src/aipu-6.2.0" "$1/usr/lib/aarch64-linux-gnu" "$1/usr/bin/load-modules.sh" \
           "$1/etc/mpv" "$1/usr/local/bin/ncz-sky1-audio-autoswitch" "$1/etc/systemd/user/ncz-sky1-audio-autoswitch.service"
    rm -f "$1/etc/systemd/user/graphical-session.target.wants/ncz-sky1-audio-autoswitch.service"
    . "$ROOT/build/lib/kernel-lines.sh"
    local stable next def k
    stable="$(ncz_kl_kver stable amd64)"; next="$(ncz_kl_kver next amd64)"
    def="$(ncz_kl_default_kver desktop amd64)"
    rm -rf "$1/usr/lib/modules"; mkdir -p "$1/usr/lib/modules/$stable/updates/dkms" "$1/usr/lib/modules/$next/updates/dkms"
    mkdir -p "$1/etc/ncz" "$1/boot"
    printf 'desktop\n' > "$1/etc/ncz/flavour"
    mkdir -p "$1/usr/lib/firmware/intel/vpu" \
        "$1/usr/local/lib/cix-installer/assets/nvidia" "$1/usr/local/lib/cix-installer/post-install/lib"
    for k in "$stable" "$next"; do
        printf 'intel_vpu.ko:\nupdates/dkms/t2smc.ko:\nupdates/dkms/t2gmux.ko:\n' > "$1/usr/lib/modules/$k/modules.dep"
        printf 'kernel\n' > "$1/boot/vmlinuz-$k"
        printf 'initrd\n' > "$1/boot/initrd.img-$k"
        touch "$1/usr/lib/modules/$k/updates/dkms/t2smc.ko" "$1/usr/lib/modules/$k/updates/dkms/t2gmux.ko"
        printf 'Package: linux-image-%s\nStatus: install ok installed\n\nPackage: linux-headers-%s\nStatus: install ok installed\n\n' "$k" "$k" >> "$1/var/lib/dpkg/status"
    done
    # GPU-less target (the QEMU gate): 54-gpu-accel records no NVIDIA GPU, no nvidia DKMS tree.
    mkdir -p "$1/var/lib/ncz"; echo 'skipped:no-nvidia-gpu' > "$1/var/lib/ncz/cuda-toolkit.status"
    # ncz-boot-refresh layout: /ncz/<kver>-<sha256>-<sha256>/{vmlinuz,initrd} on the ESP.
    local hs hn ds dn
    hs="$(printf 'a%.0s' $(seq 64))"; hn="$(printf 'b%.0s' $(seq 64))"
    ds="/ncz/$stable-$hs-$hs"; dn="/ncz/$next-$hn-$hn"
    cat > "$1/refind.conf" <<EOF
use_graphics_for linux,grub
resolution max
default_selection "NCZ-OS kernel $def"
menuentry "NCZ-OS kernel $stable" {
    loader $ds/vmlinuz
    initrd $ds/initrd
    icon /EFI/BOOT/themes/cygnus/os_ncz.png
}
menuentry "NCZ-OS kernel $next" {
    loader $dn/vmlinuz
    initrd $dn/initrd
    icon /EFI/BOOT/themes/cygnus/os_ncz.png
}
menuentry "NCZ-OS Rescue" {
    loader $ds/vmlinuz
    initrd $ds/initrd
    icon /EFI/BOOT/themes/cygnus/os_ncz.png
}
menuentry "NCZ-OS Rescue Partition" {
    loader $ds/vmlinuz
    initrd $ds/initrd
    icon /EFI/BOOT/themes/cygnus/os_ncz.png
}
EOF
    printf '%s\n' "::$ds/" "::$dn/" "::$ds/vmlinuz" "::$ds/initrd" "::$dn/vmlinuz" "::$dn/initrd" >> "$1/esp-ncz.list"
    touch "$1/usr/lib/firmware/intel/vpu/fixture.bin" \
        "$1/usr/lib/modules/$stable/intel_vpu.ko" \
        "$1/usr/local/lib/cix-installer/assets/nvidia/cuda-keyring_1.1-1_all.deb" \
        "$1/usr/local/lib/cix-installer/assets/nvidia/ncz-cuda-setup" \
        "$1/usr/local/lib/cix-installer/post-install/lib/intel-accel.sh"
    sed -i '/^Package: chromium-ncz-sky1$/,+2d' "$1/var/lib/dpkg/status"
}
m_id_arch_amd64() { m_amd64_strip "$1"; echo arm64 > "$1/usr/local/lib/cix-installer/BUILD_ARCH"; }
m_id_arch_arm()  { echo amd64 > "$1/usr/local/lib/cix-installer/BUILD_ARCH"; }
m_amd64_leak_perf() { m_amd64_strip "$1"; m_leak_perf "$1"; }
m_leak_perf_dropin() { mkdir -p "$1/etc/systemd/system/greetd.service.d"; printf '[Service]\nExecStartPre=/usr/local/bin/ncz-performance-mode on\n' > "$1/etc/systemd/system/greetd.service.d/ncz-performance-mode.conf"; }
m_amd64_leak_perf_dropin() { m_amd64_strip "$1"; m_leak_perf_dropin "$1"; }
m_amd64_leak_display() { m_amd64_strip "$1"; m_leak_display "$1"; }
m_greetd_dropins() {   # what 55-greeter writes: arch-neutral 10- always, 11- display-detect on arm64
    mkdir -p "$1/etc/systemd/system/greetd.service.d"
    printf '[Unit]\nAfter=ncz-usb2-rescan.service\nWants=ncz-usb2-rescan.service\n' > "$1/etc/systemd/system/greetd.service.d/10-ncz-drm.conf"
}
m_amd64_greetd_ok() { m_amd64_strip "$1"; m_greetd_dropins "$1"; }
m_amd64_leak_greetd_display() {
    m_amd64_greetd_ok "$1"
    printf '[Unit]\nAfter=cix-detect-display.service\nWants=cix-detect-display.service\n' > "$1/etc/systemd/system/greetd.service.d/11-ncz-display-detect.conf"
}
m_amd64_leak_dracut() { m_amd64_strip "$1"; m_leak_dracut "$1"; }
m_amd64_strip_leak() { m_amd64_strip "$1"; m_leak_getty "$1"; }
m_amd64_strip_nohost() { m_amd64_strip "$1"; echo ncz-setup > "$1/etc/hostname"; }
m_amd64_strip_nosudo() { m_amd64_strip "$1"; sed -i '/^Package: sudo$/,+2d' "$1/var/lib/dpkg/status"; }
m_amd64_strip_nochrome() { m_amd64_strip "$1"; sed -i '/^Package: google-chrome-stable$/,+2d' "$1/var/lib/dpkg/status"; }
m_amd64_leak_tour_vpu() { m_amd64_strip "$1"; mkdir -p "$1/opt/singularity/share/singularity/tour"; printf '[Slide]\nOrder=85\nTitle=x\nBody=x\nScene=launcher\n' > "$1/opt/singularity/share/singularity/tour/85-ncz-chromium-vpu.slide"; }
m_amd64_strip_stale_bing() { m_amd64_strip "$1"; printf 'old' > "$1/opt/singularity/lib/singularity/plugins/wallpapers-bing/libwallpapers-bing.so"; }
m_amd64_strip_nokernel() { m_amd64_strip "$1"; rm -rf "$1/usr/lib/modules"; }
m_amd64_no_t2_dkms() {
    m_amd64_strip "$1"
    . "$ROOT/build/lib/kernel-lines.sh"
    local k; k="$(ncz_kl_kver next amd64)"
    rm -f "$1/usr/lib/modules/$k/updates/dkms/t2gmux.ko"
}
m_amd64_mixed_t2_modules() {
    m_amd64_strip "$1"
    local tree="$1/usr/lib/modules/$(ncz_kl_kver next amd64)"
    mkdir -p "$tree/kernel/drivers/staging/t2-apple"
    mv "$tree/updates/dkms/t2gmux.ko" "$tree/kernel/drivers/staging/t2-apple/t2gmux.ko.xz"
}
m_amd64_no_nvidia_dkms() {   # driver installed (dkms tree exists) but the module is missing for one kernel
    m_amd64_strip "$1"
    . "$ROOT/build/lib/kernel-lines.sh"
    mkdir -p "$1/var/lib/dkms/nvidia/1"
    touch "$1/usr/lib/modules/$(ncz_kl_kver next amd64)/updates/dkms/nvidia.ko"
}
m_amd64_nvidia_dkms_ok() {
    m_amd64_strip "$1"
    . "$ROOT/build/lib/kernel-lines.sh"
    local k; mkdir -p "$1/var/lib/dkms/nvidia/1"
    for k in "$(ncz_kl_kver stable amd64)" "$(ncz_kl_kver next amd64)"; do touch "$1/usr/lib/modules/$k/updates/dkms/nvidia.ko"; done
}
m_amd64_cuda_pending() { m_amd64_strip "$1"; echo 'pending:install' > "$1/var/lib/ncz/cuda-toolkit.status"; }
m_amd64_cuda_failed() { m_amd64_strip "$1"; echo 'failed:keyring-not-staged' > "$1/var/lib/ncz/cuda-toolkit.status"; }
m_amd64_cuda_nostatus() { m_amd64_strip "$1"; rm -f "$1/var/lib/ncz/cuda-toolkit.status"; }
m_amd64_refind_legacy() {
    m_amd64_strip "$1"
    . "$ROOT/build/lib/kernel-lines.sh"
    local s n; s="$(ncz_kl_kver stable amd64)"; n="$(ncz_kl_kver next amd64)"
    sed -i -E "s#loader /ncz/$s-[0-9a-f-]+/vmlinuz#loader /boot/vmlinuz-$s#; s#loader /ncz/$n-[0-9a-f-]+/vmlinuz#loader /boot/vmlinuz-$n#" "$1/refind.conf"
    printf '%s\n' "::/EFI/BOOT/icons/boot_linux.png" "::/EFI/BOOT/themes/cygnus/theme.conf" "::/EFI/BOOT/themes/cygnus/background-1920x1080.png" "::/EFI/BOOT/themes/cygnus/os_ncz.png" > "$1/esp-ncz.list"
}
m_amd64_refind_no_next() {
    m_amd64_strip "$1"
    . "$ROOT/build/lib/kernel-lines.sh"
    sed -i "\#/ncz/$(ncz_kl_kver next amd64)-#d" "$1/refind.conf"
}
m_amd64_refind_no_initrd() {   # every entry of the first kernel pair loses its initrd (rescue stanzas boot that pair too)
    m_amd64_strip "$1"; local d; d="$(grep -m1 -oE '/ncz/[^ ]+/vmlinuz' "$1/refind.conf")"; d="${d%/vmlinuz}"
    sed -i "\#^    initrd ${d}/initrd\$#d" "$1/refind.conf"
}
m_amd64_esp_missing_kernel() { m_amd64_strip "$1"; sed -i '0,/\/vmlinuz$/{/\/vmlinuz$/d}' "$1/esp-ncz.list"; }
m_amd64_esp_no_listing() { m_amd64_strip "$1"; rm -f "$1/esp-ncz.list"; }
m_amd64_refind_wrong_hash_len() {   # every reference to the first kernel pair gets a malformed (65-char) hash dir
    m_amd64_strip "$1"; local d; d="$(grep -m1 -oE '/ncz/[^ ]+/vmlinuz' "$1/refind.conf")"; d="${d%/vmlinuz}"
    sed -i "s#${d}/#${d}x/#g" "$1/refind.conf"
}
m_ssh_off()      { printf 'PasswordAuthentication no\n' > "$1/etc/ssh/sshd_config.d/10-ncz-fleet.conf"; }
m_ssh_late_no()  { printf 'PasswordAuthentication no\n' > "$1/etc/ssh/sshd_config.d/60-cloudimg-settings.conf"; }
m_ssh_unset()    { rm -f "$1/etc/ssh/sshd_config.d/10-ncz-fleet.conf"; }
m_ssh_main_first() { printf 'PasswordAuthentication no\nInclude /etc/ssh/sshd_config.d/*.conf\n' > "$1/etc/ssh/sshd_config"; }
m_ssh_nofile()   { rm -f "$1/etc/ssh/sshd_config"; }
m_gpu_hwp()      { rm -f "$1/usr/local/bin/ncz-gpu-hw-present"; }
m_gpu_status()   { echo '#!/bin/sh' > "$1/usr/bin/ncz-gpu-status"; }
m_gpu_unit()     { rm -f "$1/etc/systemd/system/multi-user.target.wants/ncz-gpu-health.service"; }
m_gpu_env()      { echo x > "$1/usr/local/bin/ncz-gpu-env"; }
m_gpu_session()  { echo x > "$1/opt/singularity/bin/singularity-labwc-session"; }
m_gpu_egl()      { rm -f "$1/etc/glvnd/egl_vendor.d/10_cix.json"; }
m_gpu_egl_leak() { m_amd64_strip "$1"; mkdir -p "$1/etc/glvnd/egl_vendor.d"; ln -s /x "$1/etc/glvnd/egl_vendor.d/10_cix.json"; }
m_no_loader()   { rm -f "$1/usr/bin/load-modules.sh"; }
# (iv-a) the operator's account: the first hardware install booted to a greeter with no regular user
m_no_account()      { printf 'root:x:0:0:root:/root:/bin/bash\nsshd:x:100:65534::/run/sshd:/usr/sbin/nologin\n' > "$1/etc/passwd"; }
m_nologin_account() { sed -i 's#/bin/bash$#/usr/sbin/nologin#; s#^root:x:0:0:root:/root:/usr/sbin/nologin#root:x:0:0:root:/root:/bin/bash#' "$1/etc/passwd"; }
m_low_uid_account() { sed -i 's/^nczuser:x:1000:1000/nczuser:x:999:999/' "$1/etc/passwd"; }
m_locked_account()  { sed -i 's/^nczuser:[^:]*:/nczuser:!:/' "$1/etc/shadow"; }
m_other_account()   { sed -i 's/^nczuser:/ops:/' "$1/etc/passwd" "$1/etc/shadow"; }
# The unit runs the ncz-boot-fixes loader through the 81-vpu.sh drop-in; the vendor /usr/bin file is stale.
m_loader_dropin() {
    mkdir -p "$1/etc/systemd/system/load-modules.service.d" "$1/usr/lib/ncz"
    printf '[Service]\nExecStart=\nExecStart=/usr/lib/ncz/load-modules.sh\n' > "$1/etc/systemd/system/load-modules.service.d/10-ncz-loader.conf"
    printf 'ln -sf $_d /dev/video-cixdec0\nln -sf $_d /dev/video-cixenc0\n' > "$1/usr/lib/ncz/load-modules.sh"
    printf 'insmod /lib/modules/6.6.10-cix-build-generic/extra/amvx.ko\n' > "$1/usr/bin/load-modules.sh"
}
m_loader_dropin_noenc() { m_loader_dropin "$1"; printf 'ln -sf $_d /dev/video-cixdec0\n' > "$1/usr/lib/ncz/load-modules.sh"; }
m_loader_stale_only() { printf 'insmod /lib/modules/6.6.10-cix-build-generic/extra/amvx.ko\n' > "$1/usr/bin/load-modules.sh"; }

run_case "healthy installed root passes"        0 ""
run_case "serial-getty@ttyAMA0 not enabled fails" 1 m_no_serial_getty
run_case "installed boot cmdline without sky1_pcie_native=off fails" 1 m_refresh_no_acpi_pcie
run_case "installed boot cmdline with tty0 not last fails" 1 m_refresh_serial_last
run_case "missing hevcenc.fwb fails"            1 m_no_fwb
run_case "missing dsp_fw.bin fails"             1 m_no_dsp
run_case "aipu 5.11.0 fails"                    1 m_old_aipu
run_case "aipu not built fails"                 1 m_no_aipu
run_case "no /usr/src/aipu-6.2.0 fails"         1 m_no_src
run_case "no dkms state for the kernel fails"   1 m_no_dkmsstate
run_case "no dkms binary fails"                 1 m_no_dkms
run_case "amvx not registered fails"            1 m_no_amvx
run_case "google-chrome-stable absent fails"    1 m_no_chrome
run_case "chrome removed-not-purged fails"      1 m_half_chrome
run_case "ffmpeg without v4l2m2m fails"         1 m_no_v4l2m2m
run_case "no cixdec0 loader fails"              1 m_no_loader
run_case "account: healthy root has a regular, unlocked account"      0 ""
m_gfx_textonly()  { sed -i '1i textonly' "$1/refind.conf"; }
m_gfx_pinned()    { sed -i 's/^resolution max$/resolution 1920 1080/' "$1/refind.conf"; }
m_gfx_noresmax()  { sed -i '/^resolution max$/d' "$1/refind.conf"; }
m_gfx_nographics(){ sed -i '/^use_graphics_for/d' "$1/refind.conf"; }
m_gfx_noicons()   { sed -i '/icons\/boot_linux.png/d' "$1/esp-ncz.list"; }
m_gfx_notheme()   { sed -i '/themes\/cygnus\/theme.conf/d' "$1/esp-ncz.list"; }
m_amd64_rescue_default() {   # a rescue entry on the DEFAULT (next) kernel pair, as 1.1.6 wrote on a desktop
    m_amd64_strip "$1"; . "$ROOT/build/lib/kernel-lines.sh"
    local n d; n="$(ncz_kl_kver next amd64)"; d="/ncz/$n-$(printf 'b%.0s' $(seq 64))-$(printf 'b%.0s' $(seq 64))"
    printf 'menuentry "NCZ-OS Rescue Partition (Magnetar Server)" {\n    loader %s/vmlinuz\n    initrd %s/initrd\n    icon /EFI/BOOT/themes/cygnus/os_ncz.png\n}\n' "$d" "$d" >> "$1/refind.conf"
    printf '%s\n' "::$d/" "::$d/vmlinuz" "::$d/initrd" >> "$1/esp-ncz.list"
}
m_rescue_missing() { awk 'BEGIN{skip=0} /^menuentry "NCZ-OS Rescue/{skip=1} skip&&/^}/{skip=0; next} !skip{print}' "$1/refind.conf" > "$1/refind.conf.new" && mv "$1/refind.conf.new" "$1/refind.conf"; }
m_amd64_partition_wrong_kver() {
    m_amd64_strip "$1"; . "$ROOT/build/lib/kernel-lines.sh"
    printf 'PARTUUID=abcd-0002\nKVER=%s\nDEV=/dev/vda2\n' "$(ncz_kl_kver next amd64)" > "$1/usr/local/lib/cix-installer/RESCUE_READY"
}
TEST_ARCH=amd64 run_case "rescue: both rescue entries on the recovery kernel pass (amd64)"      0 m_amd64_strip
TEST_ARCH=amd64 run_case "rescue: a rescue entry on the default kernel pair fails (amd64)"      1 m_amd64_rescue_default "not the recovery kernel"
run_case "rescue: no rescue entry fails (arm64)"                                1 m_rescue_missing "no 'NCZ-OS Rescue'"
TEST_ARCH=amd64 run_case "rescue: a rescue partition carrying the wrong kernel fails (amd64)"   1 m_amd64_partition_wrong_kver "rescue partition carries"
run_case "menu: a graphical menu with icons and the theme passes"      0 ""
m_icon_no_chrome()   { rm -f "$1/usr/share/icons/hicolor/scalable/apps/google-chrome.iride"; }
m_icon_no_chromium() { rm -f "$1/usr/share/icons/hicolor/scalable/apps/chromium-ncz-sky1.iride"; }
m_amd64_icon_no_chrome() { m_amd64_strip "$1"; m_icon_no_chrome "$1"; }
run_case "icons: no Chrome Iride icon fails (arm64)"                    1 m_icon_no_chrome "google-chrome.iride"
run_case "icons: no NCZ Chromium Iride icon fails (arm64)"              1 m_icon_no_chromium "chromium-ncz-sky1.iride"
TEST_ARCH=amd64 run_case "icons: no Chrome Iride icon fails (amd64)"    1 m_amd64_icon_no_chrome "google-chrome.iride"
run_case "menu: 'textonly' in the installed menu fails"                1 m_gfx_textonly "carries 'textonly'"
run_case "menu: a pinned resolution fails"                             1 m_gfx_pinned "pins a resolution"
run_case "menu: no 'resolution max' fails"                             1 m_gfx_noresmax "lacks 'resolution max'"
run_case "menu: no use_graphics_for fails"                             1 m_gfx_nographics "lacks 'use_graphics_for"
run_case "menu: no icons/ on the ESP fails"                            1 m_gfx_noicons "lacks efi/boot/icons/boot_linux.png"
run_case "menu: no theme on the ESP fails"                             1 m_gfx_notheme "lacks efi/boot/themes/cygnus/theme.conf"
run_case "account: no regular account fails"                          1 m_no_account "no regular account"
run_case "account: a nologin account does not count"                  1 m_nologin_account "no regular account"
run_case "account: uid 999 does not count"                            1 m_low_uid_account "no regular account"
run_case "account: a locked account fails"                            1 m_locked_account "no usable password hash"
CASE_ENV="VERIFY_EXPECT_LOCKED=1" run_case "account: locked is accepted when no password was chosen" 0 m_locked_account
CASE_ENV="VERIFY_EXPECT_USER=nczuser" run_case "account: the expected user exists"                    0 ""
CASE_ENV="VERIFY_EXPECT_USER=nczuser" run_case "account: the expected user is missing"               1 m_other_account "expected account"
if perl -e 'exit(crypt("a",q($6$s$)) =~ /^\$6\$/ ? 0 : 1)' 2>/dev/null; then
    CASE_ENV="VERIFY_EXPECT_USER=nczuser VERIFY_EXPECT_PASSWORD=gatepw" run_case "account: the installed password verifies against the hash" 0 ""
    CASE_ENV="VERIFY_EXPECT_USER=nczuser VERIFY_EXPECT_PASSWORD=wrongpw" run_case "account: a wrong password does NOT verify" 1 "" "does NOT verify"
else
    echo "note: perl crypt cannot do sha512 here (macOS libc): password verification cases skipped"
fi
run_case "placeholder hostname fails"           1 m_hn_setup
run_case "MAC-hex fallback hostname fails"      1 m_hn_machex
run_case "malformed generated hostname fails"   1 m_hn_upper
run_case "resolv.conf: systemd-resolved stub link passes" 0 "" "resolv.conf -> ../run/systemd/resolve/stub-resolv.conf"
run_case "resolv.conf: copied stub file fails"   1 m_rc_stubcopy "a copied file"
run_case "resolv.conf: installer static file passes" 0 m_rc_static "written for this system"
run_case "resolv.conf: empty file fails"         1 m_rc_empty
run_case "resolv.conf: missing fails"            1 m_rc_missing
run_case "hosts naming another host fails"       1 m_hosts_other "names other hosts"
run_case "hosts with the own FQDN passes"        0 m_hosts_fqdn "local names and ncz-acrab-1717"
run_case "no wallpaper helper fails"            1 m_wp_nohelper
run_case "ocs helper missing fails" 1 m_wp_ocs_nohelper
run_case "ocs symlink missing fails" 1 m_wp_ocs_nolink
run_case "no neutral-name wallpaper helper fails" 1 m_wp_nolink
run_case "missing daily timer unit fails"       1 m_wp_nounit
run_case "wallpaper timer not enabled fails"    1 m_wp_noenable
run_case "stale unpatched plugin .so fails"     1 m_wp_stale
run_case "missing wallpapers-bing plugin fails" 1 m_wp_noplugin
run_case "stale sensors plugin fails"           1 m_sens_stale
run_case "missing sensors plugin fails"         1 m_sens_missing
run_case "NCZ tour slide missing fails"         1 m_tour_slides_missing
run_case "arm64: NCZ Chromium VPU tour slide missing fails" 1 m_tour_vpu_missing
run_case "first-login tour entry missing fails"  1 m_tour_entry_missing
run_case "first-login tour guard missing fails"  1 m_tour_guard_missing
run_case "upstream tour switch left on fails"    1 m_tour_switch_on
run_case "sudo not installed fails"             1 m_no_sudo
run_case "arm64: dropped firmware-ipw2x00 is not required" 0 m_fw_notinst_ipw
run_case "systemd-coredump absent fails"        1 m_no_coredump
run_case "no installed packages at all fails the BOM check (not skipped)" 1 m_no_installed_list "no installed-package list to check"
run_case "firmware-mediatek (MT7922 WiFi/BT) absent fails" 1 m_no_fw_mediatek
run_case "firmware-realtek removed-not-purged fails" 1 m_half_fw_realtek
run_case "empty sudo group fails"               1 m_sudo_empty
run_case "VA driver present and mpv on vaapi fails" 1 m_va_and_mpv_vaapi
run_case "no encode node helper fails"          1 m_no_encnode
run_case "loader via the 81-vpu drop-in (stale vendor /usr/bin file) passes" 0 m_loader_dropin
run_case "drop-in loader without the encode node fails"                     1 m_loader_dropin_noenc "video-cixenc0 symlink logic"
run_case "stale vendor loader only (no drop-in, no node logic) fails"        1 m_loader_stale_only "video-cixdec0 symlink logic"
run_case "mpv vaapi without a VA driver fails"   1 m_mpv_vaapi_no_driver
run_case "mpv without hwdec fails"              1 m_no_mpv
run_case "screensavers requested but absent fails" 1 m_ss_missing
run_case "screensavers with 74 of 84 hacks fails"  1 m_ss_hacks
run_case "screensavers without launcher fails"  1 m_ss_launcher
run_case "plugin pkg installed but .so missing fails" 1 m_ssp_installed_no_so
run_case "plugin pkg installed but .plugin manifest missing fails" 1 m_ssp_installed_no_pluginfile
run_case "plugin file says another version than the installed package fails" 1 m_ssp_installed_stale_version
run_case "plugin file names an icon the package does not install fails" 1 m_ssp_installed_no_icon
run_case "lock category without the row in the installed shell fails" 1 m_ssp_installed_no_shell_row
run_case "a tools-category plugin does not need the shell row" 0 m_ssp_installed_old_category
run_case "plugin pkg installed but no plugin files fails" 1 m_ssp_installed_nofiles
run_case "plugin pkg installed with files present passes" 0 m_ssp_pkg
run_case "plugin pinned by the image but not installed fails" 1 m_ssp_pinned_missing
run_case "plugin pinned and installed passes"            0 m_ssp_pinned_ok
run_case "plugin installed at another version than the pin fails" 1 m_ssp_pinned_wrongver
run_case "plugin pinned, default-enabled override missing fails" 1 m_ssp_pinned_no_override
run_case "plugin pinned, override without 'screensaver' fails" 1 m_ssp_pinned_no_ss_entry
VERIFY_EXPECT_SS_PLUGIN=1 run_case "plugin expected by the caller but absent fails" 1 ""
VERIFY_EXPECT_SS_PLUGIN=0 run_case "plugin not expected by the caller (pin present) is skipped" 0 m_ssp_pinned_missing
run_case "gtk4-reference installed fails"        1 m_ss_ref
run_case "idled timer not enabled fails"        1 m_ss_noidled
run_case "old idle-manager still enabled fails" 1 m_ss_oldidle
run_case "schema not compiled fails"            1 m_ss_schema
run_case "catalogue under 74 rows fails"        1 m_ss_short_catalogue
run_case "default saver is not blackhole fails" 1 m_ss_no_blackhole_default
run_case "screensaver feed missing fails"       1 m_ss_feed_missing
run_case "screensaver feed without v2 policy markers fails" 1 m_ss_feed_no_v2
run_case "screensaver feed with legacy weak marker but wrong fps/div fails" 1 m_ss_feed_oldfeed
run_case "screensaver feed with wrong lock fps fails" 1 m_ss_feed_wrong_fps
run_case "screensaver feed rendering at half resolution fails" 1 m_ss_feed_render_div2
run_case "screensaver feed without LFS_FLAG_PAUSE fails" 1 m_ss_feed_no_pause
run_case "screensaver feed with timer freeze mode fails" 1 m_ss_feed_wrong_freeze
run_case "version below the floor fails"        1 m_ss_tooold
run_case "Cygnus effective-default override missing fails" 1 m_ss_no_override
run_case "no audio autoswitch daemon fails"     1 m_aud_nodaemon
run_case "DP-only audio daemon (no analog fallback) fails" 1 m_aud_dponly
run_case "no audio autoswitch unit fails"       1 m_aud_nounit
run_case "audio autoswitch not enabled fails"   1 m_aud_noenable
run_case "no pactl fails"                       1 m_aud_nopactl
run_case "screensavers not requested is skipped" 0 m_ss_unrequested
VERIFY_EXPECT_SCREENSAVERS=1 run_case "expected by the caller but absent fails even with no manifest" 1 m_ss_unrequested


# ---- arm64-only checks must not run on amd64 and Sky1 policy must not leak onto it -----------------
export TEST_ARCH=amd64
run_case "amd64: a healthy x86 target passes with no Sky1 content"  0 m_amd64_strip
run_case "amd64: plugin pinned and installed passes"                0 m_amd64_ssp_pinned_ok
run_case "amd64: plugin pinned but not installed fails"             1 m_amd64_ssp_pinned_missing
run_case "amd64: serial-getty@ttyAMA0 leak fails"                   1 m_amd64_strip_leak
run_case "amd64: placeholder hostname fails"                        1 m_amd64_strip_nohost
run_case "amd64: sudo missing fails"                                1 m_amd64_strip_nosudo
run_case "amd64: firmware-iwlwifi missing fails"                    1 m_amd64_strip_no_iwlwifi
run_case "amd64: firmware-ipw2x00 (licence-gated) not-installed fails" 1 m_amd64_fw_notinst_ipw
run_case "amd64: google-chrome-stable missing fails"                1 m_amd64_strip_nochrome
run_case "amd64: stale Bing plugin fails"                           1 m_amd64_strip_stale_bing
run_case "amd64: NCZ Chromium VPU tour slide leak fails"           1 m_amd64_leak_tour_vpu
run_case "amd64: no kernel module tree fails"                       1 m_amd64_strip_nokernel
run_case "amd64: missing T2 DKMS module fails"                       1 m_amd64_no_t2_dkms
run_case "amd64: mixed in-tree and DKMS T2 modules pass"            0 m_amd64_mixed_t2_modules
run_case "amd64: missing NVIDIA DKMS module fails"                   1 m_amd64_no_nvidia_dkms "nvidia DKMS module missing"
run_case "amd64: nvidia driver installed with both modules passes"       0 m_amd64_nvidia_dkms_ok
run_case "amd64: GPU-less target (skipped:no-nvidia-gpu) passes"         0 m_amd64_strip
run_case "amd64: cuda pending:install passes without nvidia.ko"          0 m_amd64_cuda_pending
run_case "amd64: cuda failed:* status fails"                             1 m_amd64_cuda_failed "CUDA/driver status is"
run_case "amd64: missing cuda status record fails"                       1 m_amd64_cuda_nostatus "cuda-toolkit.status missing"
run_case "amd64: legacy vmlinuz-<kver> loader still accepted"            0 m_amd64_refind_legacy
run_case "amd64: refind entry for one kernel missing fails"              1 m_amd64_refind_no_next "rEFInd config has no entry targeting"
run_case "amd64: refind entry without initrd fails"                      1 m_amd64_refind_no_initrd "rEFInd config has no entry targeting"
run_case "amd64: refind loader not on the ESP fails"                     1 m_amd64_esp_missing_kernel "rEFInd config has no entry targeting"
run_case "amd64: no ESP listing supplied fails"                          1 m_amd64_esp_no_listing "rEFInd config has no entry targeting"
run_case "amd64: malformed hash dir does not count as an entry"          1 m_amd64_refind_wrong_hash_len "rEFInd config has no entry targeting"
run_case "amd64: BUILD_ARCH of the other architecture fails"        1 m_id_arch_amd64
run_case "amd64: ncz-performance-mode leak fails"                   1 m_amd64_leak_perf
run_case "amd64: greetd ncz-performance-mode drop-in leak fails"     1 m_amd64_leak_perf_dropin
run_case "amd64: cix-detect-display leak fails"                     1 m_amd64_leak_display
run_case "amd64: greetd drop-ins without display-detect pass"        0 m_amd64_greetd_ok
run_case "amd64: greetd Wants=cix-detect-display drop-in fails"      1 m_amd64_leak_greetd_display
run_case "amd64: Sky1 dracut config leak fails"                     1 m_amd64_leak_dracut
run_case "gpu: amd64 with a leaked Mali EGL entry fails"        1 m_gpu_egl_leak
unset TEST_ARCH
run_case "ssh: PasswordAuthentication no fails"                1 m_ssh_off
run_case "ssh: a later drop-in saying no does not override 10-"  0 m_ssh_late_no
run_case "ssh: no PasswordAuthentication anywhere fails"        1 m_ssh_unset
run_case "ssh: a main-file 'no' before the Include wins and fails" 1 m_ssh_main_first
run_case "ssh: missing sshd_config fails"                       1 m_ssh_nofile
run_case "gpu: missing ncz-gpu-hw-present fails"               1 m_gpu_hwp
run_case "gpu: ncz-gpu-status without --require-hardware fails" 1 m_gpu_status
run_case "gpu: health unit not enabled fails"                   1 m_gpu_unit
run_case "gpu: ncz-gpu-env without the software guard fails"    1 m_gpu_env
run_case "gpu: labwc-session without the overlay patch fails"   1 m_gpu_session
run_case "gpu: arm64 without the Mali EGL vendor entry fails"   1 m_gpu_egl
run_case "arm64: wrong BUILD_ARCH fails"                        1 m_id_arch_arm
run_case "identity: RELEASE not NCZ-OS fails"                   1 m_id_release
run_case "apt separation: pin file missing fails"             1 m_apt_nopin
run_case "apt separation: two NCZ repos enabled fails"        1 m_apt_tworepos
run_case "apt separation: ncz-apt-policy not installed fails" 1 m_apt_nopolicy
run_case "kernel lines: a missing metapackage fails" 1 m_no_kernel_next "ncz-kernel-next is not installed"
TEST_ARCH=amd64 run_case "kernel lines: amd64 without ncz-t2-sleep fails" 1 m_no_t2_sleep "ncz-t2-sleep is not installed"
run_case "ldconfig: tolerate-race drop-in missing fails"        1 m_ld_dropin
run_case "ldconfig: /etc/.updated stamp missing fails"         1 m_ld_stamp
# ---- install options (both architectures) ----------------------------------------------------------
for TEST_ARCH in arm64 amd64; do
    export TEST_ARCH
    _m=""; [ "$TEST_ARCH" = amd64 ] && _m="m_amd64_strip"
    VERIFY_EXPECT_COMPONENTS=desktop,browsers,wallpaper-rotator,mgmt-container,rescue-partition \
        run_case "$TEST_ARCH options: all selected passes" 0 "$_m"
    m_t1() { [ -n "$_m" ] && "$_m" "$1"; m_opt_desktop_only "$1"; }
    VERIFY_EXPECT_COMPONENTS=desktop,browsers,wallpaper-rotator run_case "$TEST_ARCH options: rescue off + mgmt off passes" 0 m_t1
    m_t2() { [ -n "$_m" ] && "$_m" "$1"; m_opt_desktop_mgmt "$1"; }
    VERIFY_EXPECT_COMPONENTS=desktop,browsers,wallpaper-rotator,mgmt-container run_case "$TEST_ARCH options: rescue off + mgmt on passes" 0 m_t2
    m_t3() { [ -n "$_m" ] && "$_m" "$1"; m_opt_none "$1"; }
    VERIFY_EXPECT_COMPONENTS=none run_case "$TEST_ARCH options: all off (minimal console) passes" 0 m_t3
    m_t4() { [ -n "$_m" ] && "$_m" "$1"; m_opt_none_failsafe "$1"; }
    run_case "$TEST_ARCH options: failsafe console installed with mgmt off fails" 1 m_t4 "ncz-failsafe"
    m_f1() { [ -n "$_m" ] && "$_m" "$1"; m_opt_none_fsbox "$1"; }
    run_case "$TEST_ARCH options: failsafe box ticked without mgmt passes" 0 m_f1
    m_f2() { [ -n "$_m" ] && "$_m" "$1"; m_opt_none_fsbox_missing "$1"; }
    run_case "$TEST_ARCH options: failsafe box ticked but no console fails" 1 m_f2 "ncz-failsafe"
    m_f3() { [ -n "$_m" ] && "$_m" "$1"; m_opt_full_fsoff_masked "$1"; }
    run_case "$TEST_ARCH options: mgmt on, failsafe box unticked (masked unit) passes" 0 m_f3
    m_f4() { [ -n "$_m" ] && "$_m" "$1"; m_opt_full_fsoff "$1"; }
    run_case "$TEST_ARCH options: failsafe box unticked but the console is installed fails" 1 m_f4 "ncz-failsafe"
    m_t5() { [ -n "$_m" ] && "$_m" "$1"; m_opt_none_marker "$1"; }
    run_case "$TEST_ARCH options: RESCUE_READY with rescue off fails" 1 m_t5 "RESCUE_READY exists"
    m_t6() { [ -n "$_m" ] && "$_m" "$1"; m_opt_full_no_marker "$1"; }
    run_case "$TEST_ARCH options: rescue selected but no RESCUE_READY fails" 1 m_t6 "RESCUE_READY missing"
    m_t7() { [ -n "$_m" ] && "$_m" "$1"; m_opt_full_no_failsafe "$1"; }
    run_case "$TEST_ARCH options: mgmt selected but no failsafe console fails" 1 m_t7 "ncz-failsafe"
    m_t8() { [ -n "$_m" ] && "$_m" "$1"; m_opt_full_empty_marker "$1"; }
    run_case "$TEST_ARCH options: RESCUE_READY without a PARTUUID fails" 1 m_t8 "no PARTUUID"
    m_t9() { [ -n "$_m" ] && "$_m" "$1"; m_opt_desktop_only "$1"; }
    VERIFY_EXPECT_COMPONENTS=none run_case "$TEST_ARCH options: record differs from the answer fails" 1 m_t9 "installer was answered"
    m_t10() { [ -n "$_m" ] && "$_m" "$1"; m_opt_no_record "$1"; }
    run_case "$TEST_ARCH options: no record keeps every option expected (mgmt missing fails)" 1 m_t10 "mgmt-container selected"
    # --- the nspawn entry: the package default is NOT a selection signal ------
    # The ncz-boot-fixes package links /etc/systemd/nspawn/ncz-recovery.nspawn
    # into its own /usr/share defaults in EVERY install, so an install that
    # did NOT select mgmt-container still carries the link. Reading it as
    # proof of the selection failed the 'norescue' KVM gate on 2026-11-22.
    m_ns1() { [ -n "$_m" ] && "$_m" "$1"; m_ns_pkg_default "$1"; }
    VERIFY_EXPECT_COMPONENTS=desktop,browsers,wallpaper-rotator \
        run_case "$TEST_ARCH options: the package-default nspawn link with mgmt off passes" 0 m_ns1
    m_ns2() { [ -n "$_m" ] && "$_m" "$1"; m_ns_regular_no_mgmt "$1"; }
    VERIFY_EXPECT_COMPONENTS=desktop,browsers,wallpaper-rotator \
        run_case "$TEST_ARCH options: a real nspawn entry with mgmt off fails" 1 m_ns2 "mgmt-container was not selected"
    m_ns3() { [ -n "$_m" ] && "$_m" "$1"; m_ns_pkg_default_mgmt "$1"; }
    VERIFY_EXPECT_COMPONENTS=desktop,browsers,wallpaper-rotator,mgmt-container \
        run_case "$TEST_ARCH options: the package-default nspawn link with mgmt on passes" 0 m_ns3
    m_ns4() { [ -n "$_m" ] && "$_m" "$1"; m_ns_missing_mgmt "$1"; }
    VERIFY_EXPECT_COMPONENTS=desktop,browsers,wallpaper-rotator,mgmt-container \
        run_case "$TEST_ARCH options: mgmt on but the nspawn entry is missing fails" 1 m_ns4 "ncz-recovery.nspawn is missing"
    m_ns5() { [ -n "$_m" ] && "$_m" "$1"; m_ns_dangling_mgmt "$1"; }
    VERIFY_EXPECT_COMPONENTS=desktop,browsers,wallpaper-rotator,mgmt-container \
        run_case "$TEST_ARCH options: mgmt on but the nspawn entry dangles fails" 1 m_ns5 "dangling symlink"
    m_ns6() { [ -n "$_m" ] && "$_m" "$1"; m_ns_pkg_default_no_payload "$1"; }
    VERIFY_EXPECT_COMPONENTS=desktop,browsers,wallpaper-rotator,mgmt-container \
        run_case "$TEST_ARCH options: mgmt on but the nspawn payload is missing fails" 1 m_ns6 "payload"
    m_ns7() { [ -n "$_m" ] && "$_m" "$1"; m_ns_relative_pkg_default "$1"; }
    VERIFY_EXPECT_COMPONENTS=desktop,browsers,wallpaper-rotator,mgmt-container \
        run_case "$TEST_ARCH options: a relative link into the packaged defaults passes" 0 m_ns7
    m_ns8() { [ -n "$_m" ] && "$_m" "$1"; m_ns_relative_dangling "$1"; }
    VERIFY_EXPECT_COMPONENTS=desktop,browsers,wallpaper-rotator,mgmt-container \
        run_case "$TEST_ARCH options: a relative link to nothing fails" 1 m_ns8 "dangling symlink"
done
unset TEST_ARCH

# --- the link-target resolver, on its own (no image needed) -----------------------------------
# The verifier reads a symlink's target out of the image and resolves it to
# the file the kernel would reach. A relative target is relative to the
# directory that holds the link, and "." / ".." segments are folded away, so
# the result names a file that can be looked up in the image. The helper is
# exercised here directly: a wrong join shows up as a path that is not the
# one the link points at, which is exactly what made the package default
# look like a dangling link.
_ns_fn="$W/symlink-target.sh"
sed -n '/^symlink_target_abs()/,/^}/p' "$VERIFIER" > "$_ns_fn"
# The helper asks symlink_target() for the raw target; stub that one call.
cat >> "$_ns_fn" <<'NSSTUB'
symlink_target() { printf '%s' "$NS_STUB_TARGET"; }
NSSTUB
# shellcheck source=/dev/null
. "$_ns_fn"
ns_expect() {   # $1 = link path, $2 = stored target, $3 = expected absolute path
    NS_STUB_TARGET="$2"
    local got
    got="$(symlink_target_abs "$1")"
    if [ "$got" = "$3" ]; then
        echo "PASS  link target: '$1' -> '$2' resolves to '$got'"; PASS=$((PASS+1))
    else
        echo "FAIL  link target: '$1' -> '$2' resolved to '$got', expected '$3'"; FAILS=$((FAILS+1))
    fi
}
ns_expect "/etc/systemd/nspawn/ncz-recovery.nspawn" \
    "/usr/share/ncz-boot-fixes/defaults/systemd/nspawn/ncz-recovery.nspawn" \
    "/usr/share/ncz-boot-fixes/defaults/systemd/nspawn/ncz-recovery.nspawn"
ns_expect "/etc/systemd/nspawn/ncz-recovery.nspawn" \
    "../../../usr/share/ncz-boot-fixes/defaults/systemd/nspawn/ncz-recovery.nspawn" \
    "/usr/share/ncz-boot-fixes/defaults/systemd/nspawn/ncz-recovery.nspawn"
ns_expect "/etc/systemd/nspawn/ncz-recovery.nspawn" \
    "../../../../usr/local/lib/cix-installer/assets/mgmt/gone.nspawn" \
    "/usr/local/lib/cix-installer/assets/mgmt/gone.nspawn"
ns_expect "/link" "target" "/target"
ns_expect "/link" "/abs/target" "/abs/target"
ns_expect "/etc/systemd/nspawn/link" "./sibling" "/etc/systemd/nspawn/sibling"
ns_expect "/etc/systemd/nspawn/link" "../other" "/etc/systemd/other"

run_case "sinty: daemon missing reports not wired" 1 m_sinty_daemon_missing \
    "default kernel 7.4.0-test carries sinty_scheduler, but /usr/libexec/sinty-schedd is missing"
run_case "sinty: daemon in the image is read as wired" 1 m_sinty_daemon_present \
    "wired for default kernel 7.4.0-test"

echo "verifier tests: $PASS passed, $FAILS failed"
[ "$FAILS" = 0 ]
