#!/bin/bash
set -u
ROOT=$(cd "$(dirname "$0")/.." && pwd)
T=$(mktemp -d "${TMPDIR:-$ROOT}/.t2-kernel-fixtures.XXXXXX") || exit 2
trap 'rm -rf "$T"' EXIT
CHECK="$ROOT/build/check-t2-dkms-for-kernels.sh"
pass=0 fail=0
ok() { pass=$((pass+1)); echo "PASS: $1"; }
bad() { fail=$((fail+1)); echo "FAIL: $1"; }
make_root() {
    local name=$1; mkdir -p "$T/$name/usr/src/t2gmux-1" "$T/$name/usr/src/t2smc-1" "$T/$name/var/lib/dpkg" "$T/$name/lib/modules"
    mkdir -p "$T/$name/usr/local/lib/cix-installer"
    printf '%s\n' '# shipped T2 kernels' 7.4.0-rc3-t2-ncz 7.3.5-t2-ncz > "$T/$name/usr/local/lib/cix-installer/KVER_LIST_AMD64"
    printf 'Package: linux-headers-7.4.0-rc3-t2-ncz\nStatus: install ok installed\n\nPackage: linux-headers-7.3.5-t2-ncz\nStatus: install ok installed\n\nPackage: linux-headers-7.1.10-amd64\nStatus: install ok installed\n' > "$T/$name/var/lib/dpkg/status"
    for k in 7.4.0-rc3-t2-ncz 7.3.5-t2-ncz 7.1.10-amd64; do mkdir -p "$T/$name/lib/modules/$k/updates/dkms"; touch "$T/$name/lib/modules/$k/updates/dkms/t2gmux.ko" "$T/$name/lib/modules/$k/updates/dkms/t2smc.ko"; done
}
status_ok() {
    case "$1" in
        7.4.0-rc3-t2-ncz) printf 't2gmux/0.9, %s, x86_64: installed\n' "$1"; printf 't2smc/0.2, %s, x86_64: installed\n' "$1" ;;
        7.3.5-t2-ncz) printf 't2gmux, 0.9, %s, x86_64: installed\n' "$1"; printf 't2smc, 0.2, %s, x86_64: installed\n' "$1" ;;
    esac
}
run() { env NCZ_T2_DKMS_STATUS_FILE="$2" NCZ_T2_MODINFO_FIXTURE="$3" "$CHECK" --root "$1" --arch amd64 >/dev/null 2>&1; }
make_root good
status_ok 7.4.0-rc3-t2-ncz > "$T/status"
status_ok 7.3.5-t2-ncz >> "$T/status"
mkdir "$T/vermagic"
for k in 7.4.0-rc3-t2-ncz 7.3.5-t2-ncz; do for m in t2gmux t2smc; do echo "$k SMP" > "$T/vermagic/$k.$m"; done; done
if run "$T/good" "$T/status" "$T/vermagic"; then ok 'fully provisioned two-kernel rootfs'; else bad 'fully provisioned two-kernel rootfs'; fi
# A T2 module directory omitted from the shipped list must fail closed.
cp -a "$T/good" "$T/unlisted-t2"
sed -i '/7.3.5-t2-ncz/d' "$T/unlisted-t2/usr/local/lib/cix-installer/KVER_LIST_AMD64"
if run "$T/unlisted-t2" "$T/status" "$T/vermagic"; then bad 'unlisted T2 kernel accepted'; else ok 'unlisted T2 kernel rejected'; fi
# Independent failure fixtures.
cp -a "$T/good" "$T/noheaders"; sed -i '/Package: linux-headers-7.3.5-t2-ncz/,$d' "$T/noheaders/var/lib/dpkg/status"
run "$T/noheaders" "$T/status" "$T/vermagic" && bad 'missing headers accepted' || ok 'missing headers rejected'
: > "$T/empty-status"
run "$T/good" "$T/empty-status" "$T/vermagic" && bad 'missing dkms output accepted' || ok 'missing dkms output rejected'
cp -a "$T/good" "$T/in-tree"
for k in 7.4.0-rc3-t2-ncz 7.3.5-t2-ncz; do
    tree="$T/in-tree/lib/modules/$k"
    mkdir -p "$tree/kernel/drivers/staging/t2-apple"
    for m in t2smc t2gmux; do
        mv "$tree/updates/dkms/$m.ko" "$tree/kernel/drivers/staging/t2-apple/$m.ko.xz"
    done
