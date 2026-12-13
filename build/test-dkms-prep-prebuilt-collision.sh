#!/bin/bash
# test-dkms-prep-prebuilt-collision.sh -- post-install/79-dkms-prep.sh must not
# fail when dkms refuses to install cix-gpu-kmd over the prebuilt Mali modules
# the kernel package ships in <kver>/updates/, and must still fail on every
# other autoinstall failure.
#
# 2026-12-12 arm64 KVM gate (f44e5d7d4), every install, both kernels:
#   Module /lib/modules/<k>/updates/mali_kbase.ko already installed at version
#   r53p0-00eac0, override by specifying --force   (and the two helper modules)
#   Error! Installation aborted.
#   Autoinstall on <k> failed for module(s) cix-gpu-kmd(6).
# 79 exited 1 although aipu and cix-vpu-driver installed and 82-mali-gpu.sh
# then installed cix-gpu-kmd behind its struct-module check.
#
# Runs the real single-kernel hook against a fixture kernel tree with stub
# dkms/toolchain/update-initramfs/modinfo on PATH. The dkms stub replays the
# gate log text. A control run with the tolerance removed must fail, or the
# fixture does not reproduce the defect.
set -uo pipefail
ROOT="$(cd "$(dirname "$(readlink -f "$0")")/.." && pwd)"
HOOK="${NCZ_HOOK_UNDER_TEST:-$ROOT/post-install/79-dkms-prep.sh}"
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); echo "  PASS  $1"; return 0; }
bad() { FAIL=$((FAIL+1)); echo "  FAIL  $1"; [ -z "${2:-}" ] || printf '%s\n' "$2" | sed 's/^/        /'; return 0; }
T="$(mktemp -d "${TMPDIR:-$HOME}/.dkms-collide.XXXXXX")" || exit 1
trap 'rm -rf "$T"' EXIT
K="7.3.8-sky1-ncz"
LM="$T/lm"; BOOT="$T/boot"; BIN="$T/bin"
mkdir -p "$BIN" "$BOOT"
export BOOT

# fixture kernel tree: native host tools, correct localversion and release
mktree() {
    rm -rf "$LM"
    local b="$LM/$K/build" t
    for t in scripts/basic/fixdep scripts/mod/modpost scripts/genksyms/genksyms; do
        mkdir -p "$b/$(dirname "$t")"; printf '#!/bin/sh\nexit 0\n' > "$b/$t"; chmod +x "$b/$t"
    done
    mkdir -p "$b/include/config" "$LM/$K/updates"
    printf '%s\n' "$K" > "$b/include/config/kernel.release"
    printf '%s\n' "-sky1-ncz" > "$b/localversion-ncz"
    : > "$BOOT/calls"; rm -f "$BOOT/initrd.img-$K"
}
prebuilt() {   # prebuilt <vermagic>: the kernel package's modules in updates/
    local m
    for m in mali_kbase memory_group_manager protected_memory_allocator; do
        printf 'vermagic=%s\n' "$1" > "$LM/$K/updates/$m.ko"
    done
}

for t in gcc aarch64-linux-gnu-gcc make flex bison bc apt-get; do
    printf '#!/bin/sh\nexit 0\n' > "$BIN/$t"
done
cat > "$BIN/update-initramfs" <<'S'
#!/bin/sh
# update-initramfs -u -k <kver>
echo "update-initramfs $*" >> "$BOOT/calls"
echo initrd > "$BOOT/initrd.img-$3"
S
cat > "$BIN/modinfo" <<'S'
#!/bin/sh
# modinfo -F vermagic <file>: fixture modules hold "vermagic=<v>"
[ -f "$3" ] || exit 1
sed -n 's/^vermagic=//p' "$3"
S
cat > "$BIN/dkms" <<'S'
#!/bin/bash
K="$NCZ_T_K"; U="$NCZ_LIB_MODULES/$K/updates"
if [ "$1" = status ]; then
    st=built; [ "$SCEN" = notbuilt ] && st=added
    if [ "$SCEN" = wrongver ]; then   # 0.9 built, the 1.0 autoinstall tried only added
        case " $* " in *" -v 1.0 "*) echo "cix-gpu-kmd/1.0: added" ;;
            *) echo "cix-gpu-kmd/0.9, $K, aarch64: built"; echo "cix-gpu-kmd/1.0: added" ;; esac
        exit 0
    fi
    echo "cix-gpu-kmd/1.0, $K, aarch64: $st"; exit 0
