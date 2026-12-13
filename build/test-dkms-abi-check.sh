#!/bin/bash
# test-dkms-abi-check.sh -- the cix-gpu-kmd DKMS build must refuse modules whose struct module
# differs from the kernel's, and the cix-gpu-kmd-dkms deb must let dkms install over the kernel
# package's prebuilt Mali modules on every path.
#
# Kernel upgrade on an installed arm64 system (2026-12-12): the kernel packages ship prebuilt
# mali_kbase, memory_group_manager and protected_memory_allocator in <kver>/updates/, built from the
# same source at the same version as cix-gpu-kmd. Every dkms path without --force refused the DKMS
# build ("Module .../updates/mali_kbase.ko already installed at version r53p0-00eac0, override by
# specifying --force", "Installation aborted", autoinstall exit 11): the /etc/kernel dkms hooks, and
# the deb's own postinst on an upgrade, which left cix-gpu-kmd "built" on every kernel and made
# ncz-boot-refresh's DKMS gate fail. Paths WITH --force (the linux-headers postinst, 82-mali-gpu.sh)
# installed the DKMS build over the prebuilt with no struct module check on the upgrade path.
#
# Checks:
#   1. src/ncz-dkms-abi-check.sh on fixture ELF modules (real readelf): equal struct module passes;
#      a different one, an unreadable built module, and a missing reference with prebuilt modules
#      present are refused; no reference and no prebuilt modules (module-absent kernel) passes;
#      a compressed in-tree reference is read.
#   2. dkms.conf MAKE[0], evaluated the way dkms 3.2.2 does (incl. the " LLVM=1" it appends for
#      clang-built kernels), runs gpu.mk and then the check for exactly the BUILT_MODULE_NAMEs;
#      LLVM=1 reaches gpu.mk and never the check. build-dkms-debs.sh and 79 stay executable.
#   3. build/build-dkms-debs.sh (real builder, fixture tree) puts the version override and the
#      check script in cix-gpu-kmd-dkms and nowhere else, and its postinst installs per kernel.
set -uo pipefail
ROOT="$(cd "$(dirname "$(readlink -f "$0")")/.." && pwd)"
CHECK="$ROOT/assets/kernel/mali/src/ncz-dkms-abi-check.sh"
CONF="$ROOT/assets/kernel/mali/dkms.conf"
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); echo "  PASS  $1"; return 0; }
bad() { FAIL=$((FAIL+1)); echo "  FAIL  $1"; [ -z "${2:-}" ] || printf '%s\n' "$2" | sed 's/^/        /'; return 0; }
T="$(mktemp -d "${TMPDIR:-$HOME}/.dkms-abi.XXXXXX")" || exit 1
trap 'rm -rf "$T"' EXIT
for t in gcc objcopy readelf; do
    command -v "$t" >/dev/null 2>&1 || { echo "SKIP: $t not installed"; exit 0; }
done

# mkko <out> <this_module size in bytes>: an ELF object with a .gnu.linkonce.this_module section
mkko() {
    mkdir -p "$(dirname "$1")"
    head -c "$2" /dev/zero > "$T/blob"
    printf 'int x;\n' | gcc -c -x c - -o "$T/o.o" || return 1
    objcopy --add-section .gnu.linkonce.this_module="$T/blob" \
        --set-section-flags .gnu.linkonce.this_module=alloc,data,contents "$T/o.o" "$1"
}
K=7.3.8-sky1-ncz
MODS="mali_kbase memory_group_manager protected_memory_allocator"
LM="$T/lm"; B="$T/build"
fixture() {  # fixture <ref size|none> <prebuilt yes|no> <built size> [mali size]
    rm -rf "$LM" "$B"; mkdir -p "$LM/$K/kernel/drivers/a" "$LM/$K/updates" "$B"
    if [ "$1" != none ]; then
        mkko "$LM/$K/kernel/drivers/a/aa.ko" "$1"
        mkko "$LM/$K/kernel/drivers/a/zz.ko" 64   # sorts after: must not be the reference
    fi
    local m
    for m in $MODS; do
        [ "$2" = yes ] && mkko "$LM/$K/updates/$m.ko" "${1/none/1280}"
        mkko "$B/$m.ko" "$3"
    done
    [ -n "${4:-}" ] && mkko "$B/mali_kbase.ko" "$4"
    return 0
}
run() { NCZ_MODULES_ROOT="$LM" sh "$CHECK" "$K" "$B" $MODS >"$T/out" 2>&1; echo $?; }

