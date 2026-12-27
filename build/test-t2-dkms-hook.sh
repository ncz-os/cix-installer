#!/bin/bash
# shellcheck disable=SC2015
# test-t2-dkms-hook.sh -- post-install/56-t2-dkms.sh builds t2smc/t2gmux/t2smp only; t2thunderbolt
# is opt-in (NCZ_T2_DKMS_EXTRA=t2thunderbolt), blacklisted otherwise, and a stale registration is removed.
# Runs the real hook against a sandbox with a fake dkms that records its calls.
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
HOOK="${NCZ_HOOK_UNDER_TEST:-$ROOT/post-install/56-t2-dkms.sh}"
# NCZ_T2_DETECT_REAL lets the test point at a stale-copy of the helper; the
# default is the worktree's assets/refind/ncz-t2-detect.sh.
T2_DETECT="${NCZ_T2_DETECT_REAL:-$ROOT/assets/refind/ncz-t2-detect.sh}"
T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
# shellcheck disable=SC1091
source "$ROOT/build/lib/kernel-lines.sh"
KVER_STABLE=$(ncz_kl_kver stable amd64)
KVER_NEXT=$(ncz_kl_kver next amd64)
pass=0; fail=0
ok()  { pass=$((pass + 1)); echo "ok   $1"; }
bad() { fail=$((fail + 1)); echo "FAIL $1"; }

# mkbox $box $vendor $product
# Creates a sandbox with assets for t2smc, t2gmux, t2smp, t2thunderbolt;
# a DMI fixture (sys_vendor + product_name); an empty NCZ_KVER_LIST file
# (callers use set_kver_list to populate it); and a fake dkms binary that
# records every call.
mkbox() {
    local b="$1" vendor="$2" product="$3"
    rm -rf "$b"; mkdir -p "$b/assets" "$b/dmi" "$b/usrsrc" "$b/modprobe.d" "$b/libmodules" "$b/bin" "$b/meta"
    printf '%s\n' "$vendor" > "$b/dmi/sys_vendor"
    printf '%s\n' "$product" > "$b/dmi/product_name"
    for m in t2smc t2gmux t2smp t2thunderbolt; do
        mkdir -p "$b/assets/$m/src"
        # Synthetic PACKAGE_VERSION: this test exercises the hook mechanism,
        # not real module versions (all four fixtures deliberately share 0.1).
        printf 'PACKAGE_NAME="%s"\nPACKAGE_VERSION="0.1"\n' "$m" > "$b/assets/$m/dkms.conf"
        echo "/* $m */" > "$b/assets/$m/src/$m.c"
    done
    : > "$b/dkms.calls"; : > "$b/dkms.status"
    printf 'root:x:0:0:root:/root:/bin/bash\noperator:x:1000:1000::/home/operator:/bin/bash\n' > "$b/passwd"
    cat > "$b/bin/dkms" <<SH
#!/bin/sh
echo "\$*" >> "$b/dkms.calls"
case "\$1" in
    status) cat "$b/dkms.status" ;;
    build)
        [ ! -e "$b/dkms.fail" ] || exit 1
        [ ! -e "$b/dkms.fail.\$3" ] || exit 1
        if [ -e "$b/dkms.exclude" ]; then
            [ ! -e "$b/dkms.provide" ] || touch "$b/libmodules/\$7/kernel/drivers/staging/t2-apple/\$3.ko.xz"
            exit 77
        fi ;;
    install)
        mkdir -p "$b/libmodules/\$7/updates/dkms"
        touch "$b/libmodules/\$7/updates/dkms/\$3.ko.xz" ;;
    remove) m=""; while [ \$# -gt 0 ]; do [ "\$1" = -m ] && m="\$2"; shift; done; grep -v "^\$m" "$b/dkms.status" > "$b/dkms.status.n"; mv "$b/dkms.status.n" "$b/dkms.status" ;;
esac
exit 0
SH
    chmod +x "$b/bin/dkms"
    cat > "$b/bin/dpkg-query" <<'SH'
#!/bin/sh
printf 'install ok installed\n'
SH
    cat > "$b/bin/dpkg" <<'SH'
#!/bin/sh
[ "$1" = --print-architecture ] && echo amd64
SH
    cat > "$b/bin/apt-get" <<'SH'
#!/bin/sh
echo "$*" >> "${NCZ_TEST_BOX:?}/apt.calls"
[ ! -e "$NCZ_TEST_BOX/apt.fail" ]
SH
    cat > "$b/bin/usermod" <<'SH'
#!/bin/sh
printf '%s\n' "$*" >> "${NCZ_TEST_BOX:?}/usermod.calls"
SH
    cat > "$b/bin/systemctl" <<'SH'
#!/bin/sh
printf '%s\n' "$*" >> "${NCZ_TEST_BOX:?}/systemctl.calls"
[ ! -e "$NCZ_TEST_BOX/systemctl.fail" ]
SH
    cat > "$b/bin/update-initramfs" <<'SH'
#!/bin/sh
while [ "$#" -gt 0 ]; do [ "$1" = -k ] && { shift; [ -e "${NCZ_INITRAMFS_FAIL:-}" ] || { mkdir -p "${NCZ_BOOT:-/boot}"; printf initramfs > "${NCZ_BOOT:-/boot}/initrd.img-$1"; }; }; shift; done
SH
    chmod +x "$b/bin/"*
}

