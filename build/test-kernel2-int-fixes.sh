#!/bin/bash
# shellcheck disable=SC1090,SC2016,SC2015
# test-kernel2-int-fixes.sh -- regression tests for the two-kernel integration
# fixes (the lane kernel2 int). Each case FAILS on the base and passes after:
#   1. arm64 prune keeps BOTH contract kernels (newline-separated KERNEL_VERS)
#   2. amd64 update-initramfs uses -u when the initrd already exists
#   3. amd64 dpkg -i has the apt-get -f install fallback
#   4. amd64 find_deb is scoped to the line's staged dir (duplicate kver safe)
#   5. stage-amd64 stage_line propagates cp/mkdir/printf failures
#   6. stage-amd64 classifies image/header by basename, not full path
#   7. arm64 default kernel resolves server flavour at order 10 (BUILD_VARIANT
#      env AND the $INSTALLER_META/BUILD_VARIANT file fallback)
#   8. 82-mali-gpu fail-closed: absent overlay / empty vermagic / bad size /
#      mixed overlay (validate ALL modules before installing ANY)
#   9. amd64 hook finds kernel-lines.sh in build/lib (unified lookup)
# Sandboxed: fake dpkg/apt-get/depmod/update-initramfs/modinfo/readelf; no root.
# NCZ_TEST_REPO lets the before/after harness point at a different checkout.
set -uo pipefail
ROOT="${NCZ_TEST_REPO:-$(cd "$(dirname "$0")/.." && pwd)}"
KL="$ROOT/build/lib/kernel-lines.sh"
# shellcheck disable=SC1091
source "$KL"
A_STABLE=$(ncz_kl_kver stable amd64); A_NEXT=$(ncz_kl_kver next amd64)
A_PKG_S=$(ncz_kl_pkg stable amd64);  A_PKG_N=$(ncz_kl_pkg next amd64)
S_STABLE=$(ncz_kl_kver stable arm64); S_NEXT=$(ncz_kl_kver next arm64)
T="$ROOT/.kernel2-int-test.$$"; mkdir -p "$T"; trap 'rm -rf "$T"' EXIT
pass=0; fail=0
ok()  { pass=$((pass+1)); echo "ok   $1"; }
bad() { fail=$((fail+1)); echo "FAIL $1"; }

# ---- shared fake bin dir for the amd64 hook -------------------------------
mkbins() {  # $1 = box
    local b="$1"; mkdir -p "$b/bin"
    cat > "$b/bin/dpkg" <<SH
#!/bin/sh
echo "\$*" >> "$b/dpkg.calls"
[ ! -e "$b/dpkg.fail" ] || exit 1
exit 0
SH
    # dpkg-query must answer -W -f='${Status}\t${Version}' with the real pair:
    # the pinned pkgver ($A_PKG_S/$A_PKG_N are in scope from lines 21-22).
    cat > "$b/bin/dpkg-query" <<SH
#!/bin/sh
pkg="\$0"
for a in "\$@"; do [ -n "\$a" ] && pkg="\$a"; done
case "\$pkg" in
    linux-image-${A_STABLE}*)    printf 'install ok installed\\t${A_PKG_S}\\n' ;;
    linux-image-${A_NEXT}*)      printf 'install ok installed\\t${A_PKG_N}\\n' ;;
    linux-headers-${A_STABLE}*)  printf 'install ok installed\\t${A_PKG_S}\\n' ;;
    linux-headers-${A_NEXT}*)    printf 'install ok installed\\t${A_PKG_N}\\n' ;;
    *) printf 'install ok installed\\tunknown\\n' ;;
esac
SH
    cat > "$b/bin/apt-get" <<SH
#!/bin/sh
echo "\$*" >> "$b/apt.calls"
exit 0
SH
    cat > "$b/bin/depmod" <<'SH'
#!/bin/sh
exit 0
SH
    # update-initramfs: -c fails if the initrd already exists (real behavior);
    # -u always succeeds. Records the mode used. The hook was rewritten by
    # amd64_hook_copy so its /boot/ paths point at $b/boot; run_amd64 exports
    # BOOT_DIR=$b/boot so this stub writes to exactly the file the hook checks
    # (falling back to /boot if BOOT_DIR is not set).
    cat > "$b/bin/update-initramfs" <<SH
