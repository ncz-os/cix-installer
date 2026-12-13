#!/bin/bash
# build-dkms-debs.sh — package the accelerator DKMS sources as real .debs.
#
# WHY THIS EXISTS.
#
# All four accelerator modules are built and working on a shipped system, but
# only ONE of them is owned by dpkg. Measured on an O6N running the current
# image:
#
#   dkms status              dpkg -l
#   aipu/6.2.0        ok     cix-npu-driver-dkms  6.2.0-...   <- packaged
#   cix-gpu-kmd/1.0   ok     (absent)                          <- not packaged
#   panthor-cix/7.2.0 ok     (absent)                          <- not packaged
#   cix-vpu-driver/…  ok     (absent)                          <- not packaged
#
# The post-install hooks copy the sources into /usr/src and run `dkms add`
# directly, so dpkg never learns the files exist. The consequence is that three
# of the four drivers have NO UPDATE PATH: apt cannot upgrade a package it does
# not know about, and there is nothing to publish to the repo. 82-mali-gpu.sh
# says as much in its own comments -- it refers to a cix-gpu-dkms .deb and adds
# "Nothing in this repo ever built that deb".
#
# This builds them, using EXACTLY the staging rule each hook already uses, so a
# package contains what the hook would have copied and nothing else:
#
#   mali    src/ + dkms.conf
#   vpu     src/ + dkms.conf
#   npu     src/ + dkms.conf
#   panthor the whole asset dir minus build artifacts, the patches/ dir and
#           the per-KVER prebuilt overlay dirs (<kver>/panthor.ko)
#
# Usage: build/build-dkms-debs.sh [driver ...]     (default: all four)
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
umask 022   # reproducible file modes (the version gate compares content)
# Revision default comes from release.conf (one value for both arches); see the BUMP RULE there.
# shellcheck source=../release.conf
. "$ROOT/release.conf"
OUT="$ROOT/build/dkms-debs"
DRIVERS=("$@")
[ ${#DRIVERS[@]} -eq 0 ] && DRIVERS=(mali vpu npu)

conf_get() {  # conf_get <file> <key>
    sed -n "s/^$2=\"\{0,1\}\([^\"]*\)\"\{0,1\}[[:space:]]*$/\1/p" "$1" | head -1
}

install -d "$OUT"
built=0

# Reproducible bytes (2026-10-13): the published debs carried wall-clock mtimes, a 0700 root
# directory from mktemp and an Installed-Size from `du -sk` (allocated blocks, so it differs per
# filesystem), so no two builds matched. Every revision from 3 on clamps all member mtimes to a
# fixed epoch per NCZ_DKMS_DEB_REV, sets directories to 0755 and sums real file sizes, so the same
# source gives the same deb on every host. A new revision needs its own epoch here.
case "${NCZ_DKMS_DEB_EPOCH:-}" in
    '') case "$NCZ_DKMS_DEB_REV" in
            3) DKMS_DEB_EPOCH=1791921600 ;;   # 2026-10-13T20:00:00Z, when +ncz3 was cut
            4) DKMS_DEB_EPOCH=1794530400 ;;   # 2026-11-13T00:40:00Z, fixed epoch for +ncz4
            5) DKMS_DEB_EPOCH=1794598200 ;;   # 2026-11-13T19:30:00Z, fixed epoch for +ncz5
            6) DKMS_DEB_EPOCH=1796034600 ;;   # 2026-11-30T10:30:00Z, fixed epoch for +ncz6
            7) DKMS_DEB_EPOCH=1797098400 ;;   # 2026-12-12T18:00:00Z, fixed epoch for +ncz7
            8) DKMS_DEB_EPOCH=1797112800 ;;   # 2026-12-12T22:00:00Z, fixed epoch for +ncz8
            *) DKMS_DEB_EPOCH="" ;;
        esac ;;
    *[!0-9]*) echo "ERROR: NCZ_DKMS_DEB_EPOCH must be an integer" >&2; exit 1 ;;
    *) DKMS_DEB_EPOCH="$NCZ_DKMS_DEB_EPOCH" ;;
esac
[ -n "$DKMS_DEB_EPOCH" ] || echo "NOTE: no fixed epoch for +ncz$NCZ_DKMS_DEB_REV: member mtimes are the build time" >&2

