#!/bin/bash
# 79-dkms-prep.sh — make the shipped kernel headers usable for DKMS.
#
# Design rule: all CIX accelerator drivers ship out-of-tree via DKMS.
# That is impossible on a stock install, because the kernel-headers tree we ship
# is a Yocto BUILD-HOST artifact, not a target-usable one. Four separate defects,
# each of which alone makes every DKMS build fail. All four were found the hard
# way on an O6N test board against 7.2.0-rc6-sky1-ncz:
#
#   1. HOST TOOLS ARE FOREIGN BINARIES.
#      scripts/basic/fixdep and scripts/mod/modpost are ELF aarch64 but linked
#      against Yocto's uninative loader:
#          interpreter /ybuild/tmp/sysroots-uninative/aarch64-linux/lib/ld-linux-aarch64.so.1
#      That path does not exist here, so execve fails and the kernel build
#      reports "/bin/sh: 1: .../fixdep: not found" for a file that is plainly
#      present. Rebuild them natively.
#
#   2. THE LOCALVERSION SUFFIX IS NOT IN THE SHIPPED CONFIG.
#      Yocto passes KERNEL_LOCALVERSION="-sky1-ncz" out-of-band, so the shipped
#      .config carries CONFIG_LOCALVERSION="" and there is no localversion* file.
#      Anything that regenerates the release string on target therefore produces
#      "7.2.0-rc6" instead of "7.2.0-rc6-sky1-ncz", every DKMS module is stamped
#      with that vermagic, and NONE of them load. Same class of bug as the rc5
#      hardcode in cix-gpu-kmd_1.0.bb, one layer further down: the release string
#      must be derivable from the shipped artifacts, never re-guessed.
#      Fix: write a localversion-* file, which kbuild appends verbatim.
#
#   3. GENERATED SOURCES ARE MISSING.
#      scripts/selinux/mdp needs security/selinux/include/classmap.h, which the
#      headers package does not ship, and it aborts the whole `scripts` target
#      before modpost is reached. mdp is a policy-authoring tool irrelevant to
#      building modules, so neutralise its subdir for the duration of the build
#      rather than vendor generated headers we would then have to keep in sync.
#
#   4. NO TOOLCHAIN.
#      A stock install has no dkms, gcc, make, flex, bison, bc, libelf, or the
#      aarch64-linux-gnu-gcc driver that the Mali DKMS makefile invokes.
#
# This script is idempotent and never fatal: a failure here costs DKMS rebuilds
# on future kernel upgrades, but the prebuilt overlays in assets/kernel/ still
# carry the boot, so it must not take an install down with it.
# NCZ-PLATFORM-GUARD: sky1-arm64 only (docs/PLATFORM-SPLIT-DESIGN.md). Arch order matches
# run-all.sh: NCZ_TARGET_ARCH, then the late.sh BUILD_ARCH stamp, then dpkg. An
# undetectable arch does NOT skip (legacy behavior).
_ncz_pg_arch="${NCZ_TARGET_ARCH:-}"
[ -n "$_ncz_pg_arch" ] || _ncz_pg_arch=$(cat /usr/local/lib/cix-installer/BUILD_ARCH 2>/dev/null | tr -d '[:space:]')
[ -n "$_ncz_pg_arch" ] || _ncz_pg_arch=$(dpkg --print-architecture 2>/dev/null || true)
case "$_ncz_pg_arch" in
    arm64|aarch64|"") ;;
    *) echo "[${0##*/}] platform guard: arch=$_ncz_pg_arch is not sky1-arm64; skipping"; exit 0 ;;
esac
unset _ncz_pg_arch
set -uo pipefail

