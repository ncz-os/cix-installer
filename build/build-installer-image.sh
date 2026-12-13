#!/bin/bash
# Shared raw-GPT installer-image orchestration for amd64 and arm64.
# Mechanics are identical; only kernel packaging and architecture assets differ.
set -euo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
ARCH=${ARCH:-$(dpkg --print-architecture 2>/dev/null || uname -m)}
case "$ARCH" in aarch64) ARCH=arm64 ;; x86_64) ARCH=amd64 ;; esac
case "$ARCH" in amd64|arm64) ;; *) echo "FATAL: unsupported ARCH=$ARCH" >&2; exit 2 ;; esac

# The two-line kernel contract is the ONLY source of kernel versions for the
# installer inputs (assets/kernel/KERNEL-LINES via build/lib/kernel-lines.sh).
# shellcheck source=lib/kernel-lines.sh
. "$ROOT/build/lib/kernel-lines.sh"

SUBSTRATE_ISO=${SUBSTRATE_ISO:?set SUBSTRATE_ISO to a Debian installer ISO}
SUBSTRATE_URL=${SUBSTRATE_URL:-file://$SUBSTRATE_ISO}
OUTPUT=${OUTPUT:?set OUTPUT to the final .img path}
WORK_DIR=${WORK_DIR:-$HOME/build-tmp/cix-installer-$ARCH}
PROFILE_ARGS=()
if [ "${NCZ_VARIANT:-desktop}" = converged ]; then
  NCZ_DESKTOP_PAYLOAD_BASE_URL=$(python3 -I "$ROOT/build/converged-manifest.py" check-prefix "${NCZ_DESKTOP_PAYLOAD_BASE_URL:-}")
  export NCZ_DESKTOP_PAYLOAD_BASE_URL NCZ_DESKTOP_PAYLOAD=online
  export NCZ_ASSETS_EXPORT_DIR="${NCZ_ASSETS_EXPORT_DIR:-$OUTPUT.payload}"
  PROFILE_ARGS=(--profile-set "desktop,server")
fi

# BUILD_VERSION / BUILD_SHA -- the release rule requires the commit SHA be
# stamped into every produced artifact. The caller (Makefile, dispatch
# host, CI) is the AUTHORITATIVE source: if it set BUILD_VERSION and/or
# BUILD_SHA in its environment, use those verbatim. Only fall back to git
# if neither was given. Inside the rootful ncz-imagebuild container git
# can't read the host checkout because of dubious-ownership (the host UID
# is not the container UID), so add the canonical safe-directory escape
# hatch BEFORE invoking git -- this is the same project-standard fix the
# kernel-build checklist §0f and preflight-freshness-gate.sh already use,
# just applied one step earlier so the in-container default works
# without manual intervention. If git STILL fails after that, error out
# loudly rather than silently producing a `ncz-os-arm64-<date>-.img`
# with an empty sha component (the 2026-09-28 arm64 stage-2 incident:
# the operator got an unstamped artifact and the entire nightly ISO
# pipeline stalled because nobody could tell which build was which).
if [ -z "${BUILD_VERSION:-}" ] && [ -n "${BUILD_SHA:-}" ]; then
    BUILD_VERSION="$(date -u +%Y.%m.%d)-${BUILD_SHA}"
fi
if [ -z "${BUILD_VERSION:-}" ]; then
    git config --global --add safe.directory '*' 2>/dev/null || true
    if command -v git >/dev/null 2>&1 && [ -e "$ROOT/.git" ]; then
        _sha=$(git -C "$ROOT" rev-parse --short HEAD 2>/dev/null || true)
        if [ -n "$_sha" ]; then
            BUILD_VERSION="$(date -u +%Y.%m.%d)-${_sha}"
        fi
    fi
    if [ -z "${BUILD_VERSION:-}" ]; then
        echo "FATAL: BUILD_VERSION/BUILD_SHA unresolved." >&2
        echo "       Either pass BUILD_VERSION=\$(date -u +%Y.%m.%d)-<sha> or" >&2
        echo "       BUILD_SHA=<sha> in the environment, or fix git ownership" >&2
        echo "       in the container (git config --global --add safe.directory '*')." >&2
        echo "       An unstamped 'ncz-os-<arch>-<date>-.img' is not a valid artifact." >&2
        exit 3
    fi
fi
# Final guard -- this should be unreachable, but a defense-in-depth
# refuse-to-ship-empty-sha guard here means a regression in the
# caller-supplied path ALSO can't slip an empty sha past us.
case "$BUILD_VERSION" in
    *-) echo "FATAL: BUILD_VERSION ends in '-' (empty sha component): $BUILD_VERSION" >&2
         echo "       an unstamped artifact is not a valid artifact." >&2
         exit 3 ;;
