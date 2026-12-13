#!/bin/bash
# stage-accel-overlays.sh -- per-kernel step: build the Sky1 Mali, VPU, and NPU
# overlays against one Yocto kernel build, install
# them into assets/kernel/<drv>/<kver>/, and refuse to continue unless every
# one of them matches that kernel and today's source.
#
# WHY (2026-10-07): panthor is part of the regular per-kernel build,
# every kernel, every time. Until now release-kernel.sh rebuilt panthor with
# whatever panthor-cix happened to be registered in the build host's DKMS
# and never staged the result, so the panthor.ko in assets/ was a hand step
# and the r200 O6N ended up with mali_kbase.ko only.
#
# What it does:
#   1. runs build/build-accel-overlays.sh in the Yocto container with the
#      kernel's own OE toolchain, against <kernel-work-dir>/build (the real
#      build tree: Module.symvers, .config, generated headers);
#   2. replaces assets/kernel/<drv>/<kver>/ with the result (.ko files plus
#      SOURCE.sha256);
#   3. verify-overlay-modversions.py against that build's Module.symvers and
#      struct module size (an in-tree .ko of the same build) and
#      verify-dkms-deb-sources.py --overlays. Any failure exits non-zero.
#
# Usage:
#   build/stage-accel-overlays.sh <kernel-work-dir> <kver>
#     kernel-work-dir  .../work/cixmini-nclawzero-linux/linux-cix-sky1-ncz/<ver>
#                      (must live under $NCZ_YBUILD_DIR, default ~/ybuild)
# Environment: NCZ_YBUILD_DIR, NCZ_YOCTO_IMAGE (default ncz-yocto-y6:trixie).
set -euo pipefail

SCRIPT_PATH="$(readlink -f "${BASH_SOURCE[0]}")"
ROOT="$(cd "$(dirname "$SCRIPT_PATH")/.." && pwd -P)"
[ "$#" -eq 2 ] || { echo "usage: $0 <kernel-work-dir> <kver>" >&2; exit 2; }
KDIR="$(cd "$1" && pwd)"; KVER="$2"
YB="$(cd "${NCZ_YBUILD_DIR:-$HOME/ybuild}" && pwd)"
IMAGE="${NCZ_YOCTO_IMAGE:-ncz-yocto-y6:trixie}"
DRIVERS=(mali vpu npu)

die() { echo "stage-accel-overlays: FAIL: $*" >&2; exit 1; }

