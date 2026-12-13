#!/bin/bash
# test-cix-gpu-kmd-dkms-upgrade.sh -- what happens to cix-gpu-kmd on an INSTALLED arm64 system when a
# kernel or the cix-gpu-kmd-dkms package itself is upgraded. Real dkms, real kernel packages, real
# Mali build: runs each scenario in a throwaway podman container on an unpacked arm64 base layer.
#
# Usage (aarch64 host, sudo podman):
#   NCZ_ARM64_ROOTFS=<unsquashed base.squashfs> build/test-cix-gpu-kmd-dkms-upgrade.sh [NEW_DEB]
#   NEW_DEB defaults to build/dkms-debs/cix-gpu-kmd-dkms_1.0+ncz<NCZ_DKMS_DEB_REV>_all.deb.
#   NCZ_BASE_DEB (default: the cix-gpu-kmd-dkms deb staged in the rootfs) is what the installed
#   system carries before the upgrade. Skips (exit 0) without an aarch64 host or a rootfs.
#
# Every scenario starts as an installed system: a cix-gpu-kmd-dkms deb installed and cix-gpu-kmd
# force-installed for both kernels after the struct module check (what post-install/82-mali-gpu.sh
# leaves). pkg-upgrade starts from BASE_DEB (what shipped) and then upgrades to NEW_DEB; the kernel
# scenarios start from NEW_DEB (an image that carries it) and then:
#   pkg-upgrade    BASE_DEB -> NEW_DEB through dpkg. cix-gpu-kmd must be "installed" for both kernels and pass
#                  ncz-boot-refresh's DKMS gate. (+ncz6: the postinst's autoinstall was refused by
#                  the prebuilt modules, both kernels ended "built", the gate failed.)
#   kernel-hook    NEW kernel: its dkms install is removed (prebuilt modules back in updates/), then
#                  /etc/kernel/postinst.d/dkms runs for it. Must exit 0 with the DKMS build installed
#                  and the prebuilt modules archived intact by dkms. (+ncz6: exit 1, "Installation
#                  aborted".)
#   abi-mismatch   NEW kernel, but its in-tree reference module is swapped for one with the OTHER
#                  kernel's struct module size, so the DKMS build no longer matches it; then the NCZ
#                  linux-headers postinst runs (dkms build/install --force). The DKMS build must not
#                  be installed, the kernel package's prebuilt modules must stay byte-identical and
#                  stay what modprobe resolves, and the postinst must fail loudly. (+ncz6: exit 0
#                  and the mismatched DKMS build replaced the prebuilt modules.)
#   module-absent  NEW kernel without prebuilt Mali modules; NCZ linux-headers postinst. DKMS must
#                  build and install them as before (regression guard, passes on +ncz6 too).
set -uo pipefail
ROOT="$(cd "$(dirname "$(readlink -f "$0")")/.." && pwd)"
# shellcheck source=../release.conf
. "$ROOT/release.conf"
NEW_DEB="$(readlink -f "${1:-$ROOT/build/dkms-debs/cix-gpu-kmd-dkms_1.0+ncz${NCZ_DKMS_DEB_REV}_all.deb}")"
RFS="${NCZ_ARM64_ROOTFS:-}"
[ "$(uname -m)" = aarch64 ] || { echo "SKIP: needs an aarch64 host (real arm64 kernel trees and dkms)"; exit 0; }
[ -n "$RFS" ] && [ -x "$RFS/usr/sbin/dkms" ] || { echo "SKIP: NCZ_ARM64_ROOTFS is not an unpacked arm64 base layer with dkms"; exit 0; }
command -v podman >/dev/null 2>&1 || { echo "SKIP: podman not installed"; exit 0; }
[ -f "$NEW_DEB" ] || { echo "FAIL: no deb at $NEW_DEB (build/build-dkms-debs.sh mali)"; exit 1; }
BASE_DEB="${NCZ_BASE_DEB:-$(ls "$RFS"/usr/local/lib/cix-installer/assets/cix-debs/cix-gpu-kmd-dkms_*_all.deb 2>/dev/null | head -n 1)}"
[ -f "$BASE_DEB" ] || { echo "FAIL: no base cix-gpu-kmd-dkms deb (set NCZ_BASE_DEB)"; exit 1; }
SCEN="${NCZ_SCENARIOS:-pkg-upgrade kernel-hook abi-mismatch module-absent}"

T="$(mktemp -d "${TMPDIR:-$HOME}/.dkms-upgrade.XXXXXX")" || exit 1
trap 'rm -rf "$T"' EXIT
cp "$NEW_DEB" "$T/new.deb"; cp "$BASE_DEB" "$T/base.deb"
echo "new deb:  $(basename "$NEW_DEB")"
echo "base deb: $(basename "$BASE_DEB")"

