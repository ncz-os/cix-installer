#!/bin/bash
# test-sinty-kernel-modules.sh -- prove build/check-sinty-kernel-modules.sh
# (the standing "no Sinty on 7.3.x, ever" gate) actually fires, on BOTH arches.
#
# The gate reads built kernel debs and is a no-op (SKIP) when they are absent,
# so this suite plants throwaway debs -- a control file plus a fake module tree,
# built with dpkg-deb -- and drives the real gate:
#
#   * 7.3.x fixture with a planted sinty_scheduler.ko  -> gate FAILS
#   * 7.3.x fixture with a compressed sinty*.ko.xz     -> gate FAILS
#   * 7.3.x fixture with CONFIG_SINTY_COMPUTE=m in the HEADERS package
#                                                        -> gate FAILS
#   * 7.3.x fixture with CONFIG_SINTY_COMPUTE=m in the IMAGE package
#     (boot/config-<kver>, the real arm64 layout)      -> gate FAILS
#   * 7.3.x fixture with NO readable config             -> gate FAILS (closed:
#     "could not check" must never look like "clean")
#   * clean 7.3.x fixture ("# CONFIG_X is not set")    -> gate PASSES
#   * 7.4.x fixture WITHOUT sinty modules               -> gate FAILS
#   * 7.4.x fixture whose config says the symbols are not =m
#                                                        -> gate FAILS
#   * 7.4.x fixture with commented-out "# CONFIG_X=m"   -> gate FAILS (the
#     symbol is absent, not built; the gate must not misclassify it as "m")
#   * 7.4.x fixture with a non-m/y/n config value        -> gate FAILS (the
#     value is "other...", not "m")
#   * clean 7.4.x fixture (both modules + both =m)      -> gate PASSES
#   * clean 7.4.x fixture with 6000 files, so grep exits at the first match
#     (SIGPIPE / pipefail regression)                   -> gate PASSES
#   * nothing staged                                    -> gate SKIPS (rc 0),
#                                                          --require-all fails
# every case twice, amd64 and arm64 (the arm64 parity this change adds).
#
# The fixture configs use the real kernel .config spelling "# CONFIG_X is not
# set" (no "=" after the name), which is the form the gate must recognise.
#
# Run: bash build/test-sinty-kernel-modules.sh     Exit 0 = all cases pass.
# shellcheck source=lib/deb-fixture.sh
. "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/lib/deb-fixture.sh"
ncz_deb_fixture_check || { echo "test-sinty-kernel-modules: ENVIRONMENT: this host cannot build deb fixtures; not a code failure" >&2; exit 3; }

set -uo pipefail
HERE="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
REPO="$(cd "$HERE/.." && pwd)"
GATE="$HERE/check-sinty-kernel-modules.sh"
[ -r "$GATE" ] || { echo "FAIL: missing $GATE" >&2; exit 2; }
command -v dpkg-deb >/dev/null 2>&1 || { echo "test-sinty-kernel-modules: ENVIRONMENT: dpkg-deb not available; not a code failure" >&2; exit 3; }
W="$(mktemp -d "${TMPDIR:-/var/tmp}/sinty-gate-test.XXXXXX")" || { echo "SKIP/ENV: cannot create a temp dir" >&2; exit 3; }
trap 'rm -rf "$W"' EXIT

PASS=0
FAIL=0
ok()  { PASS=$((PASS + 1)); echo "  ok   $*"; }
bad() { FAIL=$((FAIL + 1)); echo "  FAIL $*"; [ -n "${2:-}" ] && printf '%s\n' "$2" | sed 's/^/        /'; }

# _kver/_pkg resolve through KERNEL-LINES, the same source the gate reads.
kver_of() { ( . "$REPO/build/lib/kernel-lines.sh"; ncz_kl_kver "$2" "$1" ); }
pkg_of()  { ( . "$REPO/build/lib/kernel-lines.sh"; ncz_kl_pkg  "$2" "$1" ); }

# build_deb OUT PKG ARCH VERSION TREE_BUILDER -- TREE_BUILDER populates a root.
build_deb() {
    local out="$1" pkg="$2" arch="$3" ver="$4" builder="$5" root
    root="$(mktemp -d "$W/root.XXXXXX")"
    mkdir -p "$root/DEBIAN"
    printf 'Package: %s\nVersion: %s\nArchitecture: %s\nMaintainer: test <t@t>\nDescription: sinty gate fixture\n' \
        "$pkg" "$ver" "$arch" > "$root/DEBIAN/control"
    "$builder" "$root"
    dpkg-deb --root-owner-group -b "$root" "$out" >/dev/null 2>&1 \
        || { echo "fixture build failed: $out" >&2; rm -rf "$root"; return 1; }
    rm -rf "$root"
}