[ -f "$KDIR/build/Module.symvers" ] || die "$KDIR/build/Module.symvers missing (kernel not built?)"
built_kver="$(cat "$KDIR/build/include/config/kernel.release" 2>/dev/null || true)"
[ "$built_kver" = "$KVER" ] || die "$KDIR built '$built_kver', asked for '$KVER'"
case "$KDIR" in "$YB"/*) ;; *) die "$KDIR is not under $YB (set NCZ_YBUILD_DIR)" ;; esac
CKDIR="/ybuild${KDIR#"$YB"}"
TC="$CKDIR/recipe-sysroot-native/usr/bin/aarch64-nclawzero-linux"
[ -x "$KDIR/recipe-sysroot-native/usr/bin/aarch64-nclawzero-linux/aarch64-nclawzero-linux-gcc" ] \
    || die "no OE toolchain under $KDIR/recipe-sysroot-native"
# pahole: with CONFIG_DEBUG_INFO_BTF_MODULES=y every module link runs it
# (scripts/gen-btf.sh). The yocto image has none; the kernel recipe builds
# pahole-native into its own native sysroot, and that is the pahole the
# kernel's in-tree modules were linked with. Appended after /usr/bin so it
# shadows nothing the container already has.
NATIVE_BIN="$CKDIR/recipe-sysroot-native/usr/bin"
if grep -qx 'CONFIG_DEBUG_INFO_BTF_MODULES=y' "$KDIR/build/.config" 2>/dev/null; then
    [ -x "$KDIR/recipe-sysroot-native/usr/bin/pahole" ] \
        || die "CONFIG_DEBUG_INFO_BTF_MODULES=y but no pahole in $KDIR/recipe-sysroot-native/usr/bin"
fi

WORK="$ROOT/build/accel-overlays"
OUT_REL="build/accel-overlays/$KVER"
JOB_TMP="${TMPDIR:-${NCZ_JOB_SCRATCH:-}}"
[ -n "$JOB_TMP" ] && [ -d "$JOB_TMP" ] && [ -w "$JOB_TMP" ] \
    || die "set TMPDIR to a writable job-workspace scratch directory"
JOB_TMP="$(cd "$JOB_TMP" && pwd -P)"
case "$JOB_TMP" in "$ROOT"/*) ;; *) die "TMPDIR must be inside the job workspace $ROOT" ;; esac
JOB_TMP_FS="$(stat -f -c %T "$JOB_TMP")"
case "$JOB_TMP_FS" in tmpfs|ramfs) die "TMPDIR is on $JOB_TMP_FS; job scratch must use workspace storage" ;; esac
rm -rf "${WORK:?}/$KVER"
mkdir -p "$WORK"

echo "== building ${DRIVERS[*]} against $KVER ($KDIR)"
podman run --rm --security-opt label=disable --userns=keep-id \
    -v "$YB:/ybuild" -v "$ROOT:/repo" -v "$JOB_TMP:/worktmp" --entrypoint /bin/bash "$IMAGE" \
    -c "set -e; export TMPDIR=/worktmp PATH=$TC:/usr/bin:/bin:$NATIVE_BIN \
       CROSS_COMPILE=aarch64-nclawzero-linux- ARCH=arm64; cd /repo && \
     bash build/build-accel-overlays.sh $CKDIR/build $KVER /repo/$OUT_REL ${DRIVERS[*]}" \
    || die "accelerator overlay build failed (logs: $ROOT/$OUT_REL/build-<drv>.log)"

for drv in "${DRIVERS[@]}"; do
    src="$ROOT/$OUT_REL/$drv/$KVER"
    ls "$src"/*.ko >/dev/null 2>&1 || die "$drv produced no .ko"
    [ -s "$src/SOURCE.sha256" ] || die "$drv has no SOURCE.sha256"
    dst="$ROOT/assets/kernel/$drv/$KVER"
    mkdir -p "$dst"
    rm -f "$dst"/*.ko "$dst/SOURCE.sha256"
    cp -a "$src"/*.ko "$src/SOURCE.sha256" "$dst/"
    echo "  staged $(ls "$dst"/*.ko | wc -l) module(s) -> assets/kernel/$drv/$KVER/"
done

# struct module reference: an in-tree module linked by this same kernel build.
# assets/kernel/mainline may still pin the previous kernel at this point, so
# its modules-cixmini.tgz is not the right reference here.
# Any in-tree module will do: all of them are compiled against the same
# autoconf.h, so all carry the same struct module.
REF_KO="$(set +o pipefail; find "$KDIR/build/drivers" -type f -name '*.ko' 2>/dev/null | LC_ALL=C sort | head -1)"
[ -n "$REF_KO" ] || die "no in-tree .ko under $KDIR/build/drivers (struct module reference)"
python3 "$ROOT/build/verify-overlay-modversions.py" --root "$ROOT" \
    --symvers "$KDIR/build/Module.symvers" --kver "$KVER" --ref-ko "$REF_KO" \
    || die "overlays do not match $KDIR/build (Module.symvers CRCs or struct module size)"
python3 "$ROOT/build/verify-dkms-deb-sources.py" --root "$ROOT" --overlays "$KVER" \
    || die "overlay SOURCE.sha256 does not match assets/kernel/<drv>"
echo "stage-accel-overlays: OK ($KVER: ${DRIVERS[*]})"