#!/bin/sh
mode=""; k=""
while [ \$# -gt 0 ]; do case "\$1" in -c|-u) mode="\$1";; -k) shift; k="\$1";; esac; shift; done
boot="\${BOOT_DIR:-/boot}"
echo "\$mode \$k" >> "$b/initramfs.calls"
if [ "\$mode" = -c ] && [ -e "\$boot/initrd.img-\$k" ]; then
    echo "update-initramfs: \$boot/initrd.img-\$k already exists. Cannot create." >&2
    exit 1
fi
mkdir -p "\$boot"; printf 'initrd\n' > "\$boot/initrd.img-\$k"
exit 0
SH
    chmod +x "$b/bin/"*
}

# Rewrite the amd64 hook's absolute target paths into the sandbox and stub the
# purity helper (its apt-pin side effects are out of scope here).
amd64_hook_copy() {  # $1 = box
    local b="$1"; mkdir -p "$b/hook/lib"
    sed -e "s#/usr/local/lib/cix-installer#$b/meta#g" \
        -e "s#/boot/#$b/boot/#g" \
        -e "s#/lib/modules/#$b/libmodules/#g" \
        "$ROOT/post-install/10-amd64-kernel.sh" > "$b/hook/10-amd64-kernel.sh"
    printf 'ncz_write_kernel_purity_pin() { :; }\n' > "$b/hook/lib/kernel-purity.sh"
}

stage_amd64_debs() {  # $1 = box
    local b="$1"
    mkdir -p "$b/assets/amd64-stable" "$b/assets/amd64-next"
    : > "$b/assets/amd64-stable/linux-image-${A_STABLE}_${A_PKG_S}_amd64.deb"
    : > "$b/assets/amd64-stable/linux-headers-${A_STABLE}_${A_PKG_S}_amd64.deb"
    : > "$b/assets/amd64-next/linux-image-${A_NEXT}_${A_PKG_N}_amd64.deb"
    : > "$b/assets/amd64-next/linux-headers-${A_NEXT}_${A_PKG_N}_amd64.deb"
}

run_amd64() {  # $1 = box ; extra env via "$@"
    local b="$1"; shift
    env -i PATH="$b/bin:$PATH" \
        BOOT_DIR="$b/boot" \
        NCZ_TARGET_ARCH=amd64 \
        NCZ_ASSETS_KERNEL="$b/assets" \
        NCZ_KERNEL_LINES_LIB="$KL" \
        "$@" bash "$b/hook/10-amd64-kernel.sh" > "$b/out" 2>&1
}

prep_kernels() {  # $1 = box ; create vmlinuz + module trees for both kvers
    local b="$1" k
    for k in "$A_STABLE" "$A_NEXT"; do
        mkdir -p "$b/boot" "$b/libmodules/$k"
        printf 'kernel\n' > "$b/boot/vmlinuz-$k"
    done
}

# ---- 1. arm64 prune keeps both contract kernels ---------------------------
B="$T/prune"; mkdir -p "$B/libmodules" "$B/boot"
for k in "$S_STABLE" "$S_NEXT" "6.6.0-orphan"; do
    mkdir -p "$B/libmodules/$k"; printf 'k\n' > "$B/boot/vmlinuz-$k"; printf 'i\n' > "$B/boot/initrd.img-$k"
done
# Extract the helper (present only after the fix) + both prune loops.
sed -n '/^ncz_kver_wanted() {/,/^}/p' "$ROOT/post-install/10-our-kernel.sh" > "$B/snippet.sh"
awk '/^echo "\[10\] pruning orphaned \/usr\/lib\/modules/{f=1} /^for _kv in \$KERNEL_VERS; do depmod/{f=0} f' \
    "$ROOT/post-install/10-our-kernel.sh" \
    | sed -e "s#/usr/lib/modules#$B/libmodules#g" -e "s#/boot#$B/boot#g" >> "$B/snippet.sh"