for drv in "${DRIVERS[@]}"; do
    ASSET="$ROOT/assets/kernel/$drv"
    CONF="$ASSET/dkms.conf"
    if [ ! -f "$CONF" ]; then
        echo "SKIP $drv: no dkms.conf at $CONF" >&2
        continue
    fi

    NAME="$(conf_get "$CONF" PACKAGE_NAME)"
    VER="$(conf_get "$CONF" PACKAGE_VERSION)"
    if [ -z "$NAME" ] || [ -z "$VER" ]; then
        echo "SKIP $drv: dkms.conf has no PACKAGE_NAME/PACKAGE_VERSION" >&2
        continue
    fi

    WORK="$(mktemp -d)"
    SRCDIR="$WORK/usr/src/${NAME}-${VER}"
    install -d "$WORK/DEBIAN" "$SRCDIR" "$WORK/usr/share/doc/${NAME}"

    # Mirror the hook's staging rule for this driver. (The panthor-cix
    # special case is GONE: Panthor is not shipped, order 01:35Z 2026-11-15.
    # Sources may stay in the repo tree but are never packaged.)
    if [ "$drv" = panthor ]; then
        echo "SKIP panthor: Panthor is not shipped (Mali is the only GPU driver)" >&2
        rm -rf "$WORK"; continue
    fi
    if [ -d "$ASSET/src" ] && [ -n "$(ls -A "$ASSET/src" 2>/dev/null)" ]; then
        cp -a "$ASSET/src"/. "$SRCDIR"/
    else
        echo "SKIP $drv: $ASSET/src is empty and no special rule applies" >&2
        rm -rf "$WORK"; continue
    fi
    cp -a "$CONF" "$SRCDIR/dkms.conf"

    # A DKMS package with no buildable source is worse than no package: it
    # installs clean and then fails at module build time on the target.
    if [ -z "$(ls -A "$SRCDIR" 2>/dev/null)" ]; then
        echo "SKIP $drv: staged source tree is empty" >&2
        rm -rf "$WORK"; continue
    fi
    [ -f "$SRCDIR/dkms.conf" ] || { echo "SKIP $drv: no dkms.conf staged" >&2; rm -rf "$WORK"; continue; }

    # cix-gpu-kmd: the kernel packages ship prebuilt mali_kbase, memory_group_manager and
    # protected_memory_allocator in <kver>/updates/, built from this source at this version, and
    # dkms refuses to install a module of the same version over them ("Installation aborted",
    # exit 6). That refusal hit every path that does not pass --force: dkms autoinstall and the
    # /etc/kernel hooks on a new kernel, and this package's own postinst on an upgrade, which left
    # the package "built" and failed ncz-boot-refresh's DKMS gate. dkms 3.x reads
    # <module>_version-override from this directory and then skips its module version comparison:
    # the same-version refusal and also the "is not newer than" downgrade guard (the obsolete-by
    # check still runs). The archived prebuilt goes to /var/lib/dkms/<module>/original_module and
    # comes back on uninstall. The struct-module check that decides whether a build may replace
    # the prebuilt modules runs inside the build (dkms.conf MAKE[0] -> ncz-dkms.mk ->
    # ncz-dkms-abi-check.sh), so it holds with and without --force.
    if [ "$NAME" = cix-gpu-kmd ]; then
        for _f in ncz-dkms.mk ncz-dkms-abi-check.sh; do
            [ -f "$SRCDIR/$_f" ] \
                || { echo "ERROR: $drv: src/$_f missing (dkms.conf MAKE[0] runs it)" >&2; rm -rf "$WORK"; exit 1; }
        done
        install -d "$WORK/usr/share/dkms/modules_to_force_install"
        printf '%s_version-override\n' "$NAME" > "$WORK/usr/share/dkms/modules_to_force_install/$NAME"
    fi

    find "$WORK" -type d -exec chmod 0755 {} +
    # File modes come from the checkout umask (0664 on one host, 0644 on another): keep only
    # the executable bit, which is what git records.
    find "$WORK/usr" -type f -perm /111 -exec chmod 0755 {} +
    find "$WORK/usr" -type f ! -perm /111 -exec chmod 0644 {} +
    if [ -n "$DKMS_DEB_EPOCH" ]; then
        SIZE_KB=$(find "$WORK/usr" -type f -printf '%s\n' | awk '{s+=$1} END{printf "%d", (s+1023)/1024}')
    else
        SIZE_KB=$(du -sk "$WORK/usr" | cut -f1)
    fi
    DEB_VER="${VER}+ncz${NCZ_DKMS_DEB_REV:?release.conf must define NCZ_DKMS_DEB_REV}"

    cat > "$WORK/DEBIAN/control" <<CONTROL
Package: ${NAME}-dkms
Version: ${DEB_VER}
Section: kernel
Priority: optional
Architecture: all
Maintainer: Jason Perlow <jperlow@gmail.com>
Installed-Size: ${SIZE_KB}
Depends: dkms (>= 3.0)
Provides: ${NAME}
Description: ${NAME} kernel module (DKMS source)
 DKMS source for the ${NAME} module used by NCZ-OS on CIX Sky1 hardware.
 .
 The module is rebuilt automatically against each installed kernel, so it
 survives kernel upgrades instead of being silently replaced by an in-tree
 copy of the same name.
CONTROL

    cat > "$WORK/DEBIAN/postinst" <<POSTINST