put_mod() {  # ROOT KVER NAME[.xz]  -- fake module under the kver module tree
    local root="$1" kver="$2" name="$3"
    install -d "$root/lib/modules/$kver/kernel/drivers/block"
    printf 'fake module\n' > "$root/lib/modules/$kver/kernel/drivers/block/$name"
}
put_cfg() {  # ROOT KVER CONTENT -- headers-style config tree
    local root="$1" kver="$2" content="$3"
    install -d "$root/usr/src/linux-headers-$kver"
    printf '%s\n' "$content" > "$root/usr/src/linux-headers-$kver/.config"
}
put_boot_cfg() {  # ROOT KVER CONTENT -- image-style config (the real arm64 layout:
    local root="$1" kver="$2" content="$3"     # build/build-kernel-debs.sh installs
    install -d "$root/boot"                     # assets/kernel/<ch>/config-<kver>
    printf '%s\n' "$content" > "$root/boot/config-$kver"   # as boot/config-<kver>
}
# A real kernel .config states a disabled symbol as "# CONFIG_X is not set" --
# that form carries no "=" and must still be recognised as "n" (not "absent").
CLEAN_CFG='# CONFIG_SINTY_COMPUTE is not set
# CONFIG_SINTY_SCHEDULER is not set'
SINTY_CFG='CONFIG_SINTY_COMPUTE=m
CONFIG_SINTY_SCHEDULER=m'
# A commented-out assignment is NOT a config state: "# CONFIG_X=m" must report
# "absent" (the symbol is not actually built), not "m" or "other".
COMMENTED_CFG='# CONFIG_SINTY_COMPUTE=m
# CONFIG_SINTY_SCHEDULER=m'
# Values other than y/m/n must be reported as "other..." (not "m", not "n").
OTHER_CFG='CONFIG_SINTY_COMPUTE=xyz
CONFIG_SINTY_SCHEDULER=xyz'

# Pair builders: image package and headers package for one kver.
# The image package carries the config (boot/config-<kver>) exactly as the real
# arm64 kernel debs do; the headers package carries a config tree too, so both
# config sources are exercised.
#
# The config in the image package must agree with the line: 7.3.x says "not
# set", 7.4.x says "=m". The headers package carries the matching content.
img_clean()    { local root="$1" kver="$2"; install -d "$root/boot"; printf 'vmlinuz\n' > "$root/boot/vmlinuz-$kver"; put_boot_cfg "$root" "$kver" "$CLEAN_CFG"; }
# A 7.4.x image big enough that grep exits at the first match: the module check
# must not be defeated by SIGPIPE (the target's regression case).
img_big()      { local root="$1" kver="$2" i; img_mods "$root" "$kver"; install -d "$root/usr/share/fixture-big"; for i in $(seq 1 6000); do : > "$root/usr/share/fixture-big/zzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzz-$i"; done; }
# img_mods starts from img_clean (which now writes the "not set" config) and then
# overwrites it with the =m config, so the image and its config agree.
img_mods()     { local root="$1" kver="$2"; img_clean "$root" "$kver"; put_boot_cfg "$root" "$kver" "$SINTY_CFG"; put_mod "$root" "$kver" sinty_compute.ko; put_mod "$root" "$kver" sinty_scheduler.ko; }
img_planted()  { local root="$1" kver="$2"; img_clean "$root" "$kver"; put_mod "$root" "$kver" "$3"; }
img_sinty_cfg(){ local root="$1" kver="$2"; install -d "$root/boot"; printf 'vmlinuz\n' > "$root/boot/vmlinuz-$kver"; put_boot_cfg "$root" "$kver" "$SINTY_CFG"; }
img_commented_cfg(){ local root="$1" kver="$2"; install -d "$root/boot"; printf 'vmlinuz\n' > "$root/boot/vmlinuz-$kver"; put_boot_cfg "$root" "$kver" "$COMMENTED_CFG"; }
img_other_cfg(){ local root="$1" kver="$2"; install -d "$root/boot"; printf 'vmlinuz\n' > "$root/boot/vmlinuz-$kver"; put_boot_cfg "$root" "$kver" "$OTHER_CFG"; }
img_no_cfg()   { local root="$1" kver="$2"; install -d "$root/boot"; printf 'vmlinuz\n' > "$root/boot/vmlinuz-$kver"; }
hdr_clean()    { local root="$1" kver="$2"; put_cfg "$root" "$kver" "$CLEAN_CFG"; }
hdr_sinty()    { local root="$1" kver="$2"; put_cfg "$root" "$kver" "$SINTY_CFG"; }
hdr_no_cfg()   { local root="$1" kver="$2"; install -d "$root/usr/src"; }