KERNEL_VERS="$(printf '%s\n%s\n' "$S_STABLE" "$S_NEXT")" bash "$B/snippet.sh" > "$B/out" 2>&1
if [ -d "$B/libmodules/$S_STABLE" ] && [ -d "$B/libmodules/$S_NEXT" ] \
   && [ -e "$B/boot/vmlinuz-$S_STABLE" ] && [ -e "$B/boot/vmlinuz-$S_NEXT" ]; then
    ok "arm64 prune keeps both contract kernels (modules + /boot)"
else
    bad "arm64 prune deleted a contract kernel (newline-separated KERNEL_VERS)"
fi
if [ ! -d "$B/libmodules/6.6.0-orphan" ] && [ ! -e "$B/boot/vmlinuz-6.6.0-orphan" ]; then
    ok "arm64 prune still removes the orphan kernel"
else
    bad "arm64 prune failed to remove the orphan kernel"
fi

# ---- 2. amd64 initramfs -u when initrd already exists ---------------------
B="$T/initrd"; mkbins "$B"; amd64_hook_copy "$B"; stage_amd64_debs "$B"; prep_kernels "$B"
printf 'preexisting\n' > "$B/boot/initrd.img-$A_STABLE"
printf 'preexisting\n' > "$B/boot/initrd.img-$A_NEXT"
if run_amd64 "$B" && grep -q "^-u $A_STABLE" "$B/initramfs.calls" && grep -q "^-u $A_NEXT" "$B/initramfs.calls"; then
    ok "amd64 uses update-initramfs -u when the initrd already exists"
else
    bad "amd64 update-initramfs -c aborted on a pre-existing initrd"
fi

# ---- 3. amd64 dpkg -i apt-get -f install fallback -------------------------
B="$T/fallback"; mkbins "$B"; amd64_hook_copy "$B"; stage_amd64_debs "$B"; prep_kernels "$B"
: > "$B/dpkg.fail"   # dpkg -i always reports unmet deps; apt-get -f must rescue
if run_amd64 "$B" && grep -q -- "-f install" "$B/apt.calls"; then
    ok "amd64 falls back to apt-get -f install when dpkg -i fails"
else
    bad "amd64 aborted on dpkg -i unmet deps (no apt-get -f fallback)"
fi

# ---- 4. amd64 find_deb scoped to the line dir -----------------------------
B="$T/scope"; mkbins "$B"; amd64_hook_copy "$B"; stage_amd64_debs "$B"; prep_kernels "$B"
# Duplicate the STABLE image deb into the NEXT dir (same kver/pkgver collision).
cp "$B/assets/amd64-stable/linux-image-${A_STABLE}_${A_PKG_S}_amd64.deb" \
   "$B/assets/amd64-next/linux-image-${A_STABLE}_${A_PKG_S}_amd64.deb"
if run_amd64 "$B"; then
    ok "amd64 find_deb scoped per line tolerates a duplicate deb in the other line"
else
    bad "amd64 find_deb aborted on a duplicate deb across line dirs"
fi

# ---- 5. stage_line propagates a cp failure --------------------------------
# src dir deliberately does NOT contain "linux-image" so the basename bug
# (case 6) cannot mask the cp-guard behavior under test.
B="$T/stagefail"; mkdir -p "$B/bin" "$B/src/stable-pool" "$B/stage" "$B/pool/kernel-staging"
# fake cp that always fails (simulates out-of-space / permission error)
printf '#!/bin/sh\nexit 1\n' > "$B/bin/cp"; chmod +x "$B/bin/cp"
# Provide a manifest pin matching fake debs so SHA stage passes up to cp.
img="$B/src/stable-pool/linux-image-${A_STABLE}_${A_PKG_S}_amd64.deb"
hdr="$B/src/stable-pool/linux-headers-${A_STABLE}_${A_PKG_S}_amd64.deb"
printf 'img\n' > "$img"; printf 'hdr\n' > "$hdr"
ISUM=$(sha256sum "$img" | cut -d' ' -f1); HSUM=$(sha256sum "$hdr" | cut -d' ' -f1)
printf 'linux-image-%s\t%s\tamd64\t%s\n' "$A_STABLE" "$A_PKG_S" "$ISUM" > "$B/manifest.tsv"
printf 'linux-headers-%s\t%s\tamd64\t%s\n' "$A_STABLE" "$A_PKG_S" "$HSUM" >> "$B/manifest.tsv"
env -i PATH="$B/bin:$PATH" NCZ_AMD64_STABLE_SRC="$B/src/stable-pool" \
    NCZ_YOCTO_SHARED_DIR="$B/pool" \
    NCZ_AMD64_STAGE_ROOT="$B/stage" NCZ_AMD64_MANIFEST="$B/manifest.tsv" \
    NCZ_KERNEL_LINES_LIB="$KL" bash "$ROOT/build/stage-amd64-kernel.sh" stable > "$B/out" 2>&1
