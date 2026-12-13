# build/lib/stage-hook-libs.sh -- stage the build-tree helpers that post-install hooks source.
#
# build-squashfs-layers.sh copies post-install/, manifests/ and assets/ into the layer chroot
# but not build/, so a hook that looks for build/lib/kernel-lines.sh under
# $INSTALLER_META (post-install/10-our-kernel.sh, 10-amd64-kernel.sh, 79-dkms-prep.sh) found
# nothing and the base layer was refused ("kernel-lines helper is missing", arm64 run 75a).
#
# ncz_stage_hook_libs <root> <chroot>: install <root>/build/lib/kernel-lines.sh at
# <chroot>/usr/local/lib/cix-installer/build/lib/ and make sure
# <chroot>/usr/local/lib/cix-installer/assets/kernel/KERNEL-LINES exists (the helper reads it
# relative to itself). A second copy goes to post-install/lib/ because hooks look for it there
# first ($HERE/lib/kernel-lines.sh; 56-t2-dkms.sh looked ONLY there, kvm-gate 2026-11-24).
# SUDO may be set to "sudo". Returns non-zero if a source is missing.
#
# NCZ_HOOK_LIB_STAGED lists every path (relative to /usr/local/lib/cix-installer) the helper is
# staged at; build/check-layers.sh and build/test-hook-lib-resolution.sh read it.
NCZ_HOOK_LIB_STAGED="build/lib/kernel-lines.sh post-install/lib/kernel-lines.sh assets/kernel/KERNEL-LINES"
ncz_stage_hook_libs() {
    local root="$1" chroot="$2" meta="$2/usr/local/lib/cix-installer"
    [ -r "$root/build/lib/kernel-lines.sh" ] && [ -r "$root/assets/kernel/KERNEL-LINES" ] \
        || { echo "stage-hook-libs: $root lacks build/lib/kernel-lines.sh or assets/kernel/KERNEL-LINES" >&2; return 1; }
    ${SUDO:-} install -d -m0755 "$meta/build/lib" "$meta/post-install/lib" "$meta/assets/kernel" || return 1
    ${SUDO:-} install -m0644 "$root/build/lib/kernel-lines.sh" "$meta/build/lib/kernel-lines.sh" || return 1
    ${SUDO:-} install -m0644 "$root/build/lib/kernel-lines.sh" "$meta/post-install/lib/kernel-lines.sh" || return 1
    ${SUDO:-} install -m0644 "$root/assets/kernel/KERNEL-LINES" "$meta/assets/kernel/KERNEL-LINES" || return 1
}

# ncz_prune_kernel_overlays <assets/kernel dir> <kver>...: drop every per-kernel accelerator overlay
# directory (<drv>/<kver>) whose name is not one of the kept kvers. A bare "*" or empty keep list
# keeps nothing but never touches anything outside the five overlay trees.
ncz_prune_kernel_overlays() {
    local ka="$1" drv kd keep k; shift
    [ -d "$ka" ] || return 0
    for drv in mali npu vpu panthor modules-overlay; do
        for kd in "$ka/$drv"/[0-9]*.*-*; do
            [ -d "$kd" ] || continue
            keep=0
            for k in "$@"; do [ -n "$k" ] && [ "$(basename "$kd")" = "$k" ] && keep=1; done
            [ "$keep" = 1 ] || ${SUDO:-} rm -rf "$kd"
        done
    done
}