LAST_OUT=""
LAST_RC=0
run_gate() {  # ARCH DEBDIR [EXTRA]
    if [ -n "${3:-}" ]; then
        LAST_OUT="$(bash "$GATE" --arch "$1" --deb-dir "$2" "$3" --root "$REPO" 2>&1)"; LAST_RC=$?
    else
        LAST_OUT="$(bash "$GATE" --arch "$1" --deb-dir "$2" --root "$REPO" 2>&1)"; LAST_RC=$?
    fi
}
expect() { if [ "$LAST_RC" = "$2" ]; then ok "$1 (rc=$LAST_RC)"; else bad "$1: rc=$LAST_RC, wanted $2" "$LAST_OUT"; fi; }
contains() { grep -qF -- "$2" <<<"$LAST_OUT" && ok "$1" || bad "$1 (missing: $2)" "$LAST_OUT"; }

case_arch() {  # ARCH
    local arch="$1" d ks kn sp np
    ks="$(kver_of "$arch" stable)"; sp="$(pkg_of "$arch" stable)"
    kn="$(kver_of "$arch" next)";   np="$(pkg_of "$arch" next)"
    echo "== $arch (stable=$ks, next=$kn) =="

    echo_title() { :; }
    # --- nothing staged --------------------------------------------------
    d="$W/none-$arch"; mkdir -p "$d"
    run_gate "$arch" "$d";               expect "$arch nothing staged: gate skips" 0
    contains "$arch nothing staged: SKIP reason names the missing debs" "nothing to inspect"
    run_gate "$arch" "$d" --require-all; expect "$arch nothing staged: --require-all fails" 1

    # --- clean 7.3.x ----------------------------------------------------
    d="$W/stable-ok-$arch"; mkdir -p "$d"
    build_deb "$d/linux-image-${ks}_${sp}_${arch}.deb" "linux-image-$ks" "$arch" "$sp" "img_clean_wrap_$ks"
    build_deb "$d/linux-headers-${ks}_${sp}_${arch}.deb" "linux-headers-$ks" "$arch" "$sp" "hdr_clean_wrap_$ks"
    run_gate "$arch" "$d"; expect "$arch clean 7.3.x: gate passes" 0
    contains "$arch clean 7.3.x: PASS line" "7.3.x carries no Sinty"

    # --- 7.3.x with a planted sinty_scheduler.ko ------------------------
    d="$W/stable-planted-$arch"; mkdir -p "$d"
    build_deb "$d/linux-image-${ks}_${sp}_${arch}.deb" "linux-image-$ks" "$arch" "$sp" "img_planted_wrap_$ks"
    build_deb "$d/linux-headers-${ks}_${sp}_${arch}.deb" "linux-headers-$ks" "$arch" "$sp" "hdr_clean_wrap_$ks"
    run_gate "$arch" "$d"; expect "$arch 7.3.x with planted sinty_scheduler.ko: gate FAILS" 1
    contains "$arch planted .ko: FAIL reason" "carries Sinty modules"

    # --- 7.3.x with a compressed sinty_compute.ko.xz --------------------
    d="$W/stable-xz-$arch"; mkdir -p "$d"
    build_deb "$d/linux-image-${ks}_${sp}_${arch}.deb" "linux-image-$ks" "$arch" "$sp" "img_xz_wrap_$ks"
    build_deb "$d/linux-headers-${ks}_${sp}_${arch}.deb" "linux-headers-$ks" "$arch" "$sp" "hdr_clean_wrap_$ks"
    run_gate "$arch" "$d"; expect "$arch 7.3.x with sinty_compute.ko.xz: gate FAILS" 1

    # --- 7.3.x with CONFIG_SINTY_COMPUTE=m ------------------------------
    # The config rides in the IMAGE package on arm64 (boot/config-<kver>) and in
    # the HEADERS package on amd64. Both sources must be read, so this case is
    # built with the config in the headers package only...
    d="$W/stable-cfg-$arch"; mkdir -p "$d"
    build_deb "$d/linux-image-${ks}_${sp}_${arch}.deb" "linux-image-$ks" "$arch" "$sp" "img_no_cfg_wrap_$ks"
    build_deb "$d/linux-headers-${ks}_${sp}_${arch}.deb" "linux-headers-$ks" "$arch" "$sp" "hdr_sinty_wrap_$ks"
    run_gate "$arch" "$d"; expect "$arch 7.3.x with CONFIG_SINTY_COMPUTE=m (headers package): gate FAILS" 1
    contains "$arch planted CONFIG: FAIL reason" "CONFIG_SINTY_COMPUTE=m"

    # ...and this one with the config in the IMAGE package (the real arm64
    # layout): the gate must read it there too, or the rule is unenforced.
    d="$W/stable-cfgimg-$arch"; mkdir -p "$d"
    build_deb "$d/linux-image-${ks}_${sp}_${arch}.deb" "linux-image-$ks" "$arch" "$sp" "img_sinty_cfg_wrap_$ks"
    build_deb "$d/linux-headers-${ks}_${sp}_${arch}.deb" "linux-headers-$ks" "$arch" "$sp" "hdr_no_cfg_wrap_$ks"
    run_gate "$arch" "$d"; expect "$arch 7.3.x with CONFIG_SINTY_COMPUTE=m (image package): gate FAILS" 1
    contains "$arch planted CONFIG in the image package: FAIL reason" "CONFIG_SINTY_COMPUTE=m"

    # --- a 7.3.x package with NO readable config fails CLOSED -------------
    # "we could not read the config" must never look like "the kernel is clean".
    d="$W/stable-nocfg-$arch"; mkdir -p "$d"
    build_deb "$d/linux-image-${ks}_${sp}_${arch}.deb" "linux-image-$ks" "$arch" "$sp" "img_no_cfg_wrap_$ks"
    build_deb "$d/linux-headers-${ks}_${sp}_${arch}.deb" "linux-headers-$ks" "$arch" "$sp" "hdr_no_cfg_wrap_$ks"
    run_gate "$arch" "$d"; expect "$arch 7.3.x with no readable config: gate FAILS (closed)" 1
    contains "$arch no config: FAIL reason" "no readable kernel config"

    # --- 7.4.x without the modules --------------------------------------
    d="$W/next-nomods-$arch"; mkdir -p "$d"
    build_deb "$d/linux-image-${kn}_${np}_${arch}.deb" "linux-image-$kn" "$arch" "$np" "img_clean_wrap_$kn"
    build_deb "$d/linux-headers-${kn}_${np}_${arch}.deb" "linux-headers-$kn" "$arch" "$np" "hdr_sinty_wrap_$kn"
    run_gate "$arch" "$d"; expect "$arch 7.4.x without sinty modules: gate FAILS" 1
    contains "$arch 7.4 no-mods: FAIL reason" "missing sinty_compute.ko"

    # --- clean 7.4.x ----------------------------------------------------
    d="$W/next-ok-$arch"; mkdir -p "$d"
    build_deb "$d/linux-image-${kn}_${np}_${arch}.deb" "linux-image-$kn" "$arch" "$np" "img_mods_wrap_$kn"
    build_deb "$d/linux-headers-${kn}_${np}_${arch}.deb" "linux-headers-$kn" "$arch" "$np" "hdr_sinty_wrap_$kn"
    run_gate "$arch" "$d"; expect "$arch clean 7.4.x: gate passes" 0

    # --- clean 7.4.x with a LARGE package: the modules must still be found ------------------------------
    # Regression: the gate piped the file list into `grep -q`; with enough files grep exits at the first
    # match, printf dies of SIGPIPE and pipefail made the test false, so a package that carries both
    # modules was reported "missing sinty_compute.ko" (arm64 7.4.0-rc5 image, 2026-12-01).
    d="$W/next-big-$arch"; mkdir -p "$d"
    build_deb "$d/linux-image-${kn}_${np}_${arch}.deb" "linux-image-$kn" "$arch" "$np" "img_big_wrap_$kn"
    build_deb "$d/linux-headers-${kn}_${np}_${arch}.deb" "linux-headers-$kn" "$arch" "$np" "hdr_sinty_wrap_$kn"
    run_gate "$arch" "$d"; expect "$arch clean 7.4.x, 6000-file package: gate passes" 0
    contains "$arch clean 7.4.x: PASS line" "sinty_compute.ko + sinty_scheduler.ko"

    # --- a 7.4.x package whose config says the symbols are NOT modules ----
    # The modules are present but the config says "not set": the shipped bytes
    # and the shipped config disagree, and the gate must say so.
    d="$W/next-cfgnotm-$arch"; mkdir -p "$d"
    build_deb "$d/linux-image-${kn}_${np}_${arch}.deb" "linux-image-$kn" "$arch" "$np" "img_mods_cfgn_notm_wrap_$kn"
    build_deb "$d/linux-headers-${kn}_${np}_${arch}.deb" "linux-headers-$kn" "$arch" "$np" "hdr_clean_wrap_$kn"
    run_gate "$arch" "$d"; expect "$arch 7.4.x with CONFIG_SINTY_* not =m: gate FAILS" 1
    contains "$arch 7.4 not-m: FAIL reason" "must have CONFIG_SINTY_COMPUTE=m"

    # --- a 7.4.x package whose symbols are commented-out assignments --------
    # "# CONFIG_X=m" must be read as "absent" (the symbol is not actually built
    # as a module), not misclassified as "m" or "other"; the gate must FAIL.
    d="$W/next-cfgcommented-$arch"; mkdir -p "$d"
    build_deb "$d/linux-image-${kn}_${np}_${arch}.deb" "linux-image-$kn" "$arch" "$np" "img_mods_commented_wrap_$kn"
    build_deb "$d/linux-headers-${kn}_${np}_${arch}.deb" "linux-headers-$kn" "$arch" "$np" "hdr_clean_wrap_$kn"
    run_gate "$arch" "$d"; expect "$arch 7.4.x with commented-out CONFIG_SINTY_*: gate FAILS" 1
    contains "$arch 7.4 commented: FAIL reason" "must have CONFIG_SINTY_COMPUTE=m"
    contains "$arch 7.4 commented: state is absent" "'absent'"

    # --- a 7.4.x package whose symbols carry a value other than m -----------
    # CONFIG_X=<weird> must be read as "other..." (not "m"), so the gate FAILS.
    d="$W/next-cfgother-$arch"; mkdir -p "$d"
    build_deb "$d/linux-image-${kn}_${np}_${arch}.deb" "linux-image-$kn" "$arch" "$np" "img_mods_other_wrap_$kn"
    build_deb "$d/linux-headers-${kn}_${np}_${arch}.deb" "linux-headers-$kn" "$arch" "$np" "hdr_clean_wrap_$kn"
    run_gate "$arch" "$d"; expect "$arch 7.4.x with CONFIG_SINTY_* other value: gate FAILS" 1
    contains "$arch 7.4 other: FAIL reason" "must have CONFIG_SINTY_COMPUTE=m"
    contains "$arch 7.4 other: state is other" "'other"

    # fixed-kver wrappers (builders take ROOT only; kver is baked in)
    :
}