echo "[79] preparing kernel headers for DKMS"
SCRIPT_DIR="$(cd "$(dirname "$(readlink -f "$0")")" && pwd)"
if [ -z "${NCZ_SKY1_SINGLE_KVER:-}" ]; then
    KL_LIB="${NCZ_KERNEL_LINES_LIB:-}"
    [ -n "$KL_LIB" ] || KL_LIB="$SCRIPT_DIR/lib/kernel-lines.sh"
    [ -r "$KL_LIB" ] || KL_LIB="$SCRIPT_DIR/../build/lib/kernel-lines.sh"
    [ -r "$KL_LIB" ] || KL_LIB=/usr/local/lib/cix-installer/build/lib/kernel-lines.sh
    [ -r "$KL_LIB" ] || KL_LIB=/usr/local/lib/cix-installer/lib/kernel-lines.sh
    [ -r "$KL_LIB" ] || { echo "[79] ERROR: kernel-lines helper is missing" >&2; exit 1; }
    # shellcheck source=../build/lib/kernel-lines.sh
    . "$KL_LIB"
    _all_kvers="$(ncz_kl_all_kvers arm64)" || { echo "[79] ERROR: cannot resolve both Sky1 KVERs" >&2; exit 1; }
    # Prepare EVERY contract kernel and report all failures at the end: stopping at the first
    # failing kernel left the other kernel's DKMS modules unbuilt (cix-gpu-kmd stayed `added` for
    # 7.4.0-rc4 after 7.3.5 failed, and ncz-boot-refresh then refused the bootloader).
    _failed=""
    for _kv in $_all_kvers; do
        if [ ! -d "${NCZ_LIB_MODULES:-/lib/modules}/$_kv/build" ]; then
            echo "[79] ERROR: required headers tree missing for $_kv" >&2
            _failed="$_failed $_kv(no-headers)"
            continue
        fi
        NCZ_SKY1_SINGLE_KVER="$_kv" "${NCZ_DKMS_PREP_SINGLE:-$(readlink -f "$0")}" || {
            echo "[79] ERROR: DKMS preparation failed for $_kv; continuing with the remaining kernel(s)" >&2
            _failed="$_failed $_kv"
        }
    done
    if [ -n "$_failed" ]; then
        echo "[79] ERROR: DKMS preparation failed for:$_failed" >&2
        exit 1
    fi
    exit 0
fi

