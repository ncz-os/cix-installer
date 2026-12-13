#!/usr/bin/env bash
# Resolve every Sky1 kernel input against the checkout, report sha256 + size.
# Dry-run only: no network, no writes. Executes the ACTUAL resolution code
# from the consuming scripts where it can (not a re-implementation), so a
# pointer rename or a changed resolution rule cannot silently diverge from
# this report.
#
# Two kernel lines: the contract (assets/kernel/KERNEL-LINES via
# build/lib/kernel-lines.sh) is the only source of KVERs. Section 0 reports
# the contract itself; the installer section runs the real
# ncz_sky1_installer_assets resolver from build/build-installer-image.sh and
# its KVER gates; the last sections report staged assets per kernel line and
# the boot-menu generator.
set -u
ROOT=$(cd "$(dirname "$0")/.." && pwd)
[ $# -ge 1 ] && ROOT=$(cd "$1" && pwd)
cd "$ROOT" || exit 1

# shellcheck source=lib/kernel-lines.sh
. "$ROOT/build/lib/kernel-lines.sh"

describe() { # path
    local p=$1
    if [ -e "$p" ]; then
        printf '   %-72s %10s bytes  sha256=%s\n' "$p" "$(stat -c%s "$p")" "$(sha256sum "$p" | cut -c1-16)…"
    else
        printf '   %-72s MISSING\n' "$p"
    fi
}

echo "== Sky1 kernel inputs in $ROOT =="
echo
echo "0. two-line contract (assets/kernel/KERNEL-LINES)"
if ncz_kl_validate >/dev/null 2>&1; then
    echo "   contract: OK"
else
    echo "   contract: FAILED validation"
fi
for line in stable next; do
    kver=$(ncz_kl_kver "$line" arm64) || kver="(none)"
    pkg=$(ncz_kl_pkg "$line" arm64) || pkg="(none)"
    echo "   line $line: KVER=$kver pkg=$pkg"
done
for flavour in desktop server; do
    echo "   flavour $flavour: default=$(ncz_kl_default_kver "$flavour" arm64 || echo '(none)')" \
         "extra=$(ncz_kl_extra_kver "$flavour" arm64 || echo '(none)')" \
         "($(ncz_kl_extra_label "$flavour" || echo '?'))"
done
echo "   installer: $(ncz_kl_installer_kver arm64 || echo '(none)') (INSTALLER_LINE=$(ncz_kl_get INSTALLER_LINE || echo '?'))"
echo "   recovery:  $(ncz_kl_recovery_kver arm64 || echo '(none)') (RECOVERY_LINE=$(ncz_kl_get RECOVERY_LINE || echo '?'))"
echo
echo "1. installed-system kernel (post-install/10-our-kernel.sh)"
grep -n 'KVER_NEXT=\$(cat ' post-install/10-our-kernel.sh | head -1 | sed 's/^/   reads: /'
echo "   -> the sidecar names ONE kernel; under the two-line contract the payload"
echo "      must install BOTH contract KVERs (linux-image-<KVER> + linux-headers-<KVER>)"
echo
echo "2. NPU/VPU/Mali per-kernel builds (post-install/80-npu.sh, 81-vpu.sh, 82-mali-gpu.sh)"
for f in post-install/80-npu.sh post-install/81-vpu.sh; do
    grep -n 'ncz_sky1_kernel_vers ' "$f" | head -1 | sed "s|^|   $f: |"
done
grep -n '/usr/lib/modules/\$KVER/build' post-install/80-npu.sh | head -1 | sed 's/^/   80-npu.sh headers: /'
echo "   -> discovery = KVER_NEXT sidecar + every *-sky1-ncz module tree on disk"
echo "      (post-install/lib/sky1-kernels.sh); headers must exist for BOTH contract KVERs"
echo
echo "3. installer kernel staging (build/stage-kernel.sh -> assets/kernel/<channel>)"
for ch in mainline edge; do
    p="assets/kernel/$ch"
    if [ -e "$p" ]; then
        echo "   pointer $p -> $(readlink -f "$p")"
        describe "$p/Image-cixmini.bin"
        describe "$p/modules-cixmini.tgz"
        describe "$p/KVER"
    else
        printf '   %-72s MISSING (symlink target lives outside this clone)\n' "$p"
    fi
done
echo
echo "4. build-installer-image.sh (kernel written to the installer ESP as /linux)"
if grep -q '^ncz_sky1_installer_assets() {' build/build-installer-image.sh; then
    # Run the REAL resolver + gates from the build script against the
    # contract. Extract the two function definitions into a scratch file and
    # source it (the repo's extract-and-run convention, see
    # test-component-selection.sh) — no eval of interpolated text.
    _scratch_base="${TMPDIR:-$ROOT/.codex-tmp-fqpjmg8g}"
    mkdir -p "$_scratch_base"
    _scratch=$(mktemp -d "$_scratch_base/resolve-sky1.XXXXXX")
    trap 'rm -rf "$_scratch"' EXIT
    _fnfile="$_scratch/resolver.sh"
    sed -n '/^ncz_sky1_installer_assets() {/,/^}/p;/^ncz_sky1_modules_kvers() {/,/^}/p' \
        build/build-installer-image.sh > "$_fnfile"
    # shellcheck source=/dev/null
    . "$_fnfile"
    inst_kver=$(ncz_kl_installer_kver arm64) || inst_kver=""
    inst_dir=$(ncz_sky1_installer_assets "$inst_kver") || inst_dir=""
    if [ -n "$inst_dir" ]; then
        echo "   resolver picked: $inst_dir (contract installer KVER=$inst_kver)"
        describe "$inst_dir/Image-cixmini.bin"
        describe "$inst_dir/modules-cixmini.tgz"
        if [ -f "$inst_dir/KVER" ] && [ "$(tr -d '[:space:]' < "$inst_dir/KVER")" = "$inst_kver" ]; then
            echo "   gate KVER sidecar == INSTALLER_LINE: PASS"
        else
            echo "   gate KVER sidecar == INSTALLER_LINE: FAIL"
        fi
        if [ -f "$inst_dir/modules-cixmini.tgz" ]; then
            mod_kvers=$(ncz_sky1_modules_kvers "$inst_dir/modules-cixmini.tgz")
            if [ "$mod_kvers" = "$inst_kver" ]; then
                echo "   gate modules tarball KVER == INSTALLER_LINE: PASS"
            else
                echo "   gate modules tarball KVER == INSTALLER_LINE: FAIL (carries '$mod_kvers')"
            fi
        fi
    else
        echo "   kernel: MISSING (no KVER-verified assets for installer KVER '$inst_kver')"
    fi
else
    # Older checkout: single-line resolution, report it as-is. Expand the
    # literal $ROOT token by substitution (no eval of extracted text).
    inst_img=$(grep -oE '"\$ROOT/assets/kernel/[a-z-]+/Image-cixmini.bin"' build/build-installer-image.sh | head -1 | tr -d '"')
    inst_mod=$(grep -oE '"\$ROOT/assets/kernel/[a-z-]+/modules-cixmini.tgz"' build/build-installer-image.sh | head -1 | tr -d '"')
    inst_img=${inst_img//\$ROOT/$ROOT}
    inst_mod=${inst_mod//\$ROOT/$ROOT}
    describe "$inst_img"
    describe "$inst_mod"
fi
echo
echo "5. installer ESP kernel path (build/iso/build-refind-esp.py)"
grep -n 'loader /linux' build/iso/build-refind-esp.py | head -2 | sed 's/^/   /'
echo "   menuentry \"Debian GNU/Linux installer\" { loader /linux ... }  <- /linux on the ESP = the installer kernel"
echo
echo "6. installed-system ESP refresh (packaging/ncz-boot-refresh/refresh)"
grep -n 'vmlinuz-' packaging/ncz-boot-refresh/refresh | head -3 | sed 's/^/   /'
echo
echo "7. staged Sky1 line assets (payload inputs, per kernel line)"
for line in stable next; do
    kver=$(ncz_kl_kver "$line" arm64) || kver=""
    echo "   line $line (KVER=$kver):"
    found=0
    # Newest dated staging first (reverse version sort); a non-matching glob
    # stays literal and is dropped by the -d test.
    while IFS= read -r d; do
        [ -d "$d" ] || continue
        if [ -f "$d/KVER" ] && [ "$(tr -d '[:space:]' < "$d/KVER")" = "$kver" ]; then
            found=1
            echo "     KVER-verified: $d"
            describe "$d/Image-cixmini.bin"
            describe "$d/modules-cixmini.tgz"
        else
            echo "     KVER mismatch or absent: $d"
        fi
    done < <(printf '%s\n' "assets/kernel/sky1-$line" assets/kernel/r*-"$kver"-*/ | LC_ALL=C sort -rV)
    [ "$found" = 1 ] || echo "     no KVER-verified assets staged for this line"
done
echo
echo "8. Sky1 boot menu (build/70-bootloader.sh, legacy systemd-boot path)"
if grep -q 'ncz_kl_default_kver' build/70-bootloader.sh; then
    echo "   entries generated from the contract (flavour default + extra line + pinned rescue/recovery)"
else
    echo "   WARNING: boot generator still uses a single hardcoded KVER"
fi