# set_kver_list $box $kver1 $kver2 ...
# Populate the KVER_LIST_AMD64 sidecar and create matching libmodules/<kver> dirs.
set_kver_list() {
    local b="$1"; shift
    : >"$b/meta/KVER_LIST_AMD64"
    for k in "$KVER_STABLE" "$KVER_NEXT"; do
        mkdir -p "$b/libmodules/$k"
        echo "$k" >> "$b/meta/KVER_LIST_AMD64"
    done
}

# Run the hook with the sandbox as the source of truth. Extra env via $@.
# NOTE: callers that set NCZ_T2_DKMS_EXTRA on the run_hook call must also
# pass it explicitly in the args ("$@") -- env -i clears the function-level
# env, so the right-hand side of the VAR=value run_hook \$B assignment is
# not visible to env. Mirroring NCZ_T2_DKMS_EXTRA here covers the
# 'NCZ_T2_DKMS_EXTRA=t2evil' call pattern below.
run_hook() {
    local b="$1"; shift
    env -i \
        PATH="$b/bin:$PATH" \
        NCZ_TARGET_ARCH=amd64 \
        NCZ_ASSETS_KERNEL="$b/assets" \
        NCZ_DMI_ROOT="$b/dmi" \
        NCZ_USRSRC="$b/usrsrc" \
        NCZ_MODPROBE_D="$b/modprobe.d" \
        NCZ_LIB_MODULES="$b/libmodules" \
        NCZ_KVER_LIST="$b/meta/KVER_LIST_AMD64" \
        NCZ_INSTALLER_META="$b/meta" \
        NCZ_KERNEL_LINES_LIB="$ROOT/build/lib/kernel-lines.sh" \
        NCZ_BOOT="$b/boot" \
        NCZ_INITRAMFS_FAIL="$b/initramfs.fail" \
        NCZ_T2_DETECT="$T2_DETECT" \
        NCZ_TEST_BOX="$b" \
        NCZ_PASSWD_FILE="$b/passwd" \
        NCZ_T2_DKMS_EXTRA="${NCZ_T2_DKMS_EXTRA:-}" \
        "$@" \
        bash "$HOOK" >"$b/out" 2>&1
}

built() { grep -c -E "^build -m $2 " "$1/dkms.calls"; }

# 1. default on T2 hardware: t2smc + t2gmux + t2thunderbolt each built for
#    both kernels; t2thunderbolt remains blacklisted from loading.
B="$T/a"; mkbox "$B" "Apple Inc." "MacBookPro16,1"; set_kver_list "$B" "7.2.9-test"
mkdir -p "$B/libmodules/7.1.10-amd64"
run_hook "$B"
for m in t2smc t2gmux; do
    [ "$(built "$B" $m)" = 2 ] && ok "default: $m built for both kernels" || bad "default: $m not built for both kernels"
done
[ "$(built "$B" t2smp)" = 0 ] && ok "default: t2smp NOT built (in-kernel 9001 owns CPU offline)" || bad "default: t2smp was built"
[ "$(built "$B" t2thunderbolt)" = 2 ] && ok "default: t2thunderbolt built for both kernels" || bad "default: t2thunderbolt missing a kernel build"
[ "$(grep -c -- '-k 7.1.10-amd64' "$B/dkms.calls" || true)" = 0 ] && ok "default: non-T2 kernel directory NOT built" || bad "default: non-T2 kernel directory was built"
[ -d "$B/usrsrc/t2thunderbolt-0.1" ] && ok "default: t2thunderbolt source staged for DKMS" || bad "default: t2thunderbolt source missing"
if grep -qx 'blacklist t2thunderbolt' "$B/modprobe.d/ncz-t2thunderbolt.conf" 2>/dev/null && grep -qx 'install t2thunderbolt /bin/false' "$B/modprobe.d/ncz-t2thunderbolt.conf"; then ok "default: modprobe.d blacklist + install-false written"; else bad "default: blacklist file missing/incomplete"; fi