# --- resolve the exact kernel this invocation prepares ----------------------
KVER="${NCZ_SKY1_SINGLE_KVER:-${KVER_NEXT:-}}"
if [ -z "$KVER" ]; then
    # newest installed kernel that has a build tree
    for d in /lib/modules/*/build; do
        [ -d "$d" ] || continue
        k="${d%/build}"; k="${k#/lib/modules/}"
        KVER="$k"
    done
fi
LIBMOD="${NCZ_LIB_MODULES:-/lib/modules}"
if [ -z "$KVER" ] || [ ! -d "$LIBMOD/$KVER/build" ]; then
    echo "[79] no kernel build tree found — skipping (DKMS will be unavailable)"
    exit 0
fi
B="$LIBMOD/$KVER/build"
echo "[79] target kernel $KVER"

# --- 4. toolchain ------------------------------------------------------------
MISSING=""
for t in dkms gcc aarch64-linux-gnu-gcc make flex bison bc; do
    command -v "$t" >/dev/null 2>&1 || MISSING="$MISSING $t"
done
[ -e /usr/include/libelf.h ] || MISSING="$MISSING libelf"
if [ -n "$MISSING" ]; then
    echo "[79] installing build toolchain:$MISSING"
    DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
        dkms build-essential gcc gcc-aarch64-linux-gnu make flex bison bc \
        libelf-dev libselinux-dev libdw-dev zlib1g-dev \
        >/dev/null 2>&1 \
        && echo "[79] toolchain installed" \
        || echo "[79] WARNING: toolchain install failed — DKMS rebuilds will not work"
fi

# --- 2. localversion ---------------------------------------------------------
# Derive the suffix from KVER itself rather than hardcoding it: KVER is
# "<upstream>-<suffix>", e.g. 7.2.0-rc6-sky1-ncz -> -sky1-ncz. Hardcoding a
# literal here is precisely the bug this whole exercise exists to remove.
# sed -E is portable across GNU and BSD; the \+ form is a GNU-only extension and
# silently matched nothing when this was first written, which made SUFFIX the
# WHOLE version string and would have produced a doubled release like
# "7.2.0-rc67.2.0-rc6-sky1-ncz". Guard the result rather than trust the regex.
BASE=$(printf '%s' "$KVER" | sed -E 's/^([0-9]+\.[0-9]+\.[0-9]+(-rc[0-9]+)?).*$/\1/')
SUFFIX=""
case "$KVER" in
    "$BASE"?*) [ -n "$BASE" ] && SUFFIX="${KVER#"$BASE"}" ;;
esac
case "$SUFFIX" in
    -*) : ;;                       # a real localversion always starts with '-'
    *)  SUFFIX="" ;;
esac
if [ -n "$SUFFIX" ]; then
    if [ ! -e "$B/localversion-ncz" ] || \
       [ "$(cat "$B/localversion-ncz" 2>/dev/null)" != "$SUFFIX" ]; then
        printf '%s\n' "$SUFFIX" > "$B/localversion-ncz"
        echo "[79] wrote localversion-ncz = $SUFFIX"
    else
        echo "[79] localversion-ncz already correct ($SUFFIX)"
    fi
else
    echo "[79] WARNING: could not derive a localversion suffix from $KVER;" \
         "DKMS modules may be built with the wrong vermagic"
fi

# --- 1 + 3. native host tools, with selinux/mdp neutralised ------------------
# Detect an unusable host tool by TRYING TO RUN IT, not by inspecting it with
# file(1). An earlier version gated this on `command -v file`, which meant that
# on a minimal system without file(1) the check silently concluded the tools
# were fine and skipped the rebuild -- leaving every later DKMS build to fail
# with the same baffling "not found" on a binary that exists. Exec is also the
# ground truth here: what matters is whether the loader can start it.
# 126 = found but not executable, 127 = interpreter/file not found.
tool_usable() {
    [ -x "$1" ] || return 1
    "$1" --version </dev/null >/dev/null 2>&1
    case $? in
        126|127) return 1 ;;   # cannot exec: wrong ABI or missing loader
        *)       return 0 ;;   # ran (a usage error is still a successful exec)
    esac
}

# Every host tool a DKMS build runs. genksyms is one of them: a module that
# exports symbols (aipu) runs it for CONFIG_MODVERSIONS, and the shipped r285
# headers carry a genksyms linked against Yocto's uninative loader even when
# fixdep and modpost are already native (r201 arm64 KVM gate: "genksyms: not
# found", no aipu.ko). Checking only fixdep/modpost skipped the rebuild.
HOST_TOOLS="scripts/basic/fixdep scripts/mod/modpost scripts/genksyms/genksyms"
# A gendwarfksyms kernel (Rust with MODVERSIONS) uses that tool instead.
if grep -qx 'CONFIG_GENDWARFKSYMS=y' "$B/.config" 2>/dev/null; then
    HOST_TOOLS="scripts/basic/fixdep scripts/mod/modpost scripts/gendwarfksyms/gendwarfksyms"
fi

need_rebuild=0
for tool in $HOST_TOOLS; do
    tool_usable "$B/$tool" || need_rebuild=1
done

# >>> ncz_prepare_pristine (keep identical in build/build-kernel-debs.sh,
# post-install/79-dkms-prep.sh and post-install/10-our-kernel.sh;
# build/test-headers-prepare-pristine.sh checks that they match)
#
# Rebuild the kernel host tools (fixdep, modpost, genksyms) with
# `make modules_prepare` WITHOUT letting it change the kernel configuration the
# header tree describes. modules_prepare re-runs Kconfig (syncconfig) whenever
# the compiler differs from the one that built the kernel, which on these
# trees is always (OE gcc built the kernel, Debian gcc builds DKMS). Kconfig
# then re-derives every toolchain-dependent symbol for the NEW compiler and
# rewrites .config, include/config/auto.conf and include/generated/autoconf.h.
# Every DKMS module is compiled against that autoconf.h, so a dropped symbol
# changes the module ABI. 2026-10-26 (r292): on a host without pahole,
# CONFIG_PAHOLE_VERSION became 0, CONFIG_DEBUG_INFO_BTF_MODULES disappeared,
# struct module shrank from 0x500 to 0x4c0, and the kernel refused the Mali
# modules built there ("section size must match"). On O6N the same step also
# dropped CONFIG_GCC_PLUGINS and prompted for new symbols on the terminal.
# So: snapshot the Kconfig output, run modules_prepare with stdin closed (a new
# symbol takes its default instead of waiting for an answer on a terminal
# during an apt run), put the snapshot back, and verify it is byte-identical.
#
# tools/bpf/resolve_btfids fails to build here ("linux/kasan-checks.h: No such
# file or directory": the header tree carries no tools/ sources). DKMS does not
# need it: it is only used to add BTF to a module when vmlinux is present, and
# the header tree has no vmlinux, so kbuild prints "Skipping BTF generation"
# and the module loads without BTF. That failure, like the missing
# kernel/bounds.s and asm-offsets sources, is why make runs with -k.
#
# A listed file that make creates (the shipped tree has no
# include/config/auto.conf.cmd) is removed again, so the tree ends as shipped.
#
# Safe under set -e whether or not the caller tests its status.
#
# ncz_prepare_pristine <build-dir> <log>
#   returns 0 when make was clean, make's status when it was not (expected for
#   this trimmed tree; check the tools instead), 3 when the configuration could
#   not be restored (do NOT build modules against that tree).
# Also the generated headers the kernel build shipped (bounds.h, asm-offsets.h,
# timeconst.h are computed from the configuration; compile.h names the
# compiler): the kernel's copies are the right ones, whatever make regenerated.
NCZ_KCONFIG_FILES=".config include/config/auto.conf include/config/auto.conf.cmd include/generated/autoconf.h include/generated/rustc_cfg include/config/kernel.release include/generated/utsrelease.h include/generated/bounds.h include/generated/asm-offsets.h include/generated/timeconst.h include/generated/compile.h"
ncz_prepare_pristine() {
    _np_b=$1; _np_log=$2
    _np_snap=$(mktemp -d) || return 3
    for _np_f in $NCZ_KCONFIG_FILES; do
        [ -f "$_np_b/$_np_f" ] || continue
        mkdir -p "$_np_snap/$(dirname "$_np_f")" && cp -p "$_np_b/$_np_f" "$_np_snap/$_np_f" \
            || { rm -rf "$_np_snap"; return 3; }
    done
    _np_off=$(($({ wc -c <"$_np_log"; } 2>/dev/null || echo 0) + 1))
    _np_rc=0
    make -k -C "$_np_b" -j"$(nproc 2>/dev/null || echo 2)" modules_prepare </dev/null >>"$_np_log" 2>&1 || _np_rc=$?
    # 3 is reserved for "not restored"; GNU make never exits 3, but keep it unambiguous
    if [ "$_np_rc" = 3 ]; then _np_rc=2; fi
    _np_bad=0
    for _np_f in $NCZ_KCONFIG_FILES; do
        if [ ! -f "$_np_snap/$_np_f" ]; then
            [ -e "$_np_b/$_np_f" ] || continue
            echo "ncz_prepare_pristine: Kconfig created $_np_f; removed it (the kernel's tree has none)" >>"$_np_log"
            rm -rf "${_np_b:?}/$_np_f" 2>>"$_np_log"
            if [ -e "$_np_b/$_np_f" ]; then _np_bad=1; fi
            continue
        fi
        if cmp -s "$_np_snap/$_np_f" "$_np_b/$_np_f" 2>/dev/null; then continue; fi
        echo "ncz_prepare_pristine: Kconfig rewrote $_np_f; restored the kernel's copy" >>"$_np_log"
        # a path make turned into a directory: remove it so the copy can land
        if [ -d "$_np_b/$_np_f" ]; then rm -rf "${_np_b:?}/$_np_f"; fi
        cp -p "$_np_snap/$_np_f" "$_np_b/$_np_f" 2>>"$_np_log" || _np_bad=1
        cmp -s "$_np_snap/$_np_f" "$_np_b/$_np_f" 2>/dev/null || _np_bad=1
    done
    rm -rf "$_np_snap"
    if tail -c +"$_np_off" "$_np_log" 2>/dev/null | grep -q 'resolve_btfids'; then
        echo "ncz_prepare_pristine: tools/bpf/resolve_btfids not built (no tools/ sources in the header tree); not needed for DKMS: without vmlinux kbuild skips module BTF" >>"$_np_log"
    fi
    [ "$_np_bad" = 0 ] || return 3
    return "$_np_rc"
}
# <<< ncz_prepare_pristine

if [ "$need_rebuild" = "1" ]; then
    echo "[79] rebuilding kernel host tools natively (shipped ones are Yocto build-host binaries)"
    SEL="$B/scripts/selinux/Makefile"
    SELBAK=""
    # Restore the neutralised Makefile even if we are interrupted: leaving it
    # truncated would quietly break future kernel builds in a way that looks
    # nothing like its cause.
    restore_selinux() {
        [ -n "${SELBAK:-}" ] && [ -f "$SELBAK" ] && cp -a "$SELBAK" "$SEL"
        [ -n "${SELBAK:-}" ] && rm -f "$SELBAK"
        SELBAK=""
    }
    trap 'restore_selinux' EXIT INT TERM
    if [ -f "$SEL" ]; then
        SELBAK="$(mktemp)"; cp -a "$SEL" "$SELBAK"; : > "$SEL"
    fi
    # modules_prepare builds scripts/mod/modpost; it also fails on other
    # generated sources the headers package omits (kernel/time/timeconst.bc)
    # and, with CONFIG_DEBUG_INFO_BTF_MODULES kept (pahole installed), on
    # tools/bpf/resolve_btfids (no tools/ sources: scripts/utilities.mak,
    # linux/kasan-checks.h). Those do not matter for DKMS, but a failing job
    # stops make from starting the rest, and under -j that left modpost unbuilt
    # (2026-10-06: every DKMS build then died on "No rule to make target
    # .../scripts/mod/modpost"). -k keeps going so modpost and fixdep get built.
    # Keep the log: this step failing is the difference between DKMS working and
    # not, and "somewhere in a discarded make run" is not a debuggable report.
    LOG=/var/log/ncz-dkms-prep.log
    _prep_rc=0
    ncz_prepare_pristine "$B" "$LOG" || _prep_rc=$?
    if [ "$_prep_rc" = 3 ]; then
        restore_selinux
        echo "[79] ERROR: modules_prepare changed the kernel configuration in $B and it" \
             "could not be restored; DKMS modules built against it would not load (see $LOG)"
        exit 1
    elif [ "$_prep_rc" != 0 ]; then
        echo "[79] modules_prepare returned non-zero (expected: the headers omit" \
             "some generated sources); see $LOG"
    fi
    restore_selinux
    trap - EXIT INT TERM

    for tool in $HOST_TOOLS; do
        if tool_usable "$B/$tool"; then
            echo "[79]   $tool -> native"
        else
            echo "[79]   WARNING: $tool still unusable; DKMS builds will fail" \
                 "(see $LOG)"
        fi
    done
else
    echo "[79] host tools already native"
fi

# --- verify: the release string the tree will stamp must equal KVER ----------
REL=$(cat "$B/include/config/kernel.release" 2>/dev/null || true)
if [ -n "$REL" ] && [ "$REL" != "$KVER" ]; then
    echo "[79] WARNING: build tree reports release '$REL' but kernel is '$KVER' —" \
         "DKMS modules would be stamped with the wrong vermagic and refuse to load"
elif [ -n "$REL" ]; then
    echo "[79] release string OK ($REL)"
fi

echo "[79] DKMS prep done"
if ! command -v dkms >/dev/null 2>&1; then
    echo "[79] ERROR: dkms unavailable for $KVER" >&2
    exit 1
fi

# --- DKMS autoinstall --------------------------------------------------------
# The kernel package ships prebuilt Mali modules in <kver>/updates/
# (build/build-kernel-debs.sh), and cix-gpu-kmd builds the same modules from the
# same source, so both carry the same MODULE_VERSION. dkms install then refuses
# its own build ("Module .../updates/mali_kbase.ko already installed at version
# r53p0-00eac0, override by specifying --force", "Installation aborted", exit 6),
# leaves cix-gpu-kmd "built", and autoinstall exits non-zero although every other
# module installed and the prebuilt modules load (2026-12-12 arm64 KVM gate, both
# kernels). That refusal is not a failure of this hook: 82-mali-gpu.sh decides
# whether the DKMS build replaces the prebuilt modules (struct module check, then
# dkms install --force) and asserts "installed" for every kernel. Forcing here
# would skip that check and also dkms's obsolete and pre_install checks, so
# tolerate exactly this refusal and nothing else:
#   - the package failed with dkms status 6 and "Installation aborted",
#   - every refusal is "already installed at version" (not "is not newer", not
#     "obsoleted"), naming a module directly in <kver>/updates/ (not updates/dkms/)
#     that exists and carries this kernel's vermagic,
#   - the package is cix-gpu-kmd (the only one whose modules the kernel package
#     prebuilds; aipu and cix-vpu-driver must install normally),
#   - "Error! Installation aborted." is the only Error! line in its section,
#   - dkms reports that package at the version autoinstall tried "built" for this kernel,
#   - at least one package was checked this way.
# Any other failed package, or a missing dependency, still fails the hook.
# (cix-gpu-kmd-dkms +ncz7 and later ship a dkms version override, so dkms no longer
# refuses; this tolerance covers images and systems that still carry an older deb.)
ncz_dkms_collision_only() {  # <kver> <autoinstall output file>
    local _k=$1 _log=$2 _failed _ent _m _v _seg _p _vm _n _checked=0
    _failed=$(awk -v p="Autoinstall on $_k failed for module(s) " \
        'index($0, p) == 1 { s = substr($0, length(p) + 1); sub(/\.$/, "", s); print s }' "$_log" | tail -n 1)
    [ -n "$_failed" ] || return 1
    grep -q 'autoinstall failed due to missing dependencies' "$_log" && return 1
    for _ent in $_failed; do
        case "$_ent" in *"(6)") ;; *) return 1 ;; esac
        _m=${_ent%"(6)"}
        [ "$_m" = cix-gpu-kmd ] || return 1
        _v=$(awk -v h="Autoinstall of module $_m/" -v k=" for kernel $_k " \
            'index($0, h) == 1 { s = substr($0, length(h) + 1); i = index(s, k); if (i > 1) print substr(s, 1, i - 1) }' "$_log" | tail -n 1)
        [ -n "$_v" ] || return 1
        _seg=$(awk -v h="Autoinstall of module $_m/" \
            'index($0, h) == 1 { on = 1; next }
             on && (index($0, "Autoinstall of module ") == 1 || index($0, "Autoinstall on ") == 1) { on = 0 }
             on' "$_log")
        printf '%s\n' "$_seg" | grep -qx 'Error! Installation aborted\.' || return 1
        printf '%s\n' "$_seg" | grep '^Error!' | grep -qvx 'Error! Installation aborted\.' && return 1
        printf '%s\n' "$_seg" | grep -qE 'is not newer than|obsoleted' && return 1
        _n=0
        while IFS= read -r _p; do
            [ -n "$_p" ] || continue
            case "$_p" in */"$_k"/updates/*) ;; *) return 1 ;; esac
            case "${_p#*/"$_k"/updates/}" in */*) return 1 ;; esac
            [ -f "$_p" ] || return 1
            _vm=$(modinfo -F vermagic "$_p" 2>/dev/null | awk '{print $1}')
            [ "$_vm" = "$_k" ] || return 1
            _n=$((_n + 1))
        done <<EOF