esac
echo "[build-installer-image] BUILD_VERSION=$BUILD_VERSION"
CACHE_ROOT=${CACHE_ROOT:-$ROOT/build/iso-cache/v1}
export TMPDIR=${TMPDIR:-$HOME/build-tmp}
mkdir -p "$TMPDIR" "$WORK_DIR" "$(dirname "$OUTPUT")"

run_capture() { local log=$1; shift; "$@" 2>&1 | tee "$log"; }

echo "[1/6] importing $ARCH substrate"
run_capture "$WORK_DIR/import.log" python3 "$ROOT/build/iso/import-substrate.py" \
  --iso "$SUBSTRATE_ISO" --iso-url "$SUBSTRATE_URL" --arch "$ARCH"
SUBSTRATE_NODE=$(sed -n -e 's/^node_dir: //p' -e 's/^node exists: //p' \
  "$WORK_DIR/import.log" | tail -1)
[ -d "$SUBSTRATE_NODE/extract/d-i" ] || { echo "FATAL: imported substrate has no extract/d-i" >&2; exit 1; }

# Kernel default policy gate (design rule 2026-09-30). Refuses to
# build an image whose payload would install 7.3-rc5 as the default kernel
# on Sky1-class hardware, or whose amd64 payload carries an edge kernel at
# all. The verifier is the single source of truth for "what kernel will
# this image install by default" -- every earlier gate (build-kernel-debs.sh
# revision floor, apt pin check) operates on a .deb whose KVER the build
# itself produced, so a misdirected mainline symlink slipped past all of
# them (real, shipped image 2026-09-29: KVER_NEXT=7.3.0-rc5-sky1-ncz).
# See build/verify-kernel-default-policy.sh and
# the 2026-09-30 kernel-default-policy incident.
if [ ! -x "$ROOT/build/verify-kernel-default-policy.sh" ]; then
    echo "FATAL: $ROOT/build/verify-kernel-default-policy.sh is missing or not executable" >&2
    exit 1
fi
if ! "$ROOT/build/verify-kernel-default-policy.sh" --root "$ROOT" --arch "$ARCH"; then
    echo "FATAL: kernel default policy check failed -- refusing to build $ARCH image" >&2
    echo "       (policy 2026-10-05: the unified 7.3 kernel must be the default on every arch)" >&2
    exit 1
fi

echo "[2/6] staging architecture-matched squashfs payload"
run_capture "$WORK_DIR/payload.log" python3 "$ROOT/build/iso/stage-ncz-payload.py" --arch "$ARCH"
PAYLOAD_NODE=$(sed -n -e 's/^node_dir: //p' -e 's/^node exists: //p' \
  -e 's/^OK: staged payload at //p' "$WORK_DIR/payload.log" | tail -1)
[ -d "$PAYLOAD_NODE" ] || { echo "FATAL: payload node not reported" >&2; exit 1; }