grep -Fxq -- '-o Dir::Etc::sourcelist=sources.list.d/cixmini-cdrom.list -o Dir::Etc::sourceparts=- install -y --no-install-recommends ncz-t2-fancontrol' "$B/apt.calls" 2>/dev/null \
    && ok "fan control: install only from media APT source" || bad "fan control: missing media-only install"
grep -Fxq -- '-aG ncz-t2-fancontrol operator' "$B/usermod.calls" 2>/dev/null \
    && ok "fan control: first user can use the desktop app" || bad "fan control: missing first-user access"
grep -Fxq -- '--root=/ enable t2-fancontrol.service' "$B/systemctl.calls" 2>/dev/null \
    && ok "fan control: enabled on disk for first boot" || bad "fan control: unit was not enabled offline"

# 2. idempotent: second run leaves the same file and no extra t2thunderbolt work
cp "$B/modprobe.d/ncz-t2thunderbolt.conf" "$T/conf.1"; run_hook "$B"
cmp -s "$T/conf.1" "$B/modprobe.d/ncz-t2thunderbolt.conf" && ok "idempotent: blacklist file unchanged on re-run" || bad "idempotent: file changed"
[ "$(built "$B" t2thunderbolt)" = 4 ] && ok "idempotent: t2thunderbolt built for both kernels again" || bad "idempotent: t2thunderbolt re-run incomplete"

# 3. stale registration from an earlier install is removed
B="$T/b"; mkbox "$B" "Apple Inc." "MacBookPro16,1"; set_kver_list "$B" "7.2.9-test"; echo "t2thunderbolt/0.1, 7.2.9-test: installed" > "$B/dkms.status"; mkdir -p "$B/usrsrc/t2thunderbolt-0.1"; run_hook "$B"
grep -q -E "^remove -m t2thunderbolt " "$B/dkms.calls" && ok "stale: dkms remove t2thunderbolt called" || bad "stale: dkms remove not called"
grep -q '^t2thunderbolt' "$B/dkms.status" && bad "stale: t2thunderbolt still listed in dkms status" || ok "stale: t2thunderbolt dropped from dkms status"
[ -d "$B/usrsrc/t2thunderbolt-0.1" ] && ok "stale: source tree restaged after both-kernel build" || bad "stale: source tree missing after build"

# 4. explicit opt-in
B="$T/c"; mkbox "$B" "Apple Inc." "MacBookPro16,1"; set_kver_list "$B" "7.2.9-test"; NCZ_T2_DKMS_EXTRA=t2thunderbolt run_hook "$B"
[ "$(built "$B" t2thunderbolt)" = 2 ] && ok "opt-in: t2thunderbolt built for both kernels" || bad "opt-in: t2thunderbolt not built for both kernels"
[ ! -e "$B/modprobe.d/ncz-t2thunderbolt.conf" ] && ok "opt-in: no blacklist file" || bad "opt-in: blacklist file present"

# 5. unknown extra names are ignored with a warning
B="$T/d"; mkbox "$B" "Apple Inc." "MacBookPro16,1"; set_kver_list "$B" "7.2.9-test"; NCZ_T2_DKMS_EXTRA="t2evil" run_hook "$B"
if grep -q "not a known optional module" "$B/out" && [ "$(built "$B" t2evil)" = 0 ]; then ok "unknown extra module ignored with a warning"; else bad "unknown extra module not handled"; fi

# 6. non-Apple hardware: nothing built, nothing written
B="$T/e"; mkbox "$B" "ASUSTeK COMPUTER INC." "ROG STRIX X670E-A GAMING WIFI"; set_kver_list "$B" "6.6.0-debian"
run_hook "$B"
if [ ! -s "$B/dkms.calls" ] && [ ! -e "$B/modprobe.d/ncz-t2thunderbolt.conf" ]; then ok "non-Apple: hook is inert (no dkms calls, no modprobe.d file)"; else bad "non-Apple: hook acted"; fi

