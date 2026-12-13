#!/bin/bash
# Verify the installer image and baked root enforce the kernel policy.
set -uo pipefail

HERE="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
REPO="$(cd "$HERE/.." && pwd)"
IMGBUILD="$REPO/build/build-installer-image.sh"
INITRD_PATCHER="$REPO/build/iso/patch-initrd-t2-kernel.py"
SQUASH="$REPO/build/build-squashfs-layers.sh"
KVMGATE="$REPO/build/kvm-install-gate-gpt.sh"
VERIFIER="$REPO/build/verify-installed-target.sh"
AMMANIFEST="$REPO/assets/kernel/amd64-stable-manifest.json"
for f in "$IMGBUILD" "$INITRD_PATCHER" "$SQUASH" "$KVMGATE" "$VERIFIER" "$AMMANIFEST"; do
    [ -r "$f" ] || { echo "EXTRACT FAILED: cannot read $f" >&2; exit 2; }
done

PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); echo "  PASS  $1"; }
bad() { FAIL=$((FAIL+1)); echo "  FAIL  $1"; [ -n "${2:-}" ] && printf '%s\n' "$2" | sed 's/^/        /'; }

echo "=== raw GPT image build: amd64 installer boots our kernel, not Debian's ==="
# The kernel/initrd step must have an explicit arm64 branch and an else
# (amd64) branch; without the amd64 branch the substrate's Debian kernel
# would boot the installer.
if grep -qE '^if \[ "\$ARCH" = arm64 \]; then' "$IMGBUILD" \
   && awk '/^if \[ "\$ARCH" = arm64 \]; then/{f=1} f&&/^else$/{print "else"; exit}' "$IMGBUILD" | grep >/dev/null else; then
    ok "build-installer-image.sh has an amd64 branch in the kernel/initrd step"
else
    bad "no amd64 kernel/initrd branch in build-installer-image.sh (the substrate Debian kernel would boot the installer)"
fi
if grep -q 'assets/kernel/amd64-stable' "$IMGBUILD" \
   && grep -qE "KERNEL_DEB=.*-name 'linux-image-\*\.deb'" "$IMGBUILD" \
   && grep -q 'INITRD_ARGS+=(--kernel-deb "\$KERNEL_DEB")' "$IMGBUILD"; then
    ok "amd64 branch passes the staged amd64-stable linux-image .deb to the initrd patcher"
else
    bad "amd64 branch does not pass the staged amd64-stable kernel .deb to the initrd patcher"
fi
if grep -q 'build/iso/patch-initrd-t2-kernel.py" "\${INITRD_ARGS\[@\]}"' "$IMGBUILD"; then
    ok "build-installer-image.sh runs patch-initrd-t2-kernel.py with those arguments"
else
    bad "build-installer-image.sh does not run patch-initrd-t2-kernel.py with INITRD_ARGS"
fi
if grep -q '"dpkg-deb", "-x", str(kernel_deb)' "$INITRD_PATCHER" \
   && grep -q 'glob(f"vmlinuz-{kver}")' "$INITRD_PATCHER"; then
    ok "initrd patcher extracts boot/vmlinuz-<kver> from the staged .deb"
else
    bad "initrd patcher does not extract vmlinuz from the staged kernel .deb"
fi
bash -n "$IMGBUILD" && ok "build-installer-image.sh parses" || bad "build-installer-image.sh has a syntax error"

echo "=== base squashfs layer pins Debian kernels out before its apt install ==="
pin_line="$(grep -n 'ncz_kernel_purity_pin_text' "$SQUASH" | head -1 | cut -d: -f1)"
apt_line="$(grep -n 'apt-get install -y --no-install-recommends \$_base_pkgs' "$SQUASH" | head -1 | cut -d: -f1)"
if [ -n "$pin_line" ] && grep -q '00-ncz-kernel-purity.pref' "$SQUASH"; then
    ok "base layer stages the kernel-purity pin"
else
    bad "base layer does not stage the kernel-purity pin"
fi
if [ -n "$pin_line" ] && [ -n "$apt_line" ] && [ "$pin_line" -lt "$apt_line" ]; then
    ok "the pin is written before the base installer-base.pkgs apt install (line $pin_line < $apt_line)"
else
    bad "the pin is not written before the base apt install (pin=$pin_line apt=$apt_line)"
fi