fi
[ "$1" = autoinstall ] || exit 2
echo "dkms $*" >> "$BOOT/calls"
refuse() {   # the 2026-12-12 gate text, for the given directory [and package name]
    echo "Autoinstall of module ${2:-cix-gpu-kmd}/1.0 for kernel $K (aarch64)"
    echo "Building module(s)............... done."
    for m in mali_kbase memory_group_manager protected_memory_allocator; do
        v=1.0; [ "$m" = mali_kbase ] && v=r53p0-00eac0
        echo "Module $1/$m.ko already installed at version $v, override by specifying --force" >&2
    done
    echo "Error! Installation aborted." >&2
}
aipu_ok() {
    echo "Autoinstall of module aipu/6.2.0 for kernel $K (aarch64)"
    echo "Building module(s).... done."
    echo "Installing $U/dkms/aipu.ko"; mkdir -p "$U/dkms"; : > "$U/dkms/aipu.ko"
    echo "Running depmod... done."
}
tail_fail() {
    echo "Autoinstall on $K failed for module(s) $1."
    echo "Error! One or more modules failed to install during autoinstall." >&2
    echo "Refer to previous errors for more information." >&2
    exit 11
}
case "$SCEN" in
    absent)       # no prebuilt in updates/: DKMS builds and installs as before
        aipu_ok
        echo "Autoinstall of module cix-gpu-kmd/1.0 for kernel $K (aarch64)"
        echo "Building module(s)............... done."
        for m in mali_kbase memory_group_manager protected_memory_allocator; do
            echo "Installing $U/dkms/$m.ko"; : > "$U/dkms/$m.ko"
        done
        echo "Running depmod... done."
        echo "Autoinstall on $K succeeded for module(s) aipu cix-gpu-kmd."
        exit 0 ;;
    collision|notbuilt|badvermagic|wrongver)
        aipu_ok; refuse "$U"
        echo "Autoinstall on $K succeeded for module(s) aipu."
        tail_fail "cix-gpu-kmd(6)" ;;
    dkmsdir)      # a refusal naming updates/dkms/ is DKMS's own install, not the prebuilt
        aipu_ok; refuse "$U/dkms"
        tail_fail "cix-gpu-kmd(6)" ;;
    plusbuildfail)
        echo "Autoinstall of module aipu/6.2.0 for kernel $K (aarch64)"
        echo "Error! Bad return status for module build on kernel: $K (aarch64)" >&2
        refuse "$U"
        tail_fail "aipu(10) cix-gpu-kmd(6)" ;;
    emptylist)    # the summary names no package at all
        aipu_ok; refuse "$U"
        tail_fail " " ;;
    extraerror)   # another Error! inside the package's own section
        aipu_ok; refuse "$U"; echo "Error! Something else went wrong." >&2
        tail_fail "cix-gpu-kmd(6)" ;;
    otherpkg)     # the same refusal for a package other than cix-gpu-kmd
        aipu_ok; refuse "$U" other-gpu
        tail_fail "other-gpu(6)" ;;
    copyfail)     # status 6 for a different reason
        echo "Autoinstall of module cix-gpu-kmd/1.0 for kernel $K (aarch64)"
        echo "Error! Copying '/var/lib/dkms/x/mali_kbase.ko' failed" >&2
        tail_fail "cix-gpu-kmd(6)" ;;