# ===========================================================================
# 7. apple_gmux blacklist: written on T2 DMI, NOT written on pre-T2 Mac /
#    ASUS / QEMU fixtures.
# ===========================================================================
B="$T/gmux-t2"; mkbox "$B" "Apple Inc." "MacBookPro16,1"; set_kver_list "$B" "7.2.9-ncz-t2"
run_hook "$B"
[ -f "$B/modprobe.d/ncz-t2-gmux.conf" ] \
    && ok "apple_gmux blacklist: written on T2 (MacBookPro16,1)" \
    || bad "apple_gmux blacklist: missing on T2 (MacBookPro16,1)"

B="$T/gmux-oldmac"; mkbox "$B" "Apple Inc." "MacBookPro14,1"; set_kver_list "$B" "7.2.9-ncz-t2"
run_hook "$B"
[ ! -f "$B/modprobe.d/ncz-t2-gmux.conf" ] \
    && [ ! -f "$B/modprobe.d/ncz-t2smp.conf" ] \
    && [ ! -f "$B/modprobe.d/ncz-t2thunderbolt.conf" ] \
    && ok "apple_gmux blacklist: NOT written on pre-T2 Mac (MacBookPro14,1)" \
    || bad "apple_gmux blacklist: leaked onto pre-T2 Mac"

B="$T/gmux-asus"; mkbox "$B" "ASUSTeK COMPUTER INC." "ROG STRIX X670E-A GAMING WIFI"; set_kver_list "$B" "6.6.0-debian"
run_hook "$B"
[ ! -s "$B/dkms.calls" ] \
    && [ ! -e "$B/modprobe.d/ncz-t2-gmux.conf" ] \
    && [ ! -e "$B/modprobe.d/ncz-t2smp.conf" ] \
    && [ ! -e "$B/modprobe.d/ncz-t2thunderbolt.conf" ] \
    && ok "apple_gmux blacklist: NOT written on ASUS (hook inert)" \
    || bad "apple_gmux blacklist: hook acted on non-Apple hardware"

B="$T/gmux-vm"; mkbox "$B" "QEMU" "Standard PC (Q35 + ICH9, 2009)"; set_kver_list "$B" "6.6.0-debian"
run_hook "$B"
[ ! -s "$B/dkms.calls" ] && [ ! -e "$B/modprobe.d/ncz-t2-gmux.conf" ] \
    && ok "apple_gmux blacklist: NOT written on QEMU (hook inert)" \
    || bad "apple_gmux blacklist: hook acted on VM/generic"

# ===========================================================================
# 8. t2smp drop: t2smp is NEVER built, regardless of any opt-in.
# ===========================================================================
B="$T/smp"; mkbox "$B" "Apple Inc." "MacBookPro16,1"; set_kver_list "$B" "7.2.9-ncz-t2"
run_hook "$B"
[ "$(built "$B" t2smp)" = 0 ] && ok "t2smp drop: t2smp never built (default)" || bad "t2smp drop: t2smp was built"
[ -f "$B/modprobe.d/ncz-t2smp.conf" ] && grep -qx 'blacklist t2smp' "$B/modprobe.d/ncz-t2smp.conf" \
    && grep -qx 'install t2smp /bin/false' "$B/modprobe.d/ncz-t2smp.conf" \
    && ok "t2smp drop: ncz-t2smp.conf written with blacklist + install-false" \
    || bad "t2smp drop: ncz-t2smp.conf missing or incomplete"

# ===========================================================================
# 9. Both contract kernel trees are always built, even when a caller asks for
# an older single-kernel fixture.
# ===========================================================================
B="$T/rc-only"; mkbox "$B" "Apple Inc." "MacBookPro16,1"; set_kver_list "$B" "7.3.0-rc6-1-t2-edge-aerfix"
run_hook "$B"
grep -qF -- "-k $KVER_STABLE" "$B/dkms.calls" \
    && grep -qF -- "-k $KVER_NEXT" "$B/dkms.calls" \
    && ok "contract trees: T2 modules built for both helper KVERs" \
    || bad "contract trees: T2 modules missing a helper KVER"
[ "$(built "$B" t2smp)" = 0 ] && ok "rc-only tree: t2smp still not built" || bad "rc-only tree: t2smp was built"

# ===========================================================================
# 10. KVER_LIST_AMD64 missing on T2 -> hook exits 1, refuses to fall back.
# ===========================================================================
B="$T/no-kverlist"; mkbox "$B" "Apple Inc." "MacBookPro16,1"
echo "" > "$B/meta/KVER_LIST_AMD64"
run_hook "$B" && bad "no-kverlist: hook succeeded but should have failed loudly" \
            || ok "no-kverlist: hook failed loudly (exit 1) on T2 hardware"