$(printf '%s\n' "$_seg" | sed -n 's/^Module \(.*\) already installed at version .*, override by specifying --force$/\1/p')
EOF
        [ "$_n" -gt 0 ] || return 1
        dkms status -m "$_m" -v "$_v" -k "$_k" 2>/dev/null | grep -q "^$_m/$_v, $_k, [^:]*: built" || return 1
        echo "[79] $_m/$_v is built for $_k; dkms kept the kernel package's $_n prebuilt module(s) in updates/ (same version, vermagic $_k); 82-mali-gpu.sh decides the install"
        _checked=$((_checked + 1))
    done
    [ "$_checked" -gt 0 ]
}

_ai_log=$(mktemp) || { echo "[79] ERROR: cannot create a temporary file" >&2; exit 1; }
dkms autoinstall -k "$KVER" 2>&1 | tee "$_ai_log"
_ai_rc=${PIPESTATUS[0]}
if [ "$_ai_rc" != 0 ]; then
    if ncz_dkms_collision_only "$KVER" "$_ai_log"; then
        echo "[79] DKMS autoinstall for $KVER: the only refusal is the prebuilt module(s) above; not a failure"
    else
        rm -f "$_ai_log"
        echo "[79] ERROR: DKMS autoinstall failed for $KVER" >&2
        exit 1
    fi
fi
rm -f "$_ai_log"
if ! update-initramfs -u -k "$KVER" || [ ! -s "${NCZ_BOOT_DIR:-/boot}/initrd.img-$KVER" ]; then
    echo "[79] ERROR: DKMS initramfs refresh failed for $KVER" >&2
    exit 1
fi
exit 0
