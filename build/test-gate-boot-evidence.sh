#!/bin/bash
# test-gate-boot-evidence.sh -- build/lib/gate-boot-evidence.sh against the boot-log shapes the KVM gate sees.
set -u
ROOT=$(cd "$(dirname "$0")/.." && pwd)
. "$ROOT/build/lib/gate-boot-evidence.sh"
FAILS=0
pass() { echo "  PASS: $*"; }
fail() { echo "  FAIL: $*" >&2; FAILS=$((FAILS + 1)); }
T=$(mktemp -d "${NCZ_RELEASE_CHECK_TMP:-${XDG_CACHE_HOME:-$HOME/.cache}/ncz-release-check}/gate-evidence.XXXXXX" 2>/dev/null) \
  || { mkdir -p "${XDG_CACHE_HOME:-$HOME/.cache}/ncz-release-check"; T=$(mktemp -d "${XDG_CACHE_HOME:-$HOME/.cache}/ncz-release-check/gate-evidence.XXXXXX"); }
trap 'rm -rf "$T"' EXIT

# old flat layout: rEFInd names the loader file after the kernel version
printf 'BdsDxe: starting Boot0004 "NCZ-OS"\nStarting vmlinuz-7.4.0-rc3-t2-ncz\nUsing load options root=PARTUUID=x\n' > "$T/old"
# new A/B layout, as the 2026-11-22 gate saw it: no "Starting" line, a quiet console, the login banner only
printf 'BdsDxe: starting Boot0004 "NCZ-OS" from HD(1,GPT,x)/\\EFI\\BOOT\\BOOTX64.EFI\nUsing load options root=PARTUUID=y rootwait\n[    0.080809] virt/tdx: TDX not supported by the host platform\nNCZ-OS 26.10 Cygnus Desktop  \xc2\xb7  AMD Ryzen 7 PRO 8700G  (Kernel: 7.4.0-rc3-t2-ncz)\nBuild: 2026.11.22-00802b0e\nncz-spica-5922 login: \n' > "$T/new"
printf '[    0.000000] Linux version 7.4.0-rc3-t2-ncz (gcc 15) #1 SMP\n' > "$T/banner"
# Magnetar Server: quiet console, A/B layout, and the banner has no "(Kernel: x)" -- "<label> - <cpu> - kernel <ver>"
printf 'BdsDxe: starting Boot0004 "NCZ-OS"\nUsing load options root=PARTUUID=y rootwait quiet\n\033[H\033[2JNCZ-OS 26.10 Magnetar Server - Intel(R) Core(TM) i7 - kernel 7.3.5-t2-ncz\nBuild: 2026.11.24-8efc449b\nBuild: x\nncz-spica login: \n' > "$T/server"
# a server banner of the wrong kernel must report that version (the gate compares it with the rEFInd default)
printf 'NCZ-OS 26.10 Magnetar Server - cpu - kernel 7.4.0-rc4-t2-ncz\nncz login: \n' > "$T/server-wrong"
# the failure the check exists for: the bootloader runs and nothing starts
printf 'BdsDxe: starting Boot0004 "NCZ-OS"\nUsing load options root=PARTUUID=y\nERROR: could not load /ncz/x/vmlinuz\n' > "$T/stuck"

for c in "old:7.4.0-rc3-t2-ncz" "new:7.4.0-rc3-t2-ncz" "banner:7.4.0-rc3-t2-ncz" "server:7.3.5-t2-ncz" "server-wrong:7.4.0-rc4-t2-ncz"; do
    name=${c%%:*}; want=${c#*:}
    if ncz_boot_has_kernel_evidence "$T/$name" && [ "$(ncz_boot_kernel_version "$T/$name")" = "$want" ]; then
        pass "$name boot log: kernel evidence found, version $want"
    else fail "$name boot log: evidence=$(ncz_boot_has_kernel_evidence "$T/$name" && echo yes || echo no) version=[$(ncz_boot_kernel_version "$T/$name")] want $want"; fi
done
if ! ncz_boot_has_kernel_evidence "$T/stuck" && [ -z "$(ncz_boot_kernel_version "$T/stuck")" ]; then
    pass "a bootloader that never starts a kernel is still reported as no evidence"
else fail "stuck bootloader log was accepted"; fi
# documents why the library exists: the pre-fix pattern cannot see the new layout
if ! grep -aE "Linux version|Booting Linux|Starting vmlinuz-" "$T/new" >/dev/null; then
    pass "regression proof: the pre-fix gate pattern does not match the new-layout boot log"
else fail "regression proof broken: the old pattern matches the new-layout log"; fi

if [ "$FAILS" -gt 0 ]; then echo "test-gate-boot-evidence: $FAILS finding(s)" >&2; exit 1; fi
echo "test-gate-boot-evidence: PASS"