if [ ! -f "$CHECK" ]; then
    bad "assets/kernel/mali/src/ncz-dkms-abi-check.sh is missing"
else
    fixture 1280 yes 1280;      rc=$(run); [ "$rc" = 0 ] && ok "equal struct module (0x500) accepted" || bad "equal struct module refused (rc $rc)" "$(cat "$T/out")"
    fixture 1280 yes 1280 1216; rc=$(run)
    if [ "$rc" != 0 ] && grep -q "REFUSE mali_kbase: this_module '0004c0' != kernel '000500'" "$T/out"; then ok "mali_kbase 0x4c0 against kernel 0x500 refused"; else bad "struct module mismatch not refused (rc $rc)" "$(cat "$T/out")"; fi
    fixture 1280 no 1280 1216;  rc=$(run); [ "$rc" != 0 ] && ok "mismatch refused on a kernel without prebuilt modules too" || bad "mismatch accepted without prebuilt modules" "$(cat "$T/out")"
    fixture 1280 yes 1280; : > "$B/memory_group_manager.ko"; rc=$(run)
    [ "$rc" != 0 ] && grep -q "REFUSE memory_group_manager: this_module 'unreadable'" "$T/out" && ok "unreadable built module refused" || bad "unreadable built module accepted (rc $rc)" "$(cat "$T/out")"
    fixture none yes 1280;      rc=$(run)
    [ "$rc" != 0 ] && grep -q "keeping the kernel package's prebuilt modules" "$T/out" && ok "no reference + prebuilt modules present: refused, prebuilt kept" || bad "no reference + prebuilt accepted (rc $rc)" "$(cat "$T/out")"
    fixture none no 1280;       rc=$(run); [ "$rc" = 0 ] && ok "no reference + no prebuilt (module-absent kernel): accepted as before" || bad "module-absent kernel refused (rc $rc)" "$(cat "$T/out")"
    if command -v xz >/dev/null 2>&1; then
        fixture 1280 yes 1216; xz "$LM/$K/kernel/drivers/a/aa.ko"; rc=$(run)
        [ "$rc" != 0 ] && grep -q "!= kernel '000500'" "$T/out" && ok "compressed (.ko.xz) in-tree reference is read" || bad "compressed reference not read (rc $rc)" "$(cat "$T/out")"
    fi
fi

# --- 2. dkms.conf MAKE[0], run the way dkms 3.2.2 runs it ---------------------------------
# dkms sources dkms.conf, appends " LLVM=1" to MAKE[0] when the kernel was built with clang
# (vmlinux .comment or CONFIG_CC_IS_CLANG=y), then rewrites the leading "make" to
# "make -j<n> KERNELRELEASE=<kver>" and evals it in the build dir. gpu.mk is a stub here that
# records what it was given and drops fixture modules where the real one puts them.
MK="$ROOT/assets/kernel/mali/src/ncz-dkms.mk"
built=$(sed -n 's/^BUILT_MODULE_NAME\[[0-9]*\]="\(.*\)"$/\1/p' "$CONF" | tr '\n' ' ' | sed 's/ $//')
abi_mods=$(sed -n 's/^NCZ_ABI_MODULES := //p' "$MK" 2>/dev/null)
[ -n "$abi_mods" ] && [ "$abi_mods" = "$built" ] && ok "ncz-dkms.mk checks exactly the BUILT_MODULE_NAMEs: $built" \
    || bad "ncz-dkms.mk NCZ_ABI_MODULES '$abi_mods' != BUILT_MODULE_NAMEs '$built'"