# shellcheck source=../release.conf
. "$ROOT/release.conf"
# M9 step 2 (NG-NC-02): the d-i Packages.xz index and the debootstrap-udeb
# come ONLY from the pinned snapshot (NCZ_BASE_MIRROR_SNAPSHOT) and every
# byte is sha256-checked via ncz_fetch_pinned_file (NG-NC-01). The old code
# curled both from live forky, so stage 70 could install a different udeb
# than the snapshot the provenance gate describes.
# shellcheck source=lib/installer-network-inputs.sh
. "$ROOT/build/lib/installer-network-inputs.sh"
[ -n "${NCZ_BASE_MIRROR_SNAPSHOT:-}" ] || { echo "FATAL: NCZ_BASE_MIRROR_SNAPSHOT is unset in release.conf -- refusing to fetch installer inputs from an unpinned mirror" >&2; exit 1; }
echo "[3/6] patching debootstrap installer stub (pinned inputs from snapshot $NCZ_BASE_MIRROR_SNAPSHOT)"
UDEB_ARGS=()
if [ ! -d "$SUBSTRATE_NODE/extract/pool" ]; then
  DEBOOTSTRAP_UDEB=${DEBOOTSTRAP_UDEB:-$(find "$ROOT/build/iso-cache/v1/nodes/$ARCH/substrate" \
    -path '*/extract/pool/*' -type f -name 'debootstrap-udeb_*_all.udeb' | head -1)}
  if [ ! -f "${DEBOOTSTRAP_UDEB:-}" ]; then
    echo "    no cached debootstrap udeb; fetching the pinned snapshot inputs"
    NCZ_INSTALLER_INPUTS_DIR="$WORK_DIR/pinned-installer-inputs"
    if ! ncz_installer_fetch_inputs "$ARCH" \
        "$NCZ_INSTALLER_INPUTS_DIR" \
        "${NCZ_FETCH_CACHE_DIR:-${XDG_CACHE_HOME:-$HOME/.cache}/ncz-fetch-pinned}"; then
      echo "FATAL: stage 70 cannot fetch the pinned installer inputs for $ARCH" >&2
      echo "       re-pin manifests/network-inputs.tsv from the snapshot Packages.xz" >&2
      echo "       (snapshot.debian.org/archive/debian/$NCZ_BASE_MIRROR_SNAPSHOT/)" >&2
      exit 1
    fi
    UDEB_INDEX="$NCZ_INSTALLER_INPUTS_DIR/Packages-$ARCH.xz"
    [ -f "$UDEB_INDEX" ] || { echo "FATAL: pinned d-i index $UDEB_INDEX missing after a successful fetch" >&2; exit 1; }
    # Consume the complete index instead of exiting awk on the first match.
    # With pipefail enabled, an early awk exit closes the pipe while xz is
    # still writing, so xz receives SIGPIPE and the whole substitution exits
    # 141 even though the requested Filename was found successfully.
    UDEB_REL=$(xz -dc "$UDEB_INDEX" | awk '
      $1 == "Package:" { pkg=$2 }
      !found && pkg == "debootstrap-udeb" && $1 == "Filename:" {
        print $2
        found=1
      }
    ')
    [ -n "$UDEB_REL" ] || { echo "FATAL: debootstrap-udeb absent from the pinned snapshot installer index" >&2; exit 1; }
    DEBOOTSTRAP_UDEB="$NCZ_INSTALLER_INPUTS_DIR/$(basename "$UDEB_REL")"
    [ -f "$DEBOOTSTRAP_UDEB" ] || { echo "FATAL: pinned $UDEB_REL was verified but is not staged at $DEBOOTSTRAP_UDEB" >&2; exit 1; }
  fi
  UDEB_ARGS+=(--source-udeb "$DEBOOTSTRAP_UDEB")
fi
python3 "$ROOT/build/iso/patch-debootstrap-stub.py" \
  --substrate-node-dir "$SUBSTRATE_NODE" --arch "$ARCH" "${UDEB_ARGS[@]}" \
  --report "$WORK_DIR/debootstrap-receipt.json"
PATCHED_UDEB=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["staged_udeb_path"])' "$WORK_DIR/debootstrap-receipt.json")

echo "[4/6] preparing architecture kernel/initrd"
# d-i ships no non-free firmware. Two independent sources feed the initrd:
#
#   1. Apple T2 Broadcom blobs (brcmfmac4355c1/4364b2/4364b3/4377b3). These
#      exist ONLY in our macOS-extracted tarball. There is no .deb for them:
#      firmware-brcm80211 carries 0 of those board variants (its 113 brcm/
#      files are all upstream boards), so they cannot be named in
#      manifests/net-firmware.tsv -- that table's rows resolve `package` to a
#      binary package in the offline mirror. patch-initrd-firmware.py is the
#      script that injects them, and until now nothing called it, so T2 Macs
#      booted the installer with a brcmfmac that could not associate.
#   2. The NIC/Bluetooth blobs named in manifests/net-firmware.tsv
#      (rtl_nic/*, MT79xx BT), taken from the offline mirror the medium
#      carries. Without them every Realtek NIC runs the installer unpatched
#      and the MT7922 BT reset loop floods the ring buffer.
#
# T2 goes FIRST because patch-initrd-t2-kernel.py consumes a base initrd and
# prints the patched one; feeding it the firmware-patched initrd chains the
# two rather than dropping one of them.
BASE_INITRD="$SUBSTRATE_NODE/extract/d-i/initrd.gz"
if [ "$ARCH" = amd64 ]; then
  T2_FW_TAR="$ROOT/assets/firmware/apple-t2/apple-t2-firmware-sonoma14.tar.xz"
  [ -f "$T2_FW_TAR" ] || { echo "FATAL: $T2_FW_TAR missing; the installer initrd needs the T2 Broadcom blobs" >&2; exit 1; }
  T2_FW_INITRD=$(python3 "$ROOT/build/iso/patch-initrd-firmware.py" \
      --substrate-node-dir "$SUBSTRATE_NODE" --arch "$ARCH") \
      || { echo "FATAL: T2 firmware injection failed" >&2; exit 1; }
  [ -f "$T2_FW_INITRD" ] || { echo "FATAL: T2 firmware injection produced no initrd" >&2; exit 1; }
  echo "  T2 Broadcom firmware injected -> $T2_FW_INITRD"
  BASE_INITRD="$T2_FW_INITRD"
