#!/bin/bash
# 90-ncz-cpu-performance.sh — set Sky1 CPU frequency for NPU server workloads.
# CPU frequency governs NPU job dispatch latency; this is a server image.
# NCZ-PLATFORM-GUARD: sky1-arm64 only (docs/PLATFORM-SPLIT-DESIGN.md).
_ncz_pg_arch="${NCZ_TARGET_ARCH:-}"
[ -n "$_ncz_pg_arch" ] || _ncz_pg_arch=$(cat /usr/local/lib/cix-installer/BUILD_ARCH 2>/dev/null | tr -d '[:space:]')
[ -n "$_ncz_pg_arch" ] || _ncz_pg_arch=$(dpkg --print-architecture 2>/dev/null || true)
case "$_ncz_pg_arch" in
    # Platform design allows undetectable architecture to proceed for legacy paths.
    arm64|aarch64|"") ;;
    *) echo "[90] Sky1-only hook; target architecture is '${_ncz_pg_arch:-unknown}' -- skipping"; exit 0 ;;
esac
unset _ncz_pg_arch

set -euo pipefail
ROOT="${NCZ_TARGET_ROOT:-}"
install -D -m 0644 /dev/stdin "$ROOT/etc/tmpfiles.d/ncz-cpu-performance.conf" <<'EOF'
# CPU frequency governs NPU job dispatch latency; this is a server image.
w /sys/devices/system/cpu/cpu[0-9]*/cpufreq/scaling_governor - - - - performance
EOF
echo "[90] installed performance CPU governor default for Sky1"
