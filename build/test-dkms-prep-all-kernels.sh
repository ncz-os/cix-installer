#!/bin/bash
# post-install/79-dkms-prep.sh prepares EVERY contract kernel and reports all failures at the end.
# It exited at the first failing kernel (7.3.5 headers defect), so cix-gpu-kmd was never built
# for 7.4.0-rc4 and ncz-boot-refresh's strict DKMS gate then refused the bootloader (2026-11-24).
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
HOOK="${NCZ_HOOK_UNDER_TEST:-$ROOT/post-install/79-dkms-prep.sh}"
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); echo "  PASS  $1"; }
bad() { FAIL=$((FAIL+1)); echo "  FAIL  $1"; }
T="$(mktemp -d "${TMPDIR:-$HOME}/.dkms-all.XXXXXX")"; trap 'rm -rf "$T"' EXIT
. "$ROOT/build/lib/kernel-lines.sh"
K1="$(ncz_kl_kver stable arm64)"; K2="$(ncz_kl_kver next arm64)"
mkdir -p "$T/lm/$K1/build" "$T/lm/$K2/build"
# stub for the per-kernel run: records the kernel, fails for $FAIL_KV
cat > "$T/single" <<'S'
#!/bin/bash
echo "$NCZ_SKY1_SINGLE_KVER" >> "$CALLS"
[ "$NCZ_SKY1_SINGLE_KVER" = "${FAIL_KV:-}" ] && exit 1
exit 0
S
chmod +x "$T/single"
run() { : > "$T/calls"; NCZ_TARGET_ARCH=arm64 NCZ_KERNEL_LINES_LIB="$ROOT/build/lib/kernel-lines.sh" NCZ_LIB_MODULES="$T/lm" NCZ_DKMS_PREP_SINGLE="$T/single" CALLS="$T/calls" FAIL_KV="${1:-}" bash "$HOOK" > "$T/out" 2>&1; echo $?; }
rc="$(run "")"; [ "$rc" = 0 ] && [ "$(wc -l < "$T/calls" | tr -d ' ')" = 2 ] && ok "both kernels prepared, rc 0" || bad "clean run: rc=$rc calls=$(cat "$T/calls" | tr '\n' ' ')"
rc="$(run "$K1")"
[ "$rc" = 1 ] && ok "a failing first kernel makes the hook fail" || bad "first-kernel failure rc=$rc"
grep -qx "$K2" "$T/calls" && ok "the second kernel is still prepared after the first fails (the old hook stopped)" || bad "second kernel not attempted: $(tr '\n' ' ' < "$T/calls")"
grep -q "failed for:.*$K1" "$T/out" && ok "the summary names the failed kernel" || bad "no summary line: $(tail -3 "$T/out")"
rc="$(run "$K2")"; [ "$rc" = 1 ] && grep -qx "$K1" "$T/calls" && ok "a failing second kernel still fails the hook" || bad "second-kernel failure rc=$rc"
rm -rf "$T/lm/$K1"; rc="$(run "")"
[ "$rc" = 1 ] && grep -qx "$K2" "$T/calls" && grep -q "required headers tree missing for $K1" "$T/out" && ok "a kernel without a headers tree is reported and the other one is still prepared" || bad "missing-headers case rc=$rc"
echo "dkms-prep-all-kernels tests: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
