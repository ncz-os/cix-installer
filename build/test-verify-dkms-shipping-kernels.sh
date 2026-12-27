#!/bin/bash
# Exercise --all-shipping against both contract amd64 KVERs, including negative
# inputs for a missing DKMS state tree and a missing module payload.
set -euo pipefail
HERE="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
REPO="$(cd "$HERE/.." && pwd)"
. "$REPO/build/lib/kernel-lines.sh"
T="$(mktemp -d "${TMPDIR:-$REPO}/.verify-dkms-shipping.XXXXXX")"
trap 'rm -rf "$T"' EXIT
ROOT="$T/root"; BIN="$T/bin"
mkdir -p "$ROOT/var/lib/dkms" "$BIN"
mapfile -t KVERS < <(ncz_kl_all_kvers amd64)
for kver in "${KVERS[@]}"; do
    for mod in t2smc t2gmux nvidia; do
        mkdir -p "$ROOT/var/lib/dkms/$mod/1/$kver/x86_64" "$ROOT/lib/modules/$kver/updates/dkms"
        printf '%s SMP\n' "$kver" > "$ROOT/lib/modules/$kver/updates/dkms/$mod.ko"
    done
done
cat > "$BIN/modinfo" <<'MODINFO'
#!/bin/bash
if [ "${1:-}" = -F ]; then
    path="${@: -1}"
    printf '%s SMP\n' "$(printf '%s\n' "$path" | sed -nE 's#^.*/modules/([^/]+)/.*#\1#p')"
    exit 0
fi
root=""; kver=""; mod=""
while [ "$#" -gt 0 ]; do
    case "$1" in
        -b) root="$2"; shift 2 ;;
        -k) kver="$2"; shift 2 ;;
        -n) mod="$2"; shift 2 ;;
        *) shift ;;
    esac
done
tree="$root/lib/modules/$kver"
for ko in "$tree/kernel/drivers/staging/t2-apple/$mod.ko"* "$tree/updates/dkms/$mod.ko"; do
    if [ -f "$ko" ]; then printf '%s\n' "$ko"; exit 0; fi
done
exit 1
MODINFO
cat > "$BIN/modprobe" <<'MODPROBE'
#!/bin/bash
exit 0
MODPROBE
chmod +x "$BIN/modinfo" "$BIN/modprobe"
run() { PATH="$BIN:$PATH" "$REPO/build/verify-dkms-modules.sh" --all-shipping --root "$ROOT"; }

if run > "$T/pass.log" 2>&1; then echo "PASS: both contract KVERs and all three DKMS modules accepted"; else cat "$T/pass.log"; exit 1; fi
_next="$(ncz_kl_kver next amd64)"
rm -rf "$ROOT/var/lib/dkms/nvidia/1/$_next"
if run > "$T/missing-state.log" 2>&1; then echo "FAIL: missing NVIDIA DKMS state accepted"; exit 1; fi
grep -q "DKMS NOT BUILT FOR $_next: nvidia" "$T/missing-state.log"
echo "PASS: missing NVIDIA DKMS state for second KVER rejected"
_stable="$(ncz_kl_kver stable amd64)"
rm -f "$ROOT/lib/modules/$_stable/updates/dkms/t2smc.ko"
if run > "$T/missing-module.log" 2>&1; then echo "FAIL: missing T2 module accepted"; exit 1; fi
grep -q "MODULE NOT FOUND for $_stable: t2smc" "$T/missing-module.log"
echo "PASS: missing T2 module for first KVER rejected"
# GPU-less image: no nvidia dkms tree at all is not a failure; the T2 modules still are.
rm -rf "$ROOT/var/lib/dkms/nvidia"
_stable_ko="$ROOT/lib/modules/$_stable/updates/dkms/t2smc.ko"
printf '%s SMP\n' "$_stable" > "$_stable_ko"
if run > "$T/no-nvidia.log" 2>&1; then echo "PASS: image without an NVIDIA driver (no dkms tree) accepted"; else cat "$T/no-nvidia.log"; exit 1; fi
tree="$ROOT/lib/modules/$_stable/kernel/drivers/staging/t2-apple"
mkdir -p "$tree"
mv "$_stable_ko" "$tree/t2smc.ko.xz"
rm -rf "$ROOT/var/lib/dkms/t2smc/1/$_stable"
if run > "$T/mixed.log" 2>&1; then echo "PASS: in-tree T2 module without DKMS state accepted"; else cat "$T/mixed.log"; exit 1; fi
