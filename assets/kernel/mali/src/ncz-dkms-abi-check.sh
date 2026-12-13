#!/bin/sh
# ncz-dkms-abi-check.sh <kver> <built-module-dir> <module>...
#
# Last step of the cix-gpu-kmd DKMS build (dkms.conf MAKE[0]): accept the
# modules make just built only when each one carries the struct module of the
# kernel it was built for. A non-zero exit fails the build, so dkms never marks
# the package "built" for that kernel and never installs it, with or without
# --force: the kernel package's prebuilt modules in <kver>/updates/ stay in
# place and stay the ones that load.
#
# Why this lives in the package: the kernel packages ship prebuilt Mali modules
# in <kver>/updates/ built from the same source at the same version, so dkms
# only installs over them through the version override this package ships
# (/usr/share/dkms/modules_to_force_install/cix-gpu-kmd). That override, the
# NCZ linux-headers postinst (dkms install --force) and post-install/82 all
# replace the prebuilt modules; this check is what keeps a DKMS build with the
# wrong struct module from replacing them. 2026-10-26 (O6N r292): a header tree
# whose Kconfig had drifted gave struct module 0x4c0 against the kernel's
# 0x500 and the kernel refused the module at load ("section size must match
# the kernel's built struct module size"), leaving no GPU driver.
#
# Reference: the first in-tree module of the kernel (same rule as
# post-install/82-mali-gpu.sh). Without one (the kernel image is not unpacked,
# or no readelf), the build is refused when prebuilt modules are present, so
# they stay, and accepted when none are, so a kernel without prebuilt Mali
# modules still gets its driver from DKMS as before.
#
# NCZ_MODULES_ROOT overrides /lib/modules (tests).
set -u
KVER=${1:?kernel version}
DIR=${2:?built module dir}
shift 2
ROOT=${NCZ_MODULES_ROOT:-/lib/modules}
TAG="ncz-dkms-abi-check[$KVER]"

this_module_size() {  # <file.ko[.xz|.zst|.gz]>
    _f=$1; _t=""
    case "$_f" in
        *.ko) ;;
        *.ko.xz|*.ko.zst|*.ko.gz)
            _t=$(mktemp) || return 0
            case "$_f" in
                *.xz) xz -dc "$_f" >"$_t" 2>/dev/null ;;
                *.zst) zstd -dcq "$_f" >"$_t" 2>/dev/null ;;
                *.gz) gzip -dc "$_f" >"$_t" 2>/dev/null ;;
            esac
            _f=$_t ;;
        *) return 0 ;;
    esac
    readelf -S -W "$_f" 2>/dev/null \
        | sed -n 's/.*\.gnu\.linkonce\.this_module[[:space:]]*PROGBITS[[:space:]]*[0-9a-f]*[[:space:]]*[0-9a-f]*[[:space:]]*\([0-9a-f]*\).*/\1/p' \
        | head -n 1
    [ -z "$_t" ] || rm -f "$_t"
}

REF=$(find "$ROOT/$KVER/kernel" -type f \( -name '*.ko' -o -name '*.ko.xz' -o -name '*.ko.zst' -o -name '*.ko.gz' \) 2>/dev/null \
    | LC_ALL=C sort | head -n 1)
REF_TM=""
[ -z "$REF" ] || REF_TM=$(this_module_size "$REF")

if [ -z "$REF_TM" ]; then
    prebuilt=""
    for m in "$@"; do
        for f in "$ROOT/$KVER/updates/$m.ko" "$ROOT/$KVER/updates/$m.ko.xz" "$ROOT/$KVER/updates/$m.ko.zst" "$ROOT/$KVER/updates/$m.ko.gz"; do
            [ -e "$f" ] && prebuilt="$prebuilt ${f##*/}"
        done
    done
    if [ -n "$prebuilt" ]; then
        echo "$TAG: REFUSE: no in-tree module (or no readelf) to check struct module against;" \
             "keeping the kernel package's prebuilt modules:$prebuilt" >&2
        exit 1
    fi
    echo "$TAG: no in-tree reference module and no prebuilt modules; accepting the build unchecked"
    exit 0
fi

rc=0
for m in "$@"; do
    tm=$(this_module_size "$DIR/$m.ko")
    if [ "$tm" = "$REF_TM" ]; then
        echo "$TAG: $m this_module $tm = kernel $REF_TM"
    else
        echo "$TAG: REFUSE $m: this_module '${tm:-unreadable}' != kernel '$REF_TM' ($REF);" \
             "the kernel would refuse it at load, keeping the prebuilt modules" >&2
        rc=1
    fi
done
exit "$rc"