fi
INITRD_ARGS=(--base-initrd "$BASE_INITRD" --arch "$ARCH")
FW_SUITE=$(sed -n 's/^NCZ_BASE_CODENAME=//p' "$ROOT/release.conf" | tr -d "\"' " | head -1)
FW_POOL="$ROOT/build/${FW_SUITE:-forky}-mirror/pool"
[ -d "$FW_POOL" ] || { echo "FATAL: offline mirror pool $FW_POOL missing (run make offline-mirror); the installer initrd needs its firmware-*.deb" >&2; exit 1; }
INITRD_ARGS+=(--firmware-pool "$FW_POOL" --net-firmware-table "$ROOT/manifests/net-firmware.tsv")
# Arch-scoped firmware BOM: the initrd stages only net-firmware rows whose
# package the target arch ships. arm64 uses manifests/firmware-arm64.pkgs
# (drops the amd64-only i915 row); amd64 falls through to the script default
# (manifests/firmware.pkgs).
if [ -f "$ROOT/manifests/firmware-$ARCH.pkgs" ]; then
  INITRD_ARGS+=(--firmware-bom "$ROOT/manifests/firmware-$ARCH.pkgs")
fi
# --- Sky1 installer kernel inputs: contract-driven (two kernel lines) ------
# The installer boots INSTALLER_LINE on EVERY image and flavour (operator
# rule). The KVER comes only from the contract; a staged asset directory is
# usable only when its KVER sidecar matches that exact KVER. Resolution order:
#   1. NCZ_SKY1_INSTALLER_KERNEL_DIR (explicit operator/test override — still
#      KVER-verified, it cannot skip the contract)
#   2. assets/kernel/sky1-installer/   (dedicated installer pointer)
#   3. assets/kernel/sky1-<line>/      (per-line pointer, line = INSTALLER_LINE)
#   4. assets/kernel/<line>/           (the line link build/link-kernel-mainline.sh
#                                       makes: stable; next is the mainline link)
#   5. assets/kernel/mainline/         (legacy pointer, only if KVER matches)
#   6. assets/kernel/r*-<KVER>-*/      (dated build dirs, KVER-verified)
ncz_sky1_installer_assets() { # KVER -> prints the asset dir; 1 when none match
    local kver="$1" d g line
    local -a candidates=()
    line=$(ncz_kl_get INSTALLER_LINE) || return 1
    if [ -n "${NCZ_SKY1_INSTALLER_KERNEL_DIR:-}" ]; then
        candidates+=("$NCZ_SKY1_INSTALLER_KERNEL_DIR")
    fi
    candidates+=("$ROOT/assets/kernel/sky1-installer"
                 "$ROOT/assets/kernel/sky1-$line"
                 "$ROOT/assets/kernel/$line"
                 "$ROOT/assets/kernel/mainline")
    # Dated build dirs for this exact KVER, newest revision/date first
    # (reverse version sort) so the choice is deterministic when several
    # stagings of the same KVER exist. A non-matching glob stays literal and
    # is dropped by the -d test.
    while IFS= read -r g; do
        [ -d "$g" ] && candidates+=("$g")
    done < <(printf '%s\n' "$ROOT"/assets/kernel/r*-"$kver"-*/ | LC_ALL=C sort -rV)
    for d in "${candidates[@]}"; do
        [ -f "$d/KVER" ] || continue
        [ "$(tr -d '[:space:]' < "$d/KVER")" = "$kver" ] || continue
        [ -f "$d/Image-cixmini.bin" ] && [ -f "$d/modules-cixmini.tgz" ] || continue
        printf '%s\n' "$d"
        return 0
    done
    return 1
}
ncz_sky1_modules_kvers() { # modules tarball -> unique lib/modules/<kver> names
    tar -tzf "$1" | sed 's#^\./##' \
        | awk -F/ '$1=="lib" && $2=="modules" && $3!="" {print $3}' | sort -u
}
if [ "$ARCH" = arm64 ]; then
  SKY1_INSTALLER_KVER=$(ncz_kl_installer_kver arm64) || { echo "FATAL: contract has no arm64 INSTALLER_LINE kernel" >&2; exit 1; }
  SKY1_KERNEL_DIR=$(ncz_sky1_installer_assets "$SKY1_INSTALLER_KVER") || {
    echo "FATAL: no staged Sky1 kernel assets for installer kernel $SKY1_INSTALLER_KVER (INSTALLER_LINE=$(ncz_kl_get INSTALLER_LINE))" >&2
    echo "       expected a KVER-verified directory under assets/kernel/ (sky1-installer, sky1-<line>, <line>, mainline or r*-<KVER>-*)" >&2
    exit 1; }
  # The modules tarball must carry exactly the installer KVER: the patcher
  # derives the initrd's module tree from it, and a mismatch would ship an
  # initrd whose modules do not match the kernel d-i boots.
  _sky1_mod_kvers=$(ncz_sky1_modules_kvers "$SKY1_KERNEL_DIR/modules-cixmini.tgz")
  [ "$_sky1_mod_kvers" = "$SKY1_INSTALLER_KVER" ] || {
    echo "FATAL: $SKY1_KERNEL_DIR/modules-cixmini.tgz carries '$_sky1_mod_kvers', contract installer kernel is $SKY1_INSTALLER_KVER" >&2
    exit 1; }
  INITRD_ARGS+=(--kernel-image "$SKY1_KERNEL_DIR/Image-cixmini.bin"
                --modules-tar "$SKY1_KERNEL_DIR/modules-cixmini.tgz")
  echo "  Sky1 installer kernel: $SKY1_INSTALLER_KVER (INSTALLER_LINE) from $SKY1_KERNEL_DIR"