grep -q "no usable KVER found in $B/meta/KVER_LIST_AMD64" "$B/out" && ok "no-kverlist: restored KVER diagnostic" || bad "no-kverlist: diagnostic missing"

B="$T/no-kverfile"; mkbox "$B" "Apple Inc." "MacBookPro16,1"; rm -f "$B/meta/KVER_LIST_AMD64"
run_hook "$B" && bad "no-kverfile: hook succeeded but should have failed loudly" \
                || ok "no-kverfile: missing list failed loudly on T2 hardware"
grep -q "no usable KVER found in $B/meta/KVER_LIST_AMD64" "$B/out" && ok "no-kverfile: restored KVER diagnostic" || bad "no-kverfile: diagnostic missing"

# ===========================================================================
# 11. KVER_LIST_AMD64 present but no matching /lib/modules/<kver> dir ->
#     hook refuses to fall back to /lib/modules scan.
# ===========================================================================
B="$T/missing-libmod"; mkbox "$B" "Apple Inc." "MacBookPro16,1"
echo "7.2.9-ncz-t2" > "$B/meta/KVER_LIST_AMD64"
run_hook "$B" && bad "missing-libmod: hook succeeded but should have failed loudly" \
              || ok "missing-libmod: hook failed loudly (no fallback to /lib/modules)"
grep -q "no usable KVER found in $B/meta/KVER_LIST_AMD64" "$B/out" && ok "missing-libmod: restored KVER diagnostic" || bad "missing-libmod: diagnostic missing"

# ===========================================================================
# 12. Multi-KVER build: a stable+edge image builds against BOTH KVERs.
# ===========================================================================
B="$T/multi"; mkbox "$B" "Apple Inc." "MacBookPro16,1"; set_kver_list "$B" "7.2.9-ncz-t2" "7.3.0-rc6-1-t2-edge-aerfix"
run_hook "$B"
grep -qF -- "build -m t2smc -v 0.1 -k $KVER_STABLE" "$B/dkms.calls" \
  && grep -qF -- "build -m t2smc -v 0.1 -k $KVER_NEXT" "$B/dkms.calls" \
  && ok "multi-KVER: t2smc built against both stable and edge KVERs" \
  || bad "multi-KVER: t2smc not built against both KVERs"
grep -qF -- "build -m t2gmux -v 0.1 -k $KVER_STABLE" "$B/dkms.calls" \
  && grep -qF -- "build -m t2gmux -v 0.1 -k $KVER_NEXT" "$B/dkms.calls" \
  && ok "multi-KVER: t2gmux built against both stable and edge KVERs" \
  || bad "multi-KVER: t2gmux not built against both KVERs"

# ===========================================================================
# 13. Idempotent re-run: same three modprobe.d files, no extra DKMS work.
# ===========================================================================
B="$T/idemp"; mkbox "$B" "Apple Inc." "MacBookPro16,1"; set_kver_list "$B" "7.2.9-ncz-t2"
run_hook "$B"
cp "$B/modprobe.d/ncz-t2smp.conf" "$T/ncz-t2smp.conf.1"
cp "$B/modprobe.d/ncz-t2-gmux.conf" "$T/ncz-t2-gmux.conf.1"
cp "$B/modprobe.d/ncz-t2thunderbolt.conf" "$T/ncz-t2thunderbolt.conf.1"
run_hook "$B"
cmp -s "$T/ncz-t2smp.conf.1" "$B/modprobe.d/ncz-t2smp.conf" \
    && cmp -s "$T/ncz-t2-gmux.conf.1" "$B/modprobe.d/ncz-t2-gmux.conf" \
    && cmp -s "$T/ncz-t2thunderbolt.conf.1" "$B/modprobe.d/ncz-t2thunderbolt.conf" \
    && ok "idempotent: all three modprobe.d files unchanged on re-run" \
    || bad "idempotent: modprobe.d file changed on re-run"

# ===========================================================================
# 14. Stale t2smp registration is removed on every run.
# ===========================================================================
B="$T/stale-smp"; mkbox "$B" "Apple Inc." "MacBookPro16,1"; set_kver_list "$B" "7.2.9-ncz-t2"
printf '%s\n' "t2smp/0.1, 7.2.9-ncz-t2: installed" "t2smc/0.1, 7.2.9-ncz-t2: installed" > "$B/dkms.status"
mkdir -p "$B/usrsrc/t2smp-0.1"
echo "/* stale source */" > "$B/usrsrc/t2smp-0.1/main.c"
run_hook "$B"
grep -q -E "^remove -m t2smp " "$B/dkms.calls" && ok "stale-smp: t2smp DKMS registration removed" || bad "stale-smp: t2smp registration not removed"
grep -q '^t2smp' "$B/dkms.status" && bad "stale-smp: t2smp still listed in dkms status" || ok "stale-smp: t2smp dropped from dkms status"
grep -q '^t2smc' "$B/dkms.status" && ok "stale-smp: unrelated dkms status left intact" || bad "stale-smp: fake dkms remove wiped unrelated status"
[ ! -d "$B/usrsrc/t2smp-0.1" ] && ok "stale-smp: t2smp source tree removed" || bad "stale-smp: t2smp source tree left"

