#!/bin/bash
# Exercise the shared Apple T2 detector and reject the retired PCIe option.
set -uo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
REPO="$(cd "$HERE/.." && pwd)"
HELPER="$REPO/assets/refind/ncz-t2-detect.sh"
SRC="$REPO/packaging/ncz-boot-refresh/refresh"
[ -f "$HELPER" ] || { echo "EXTRACT FAILED: $HELPER not found"; exit 2; }
[ -f "$SRC" ] || { echo "EXTRACT FAILED: $SRC not found"; exit 2; }

W="$(mktemp -d)"
trap 'rm -rf "$W"' EXIT
PASS=0; FAIL=0
ok()  { echo "  PASS  $1"; PASS=$((PASS+1)); }
nok() { echo "  FAIL  $1"; FAIL=$((FAIL+1)); }
eq()  { if [ "$2" = "$3" ]; then ok "$1 ($2)"; else nok "$1: got '$2' want '$3'"; fi; }

TOKEN="pcie_ports=compat"   # removed 2026-10-06; must never come back

mkdmi() { # mkdmi <name> <vendor> <product>
    mkdir -p "$W/dmi/$1"
    printf '%s\n' "$2" > "$W/dmi/$1/sys_vendor"
    printf '%s\n' "$3" > "$W/dmi/$1/product_name"
}
detect() { # detect <dmi-root> -> yes|no
    ( export NCZ_DMI_ROOT="$1"
      # shellcheck source=/dev/null
      . "$HELPER"
      if ncz_is_t2_hardware; then printf 'yes'; else printf 'no'; fi )
}

echo "=== DMI detection: known T2 models ==="
mkdmi mbp16   "Apple Inc." "MacBookPro16,1"
mkdmi mbp15   "Apple Inc." "MacBookPro15,4"
mkdmi mba8    "Apple Inc." "MacBookAir8,2"
mkdmi mba9    "Apple Inc." "MacBookAir9,1"
mkdmi imac19  "Apple Inc." "iMac19,1"
mkdmi imac20  "Apple Inc." "iMac20,2"
mkdmi imacpro "Apple Inc." "iMacPro1,1"
mkdmi mini    "Apple Inc." "Macmini8,1"
mkdmi macpro  "Apple Inc." "MacPro7,1"
eq "MacBookPro16,1"      "$(detect "$W/dmi/mbp16")"   "yes"
eq "MacBookPro15,4"      "$(detect "$W/dmi/mbp15")"   "yes"
eq "MacBookAir8,2"       "$(detect "$W/dmi/mba8")"    "yes"
eq "MacBookAir9,1"       "$(detect "$W/dmi/mba9")"    "yes"
eq "iMac19,1"            "$(detect "$W/dmi/imac19")"  "yes"
eq "iMac20,2"            "$(detect "$W/dmi/imac20")"  "yes"
eq "iMacPro1,1"          "$(detect "$W/dmi/imacpro")" "yes"
eq "Macmini8,1"          "$(detect "$W/dmi/mini")"    "yes"
eq "MacPro7,1"           "$(detect "$W/dmi/macpro")"  "yes"

echo "=== DMI detection: everything else fails closed ==="
mkdmi mbp11  "Apple Inc." "MacBookPro11,1"                 # pre-T2 Intel Mac
mkdmi asus   "ASUSTeK COMPUTER INC." "PRIME Z390-A"        # generic desktop
mkdmi qemu   "QEMU" "Standard PC (Q35 + ICH9, 2009)"       # VM
mkdmi unlist "Apple Inc." "MacBookPro14,3"                 # Apple, not T2
mkdir -p "$W/dmi/missing"                                  # no DMI files at all
mkdir -p "$W/dmi/emptyprod"                                # vendor but empty product
printf '%s\n' "Apple Inc." > "$W/dmi/emptyprod/sys_vendor"
: > "$W/dmi/emptyprod/product_name"
eq "MacBookPro11,1 (pre-T2)" "$(detect "$W/dmi/mbp11")"     "no"
eq "ASUS desktop"            "$(detect "$W/dmi/asus")"      "no"
eq "QEMU/KVM VM"             "$(detect "$W/dmi/qemu")"      "no"
eq "Apple unlisted model"    "$(detect "$W/dmi/unlist")"    "no"
eq "missing DMI files"       "$(detect "$W/dmi/missing")"   "no"
eq "empty product_name"      "$(detect "$W/dmi/emptyprod")" "no"

echo "=== advisory PCI bridge probe accepts either sysfs form ==="
# Advisory only (never a gate), but proven: Linux sysfs reports "0x106b", so
# the probe strips an optional 0x prefix.
mkpci() { local r="$W/pci/$1/0000:00:00.0"; mkdir -p "$r"; printf '%s\n' "$2" > "$r/vendor"; printf '%s\n' "$3" > "$r/device"; }
pci() { ( export NCZ_PCI_DEVICES_ROOT="$1"
          # shellcheck source=/dev/null
          . "$HELPER"
          if ncz_t2_pci_bridge_present; then printf 'yes'; else printf 'no'; fi ); }
mkpci bridge "0x106b" "0x1801"
mkpci nhi    "0x106b" "0x2005"
mkpci bare   "106b"   "1801"
mkpci other  "0x8086" "0x1234"
mkdir -p "$W/pci/empty"
eq "T2 bridge (0x form)"    "$(pci "$W/pci/bridge")" "yes"
eq "T2 NHI (0x form)"       "$(pci "$W/pci/nhi")"    "yes"
eq "T2 bridge (bare form)"  "$(pci "$W/pci/bare")"   "yes"
eq "other vendor -> no"     "$(pci "$W/pci/other")"  "no"
eq "empty tree -> no"       "$(pci "$W/pci/empty")"  "no"

echo "=== pcie_ports=compat stays removed (2026-10-06) ==="
for f in "$SRC" "$REPO/build/iso/build-refind-esp.py" \
         "$REPO/preseed/late.sh" "$REPO/preseed/preseed.cfg"; do
    [ -f "$f" ] || continue
    eq "no live $TOKEN in ${f#"$REPO"/}" \
       "$(grep -nE "^[^#]*$TOKEN" "$f" | wc -l | tr -d ' ')" "0"
done

echo
echo "=== amd64 T2 detect test: PASS=$PASS FAIL=$FAIL ==="
[ "$FAIL" -eq 0 ] || exit 1