cat > "$T/inside.sh" <<'INSIDE'
#!/bin/bash
# inside.sh <scenario>; runs as root in the container
set -u
SC=$1; P=cix-gpu-kmd; V=1.0; MODS="mali_kbase memory_group_manager protected_memory_allocator"
pass() { echo "  PASS  [$SC] $*"; }
fail() { echo "  FAIL  [$SC] $*"; }
tm() { readelf -S -W "$1" 2>/dev/null | sed -n 's/.*\.gnu\.linkonce\.this_module[[:space:]]*PROGBITS[[:space:]]*[0-9a-f]*[[:space:]]*[0-9a-f]*[[:space:]]*\([0-9a-f]*\).*/\1/p' | head -n 1; }
ref() { find "/lib/modules/$1/kernel" -name '*.ko' | LC_ALL=C sort | head -n 1; }
installed() { dkms status -m $P -v $V -k "$1" 2>/dev/null | grep -q ': installed'; }
resolves() { depmod -a "$1" 2>/dev/null; modinfo -k "$1" -n mali_kbase 2>/dev/null; }
pkgmd5() { awk -v f="usr/lib/modules/$1/updates/$2.ko" '$2 == f {print $1}' "/var/lib/dpkg/info/linux-image-$1.md5sums"; }
gate() {  # ncz-boot-refresh's own DKMS check
    python3 - "$1" <<'PY'
import sys, importlib.util, importlib.machinery
from pathlib import Path
loader = importlib.machinery.SourceFileLoader("br", "/usr/lib/ncz/boot-refresh")
spec = importlib.util.spec_from_loader("br", loader); br = importlib.util.module_from_spec(spec); loader.exec_module(br)
cls = [c for c in vars(br).values() if isinstance(c, type) and hasattr(c, "check_dkms")][0]
obj = cls.__new__(cls); obj.dkms_dir = Path("/var/lib/dkms"); obj.info = Path("/var/lib/dpkg/info")
try:
    obj.check_dkms(sys.argv[1])
except Exception as e:
    print(e); sys.exit(1)
PY
}
KS=$(for d in /lib/modules/*/; do k=${d%/}; k=${k##*/}; [ -f "/lib/modules/$k/build/Makefile" ] && [ -f "/lib/modules/$k/updates/mali_kbase.ko" ] && echo "$k"; done | LC_ALL=C sort)
set -- $KS
[ "$#" -ge 2 ] || { fail "need two kernels with headers and prebuilt Mali modules, found: $KS"; exit 1; }
KOLD=$1; KNEW=$2
echo "  kernels: $KOLD $KNEW (new: $KNEW); uname -r $(uname -r)"

# --- installed system: a deb + 82's checked forced install for both kernels ---
first=/t/new.deb; [ "$SC" = pkg-upgrade ] && first=/t/base.deb
dpkg -i "$first" >/dev/null 2>&1
for k in $KOLD $KNEW; do
    installed "$k" && continue
    dkms build -m $P -v $V -k "$k" >/dev/null 2>&1
    dk=$(ls /var/lib/dkms/$P/$V/"$k"/*/module/mali_kbase.ko 2>/dev/null | head -n 1)
    [ -n "$dk" ] && [ "$(tm "$dk")" = "$(tm "$(ref "$k")")" ] && dkms install -m $P -v $V -k "$k" --force >/dev/null 2>&1
done
for k in $KOLD $KNEW; do installed "$k" || { fail "setup: $P not installed for $k"; exit 1; }; done

# --- pkg-upgrade: the package upgrade arrives ---
if [ "$SC" = pkg-upgrade ]; then
    dpkg -i /t/new.deb > /tmp/out-dpkg 2>&1; rc=$?
    [ "$rc" = 0 ] || fail "dpkg -i new deb exited $rc: $(tail -n 3 /tmp/out-dpkg | tr '\n' ' ')"
fi

case "$SC" in
pkg-upgrade)
    for k in $KOLD $KNEW; do
        if installed "$k"; then pass "$P installed for $k after the package upgrade"; else fail "$P not installed for $k after the package upgrade: $(dkms status -m $P -k "$k")"; fi
        if g=$(gate "$k"); then pass "ncz-boot-refresh DKMS gate passes for $k"; else fail "ncz-boot-refresh DKMS gate: $g"; fi
        case "$(resolves "$k")" in */updates/dkms/mali_kbase.ko*) pass "$k mali_kbase resolves to the DKMS build" ;; *) fail "$k mali_kbase resolves to $(resolves "$k")" ;; esac
    done ;;