echo "=== boot-GPU fix (2010): installer AND installed kernel are the pinned r2 build ==="
# The amd64 image must BOOT and INSTALL the same boot-GPU-fixed r2 kernel (patch
# 2010). KVER is identical across r1/r2 (7.3.0-rc7-t2-ncz), so KVER-keyed checks
# cannot tell them apart -- the pin is the manifest's identity.vmlinuz_sha256.
# Three places enforce it and this test asserts all three exist:
#   1. build-installer-image.sh  -- the installer kernel file is the pin
#   2. kvm-install-gate-gpt.sh   -- the ESP /linux installer kernel is the pin,
#                                   and the pin is exported to phase 2
#   3. verify-installed-target.sh-- the INSTALLED /boot/vmlinuz-<kver> is the pin
if python3 - "$AMMANIFEST" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
# The two-line pin manifest records the mandatory patch under required_source
# (the one-kernel era used source); the verifier accepts either key.
p = (d.get("source") or d.get("required_source") or {}).get("t2_cyclops_patch", "")
assert p.endswith("2010-vga-switcheroo-keep-boot-gpu-guard-on-non-t2-apple.patch"), p
# A pin whose build is not staged yet carries no vmlinuz sha256 on purpose:
# the manifest must SAY why -- either notes_missing_hashes (one-kernel era)
# or an explicit artifacts_status=pending with a note that hashes are recorded
# when the build is staged (two-line era; never invented). build-installer-
# image.sh reads identity.vmlinuz_sha256 unconditionally and fails closed on
# the empty value. A pin that silently drops the hash is still a failure.
v = d["identity"].get("vmlinuz_sha256")
if not v:
    if d.get("notes_missing_hashes"):
        assert "vmlinuz_sha256" in d["notes_missing_hashes"], "notes_missing_hashes does not name vmlinuz_sha256"
    else:
        assert d.get("artifacts_status") == "pending", "no vmlinuz_sha256 pin and no pending/notes explanation"
        assert not d.get("artifacts"), "artifacts_status=pending but artifacts are recorded"
        note = str(d.get("note", "")) + " " + str(d.get("identity", {}).get("note", ""))
        assert "staged" in note, "pending manifest does not explain the missing hashes"
else:
    assert len(v) == 64, v
PY
then ok "manifest pins the 2010 boot-GPU patch and a vmlinuz sha256 (or records why it is not staged yet)"; else bad "manifest does not pin the 2010 boot-GPU patch, or drops the vmlinuz sha256 without a note"; fi
if grep -q 'vmlinuz_sha256' "$IMGBUILD" && grep -q 't2_cyclops_patch' "$IMGBUILD" \
   && grep -q 'installer kernel' "$IMGBUILD"; then
    ok "build-installer-image.sh asserts the installer kernel == the pinned r2 vmlinuz (2010)"
else
    bad "build-installer-image.sh does not assert the installer kernel is the pinned 2010 r2 build"
fi
if grep -q '::/linux' "$KVMGATE" && grep -q 'VERIFY_EXPECT_VMLINUZ_SHA256' "$KVMGATE" \
   && grep -q '2010-vga-switcheroo-keep-boot-gpu-guard-on-non-t2-apple' "$KVMGATE"; then
    ok "kvm-install-gate-gpt.sh asserts the ESP installer kernel is the pinned 2010 r2 build"
else
    bad "kvm-install-gate-gpt.sh does not assert the ESP /linux installer kernel against the 2010 pin"
fi
if grep -q 'VERIFY_EXPECT_VMLINUZ_SHA256' "$VERIFIER" \
   && grep -q '/boot/vmlinuz-' "$VERIFIER" \
   && grep -q '_have_vmlinuz' "$VERIFIER"; then
    ok "verify-installed-target.sh asserts the installed kernel is the pinned r2 vmlinuz"
else
    bad "verify-installed-target.sh does not assert the installed kernel against the pinned r2 vmlinuz sha"
fi
bash -n "$KVMGATE" && ok "kvm-install-gate-gpt.sh parses" || bad "kvm-install-gate-gpt.sh has a syntax error"
bash -n "$VERIFIER" && ok "verify-installed-target.sh parses" || bad "verify-installed-target.sh has a syntax error"

echo
echo "=== summary: PASS=$PASS FAIL=$FAIL ==="
[ "$FAIL" = 0 ]