# ===========================================================================
# 15. Opt-in: NCZ_T2_DKMS_EXTRA=t2thunderbolt builds t2thunderbolt, removes
#     the t2thunderbolt blacklist; t2smp and apple_gmux blacklists remain.
# ===========================================================================
B="$T/optin"; mkbox "$B" "Apple Inc." "MacBookPro16,1"; set_kver_list "$B" "7.2.9-ncz-t2"
run_hook "$B" NCZ_T2_DKMS_EXTRA=t2thunderbolt
[ "$(built "$B" t2thunderbolt)" = 2 ] && ok "opt-in: t2thunderbolt built for both kernels" || bad "opt-in: t2thunderbolt not built for both kernels"
[ ! -e "$B/modprobe.d/ncz-t2thunderbolt.conf" ] && ok "opt-in: t2thunderbolt blacklist removed" || bad "opt-in: t2thunderbolt blacklist still present"
[ -e "$B/modprobe.d/ncz-t2smp.conf" ] && ok "opt-in: t2smp blacklist still present (separate from t2thunderbolt)" || bad "opt-in: t2smp blacklist went away"
[ -e "$B/modprobe.d/ncz-t2-gmux.conf" ] && ok "opt-in: apple_gmux blacklist still present (T2 only)" || bad "opt-in: apple_gmux blacklist went away"

# ===========================================================================
# 16. KVM-gate force (operator ORDER #27(2), 2026-11-14): NCZ_T2_DKMS_FORCE=1
#     runs the BUILD path on VM/non-T2 "hardware" so the gate can assert
#     t2gmux.ko/t2smc.ko exist for the shipped kernel. Hardware POLICY is
#     unchanged under the force: t2smp stays dropped, the t2thunderbolt
#     blacklist still writes, and the apple_gmux blacklist (real-T2-only
#     contract) is NOT written on VM hardware.
# ===========================================================================
B="$T/force"; mkbox "$B" "QEMU" "Standard PC (Q35 + ICH9, 2009)"; set_kver_list "$B" "7.2.9-ncz-t2"
run_hook "$B" NCZ_T2_DKMS_FORCE=1
for m in t2smc t2gmux; do
    [ "$(built "$B" $m)" = 2 ] && ok "force: $m built for both kernels on VM hardware" || bad "force: $m not built for both kernels under NCZ_T2_DKMS_FORCE=1"
done
[ "$(built "$B" t2smp)" = 0 ] && ok "force: t2smp stays dropped under force" || bad "force: t2smp was built"
[ "$(built "$B" t2thunderbolt)" = 2 ] && ok "force: t2thunderbolt built for both kernels" || bad "force: t2thunderbolt missing a kernel build"
grep -q '^blacklist t2thunderbolt' "$B/modprobe.d/ncz-t2thunderbolt.conf" 2>/dev/null && ok "force: t2thunderbolt blacklist written" || bad "force: t2thunderbolt blacklist missing"
[ ! -e "$B/modprobe.d/ncz-t2-gmux.conf" ] && ok "force: apple_gmux blacklist NOT written on VM (real-T2-only contract holds)" || bad "force: apple_gmux blacklist leaked onto VM hardware"

# 16b. Without the force a VM run stays inert (the escape hatch is opt-in).
B="$T/force-off"; mkbox "$B" "QEMU" "Standard PC (Q35 + ICH9, 2009)"; set_kver_list "$B" "7.2.9-ncz-t2"
run_hook "$B"
[ ! -s "$B/dkms.calls" ] && ok "force-off: VM run without force stays inert" || bad "force-off: hook acted on VM without the force"

[ ! -s "$T/force/apt.calls" ] && [ ! -s "$T/force/systemctl.calls" ] && [ ! -s "$T/gmux-oldmac/apt.calls" ] \
    && ok "fan control: pre-T2 and forced KVM runs never install or enable" || bad "fan control: leaked to other hardware"