rc=$?
if [ "$rc" -ne 0 ] && ! grep -q "amd64-stable <-" "$B/out"; then
    ok "stage_line propagates a cp failure (nonzero rc, no success echo)"
else
    bad "stage_line swallowed a cp failure and reported success"
fi

# ---- 6. stage classifies by basename (src path contains 'linux-image') ----
B="$T/basename"; mkdir -p "$B/src/linux-image-cix" "$B/stage" "$B/pool/kernel-staging"
img="$B/src/linux-image-cix/linux-image-${A_STABLE}_${A_PKG_S}_amd64.deb"
hdr="$B/src/linux-image-cix/linux-headers-${A_STABLE}_${A_PKG_S}_amd64.deb"
printf 'img\n' > "$img"; printf 'hdr\n' > "$hdr"
ISUM=$(sha256sum "$img" | cut -d' ' -f1); HSUM=$(sha256sum "$hdr" | cut -d' ' -f1)
printf 'linux-image-%s\t%s\tamd64\t%s\n' "$A_STABLE" "$A_PKG_S" "$ISUM" > "$B/manifest.tsv"
printf 'linux-headers-%s\t%s\tamd64\t%s\n' "$A_STABLE" "$A_PKG_S" "$HSUM" >> "$B/manifest.tsv"
if env -i PATH="$PATH" NCZ_AMD64_STABLE_SRC="$B/src/linux-image-cix" \
    NCZ_YOCTO_SHARED_DIR="$B/pool" \
    NCZ_AMD64_STAGE_ROOT="$B/stage" NCZ_AMD64_MANIFEST="$B/manifest.tsv" \
    NCZ_KERNEL_LINES_LIB="$KL" bash "$ROOT/build/stage-amd64-kernel.sh" stable > "$B/out" 2>&1; then
    ok "stage classifies header by basename even when src path contains linux-image"
else
    bad "stage misclassified the header deb (full-path linux-image match)"
fi

# ---- 7. arm64 server flavour default at order 10 --------------------------
# Extract the KVER_NEXT default-resolution block and run it with BUILD_VARIANT
# =server and NO /etc/ncz/flavour (fresh install, before hook 49 runs).
B="$T/flavour"; mkdir -p "$B/meta"
printf 'server\n' > "$B/meta/BUILD_VARIANT"
{
    printf 'set -uo pipefail\n'
    printf 'source "%s"\n' "$KL"
    printf 'INSTALLER_META="%s"\n' "$B/meta"
    printf 'KVER_NEXT=""\n'
    sed -e "s#/etc/ncz/flavour#$B/flavour#g" "$ROOT/post-install/10-our-kernel.sh" \
        | sed -n '/^if \[ -z "\$KVER_NEXT" \]; then/,/^fi/p'
    printf 'echo "$KVER_NEXT"\n'
} > "$B/run.sh"
got=$(env -i PATH="$PATH" BUILD_VARIANT=server bash "$B/run.sh" 2>/dev/null)
# Contract: DEFAULT_LINE_server=stable, so the server default is the Stable kver.
# The base bug defaults to desktop (the Next kver) on a fresh server install.
want=$(ncz_kl_default_kver server arm64)
if [ "$got" = "$want" ]; then
    ok "arm64 resolves the server default kernel at order 10 from BUILD_VARIANT"