else
  KERNEL_DEB=${KERNEL_DEB:-$(find "$ROOT/assets/kernel/amd64-stable" -maxdepth 1 -type f -name 'linux-image-*.deb' | sort -V | tail -1)}
  [ -f "$KERNEL_DEB" ] || { echo "FATAL: set KERNEL_DEB to the amd64 installer kernel package" >&2; exit 1; }
  INITRD_ARGS+=(--kernel-deb "$KERNEL_DEB")
fi
run_capture "$WORK_DIR/initrd.log" python3 "$ROOT/build/iso/patch-initrd-t2-kernel.py" "${INITRD_ARGS[@]}"
LINUX=$(tail -2 "$WORK_DIR/initrd.log" | head -1)
INITRD=$(tail -1 "$WORK_DIR/initrd.log")
[ -f "$LINUX" ] && [ -f "$INITRD" ] || { echo "FATAL: kernel patcher outputs not found" >&2; exit 1; }

# --- regression gate: the Sky1 INSTALLER kernel must be INSTALLER_LINE ------
# build-refind-esp.py writes $LINUX as /linux on the installer ESP: that file
# IS the kernel d-i boots. patch-initrd-t2-kernel.py patches only the INITRD;
# the kernel output is a byte copy of the selected input
# (shutil.copy2(vmlinuz_src, out_linux), vmlinuz_src = --kernel-image on the
# arm64 path). Assert that byte identity with the KVER-verified staged Image
# selected above — a stale pointer can never slip a different kernel onto the
# ESP, and any future patcher change that alters the kernel trips this gate.
if [ "$ARCH" = arm64 ]; then
  _sky1_want=$(sha256sum "$SKY1_KERNEL_DIR/Image-cixmini.bin" | awk '{print $1}')
  _sky1_got=$(sha256sum "$LINUX" | awk '{print $1}')
  [ "$_sky1_got" = "$_sky1_want" ] || {
    echo "FATAL: installer kernel $LINUX sha256=$_sky1_got != staged INSTALLER_LINE image $_sky1_want ($SKY1_INSTALLER_KVER)" >&2
    exit 1; }
  echo "  installer kernel $LINUX is the INSTALLER_LINE image ($SKY1_INSTALLER_KVER): $_sky1_want"
fi