dkms_make() {  # dkms_make <llvm yes|no> <built size> -> rc; build dir $T/b, gpu.mk args in $T/b/seen
    local B2="$T/b" mk m
    rm -rf "$B2"; mkdir -p "$B2/fix"
    cp "$ROOT/assets/kernel/mali/src/"ncz-dkms* "$B2/" 2>/dev/null
    for m in $built; do mkko "$B2/fix/$m.ko" "$2"; done
    printf 'gpu:\n\t@echo "LLVM=$(LLVM) KERNELRELEASE=$(KERNELRELEASE) KERNEL_OUT=$(KERNEL_OUT) hide=[$(hide)] clean_build=$(clean_build)" > seen\n\t@mkdir -p out/GPU_OBJ && cp fix/*.ko out/GPU_OBJ/\n' > "$B2/gpu.mk"
    mk=$(kernelver=$K dkms_tree=/var/lib/dkms kernel_source_dir=/lib/modules/$K/build bash -c '. "$1"; printf "%s" "${MAKE[0]}"' _ "$CONF")
    [ "$1" = yes ] && mk="$mk LLVM=1"
    mk="${mk/#make/make -j4 KERNELRELEASE=$K}"
    ( cd "$B2" && export NCZ_MODULES_ROOT="$LM" && eval "$mk" ) >"$T/mkout" 2>&1
}
fixture 1280 yes 1280
if dkms_make no 1280; then ok "MAKE[0] as dkms runs it (gcc kernel): gpu.mk + check pass"; else bad "MAKE[0] failed for a matching build" "$(cat "$T/mkout")"; fi
grep -q "KERNELRELEASE=$K KERNEL_OUT=/lib/modules/$K/build hide=\[\] clean_build=0" "$T/b/seen" 2>/dev/null \
    && ok "gpu.mk still gets KERNELRELEASE and the dkms.conf variables" || bad "gpu.mk variables lost: $(cat "$T/b/seen" 2>/dev/null)"
if dkms_make yes 1280; then ok "MAKE[0] + ' LLVM=1' (clang kernel): build passes"; else bad "MAKE[0] + ' LLVM=1' failed" "$(cat "$T/mkout")"; fi
grep -q '^LLVM=1 ' "$T/b/seen" 2>/dev/null && ok "' LLVM=1' reaches gpu.mk" || bad "' LLVM=1' did not reach gpu.mk: $(cat "$T/b/seen" 2>/dev/null)"
if grep -q 'REFUSE LLVM=1' "$T/mkout"; then bad "the check saw LLVM=1 as a module" "$(cat "$T/mkout")"; else ok "the check never sees LLVM=1"; fi
if dkms_make yes 1216; then bad "MAKE[0] + ' LLVM=1' accepted a struct module mismatch" "$(cat "$T/mkout")"
else grep -q "REFUSE mali_kbase: this_module '0004c0' != kernel '000500'" "$T/mkout" && ok "MAKE[0] + ' LLVM=1' still refuses a struct module mismatch" || bad "mismatch failed for another reason" "$(cat "$T/mkout")"; fi

# --- 2b. the deb builder stays executable (build/stage-canonical-assets.sh gates on -x) ---------
for f in build/build-dkms-debs.sh post-install/79-dkms-prep.sh; do
    mode=$(git -C "$ROOT" ls-files -s -- "$f" 2>/dev/null | awk '{print $1}')
    if [ -x "$ROOT/$f" ] && { [ -z "$mode" ] || [ "$mode" = 100755 ]; }; then ok "$f is executable (git mode ${mode:-n/a})"
    else bad "$f is not executable (git mode ${mode:-n/a}): stage-canonical-assets.sh skips the DKMS debs"; fi
done
loc=$(sed -n 's/^BUILT_MODULE_LOCATION\[[0-9]*\]="\(.*\)"$/\1/p' "$CONF" | sort -u)
[ "$loc" = out/GPU_OBJ ] && ok "every BUILT_MODULE_LOCATION is out/GPU_OBJ (the dir the check reads)" || bad "BUILT_MODULE_LOCATION differs from the checked dir: $loc"