else
    bad "arm64 defaulted to '$got' on a fresh server install (want server default $want)"
fi
# Same resolution WITHOUT the BUILD_VARIANT env var: late.sh stamps the variant
# into $INSTALLER_META/BUILD_VARIANT, and the hook must fall back to that file
# when the env is unset (run-all.sh does not export BUILD_VARIANT on every path).
# Regression: if the file fallback is dropped, this run defaults to desktop.
got_fb=$(env -i PATH="$PATH" bash "$B/run.sh" 2>/dev/null)
if [ "$got_fb" = "$want" ]; then
    ok "arm64 server default falls back to \$INSTALLER_META/BUILD_VARIANT (no env var)"
else
    bad "arm64 defaulted to '$got_fb' with no BUILD_VARIANT env (file fallback want $want)"
fi

# ---- 8. 82-mali-gpu fail-closed -------------------------------------------
mali_stage() {  # $1 = box ; runs the extracted overlay stage, echoes rc
    local b="$1"
    sed -n '/^this_module_size() {/,/^# --- 2\. register cix-gpu-kmd/p' \
        "$ROOT/post-install/82-mali-gpu.sh" > "$b/overlay.sh"
    # Inline the vars (arrays do not propagate through the environment).
    bash -c "KDIR='$b/modules'; ASSET_DIR='$b/assets'; KVER_NEXT='9.9.9-test';
             MODS=(mali_kbase bifrost_kbase csf_kbase); PATH='$b/bin:$PATH';
             . '$b/overlay.sh'" > "$b/out" 2>&1
    echo $?
}
mali_bins() {  # $1 = box $2 = vermagic $3 = this_module hex
    local b="$1"; mkdir -p "$b/bin"
    printf '#!/bin/sh\nprintf "%%s\\n" "%s"\n' "$2" > "$b/bin/modinfo"
    printf '#!/bin/sh\nprintf "  [Nr] Name Type Addr Off Size\\n  [ 1] .gnu.linkonce.this_module PROGBITS 0 0 %s\\n"\n' "$3" > "$b/bin/readelf"
    printf '#!/bin/sh\nexit 0\n' > "$b/bin/depmod"
    chmod +x "$b/bin/"*
}
# 8a. absent overlay dir -> fail closed
B="$T/mali-absent"; mkdir -p "$B/modules/kernel" "$B/assets"; mali_bins "$B" "9.9.9-test" "500"
rc=$(mali_stage "$B")
[ "$rc" -ne 0 ] && ok "mali: absent per-KVER overlay fails closed" || bad "mali: absent overlay silently continued"
# 8b. empty/unreadable vermagic -> refuse + fail closed
B="$T/mali-emptyvm"; mkdir -p "$B/modules/kernel" "$B/assets/9.9.9-test"; mali_bins "$B" "" "500"
printf 'ref\n' > "$B/modules/kernel/ref.ko"
for m in mali_kbase bifrost_kbase csf_kbase; do printf 'x\n' > "$B/assets/9.9.9-test/$m.ko"; done
rc=$(mali_stage "$B")
if [ "$rc" -ne 0 ] && [ -z "$(ls -A "$B/modules/updates" 2>/dev/null)" ]; then
    ok "mali: empty vermagic refused and fails closed (nothing installed)"
else
    bad "mali: installed a module with empty/unreadable vermagic"
fi
# 8c. this_module size mismatch -> refuse + fail closed
B="$T/mali-badsize"; mkdir -p "$B/modules/kernel" "$B/assets/9.9.9-test"; mali_bins "$B" "9.9.9-test" "4c0"
printf 'ref\n' > "$B/modules/kernel/ref.ko"   # readelf stub returns 4c0 for ref too? no:
# reference must differ: give ref its own size via a separate readelf is complex;
# instead make the stub return 500 for ref.ko and 4c0 for overlays.
cat > "$B/bin/readelf" <<'SH'
#!/bin/sh
case "$*" in
    *ref.ko*) sz=500 ;;
    *) sz=4c0 ;;
