#!/bin/bash
# The installer takes the kernel metapackages from the medium, before the boot
# setup, and a failure there does not stop the boot setup.
set -euo pipefail
repo="$(cd "$(dirname "$0")/.." && pwd)"
work="$(mktemp -d "${TMPDIR:-$repo}/image-kernel-lines.XXXXXXXX")"
trap 'rm -rf "$work"' EXIT
mkdir "$work/bin"
cat > "$work/bin/apt-get" <<'EOF'
#!/bin/sh
echo "$*" >> "$CALLS"
case "$*" in *ncz-kernel-stable*) exit "${META_RC:-0}" ;; esac
EOF
printf '#!/bin/sh\necho "$TEST_ARCH"\n' > "$work/bin/dpkg"
printf '#!/bin/sh\necho 1.1.25\n' > "$work/bin/dpkg-query"
chmod +x "$work/bin/"*
export CALLS="$work/calls"
media='-o Dir::Etc::sourcelist=sources.list.d/cixmini-cdrom.list -o Dir::Etc::sourceparts=- install -y --no-install-recommends --no-remove ncz-kernel-stable ncz-kernel-next'
for TEST_ARCH in amd64 arm64; do
    export TEST_ARCH
    want="$media"; [ "$TEST_ARCH" = arm64 ] || want="$want ncz-t2-sleep"
    for META_RC in 0 100; do
        export META_RC
        : > "$CALLS"
        PATH="$work/bin:$PATH" bash "$repo/post-install/70-bootloader.sh" > "$work/out" 2>&1 \
            || { cat "$work/out"; echo "FAIL $TEST_ARCH: the hook stops when apt returns $META_RC"; exit 1; }
        printf '%s\n' "$want" 'install -y ncz-boot-install=1.1.25 ncz-boot-refresh=1.1.25' | diff - "$CALLS" \
            || { echo "FAIL $TEST_ARCH: unexpected apt calls"; exit 1; }
        [ "$META_RC" = 0 ] || grep -q '^\[70\] ERROR: ncz-kernel-stable' "$work/out"
    done
    echo "PASS $TEST_ARCH: metapackages come from the medium, then the boot setup"
done
for p in ncz-kernel-stable ncz-kernel-next; do grep -qx "$p" "$repo/manifests/install-extra.pkgs"; done
grep -qx ncz-t2-sleep "$repo/manifests/install-extra-amd64.pkgs"
echo 'PASS the package pool seeds list the metapackages and ncz-t2-sleep'