B="$T/fan-arm64"; mkbox "$B" "Apple Inc." "MacBookPro16,1"; set_kver_list "$B"
run_hook "$B" NCZ_TARGET_ARCH=arm64
[ ! -s "$B/apt.calls" ] && [ ! -s "$B/systemctl.calls" ] \
    && ok "fan control: arm64 skips even with T2 DMI" || bad "fan control: leaked onto arm64"

B="$T/fan-missing"; mkbox "$B" "Apple Inc." "MacBookPro16,1"; set_kver_list "$B"
: > "$B/apt.fail"
if ! run_hook "$B" && grep -q 'ERROR:.*ncz-t2-fancontrol.*install media' "$B/out" && [ ! -s "$B/systemctl.calls" ]; then
    ok "fan control: missing package or failed offline install is reported"
else
    bad "fan control: failed offline install was not reported"
fi

B="$T/fan-enable-failed"; mkbox "$B" "Apple Inc." "MacBookPro16,1"; set_kver_list "$B"
: > "$B/systemctl.fail"
if ! run_hook "$B" && grep -q 'ERROR:.*enable t2-fancontrol.service' "$B/out"; then
    ok "fan control: enable failure is reported"
else
    bad "fan control: enable failure was not reported"
fi

# Missing headers fail without attempting a package operation.
B="$T/no-headers"; mkbox "$B" "Apple Inc." "MacBookPro16,1"; set_kver_list "$B" "7.2.9-ncz-t2"
cat > "$B/bin/dpkg-query" <<'SH'
#!/bin/sh
exit 1
SH
chmod +x "$B/bin/dpkg-query"
run_hook "$B" && bad "missing headers: hook succeeded" || ok "missing headers: hook failed"
grep -q "linux-headers-$KVER_STABLE is not installed" "$B/out" && ok "missing headers: diagnostic printed" || bad "missing headers: diagnostic missing"
grep -q 'linux-headers' "$B/apt.calls" 2>/dev/null && bad "missing headers: apt-get asked for headers" || ok "missing headers: apt-get never asked for headers"

# A missing DKMS build for either contract kernel is a hard failure.
B="$T/dkms-failure"; mkbox "$B" "Apple Inc." "MacBookPro16,1"; set_kver_list "$B"
: > "$B/dkms.fail"
run_hook "$B" && bad "missing DKMS build: hook succeeded" || ok "missing DKMS build: hook failed"
grep -q "FAILED to build against $KVER_STABLE" "$B/out" && ok "missing DKMS build: stable failure reported" || bad "missing DKMS build: stable failure not reported"

# The fan daemon does not depend on the module loop. A module that fails to
# build (here t2thunderbolt, which is blacklisted and never loaded) still fails
# the hook, but ncz-t2-fancontrol is installed, granted and enabled regardless.
fan_ready() { # fan_ready BOX : package installed from media, first user granted, unit enabled
    grep -Fxq -- '-o Dir::Etc::sourcelist=sources.list.d/cixmini-cdrom.list -o Dir::Etc::sourceparts=- install -y --no-install-recommends ncz-t2-fancontrol' "$1/apt.calls" 2>/dev/null &&
    grep -Fxq -- '-aG ncz-t2-fancontrol operator' "$1/usermod.calls" 2>/dev/null &&
    grep -Fxq -- '--root=/ enable t2-fancontrol.service' "$1/systemctl.calls" 2>/dev/null
}
B="$T/fan-tb-failure"; mkbox "$B" "Apple Inc." "MacBookPro16,1"; set_kver_list "$B"
: > "$B/dkms.fail.t2thunderbolt"
run_hook "$B" && bad "fan control: a failed t2thunderbolt build did not fail the hook" || ok "fan control: a failed t2thunderbolt build still fails the hook"
grep -q "t2thunderbolt/0.1 FAILED to build against $KVER_STABLE" "$B/out" && [ "$(built "$B" t2smc)" = 2 ] \
    && ok "fan control: only t2thunderbolt failed, t2smc was built for both kernels" || bad "fan control: fixture did not fail t2thunderbolt alone"
fan_ready "$B" && ok "fan control: installed and enabled although t2thunderbolt failed to build" \
    || bad "fan control: skipped because an unrelated module failed to build"
B="$T/fan-all-failure"; mkbox "$B" "Apple Inc." "MacBookPro16,1"; set_kver_list "$B"
: > "$B/dkms.fail"
run_hook "$B" && bad "fan control: failed builds did not fail the hook" || ok "fan control: failed builds still fail the hook"
fan_ready "$B" && ok "fan control: installed and enabled although every module build failed" \
    || bad "fan control: skipped because the module builds failed"
