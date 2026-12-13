#!/usr/bin/env bash
# test-dkms-register-all-kernels.sh -- post-install/86-cix-dkms-register.sh must
# register/build for EVERY installed Sky1 kernel, not only the one the
# KVER_NEXT sidecar names, and must report a failure on either kernel after
# both ran (same dispatch as 79-dkms-prep.sh and 82-mali-gpu.sh).
set -u
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
HOOK="$SCRIPT_DIR/../post-install/86-cix-dkms-register.sh"
LIB="$SCRIPT_DIR/../post-install/lib/sky1-kernels.sh"
T="$(mktemp -d "${TMPDIR:-$SCRIPT_DIR}/.test-86-all.XXXXXX")"
trap 'rm -rf "$T"' EXIT
PASS=0; FAIL=0
ok() { echo "PASS: $1"; PASS=$((PASS + 1)); }
no() { echo "FAIL: $1"; FAIL=$((FAIL + 1)); }

mkdir -p "$T/post-install/lib" "$T/meta" "$T/mods/7.3.5-sky1-ncz"
cp "$LIB" "$T/post-install/lib/sky1-kernels.sh"
# sidecar names ONE kernel; the other is only on disk (the real image layout)
printf '7.4.0-rc4-sky1-ncz\n' > "$T/meta/KVER_NEXT"
mkdir -p "$T/mods/7.4.0-rc4-sky1-ncz"

# the dispatch block of the hook, then a stand-in for the per-kernel body
{
    echo '#!/bin/bash'
    echo "INSTALLER_META=$T/meta"
    echo "export NCZ_SKY1_MODULES_DIRS=$T/mods"
    sed -n '/^if \[ -z "\${NCZ_SKY1_SINGLE_KVER:-}" \]; then/,/^KVER_NEXT=/p' "$HOOK"
    echo 'echo "child ran for $KVER_NEXT"'
    echo '[ "${FAIL_K:-}" = "$KVER_NEXT" ] && exit 1'
    echo 'exit 0'
} > "$T/post-install/86.sh"
chmod +x "$T/post-install/86.sh"
grep -q 'NCZ_SKY1_SINGLE_KVER' "$T/post-install/86.sh" && ok "dispatch block extracted from the hook" || no "no dispatch block in 86-cix-dkms-register.sh"

out="$("$T/post-install/86.sh" 2>&1)"; rc=$?
[ "$rc" = 0 ] && ok "all kernels succeed -> rc 0" || no "rc=$rc"
for k in 7.3.5-sky1-ncz 7.4.0-rc4-sky1-ncz; do
    printf '%s\n' "$out" | grep -qx "child ran for $k" && ok "kernel $k handled" || { no "kernel $k not handled"; printf '%s\n' "$out"; }
done
out="$(FAIL_K=7.4.0-rc4-sky1-ncz "$T/post-install/86.sh" 2>&1)"; rc=$?
[ "$rc" = 1 ] && printf '%s\n' "$out" | grep -qx "child ran for 7.3.5-sky1-ncz" \
    && ok "failure on the first kernel does not skip the second; rc 1 at the end" || { no "failure handling (rc=$rc)"; printf '%s\n' "$out"; }

# the final cross-kernel assertion: every shipped DKMS module installed for every kernel with headers
mkdir -p "$T/modlib/7.3.5-sky1-ncz/build" "$T/modlib/7.4.0-rc4-sky1-ncz/build" "$T/bin"
: > "$T/modlib/7.3.5-sky1-ncz/build/Makefile"; : > "$T/modlib/7.4.0-rc4-sky1-ncz/build/Makefile"
sed "s#/usr/lib/modules/#$T/modlib/#" "$T/post-install/86.sh" > "$T/post-install/86b.sh"; chmod +x "$T/post-install/86b.sh"
cat > "$T/bin/dkms" <<'STUB'
#!/bin/sh
# status -m MOD -k KVER: everything installed except cix-gpu-kmd on rc4 (the 2026-11-24 arm64 failure)
mod=""; k=""
while [ $# -gt 0 ]; do case "$1" in -m) mod=$2; shift 2 ;; -k) k=$2; shift 2 ;; *) shift ;; esac; done
[ "$mod" = cix-gpu-kmd ] && [ "$k" = 7.4.0-rc4-sky1-ncz ] && exit 0
echo "$mod/1, $k, aarch64: installed"
STUB
chmod +x "$T/bin/dkms"
out="$(PATH="$T/bin:$PATH" "$T/post-install/86b.sh" 2>&1)"; rc=$?
[ "$rc" = 1 ] && printf '%s\n' "$out" | grep -q 'DKMS module not installed for: cix-gpu-kmd@7.4.0-rc4-sky1-ncz$' \
    && ok "a module missing for one kernel is named and fails the hook" || { no "cross-kernel assertion (rc=$rc)"; printf '%s\n' "$out"; }
cat > "$T/bin/dkms" <<'STUB'
#!/bin/sh
mod=""; k=""
while [ $# -gt 0 ]; do case "$1" in -m) mod=$2; shift 2 ;; -k) k=$2; shift 2 ;; *) shift ;; esac; done
echo "$mod/1, $k, aarch64: installed"
STUB
out="$(PATH="$T/bin:$PATH" "$T/post-install/86b.sh" 2>&1)"; rc=$?
[ "$rc" = 0 ] && ok "all modules installed for both kernels -> rc 0" || { no "healthy state rejected (rc=$rc)"; printf '%s\n' "$out"; }

echo "test-dkms-register-all-kernels: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