#!/bin/sh
set -e
NAME="${NAME}"
VER="${VER}"
case "\$1" in
  configure)
    # Register and build. Failure to BUILD is not made fatal: a target without
    # matching kernel headers should still end up with the source staged and
    # dkms aware of it, so a later 'dkms autoinstall' picks it up. Failure is
    # reported rather than hidden.
    #
    # Install for EVERY kernel whose headers are present, not only the running
    # one. On an upgrade the old prerm ran 'dkms remove --all', and the
    # per-module autoinstall used here before only covers uname -r, so every
    # other kernel was left without the package while ncz-boot-refresh requires
    # it "installed" for each kernel it deploys.
    if command -v dkms >/dev/null 2>&1; then
        dkms add -m "\$NAME" -v "\$VER" >/dev/null 2>&1 || true
        RUNNING="\$(uname -r)"; running_ok=0; failed=""
        for _mk in /lib/modules/*/build/Makefile; do
            [ -f "\$_mk" ] || continue
            _k="\${_mk#/lib/modules/}"; _k="\${_k%/build/Makefile}"
            if dkms status -m "\$NAME" -v "\$VER" -k "\$_k" 2>/dev/null | grep -q ': installed' \\
               || dkms install -m "\$NAME" -v "\$VER" -k "\$_k" >/dev/null 2>&1; then
                [ "\$_k" != "\$RUNNING" ] || running_ok=1
            else
                failed="\$failed \$_k"
            fi
        done
        if [ -n "\$failed" ]; then
            echo "\$NAME: dkms build or install failed for:\$failed (see the make.log under /var/lib/dkms/\$NAME/\$VER/)." >&2
            echo "  run: dkms install -m \$NAME -v \$VER -k <kernel>" >&2
        fi
        if [ "\$running_ok" != 1 ]; then
            [ -n "\$failed" ] || echo "\$NAME: no kernel headers for the running kernel \$RUNNING; dkms builds it when they are installed." >&2
        else
            # Refresh the boot image so the newly-built module is actually
            # loaded at boot, not shadowed by a stale copy embedded in the
            # existing initramfs. NCZ-OS uses dracut, not update-initramfs or
            # mkinitramfs; post-install/94-dracut-config.sh deliberately sets
            # update_initramfs=no. Confirmed by ELF build-ID comparison after
            # a real VPU incident on 2026-09-13: rebuilding via DKMS alone left
            # the old module loading from the initramfs on every reboot.
            KVER="\$(uname -r)"
            if command -v dracut >/dev/null 2>&1; then
                if TMP_INITRD="\$(mktemp /tmp/initrd-refresh-XXXXXX.img)"; then
                    if dracut --force --kver "\$KVER" "\$TMP_INITRD"; then
                        # Both copies matter: rEFInd boots the ESP copy, not
                        # /boot's copy.
                        for target in "/boot/initrd.img-\$KVER" "/boot/efi/initrd.img-\$KVER"; do
                            if [ -d "\$(dirname "\$target")" ]; then
                                if ! install -m 0644 "\$TMP_INITRD" "\$target"; then
                                    echo "WARNING: failed to install refreshed initrd to \$target" >&2
                                fi
                            fi
                        done
                    else
                        echo "WARNING: dracut failed to regenerate the initramfs -- the newly built module may not be loaded at next boot until this is done manually" >&2
                    fi
                    if ! rm -f "\$TMP_INITRD"; then
                        echo "WARNING: failed to remove temporary initrd \$TMP_INITRD" >&2
                    fi
                else
                    echo "WARNING: could not create a temporary file for the refreshed initramfs -- the newly built module may not be loaded at next boot" >&2
                fi
            else
                echo "WARNING: dracut not found -- cannot refresh boot image; the newly built module may not be loaded at next boot" >&2
            fi
        fi
    else
        echo "\$NAME: dkms is not installed; source staged only." >&2
    fi
    ;;
esac
exit 0
POSTINST

    cat > "$WORK/DEBIAN/prerm" <<PRERM
#!/bin/sh
set -e
NAME="${NAME}"
VER="${VER}"
if command -v dkms >/dev/null 2>&1; then
    dkms remove -m "\$NAME" -v "\$VER" --all >/dev/null 2>&1 || true
fi
exit 0
PRERM

    chmod 0755 "$WORK/DEBIAN/postinst" "$WORK/DEBIAN/prerm"

    printf 'DKMS source for %s %s, packaged from assets/kernel/%s.\n' \
        "$NAME" "$VER" "$drv" > "$WORK/usr/share/doc/${NAME}/README.Debian"

    DEB="$OUT/${NAME}-dkms_${DEB_VER}_all.deb"
    if [ -n "$DKMS_DEB_EPOCH" ]; then
        find "$WORK" -exec touch -h -d "@$DKMS_DEB_EPOCH" {} +
        SOURCE_DATE_EPOCH="$DKMS_DEB_EPOCH" dpkg-deb -Zxz --build --root-owner-group "$WORK" "$DEB" >/dev/null
    else
        dpkg-deb --build --root-owner-group "$WORK" "$DEB" >/dev/null
    fi
    # shellcheck source=lib/deb-version-gate.sh
    . "$ROOT/build/lib/deb-version-gate.sh"
    ncz_deb_version_gate "$DEB" || { rm -rf "$WORK"; exit 1; }
    rm -rf "$WORK"
    echo "built: $(basename "$DEB")  ($(du -h "$DEB" | cut -f1))"
    built=$((built + 1))
done

echo "---"
echo "$built package(s) in $OUT"
[ "$built" -gt 0 ] || { echo "nothing built" >&2; exit 1; }