# --- regression gate: the INSTALLER kernel must be the pinned r2 build -------
# patch-initrd-t2-kernel.py extracts boot/vmlinuz-<kver> from the staged
# assets/kernel/amd64-stable .deb and build-refind-esp.py writes it as /linux
# on the ESP: that file IS the kernel d-i boots, and it is the SAME kernel the
# installed system receives. Under the unified 7.3 policy the amd64 installer
# MUST boot the boot-GPU-fixed r2 build (patch 2010); a stale r1 kernel would
# silently reintroduce the Macmini5,1 i915 EPROBE_DEFER bug (no /dev/dri, no
# greetd, no error) and every KVER-keyed check would still pass because the
# r1/r2 kernel RELEASE strings are identical. Assert the binary we are about to
# ship is byte-for-byte the pinned r2 vmlinuz whose manifest records the 2010
# fix (the same pin verify-kernel-default-policy.sh Check 6b enforces).
if [ "$ARCH" = amd64 ]; then
  _amman="$ROOT/assets/kernel/amd64-stable-manifest.json"
  [ -f "$_amman" ] || { echo "FATAL: $_amman missing; cannot assert the installer kernel is the pinned boot-GPU-fixed r2 build" >&2; exit 1; }
  _want_vmlinuz=$(python3 -c 'import json,sys;print(json.load(open(sys.argv[1]))["identity"]["vmlinuz_sha256"])' "$_amman")
  _cyclops=$(python3 -c 'import json,sys;print(json.load(open(sys.argv[1]))["required_source"]["t2_cyclops_patch"])' "$_amman")
  case "$_cyclops" in
    *2010-vga-switcheroo-keep-boot-gpu-guard-on-non-t2-apple.patch) : ;;
    *) echo "FATAL: amd64-stable-manifest t2_cyclops_patch='$_cyclops' is not the 2010 boot-GPU fix" >&2; exit 1 ;;
  esac
  _got_vmlinuz=$(sha256sum "$LINUX" | awk '{print $1}')
  [ "$_got_vmlinuz" = "$_want_vmlinuz" ] || {
    echo "FATAL: installer kernel $LINUX sha256=$_got_vmlinuz != pinned r2 vmlinuz $_want_vmlinuz" >&2
    echo "       (the installer would boot a kernel WITHOUT the 2010 boot-GPU fix)" >&2
    exit 1; }
  echo "  installer kernel $LINUX is the pinned r2 vmlinuz (2010 boot-GPU fix): $_want_vmlinuz"
fi

echo "[5/6] building rEFInd ESP"
rm -rf "$WORK_DIR/esp"
# ESP size floor: the desktop installer keeps the historical 256 MiB floor so
# its image stays byte-identical to what this script produced before the
# Magnetar work. The server variant opts into content sizing (--size-mib 0),
# which is where the ~200 MiB saving comes from; build/iso/build-refind-esp.py
# still grows the image past its floor when the kernel+initrd need the room,
# so the 2026-09-26 "Disk full" regression cannot return either way.
case "${NCZ_VARIANT:-desktop}" in
  server) ESP_SIZE_MIB=0 ;;
  desktop|converged) ESP_SIZE_MIB=256 ;;
  *) echo "FATAL: NCZ_VARIANT must be desktop, server or converged, got '${NCZ_VARIANT}'" >&2; exit 2 ;;
esac
echo "  ESP size floor: ${ESP_SIZE_MIB} MiB (NCZ_VARIANT=${NCZ_VARIANT:-desktop})"
python3 "$ROOT/build/iso/build-refind-esp.py" --arch "$ARCH" \
  --out-dir "$WORK_DIR/esp" --size-mib "$ESP_SIZE_MIB" \
  --d-i-kernel "$LINUX" --d-i-initrd "$INITRD" \
  --build-id "$BUILD_VERSION"

echo "[6/6] writing and independently verifying raw GPT image"
python3 "$ROOT/build/iso/write-usb-image.py" --arch "$ARCH" \
  "${PROFILE_ARGS[@]}" \
  --esp-img "$WORK_DIR/esp/esp.img" --ncz-payload-dir "$PAYLOAD_NODE" \
  --installer-pool "$SUBSTRATE_NODE/extract/pool" \
  --patched-udeb "$PATCHED_UDEB" --build-version "$BUILD_VERSION" \
  --di-initrd "$INITRD" --compress "${NCZ_IMAGE_COMPRESS:-none}" \
  --out "$OUTPUT" --work-dir "$WORK_DIR/writer"
sha256sum "$OUTPUT" > "$OUTPUT.sha256"
echo "OK: $OUTPUT"