kernel-hook)
    dkms remove -m $P -v $V -k "$KNEW" >/dev/null 2>&1
    [ "$(md5sum < /lib/modules/$KNEW/updates/mali_kbase.ko | cut -d' ' -f1)" = "$(pkgmd5 "$KNEW" mali_kbase)" ] \
        || fail "setup: prebuilt mali_kbase for $KNEW not restored"
    /etc/kernel/postinst.d/dkms "$KNEW" /boot/vmlinuz-"$KNEW" > /tmp/out-hook 2>&1; rc=$?
    if [ "$rc" = 0 ]; then pass "/etc/kernel/postinst.d/dkms $KNEW exits 0"; else fail "/etc/kernel/postinst.d/dkms $KNEW exits $rc: $(grep -E 'already installed|aborted|Error' /tmp/out-hook | head -n 3 | tr '\n' ' ')"; fi
    if installed "$KNEW"; then pass "$P installed for $KNEW"; else fail "$P not installed for $KNEW: $(dkms status -m $P -k "$KNEW")"; fi
    if g=$(gate "$KNEW"); then pass "ncz-boot-refresh DKMS gate passes for $KNEW"; else fail "ncz-boot-refresh DKMS gate: $g"; fi
    for m in $MODS; do
        a=/var/lib/dkms/$P/original_module/$KNEW/$(uname -m)/$m.ko
        if [ -f "$a" ] && [ "$(md5sum < "$a" | cut -d' ' -f1)" = "$(pkgmd5 "$KNEW" "$m")" ]; then pass "prebuilt $m archived intact by dkms (restored on uninstall)"
        elif installed "$KNEW"; then fail "prebuilt $m not archived intact"; fi
    done ;;
abi-mismatch)
    dkms remove -m $P -v $V -k "$KNEW" >/dev/null 2>&1
    r_new=$(ref "$KNEW"); r_old=$(ref "$KOLD")
    [ "$(tm "$r_new")" != "$(tm "$r_old")" ] || { fail "setup: both kernels have struct module $(tm "$r_new"); cannot build a mismatch"; exit 1; }
    cp "$r_old" "$r_new"   # the kernel now claims the other kernel's struct module size
    echo "  reference for $KNEW now this_module $(tm "$r_new"); DKMS builds against the real tree"
    sh /var/lib/dpkg/info/linux-headers-"$KNEW".postinst configure > /tmp/out-hdr 2>&1; rc=$?
    if [ "$rc" != 0 ]; then pass "linux-headers postinst fails loudly (rc $rc)"; else fail "linux-headers postinst exits 0 with a mismatched DKMS build"; fi
    if installed "$KNEW"; then fail "the mismatched DKMS build was installed for $KNEW"; else pass "the mismatched DKMS build is not installed"; fi
    for m in $MODS; do
        f=/lib/modules/$KNEW/updates/$m.ko
        if [ -f "$f" ] && [ "$(md5sum < "$f" | cut -d' ' -f1)" = "$(pkgmd5 "$KNEW" "$m")" ]; then pass "prebuilt $m still in updates/, byte-identical to the kernel package"
        else fail "prebuilt $m no longer in updates/ as packaged"; fi
    done
    case "$(resolves "$KNEW")" in */updates/mali_kbase.ko*) pass "$KNEW mali_kbase resolves to the prebuilt module" ;; *) fail "$KNEW mali_kbase resolves to $(resolves "$KNEW")" ;; esac
    grep -q 'REFUSE mali_kbase' /var/lib/dkms/$P/$V/build/make.log 2>/dev/null && pass "make.log names the refusal" || echo "  note: no REFUSE line in make.log" ;;
module-absent)
    dkms remove -m $P -v $V -k "$KNEW" >/dev/null 2>&1
    for m in $MODS; do rm -f "/lib/modules/$KNEW/updates/$m.ko"; done
    sh /var/lib/dpkg/info/linux-headers-"$KNEW".postinst configure > /tmp/out-hdr 2>&1; rc=$?
    if [ "$rc" = 0 ]; then pass "linux-headers postinst exits 0"; else fail "linux-headers postinst exits $rc: $(tail -n 5 /tmp/out-hdr | tr '\n' ' ')"; fi
    if installed "$KNEW"; then pass "$P built and installed by DKMS for $KNEW"; else fail "$P not installed for $KNEW"; fi
    case "$(resolves "$KNEW")" in */updates/dkms/mali_kbase.ko*) pass "$KNEW mali_kbase resolves to the DKMS build" ;; *) fail "$KNEW mali_kbase resolves to $(resolves "$KNEW")" ;; esac ;;
*) fail "unknown scenario"; exit 1 ;;
esac
INSIDE
chmod 0755 "$T/inside.sh"

pids=()
for sc in $SCEN; do
    # shellcheck disable=SC2024  # the log is meant to be owned by the caller, not root
    sudo podman run --rm --network=none -v "$T:/t" --rootfs "$RFS:O" /bin/bash /t/inside.sh "$sc" > "$T/log.$sc" 2>&1 &
    pids+=($!)
done
for p in "${pids[@]}"; do wait "$p"; done
cat "$T"/log.*
p=$(cat "$T"/log.* | grep -c '^  PASS'); f=$(cat "$T"/log.* | grep -c '^  FAIL')
echo "cix-gpu-kmd dkms upgrade: $p passed, $f failed"
[ "$f" = 0 ] && [ "$p" -gt 0 ]
