#!/bin/bash
# Inspect the package entry points used by fresh installs and apt upgrades.
(
    set -euo pipefail
    repo="$(cd "$(dirname "$0")/.." && pwd)"
    work="$(mktemp -d "${TMPDIR:-$repo}/ncz-boot-package-test.XXXXXXXX")"
    trap 'rm -rf "$work"' EXIT
    read -r version < "$repo/packaging/ncz-boot-refresh/version"
    export NCZ_PUBLISHED_INDEX="$work/Packages"
    : > "$NCZ_PUBLISHED_INDEX"
    for arch in arm64 amd64; do
        out="$work/$arch"
        NCZ_BOOT_REFRESH_OUT="$out" "$repo/build/build-ncz-boot-refresh-debs.sh" "$arch"
        dpkg-deb -R "$out/ncz-boot-refresh_${version}_$arch.deb" "$out/refresh"
        dpkg-deb -R "$out/ncz-boot-install_${version}_all.deb" "$out/install"
        grep -Fxq "Depends: ncz-boot-refresh (= $version)" "$out/install/DEBIAN/control"
        grep -Fxq 'Recommends: ncz-kernel-stable, ncz-kernel-next' "$out/install/DEBIAN/control"
        for deb in "$out"/*.deb; do
            dpkg-deb -c "$deb" | awk '$6 == "./" && $1 == "drwxr-xr-x" {ok=1} END {exit !ok}'
        done
        NCZ_BOOT_REFRESH_OUT="$out" "$repo/build/build-ncz-boot-refresh-debs.sh" "$arch"
        cmp "$repo/packaging/ncz-boot-refresh/refresh" "$out/refresh/usr/lib/ncz/boot-refresh"
        cmp "$repo/packaging/ncz-boot-refresh/pr4.sha256" "$out/refresh/usr/lib/ncz/pr4-boot.sha256"
        # The package ships the two-line contract the installed writer reads, and
        # the packaging copy must not drift from the authoritative source.
        cmp "$repo/assets/kernel/KERNEL-LINES" "$repo/packaging/ncz-boot-refresh/KERNEL-LINES"
        test -f "$out/refresh/usr/share/ncz-boot-refresh/KERNEL-LINES"
        cmp "$repo/assets/kernel/KERNEL-LINES" "$out/refresh/usr/share/ncz-boot-refresh/KERNEL-LINES"
        for hook in kernel/postinst.d kernel/postrm.d initramfs/post-update.d; do
            path="$out/refresh/etc/$hook/zzzz-ncz-boot-refresh"
            test "$(readlink "$path")" = /usr/lib/ncz/boot-refresh-queue
        done
        queue="$out/refresh/usr/lib/ncz/boot-refresh-queue"
        test -x "$queue"
        sh -n "$queue"
        queue_bin="$out/queue-bin"
        mkdir "$queue_bin"
        printf '#!/bin/sh\nprintf "%%s\\n" "$*"\n' > "$queue_bin/dpkg-trigger"
        chmod +x "$queue_bin/dpkg-trigger"
        # The package's mount guard is replaced only in this fixture.
        sed '/^\[ .*\/etc\/ncz\/no-auto-fixes/d; /^\[ .*\/boot\/efi\/EFI\/BOOT\/refind.conf/d' "$queue" > "$out/queue"
        queued() { PATH="$queue_bin:$PATH" DPKG_MAINTSCRIPT_PACKAGE="$1" sh "$out/queue"; }
        test "$(queued linux-headers-cixmini)" = '--no-await ncz-boot-refresh'
        test "$(queued linux-image-cixmini)" = 'ncz-boot-refresh'
        test ! -d "$out/refresh/etc/apt"
        sh -n "$out/refresh/DEBIAN/postinst" "$out/install/DEBIAN/postinst"
        grep -Fxq 'interest-await ncz-boot-refresh' "$out/refresh/DEBIAN/triggers"
        grep -Fxq 'interest-noawait /usr/bin/dracut' "$out/refresh/DEBIAN/triggers"
        grep -Fxq 'interest-noawait /usr/sbin/update-initramfs' "$out/refresh/DEBIAN/triggers"
        grep -Fq 'exec /usr/lib/ncz/boot-refresh --initialize' "$out/install/DEBIAN/postinst"
        if [ "$arch" = arm64 ]; then
            test -s "$out/refresh/usr/lib/ncz/refind/refind_aa64.efi"
        else
            test -s "$out/refresh/usr/lib/ncz/refind/refind_x64.efi"
            cmp "$repo/assets/refind/ncz-t2-detect.sh" "$out/refresh/usr/lib/ncz/refind/ncz-t2-detect.sh"
        fi
        echo "PASS $arch refresh and setup package contents"
    done
    grep -Fxq 'DEBIAN_FRONTEND=noninteractive apt-get install -y ncz-boot-install' "$repo/post-install/70-bootloader.sh"
    echo 'PASS installer finalization installs the boot setup package'
    # Build the cixmini transition package with the real builder function.
    # shellcheck source=/dev/null
    . <(sed -n '/^repro_finalize_root() {/,/^}/p; /^build_cixmini_boot() {/,/^}/p' "$repo/build/build-kernel-debs.sh")
    export WORK="$work/cixmini-work"
    OUT="$work/arm64"
    export MAINT='NCZ'
    export CIXMINI_BOOT_VER=1.9+r304
    export SOURCE_DATE_EPOCH=1795132800
    build_cixmini_boot
    dpkg-deb -R "$OUT/cixmini-boot_1.9+r304_arm64.deb" "$work/cixmini"
    grep -Fxq 'Pre-Depends: ncz-boot-refresh (>= 1.0.0)' "$work/cixmini/DEBIAN/control"
    grep -Fq 'boot-refresh-adopt save' "$work/cixmini/DEBIAN/preinst"
    grep -Fq 'boot-refresh-adopt restore' "$work/cixmini/DEBIAN/postinst"
    sh -n "$work/cixmini/DEBIAN/preinst"
    sh -n "$work/cixmini/DEBIAN/postinst"
    test ! -e "$work/cixmini/usr/lib/cixmini/cixmini-update-bootloader"
    echo 'PASS cixmini transition builds with the adoption scripts and refresh pre-dependency'
    # Resolve the same local archives as the image build with a minimal base.
    target="$work/apt"
    mkdir -p "$target/etc/apt/"{apt.conf.d,preferences.d,sources.list.d} "$target/var/lib/dpkg"
    : > "$target/etc/apt/sources.list"
    for dep in systemd systemd-container zstd iproute2 kmod gdisk ethtool python3 kbd util-linux efibootmgr coreutils; do
        printf 'Package: %s\nVersion: 1\nArchitecture: arm64\nStatus: install ok installed\nDescription: fixture\n\n' "$dep"
    done > "$target/var/lib/dpkg/status"
    NCZ_FIXES_OUT="$OUT" bash "$repo/build/build-ncz-fixes-debs.sh" ncz-boot-fixes
    NCZ_USB_RECOVERY_OUT="$OUT" bash "$repo/build/build-usb-recovery-deb.sh"
    cat > "$target/apt.conf" <<EOF
Dir "$target";
Dir::Etc::main "/dev/null";
Dir::Cache::pkgcache "";
Dir::Cache::srcpkgcache "";
APT::Architecture "arm64";
APT::Architectures { "arm64"; };
EOF
    APT_CONFIG="$target/apt.conf" apt-get -s --no-install-recommends --no-remove install "$OUT"/*.deb > "$target/plan"
    awk '
        /^Conf ncz-boot-fixes / {fixes=NR}
        /^Conf ncz-usb-recovery / {usb=NR}
        /^Conf ncz-boot-refresh / {refresh=NR}
        /^Inst cixmini-boot / {cixmini=NR}
        /^Conf ncz-boot-install / {setup=NR}
        END {exit !(fixes && fixes < usb && usb < refresh && refresh < cixmini && refresh < setup)}
    ' "$target/plan"
    echo 'PASS arm64 apt simulation configures boot fixes, USB recovery and ESP refresh before unpacking cixmini-boot'
    {
        dpkg-deb -f "$OUT/ncz-boot-refresh_${version}_arm64.deb"
        printf 'Filename: ignored.deb\nSHA256: %064d\n\n' 1
    } > "$NCZ_PUBLISHED_INDEX"
    if NCZ_BOOT_REFRESH_OUT="$OUT" "$repo/build/build-ncz-boot-refresh-debs.sh" arm64 > "$work/gate.log" 2>&1; then
        echo 'FAIL rebuilt ESP package skipped its version gate' >&2
        exit 1
    fi
    grep 'is already published with DIFFERENT bytes. Bump its version.' "$work/gate.log"
    echo 'PASS ESP version gate rejects different published bytes at the same version'


) || exit $?