done
run "$T/in-tree" "$T/empty-status" "$T/vermagic" && ok 'all in-tree with no DKMS status' || bad 'all in-tree with no DKMS status'
rm -rf "$T/in-tree/usr/src"
cp -a "$T/vermagic" "$T/badvermagic"; echo '7.3.4-t2-ncz SMP' > "$T/badvermagic/7.3.5-t2-ncz.t2smc"
run "$T/in-tree" "$T/empty-status" "$T/badvermagic" && bad 'in-tree-only root skipped vermagic check' || ok 'in-tree-only root rejected wrong vermagic'
tree="$T/in-tree/lib/modules/7.3.5-t2-ncz"
mv "$tree/kernel/drivers/staging/t2-apple/t2gmux.ko.xz" "$tree/updates/dkms/t2gmux.ko.zst"
status_ok 7.3.5-t2-ncz | grep '^t2gmux' > "$T/mixed-status"
run "$T/in-tree" "$T/mixed-status" "$T/vermagic" && ok 'mixed per-kernel providers' || bad 'mixed per-kernel providers'
rm "$tree/kernel/drivers/staging/t2-apple/t2smc.ko.xz"
run "$T/in-tree" "$T/mixed-status" "$T/vermagic" && bad 'module missing from both paths accepted' || ok 'module missing from both paths rejected'
cp -a "$T/good" "$T/noko"; rm "$T/noko/lib/modules/7.3.5-t2-ncz/updates/dkms/t2smc.ko"
run "$T/noko" "$T/status" "$T/vermagic" && bad 'missing module accepted' || ok 'missing module rejected'
run "$T/good" "$T/status" "$T/badvermagic" && bad 'vermagic mismatch accepted' || ok 'vermagic mismatch rejected'
mkdir -p "$T/nokernels/usr/src/t2gmux-1" "$T/nokernels/usr/src/t2smc-1" "$T/nokernels/lib/modules" "$T/nokernels/var/lib/dpkg"
run "$T/nokernels" "$T/status" "$T/vermagic" && bad 'no kernels accepted' || ok 'no kernels rejected'
mkdir -p "$T/debian-only/usr/src/t2gmux-1" "$T/debian-only/usr/src/t2smc-1" "$T/debian-only/lib/modules/7.1.10-amd64" "$T/debian-only/var/lib/dpkg"
run "$T/debian-only" "$T/status" "$T/vermagic" && bad 'Debian kernel treated as T2' || ok 'Debian kernel ignored'
cp -a "$T/good" "$T/real-world"
rm -rf "$T/real-world/lib/modules/7.3.5-t2-ncz/updates/dkms"; sed -i '/Package: linux-headers-7.3.5-t2-ncz/,$d' "$T/real-world/var/lib/dpkg/status"
status_ok 7.4.0-rc3-t2-ncz > "$T/real-status"
run "$T/real-world" "$T/real-status" "$T/vermagic" && bad '7.4-built/7.3.5-image-only accepted' || ok '7.4-built/7.3.5-image-only rejected'
# Each incomplete or mismatched status line must fail independently.
for fixture in built wrong-kernel wrong-arch module-missing; do
    status_ok 7.4.0-rc3-t2-ncz > "$T/negative-status"
    case "$fixture" in
        built) sed -i 's/x86_64: installed/x86_64: built/' "$T/negative-status" ;;
        wrong-kernel) sed -i 's/7.4.0-rc3-t2-ncz/7.4.0-rc3-t2-ncz-foo/' "$T/negative-status" ;;
        wrong-arch) sed -i 's/x86_64/aarch64/' "$T/negative-status" ;;
        module-missing) sed -i '/^t2smc/d' "$T/negative-status" ;;
    esac
    run "$T/good" "$T/negative-status" "$T/vermagic" && bad "$fixture status accepted" || ok "$fixture status rejected"
done
status_ok 7.4.0-rc3-t2-ncz > "$T/real-lines"
grep -qx 't2gmux/0.9, 7.4.0-rc3-t2-ncz, x86_64: installed' "$T/real-lines" && ok 'captured t2gmux status fixture' || bad 'captured t2gmux status fixture'
grep -qx 't2smc/0.2, 7.4.0-rc3-t2-ncz, x86_64: installed' "$T/real-lines" && ok 'captured t2smc status fixture' || bad 'captured t2smc status fixture'
echo "t2-dkms-for-kernels tests: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
