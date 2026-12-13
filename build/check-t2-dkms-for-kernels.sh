#!/bin/bash
# Verify T2 DKMS coverage for every installed kernel in a live system or rootfs.
set -u
root=/
arch=$(dpkg --print-architecture 2>/dev/null || true)
while [ $# -gt 0 ]; do
    case $1 in
        --root) root=${2:?missing root}; shift 2 ;;
        --arch) arch=${2:?missing arch}; shift 2 ;;
        *) echo "usage: $0 [--root ROOT] [--arch amd64|arm64]" >&2; exit 2 ;;
    esac
done
fail=0
bad() { echo "T2 DKMS FAIL: $*" >&2; fail=1; }
[ -d "$root" ] && [ -r "$root" ] || { bad "rootfs is unreadable: $root"; exit 1; }
if [ "$arch" != amd64 ]; then echo "T2 DKMS: not applicable (architecture $arch)"; exit 0; fi
if [ ! -d "$root/usr/src" ] || ! compgen -G "$root/usr/src/t2gmux-*" >/dev/null || ! compgen -G "$root/usr/src/t2smc-*" >/dev/null; then
    echo "T2 DKMS: not applicable (T2 DKMS sources absent)"
    exit 0
fi
lm="$root/lib/modules"
[ -d "$lm" ] && [ -r "$lm" ] || { bad "cannot read $lm"; exit 1; }
list="$root/usr/local/lib/cix-installer/KVER_LIST_AMD64"
while IFS= read -r k; do
    case "$k" in ""|\#*) continue ;; esac
    listed_kernels="${listed_kernels:-}"$'\n'"$k"$'\n'
done < "$list" 2>/dev/null || true
for module_dir in "$lm"/*; do
    [ -d "$module_dir" ] || continue
    k=${module_dir##*/}
    case "$k" in *-t2-*)
        case "${listed_kernels:-}" in *$'\n'"$k"$'\n'*) ;;
            *) bad "$k: T2 kernel missing from $list" ;;
        esac ;;
    esac
done
mapfile -t kernels < <(find "$lm" -mindepth 1 -maxdepth 1 -type d -printf '%f\n' | grep -- '-t2-ncz$' | sort)
[ "${#kernels[@]}" -gt 0 ] || bad "no installed kernels found under $lm"
if [ -n "${NCZ_T2_DKMS_STATUS_FILE:-}" ]; then
    dkms_out=$(cat "$NCZ_T2_DKMS_STATUS_FILE" 2>/dev/null) || { bad "cannot read dkms status fixture"; dkms_out=; }
elif [ "$root" = / ]; then
    dkms_out=$(dkms status 2>&1) || { bad "dkms status failed: $dkms_out"; dkms_out=; }
else
    [ -x "$root/usr/sbin/dkms" ] || [ -x "$root/usr/bin/dkms" ] || bad "dkms output missing (no dkms executable in rootfs)"
    if [ -x "$root/usr/sbin/dkms" ] || [ -x "$root/usr/bin/dkms" ]; then
        dkms_out=$(chroot "$root" dkms status 2>&1) || { bad "dkms status failed: $dkms_out"; dkms_out=; }
    else dkms_out=; fi
fi
[ -n "$dkms_out" ] || bad "dkms status output missing or empty"
for k in "${kernels[@]}"; do
    if [ "$root" = / ]; then
        dpkg-query -W -f='${Status}' "linux-headers-$k" 2>/dev/null | grep -qx 'install ok installed' || bad "$k: linux-headers-$k not installed"
    else
        grep -q "^Package: linux-headers-$k$" "$root/var/lib/dpkg/status" 2>/dev/null && grep -A5 "^Package: linux-headers-$k$" "$root/var/lib/dpkg/status" | grep -q '^Status: install ok installed$' || bad "$k: linux-headers-$k not installed"
    fi
    for m in t2gmux t2smc; do
        printf '%s\n' "$dkms_out" | awk -F', ' -v module="$m" -v kernel="$k" '
            ($1 ~ ("^" module "/[^,]+$") && $2 == kernel && $3 == "x86_64: installed") ||
            ($1 == module && $2 != "" && $3 == kernel && $4 == "x86_64: installed") { found=1 }
            END { exit !found }
        ' || bad "$k: dkms status does not report $m installed"
        ko="$lm/$k/updates/dkms/$m.ko"
        [ -f "$ko" ] || [ -f "$ko.xz" ] || [ -f "$ko.zst" ] || { bad "$k: $ko missing"; continue; }
        if [ -n "${NCZ_T2_MODINFO_FIXTURE:-}" ]; then
            v=$(cat "$NCZ_T2_MODINFO_FIXTURE/$k.$m" 2>/dev/null | awk '{print $1}')
        elif [ "$root" = / ]; then v=$(modinfo -k "$k" -F vermagic "$m" 2>/dev/null | awk '{print $1}')
        else v=$(modinfo -b "$root" -k "$k" -F vermagic "$m" 2>/dev/null | awk '{print $1}'); fi
        [ "$v" = "$k" ] || bad "$k: $m vermagic '${v:-missing}' does not match $k"
    done
done
[ "$fail" -eq 0 ] || exit 1
echo "T2 DKMS PASS: t2gmux and t2smc verified for ${#kernels[@]} kernel(s)"