esac
printf '  [Nr] Name Type Addr Off Size\n  [ 1] .gnu.linkonce.this_module PROGBITS 0 0 %s\n' "$sz"
SH
chmod +x "$B/bin/readelf"
for m in mali_kbase bifrost_kbase csf_kbase; do printf 'x\n' > "$B/assets/9.9.9-test/$m.ko"; done
rc=$(mali_stage "$B")
if [ "$rc" -ne 0 ] && [ "$(grep -c 'REFUSE.*this_module' "$B/out")" = 3 ]; then
    ok "mali: this_module size mismatch refused for all mods and fails closed"
else
    bad "mali: this_module size mismatch did not fail closed"
fi
# 8d. MIXED overlay: one module refuses while the others pass. The fail-closed
# exit must leave NOTHING installed and must not run depmod (base bug: the
# install-as-you-go loop installed the passing modules + depmod'd them BEFORE
# the exit 1, leaving a partial Mali set in updates/ for the next boot).
B="$T/mali-mixed"; mkdir -p "$B/modules/kernel" "$B/assets/9.9.9-test"; mali_bins "$B" "9.9.9-test" "500"
printf 'ref\n' > "$B/modules/kernel/ref.ko"
# bifrost_kbase carries the wrong struct module size; ref + the other two match.
cat > "$B/bin/readelf" <<'SH'
#!/bin/sh
case "$*" in
    *bifrost_kbase*) sz=4c0 ;;
    *) sz=500 ;;
esac
printf '  [Nr] Name Type Addr Off Size\n  [ 1] .gnu.linkonce.this_module PROGBITS 0 0 %s\n' "$sz"
SH
printf '#!/bin/sh\necho "$*" >> "%s/depmod.calls"\nexit 0\n' "$B" > "$B/bin/depmod"
chmod +x "$B/bin/readelf" "$B/bin/depmod"
for m in mali_kbase bifrost_kbase csf_kbase; do printf 'x\n' > "$B/assets/9.9.9-test/$m.ko"; done
rc=$(mali_stage "$B")
if [ "$rc" -ne 0 ] && [ -z "$(ls -A "$B/modules/updates" 2>/dev/null)" ] && [ ! -e "$B/depmod.calls" ]; then
    ok "mali: mixed overlay fails closed with no partial install and no depmod"
else
    bad "mali: mixed overlay left a partial module set (or ran depmod) before failing closed"
fi

# ---- 9. amd64 hook finds kernel-lines.sh in build/lib only ----------------
B="$T/kllookup"; mkbins "$B"; stage_amd64_debs "$B"; prep_kernels "$B"
mkdir -p "$B/hook/lib" "$B/meta/build/lib"
sed -e "s#/usr/local/lib/cix-installer#$B/meta#g" -e "s#/boot/#$B/boot/#g" -e "s#/lib/modules/#$B/libmodules/#g" \
    "$ROOT/post-install/10-amd64-kernel.sh" > "$B/hook/10-amd64-kernel.sh"
printf 'ncz_write_kernel_purity_pin() { :; }\n' > "$B/hook/lib/kernel-purity.sh"
cp "$KL" "$B/meta/build/lib/kernel-lines.sh"   # ONLY the build/lib meta copy exists
# The helper resolves KERNEL-LINES relative to its own location, so stage the
# contract under the sandbox meta root too (as the real installer does).
mkdir -p "$B/meta/assets/kernel"
cp "$ROOT/assets/kernel/KERNEL-LINES" "$B/meta/assets/kernel/KERNEL-LINES"
# No NCZ_KERNEL_LINES_LIB override: the hook must discover the helper itself.
if env -i PATH="$B/bin:$PATH" BOOT_DIR="$B/boot" NCZ_TARGET_ARCH=amd64 \
    NCZ_ASSETS_KERNEL="$B/assets" \
    bash "$B/hook/10-amd64-kernel.sh" > "$B/out" 2>&1; then
    ok "amd64 hook discovers kernel-lines.sh via the unified build/lib lookup"
else
    bad "amd64 hook could not find kernel-lines.sh outside post-install/lib"
fi

echo ""
echo "test-kernel2-int-fixes: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