# Build the wrapper builder functions for a given kver, then run the cases.
# (Kept separate so the kver is passed to put_mod/put_cfg without globals.)
make_wrappers() {  # KVER
    local k="$1"
    eval "img_clean_wrap_$k() { img_clean \"\$1\" \"$k\"; }"
    eval "img_mods_wrap_$k() { img_mods \"\$1\" \"$k\"; }"
    eval "img_planted_wrap_$k() { img_planted \"\$1\" \"$k\" sinty_scheduler.ko; }"
    eval "img_big_wrap_$k() { img_big \"\$1\" \"$k\"; }"
    eval "img_xz_wrap_$k() { img_clean \"\$1\" \"$k\"; put_mod \"\$1\" \"$k\" sinty_compute.ko.xz; }"
    eval "img_sinty_cfg_wrap_$k() { img_sinty_cfg \"\$1\" \"$k\"; }"
    eval "img_no_cfg_wrap_$k() { img_no_cfg \"\$1\" \"$k\"; }"
    eval "img_mods_cfgn_notm_wrap_$k() { img_mods \"\$1\" \"$k\"; put_boot_cfg \"\$1\" \"$k\" \"$CLEAN_CFG\"; }"
    eval "img_mods_commented_wrap_$k() { img_mods \"\$1\" \"$k\"; put_boot_cfg \"\$1\" \"$k\" \"$COMMENTED_CFG\"; }"
    eval "img_mods_other_wrap_$k() { img_mods \"\$1\" \"$k\"; put_boot_cfg \"\$1\" \"$k\" \"$OTHER_CFG\"; }"
    eval "hdr_clean_wrap_$k() { hdr_clean \"\$1\" \"$k\"; }"
    eval "hdr_sinty_wrap_$k() { hdr_sinty \"\$1\" \"$k\"; }"
    eval "hdr_no_cfg_wrap_$k() { hdr_no_cfg \"\$1\" \"$k\"; }"
}

for a in amd64 arm64; do
    make_wrappers "$(kver_of "$a" stable)"
    make_wrappers "$(kver_of "$a" next)"
done
case_arch amd64
case_arch arm64

# --- an unsupported arch is a usage error --------------------------------
LAST_OUT="$(bash "$GATE" --arch riscv64 --root "$REPO" 2>&1)"; LAST_RC=$?
expect "unknown arch is a usage error" 2

echo "sinty-kernel-modules: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