B="$T/fan-no-kverlist"; mkbox "$B" "Apple Inc." "MacBookPro16,1"; rm -f "$B/meta/KVER_LIST_AMD64"
run_hook "$B" && bad "fan control: missing kernel list did not fail the hook" || ok "fan control: missing kernel list still fails the hook"
fan_ready "$B" && ok "fan control: installed and enabled although the kernel list is missing" \
    || bad "fan control: skipped because the kernel list is missing"
# A failed group grant is reported and fails the hook, but the daemon is still enabled.
B="$T/fan-usermod-failed"; mkbox "$B" "Apple Inc." "MacBookPro16,1"; set_kver_list "$B"
printf '#!/bin/sh\nexit 1\n' > "$B/bin/usermod"
if ! run_hook "$B" && grep -q 'ERROR: could not grant the first local user' "$B/out" &&
   grep -Fxq -- '--root=/ enable t2-fancontrol.service' "$B/systemctl.calls" 2>/dev/null; then
    ok "fan control: a failed group grant is reported and the unit is still enabled"
else
    bad "fan control: a failed group grant left the unit disabled or went unreported"
fi

# Likewise, a completed build without its refreshed initramfs must fail.
B="$T/initramfs-failure"; mkbox "$B" "Apple Inc." "MacBookPro16,1"; set_kver_list "$B"
: > "$B/initramfs.fail"
run_hook "$B" && bad "missing initramfs: hook succeeded" || ok "missing initramfs: hook failed"
grep -q "initramfs refresh failed for $KVER_STABLE" "$B/out" && ok "missing initramfs: stable failure reported" || bad "missing initramfs: stable failure not reported"

stage_t2() {
    local dir="$1/libmodules/$2/kernel/drivers/staging/t2-apple"
    mkdir -p "$dir"
    touch "$dir/t2smc.ko" "$dir/t2gmux.ko.xz" "$dir/t2thunderbolt.ko.zst"
}

B="$T/mixed-providers"; mkbox "$B" "Apple Inc." "MacBookPro16,1"; set_kver_list "$B"
stage_t2 "$B" "$KVER_NEXT"
if run_hook "$B" &&
   grep -Fxq "[56] provided in-tree for $KVER_NEXT: t2smc" "$B/out" &&
   [ "$(built "$B" t2smc)" = 1 ] && [ "$(built "$B" t2gmux)" = 1 ] &&
   [ "$(built "$B" t2thunderbolt)" = 1 ] &&
   grep -Fxq 'blacklist t2thunderbolt' "$B/modprobe.d/ncz-t2thunderbolt.conf"; then
    ok "mixed kernels: all three in-tree copies skip DKMS and Thunderbolt stays blacklisted"
else
    bad "mixed kernels: in-tree copies were not accepted with the default policy"
fi
stage_t2 "$B" "$KVER_STABLE"
rm "$B/bin/dpkg-query"
: > "$B/dkms.calls"
: > "$B/dkms.fail"
if run_hook "$B" NCZ_T2_DKMS_EXTRA=t2thunderbolt &&
   ! grep -Eq '^(add|build|install) ' "$B/dkms.calls" &&
   [ ! -e "$B/modprobe.d/ncz-t2thunderbolt.conf" ]; then
    ok "all in-tree: headers and DKMS builds unnecessary, Thunderbolt opt-in honored"
else
    bad "all in-tree: coverage or Thunderbolt opt-in failed"
fi

B="$T/excluded"; mkbox "$B" "Apple Inc." "MacBookPro16,1"; set_kver_list "$B"
: > "$B/dkms.exclude"
run_hook "$B" && bad "excluded build without a provider succeeded" || ok "excluded build without a provider failed"
grep -q 'excluded.*no module' "$B/out" && ok "exit 77 distinguished from a build failure" || bad "exit 77 not diagnosed"
for k in "$KVER_STABLE" "$KVER_NEXT"; do
    mkdir -p "$B/libmodules/$k/kernel/drivers/staging/t2-apple"
done
: > "$B/dkms.provide"
: > "$B/dkms.calls"
if run_hook "$B" && ! grep -q '^install ' "$B/dkms.calls"; then
    ok "exit 77 accepts an in-tree provider that appears during the build"
else
    bad "exit 77 rejected the in-tree provider or attempted DKMS install"
fi

echo "t2-dkms-hook tests: $pass passed, $fail failed"
[ "$fail" = 0 ]