# --- 3. the real deb builder on a fixture tree ----------------------------------------------
R="$T/root"
mkdir -p "$R/build/lib" "$R/assets/kernel/mali/src" "$R/assets/kernel/vpu/src"
cp "$ROOT/build/build-dkms-debs.sh" "$R/build/"; cp "$ROOT/build/lib/deb-version-gate.sh" "$R/build/lib/"
cp "$ROOT/release.conf" "$R/"
cp "$CONF" "$R/assets/kernel/mali/dkms.conf"
[ -f "$CHECK" ] && cp "$CHECK" "$R/assets/kernel/mali/src/"
[ -f "$MK" ] && cp "$MK" "$R/assets/kernel/mali/src/"
echo src > "$R/assets/kernel/mali/src/gpu.mk"
printf 'PACKAGE_NAME="cix-vpu-driver"\nPACKAGE_VERSION="1.0.2-ncz1"\nAUTOINSTALL="yes"\n' > "$R/assets/kernel/vpu/dkms.conf"
echo src > "$R/assets/kernel/vpu/src/Makefile"
: > "$T/index"
if NCZ_PUBLISHED_INDEX="$T/index" TMPDIR="$T" bash "$R/build/build-dkms-debs.sh" mali vpu >"$T/bo" 2>&1; then
    ok "build-dkms-debs.sh builds the mali and vpu debs"
    . "$ROOT/release.conf"
    G="$R/build/dkms-debs/cix-gpu-kmd-dkms_1.0+ncz${NCZ_DKMS_DEB_REV}_all.deb"
    V="$R/build/dkms-debs/cix-vpu-driver-dkms_1.0.2-ncz1+ncz${NCZ_DKMS_DEB_REV}_all.deb"
    mkdir -p "$T/xg" "$T/xv" "$T/cg" "$T/cv"
    dpkg-deb -x "$G" "$T/xg"; dpkg-deb -x "$V" "$T/xv"; dpkg-deb -e "$G" "$T/cg"; dpkg-deb -e "$V" "$T/cv"
    ov="$T/xg/usr/share/dkms/modules_to_force_install/cix-gpu-kmd"
    if [ "$(cat "$ov" 2>/dev/null)" = "cix-gpu-kmd_version-override" ] && [ "$(stat -c %a "$ov")" = 644 ]; then
        ok "cix-gpu-kmd-dkms ships modules_to_force_install/cix-gpu-kmd = cix-gpu-kmd_version-override"
    else bad "version override missing or wrong in cix-gpu-kmd-dkms" "$(dpkg-deb -c "$G")"; fi
    [ -f "$T/xg/usr/src/cix-gpu-kmd-1.0/ncz-dkms-abi-check.sh" ] && [ -f "$T/xg/usr/src/cix-gpu-kmd-1.0/ncz-dkms.mk" ] \
        && ok "the check script and ncz-dkms.mk are in the DKMS source tree" || bad "ncz-dkms-abi-check.sh or ncz-dkms.mk not in /usr/src/cix-gpu-kmd-1.0"
    grep -q '^Depends: dkms (>= 3.0)$' "$T/cg/control" && ok "cix-gpu-kmd-dkms Depends: dkms (>= 3.0) (version override support)" || bad "Depends not dkms (>= 3.0)" "$(cat "$T/cg/control")"
    [ ! -e "$T/xv/usr/share/dkms" ] && ok "cix-vpu-driver-dkms carries no override" || bad "override leaked into the vpu deb"
    for c in cg cv; do
        if grep -q 'for _mk in /lib/modules/\*/build/Makefile' "$T/$c/postinst" && grep -q 'dkms install -m "$NAME" -v "$VER" -k "$_k"' "$T/$c/postinst" \
           && ! grep -q 'dkms autoinstall -m' "$T/$c/postinst" && sh -n "$T/$c/postinst"; then
            ok "$c postinst installs for every kernel with headers (not only uname -r) and parses"
        else bad "$c postinst still autoinstalls for the running kernel only" "$(cat "$T/$c/postinst")"; fi
    done
else
    bad "build-dkms-debs.sh failed on the fixture tree" "$(cat "$T/bo")"
fi

echo "abi-check/override: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