esac
exit 2
S
chmod +x "$BIN"/*

run() {   # run <scenario> [hook]: prints the hook's exit status
    SCEN="$1" NCZ_T_K="$K" PATH="$BIN:$PATH" \
        NCZ_TARGET_ARCH=arm64 NCZ_SKY1_SINGLE_KVER="$K" NCZ_LIB_MODULES="$LM" NCZ_BOOT_DIR="$BOOT" \
        bash "${2:-$HOOK}" > "$T/out" 2>&1
    echo $?
}
initrd_done() { grep -q "update-initramfs -u -k $K" "$BOOT/calls" && [ -s "$BOOT/initrd.img-$K" ]; }

# 1. the gate's failing input: prebuilt modules valid for this kernel, dkms refuses
mktree; prebuilt "$K"
rc="$(run collision)"
if [ "$rc" = 0 ] && grep -q "cix-gpu-kmd/1.0 is built for $K; dkms kept the kernel package's 3 prebuilt module(s)" "$T/out"; then
    ok "same-version refusal over valid prebuilt modules: rc 0 with a log line"
else
    bad "same-version refusal over valid prebuilt modules: rc=$rc" "$(tail -5 "$T/out")"
fi
initrd_done && ok "the initramfs is still refreshed after the tolerated refusal" || bad "initramfs not refreshed" "$(cat "$BOOT/calls")"
for m in mali_kbase memory_group_manager protected_memory_allocator; do
    [ -f "$LM/$K/updates/$m.ko" ] || bad "the hook removed the prebuilt $m.ko"
done
grep -q "already installed at version r53p0-00eac0" "$T/out" && ok "dkms output still reaches the hook log" || bad "dkms output missing from the log"

# control: the same input with the tolerance removed must fail (the old hook did)
sed 's/if ncz_dkms_collision_only "\$KVER" "\$_ai_log"; then/if false; then/' "$HOOK" > "$T/hook-ctl"
if grep -q 'if false; then' "$T/hook-ctl"; then
    mktree; prebuilt "$K"
    rc="$(run collision "$T/hook-ctl")"
    if [ "$rc" = 1 ] && grep -q "ERROR: DKMS autoinstall failed for $K" "$T/out"; then
        ok "control: without the tolerance the gate input fails the hook with the autoinstall ERROR"
    else
        bad "control: tolerance removed but rc=$rc (fixture does not reproduce)" "$(tail -4 "$T/out")"
    fi
else
    bad "control: the tolerance call was not found in $HOOK"
fi

# 2. module absent: DKMS builds and installs, as before
mktree
rc="$(run absent)"
if [ "$rc" = 0 ] && grep -qx "dkms autoinstall -k $K" "$BOOT/calls" && [ -f "$LM/$K/updates/dkms/mali_kbase.ko" ] && initrd_done; then
    ok "no prebuilt modules: autoinstall builds and installs, initramfs refreshed, rc 0"
else
    bad "no prebuilt modules: rc=$rc" "$(tail -5 "$T/out")"
fi
if grep -q "prebuilt module(s)" "$T/out"; then bad "absent case logged a prebuilt refusal"; else ok "absent case logs no prebuilt refusal"; fi

# 3. everything else still fails the hook
check_fail() {   # check_fail <scenario> <vermagic|-> <description>
    mktree; [ "$2" = - ] || prebuilt "$2"
    local rc; rc="$(run "$1")"
    if [ "$rc" = 1 ] && grep -q "ERROR: DKMS autoinstall failed for $K" "$T/out"; then ok "$3"; else bad "$3: rc=$rc" "$(tail -4 "$T/out")"; fi
}
check_fail plusbuildfail "$K" "another package failing to build still fails the hook"
check_fail notbuilt "$K" "the refusal with the package not 'built' still fails the hook"
check_fail badvermagic "7.3.7-sky1-ncz" "a prebuilt module with another kernel's vermagic still fails the hook"
check_fail collision - "a refusal naming a module that is not on disk still fails the hook"
check_fail dkmsdir "$K" "a refusal naming updates/dkms/ (not the prebuilt) still fails the hook"
check_fail copyfail "$K" "status 6 for another reason (copy failed) still fails the hook"
check_fail emptylist "$K" "a failure summary naming no package still fails the hook"
check_fail wrongver "$K" "another version built (0.9) while the tried 1.0 is only added still fails the hook"
check_fail extraerror "$K" "a second Error! line in the package's section still fails the hook"
check_fail otherpkg "$K" "the same refusal for a package other than cix-gpu-kmd still fails the hook"

echo "dkms-prep-prebuilt-collision tests: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
