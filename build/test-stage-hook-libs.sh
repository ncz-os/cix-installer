#!/bin/bash
# Base-layer hooks must find build/lib/kernel-lines.sh inside the chroot (arm64 run 75a, 2026-11-23).
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); echo "  PASS  $1"; }
bad() { FAIL=$((FAIL+1)); echo "  FAIL  $1"; }
T="$(mktemp -d "${TMPDIR:-$HOME}/.stage-hook-libs.XXXXXX")"; trap 'rm -rf "$T"' EXIT
. "$ROOT/build/lib/stage-hook-libs.sh"

# chroot fixture as build-squashfs-layers.sh leaves it: post-install + assets staged, build/ absent
C="$T/chroot"; M="$C/usr/local/lib/cix-installer"
mkdir -p "$M/post-install" "$M/assets"; cp -a "$ROOT/assets/kernel" "$M/assets/"; cp "$ROOT/post-install/10-our-kernel.sh" "$M/post-install/"
[ ! -e "$M/build/lib/kernel-lines.sh" ] && ok "fixture has no build/lib before staging (the 75a state)"
# the lookup the hook performs (post-install/10-our-kernel.sh), against the fixture as INSTALLER_META
lookup() { local meta="$1" h="$2" l=""
    for l in "$h/lib/kernel-lines.sh" "$h/../build/lib/kernel-lines.sh" "$meta/build/lib/kernel-lines.sh" "$meta/lib/kernel-lines.sh"; do [ -r "$l" ] && { echo "$l"; return 0; }; done; return 1; }
lookup "$M" "$M/post-install" >/dev/null && bad "helper found before staging" || ok "hook lookup fails before staging"
ncz_stage_hook_libs "$ROOT" "$C" && ok "ncz_stage_hook_libs succeeds" || bad "ncz_stage_hook_libs failed"
L="$(lookup "$M" "$M/post-install")" && ok "hook lookup finds $L" || bad "hook lookup still fails after staging"
out="$(bash -c '. "$1"; ncz_kl_all_kvers arm64' _ "$L" 2>&1)"; rc=$?
[ "$rc" = 0 ] && [ -n "$out" ] && ok "staged helper runs against the staged KERNEL-LINES" || bad "staged helper failed (rc=$rc): $out"
# negatives
ncz_stage_hook_libs "$T/empty" "$T/c2" 2>/dev/null && bad "missing sources accepted" || ok "missing sources are refused"
# the builder must stage before it runs the hooks (fails on the old layer builder)
B="$ROOT/build/build-squashfs-layers.sh"
s="$(grep -n 'ncz_stage_hook_libs "\$ROOT"' "$B" | head -1 | cut -d: -f1)"; r="$(grep -n 'log "BASE: run machine-agnostic hooks' "$B" | head -1 | cut -d: -f1)"
[ -n "$s" ] && [ -n "$r" ] && [ "$s" -lt "$r" ] && ok "build-squashfs-layers.sh stages the helper before the base hooks" || bad "builder does not stage the helper before the base hooks (stage=${s:-none} hooks=${r:-none})"
[ -s "$M/post-install/lib/kernel-lines.sh" ] && ok "a second copy is staged at post-install/lib (hooks look there first)" || bad "no copy at post-install/lib"
cmp -s "$M/post-install/lib/kernel-lines.sh" "$M/build/lib/kernel-lines.sh" && ok "both staged copies are identical" || bad "staged copies differ"
# overlay prune keeps BOTH contract kernels (the single-pin prune dropped the stable line's overlays)
K="$T/ka"; for d in vpu npu mali; do for v in 7.3.5-sky1-ncz 7.4.0-rc4-sky1-ncz 7.0.12-sky1-ncz; do mkdir -p "$K/$d/$v"; : > "$K/$d/$v/x.ko"; done; done
mkdir -p "$K/mali-70012" "$K/amd64-stable"
ncz_prune_kernel_overlays "$K" 7.3.5-sky1-ncz 7.4.0-rc4-sky1-ncz
[ -d "$K/vpu/7.3.5-sky1-ncz" ] && [ -d "$K/vpu/7.4.0-rc4-sky1-ncz" ] && [ -d "$K/mali/7.3.5-sky1-ncz" ] && ok "overlay prune keeps both contract kernels" || bad "overlay prune dropped a contract kernel"
[ ! -d "$K/vpu/7.0.12-sky1-ncz" ] && [ ! -d "$K/npu/7.0.12-sky1-ncz" ] && ok "overlay prune removes a retired kernel's overlays" || bad "retired overlay kept"
[ -d "$K/mali-70012" ] && [ -d "$K/amd64-stable" ] && ok "overlay prune leaves unrelated dirs alone" || bad "overlay prune touched an unrelated dir"
ncz_prune_kernel_overlays "$K" ""; [ ! -d "$K/vpu/7.3.5-sky1-ncz" ] && [ -d "$K/amd64-stable" ] && ok "an empty keep list removes only overlay trees" || bad "empty keep list misbehaved"
# 81-vpu finds the overlay under assets/kernel/vpu/<kver>/ (where the image carries it)
grep -q 'assets/kernel/vpu/\$KVER/amvx.ko' "$ROOT/post-install/81-vpu.sh" && ok "81-vpu looks under assets/kernel/vpu/<kver>/" || bad "81-vpu does not look under assets/kernel/vpu"
# the builder prunes with the contract kernels, not a single pin
grep -q 'ncz_prune_kernel_overlays "\$_ka"' "$ROOT/build/build-squashfs-layers.sh" && grep -q 'ncz_kl_all_kvers "\$NCZ_TARGET_ARCH"' "$ROOT/build/build-squashfs-layers.sh" && ok "the layer builder prunes overlays with the KERNEL-LINES kernels" || bad "layer builder still prunes to a single kver"
echo "stage-hook-libs tests: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
