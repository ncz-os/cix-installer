#!/bin/bash
set -u
ROOT=$(cd "$(dirname "$0")/.." && pwd)
T=$(mktemp -d "$ROOT/.t2-header-fixtures.XXXXXX") || exit 2
trap 'rm -rf "$T"' EXIT
HELPER="$ROOT/post-install/lib/install-t2-kernel-headers.sh"
mkdir -p "$T/bin"
cat > "$T/bin/dpkg-query" <<'EOF'
#!/bin/sh
exit 1
EOF
cat > "$T/bin/apt-get" <<'EOF'
#!/bin/sh
printf '%s\n' "$*" >> "$APT_LOG"
EOF
chmod +x "$T/bin/"*
export PATH="$T/bin:$PATH" APT_LOG="$T/apt.log"
printf '%s\n' linux-image-7.4.0-rc3-t2-ncz linux-image-7.3.5-t2-ncz linux-image-6.12.0-1-amd64 > "$T/images"
printf '%s\n' linux-headers-7.4.0-rc3-t2-ncz linux-headers-7.3.5-t2-ncz linux-headers-6.12.0-1-amd64 > "$T/available"
pass=0 fail=0
ok() { pass=$((pass+1)); echo "PASS: $1"; }
bad() { fail=$((fail+1)); echo "FAIL: $1"; }
if bash "$HELPER" "$T/images" "$T/available" >/dev/null 2>&1; then
    grep -Fxq 'install --no-download -y --no-install-recommends linux-headers-7.4.0-rc3-t2-ncz' "$APT_LOG" \
      && grep -Fxq 'install --no-download -y --no-install-recommends linux-headers-7.3.5-t2-ncz' "$APT_LOG" \
      && ! grep -q 'linux-headers-6.12.0-1-amd64' "$APT_LOG" \
      && ok 'both T2 header packages requested; Debian kernel excluded' || bad 'header package requests did not match T2 kernels'
else bad 'available T2 headers were rejected'; fi
printf '%s\n' linux-headers-7.4.0-rc3-t2-ncz > "$T/available"
: > "$APT_LOG"
if bash "$HELPER" "$T/images" "$T/available" >"$T/out" 2>&1; then bad 'missing T2 headers accepted';
elif grep -Fq 'ERROR: linux-headers-7.3.5-t2-ncz for shipped kernel 7.3.5-t2-ncz is unavailable' "$T/out"; then
    ok 'missing T2 headers fail with a clear diagnostic'
else bad 'missing T2 headers failed without the expected diagnostic'; fi
echo "install-t2-kernel-headers tests: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
