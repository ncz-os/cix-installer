#!/bin/bash
# test-installer-base-kernel-seeds.sh -- the arm64 profile seeds name the Sky1 kernels that exist.
#
# Two-line packaging (2026-11-23) renamed the Sky1 kernel packages to the versioned
# linux-image-<KVER> / linux-headers-<KVER> pair per line. manifests/installer-base.pkgs kept
# seeding the retired one-kernel name linux-image-cixmini, which is now a virtual package with
# no installation candidate, so build/build-forky-mirror.sh refused the profile closure
# ("profile package set is not installable as one closure", arm64 image run 75a).
# Static part: the seed block follows assets/kernel/KERNEL-LINES and no retired name is seeded.
# Closure part: a hermetic apt repository built from fixture debs shaped like the reviewed ones
# (real Depends, no Provides) resolves the new seeds and FAILS on the retired seed.
# Run: bash build/test-installer-base-kernel-seeds.sh
set -u
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SEEDS="$ROOT/manifests/installer-base.pkgs"
LINES="$ROOT/assets/kernel/KERNEL-LINES"
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); echo "  PASS  $1"; }
bad() { FAIL=$((FAIL+1)); echo "  FAIL  $1"; [ -n "${2:-}" ] && printf '%s\n' "$2" | sed 's/^/        /'; }
for t in dpkg-deb apt-get apt-ftparchive; do
    command -v "$t" >/dev/null 2>&1 || { echo "SKIP: $t not available"; exit 0; }
done

seeds() { sed 's/#.*//' "$1" | awk 'NF {print $1}'; }

echo "== static: seeds follow KERNEL-LINES =="
kvers=""
for line in stable next; do
    kv="$(sed -n "s/^KVER_${line}_arm64=\(.*\)$/\1/p" "$LINES" | head -1)"
    [ -n "$kv" ] || { bad "cannot read KVER_${line}_arm64 from KERNEL-LINES"; continue; }
    kvers="$kvers $kv"
    if seeds "$SEEDS" | grep -qx "linux-image-$kv"; then ok "linux-image-$kv ($line line) is seeded"
    else bad "linux-image-$kv ($line line) is not in installer-base.pkgs"; fi
done
if seeds "$SEEDS" | grep -qx 'cixmini-boot'; then ok "cixmini-boot is still seeded"; else bad "cixmini-boot missing from the seeds"; fi
retired="$(for f in "$ROOT"/manifests/*.pkgs; do case "$f" in *amd64*) continue ;; esac; seeds "$f" | grep -xE 'linux-(image|headers)-cixmini' | sed "s#^#$(basename "$f"): #"; done)"
if [ -z "$retired" ]; then ok "no arm64 seed names the retired linux-(image|headers)-cixmini"; else bad "retired one-kernel names are still seeded" "$retired"; fi
extra="$(seeds "$SEEDS" | grep -E '^linux-image-[0-9]' | while read -r s; do case " $kvers " in *" ${s#linux-image-} "*) ;; *) echo "$s" ;; esac; done)"
if [ -z "$extra" ]; then ok "no seed names a kernel that KERNEL-LINES does not carry"; else bad "stale kernel seeds" "$extra"; fi

echo "== closure: hermetic apt repository =="
W="$(mktemp -d "${TMPDIR:-$HOME}/.kernel-seed-closure.XXXXXX")"; trap 'rm -rf "$W"' EXIT
mkdeb() {  # name version depends [provides]
    local d="$W/b-$1"; mkdir -p "$d/DEBIAN"
    { printf 'Package: %s\nVersion: %s\nArchitecture: arm64\nMaintainer: t <t@t>\nDescription: fixture\n' "$1" "$2"
      [ -n "${3:-}" ] && printf 'Depends: %s\n' "$3"
      [ -n "${4:-}" ] && printf 'Provides: %s\n' "$4"; } > "$d/DEBIAN/control"
    dpkg-deb --root-owner-group -b "$d" "$W/repo/$1_$2_arm64.deb" >/dev/null
}
mkdir -p "$W/repo"
for kv in $kvers; do
    pkgver="$(sed -n "s/^PKG_\(stable\|next\)_arm64=\(.*\)$/\2/p" "$LINES" | grep "^${kv}+" | head -1)"
    [ -n "$pkgver" ] || pkgver="${kv}+r1"
    # shaped like the reviewed debs: Depends kmod, dracut | initramfs-tools | linux-initramfs-tool, systemd; NO Provides
    mkdeb "linux-image-$kv"   "$pkgver" "kmod, dracut | initramfs-tools | linux-initramfs-tool, systemd"
    mkdeb "linux-headers-$kv" "$pkgver" "kmod, make"
done
mkdeb cixmini-boot 1.8+r303 "ncz-usb-recovery"
mkdeb ncz-usb-recovery 1.0 ""
mkdeb kmod 1 ""; mkdeb systemd 1 ""; mkdeb dracut 1 ""; mkdeb make 1 ""
( cd "$W/repo" && apt-ftparchive packages . > Packages )
mkdir -p "$W/apt/state/lists/partial" "$W/apt/cache/archives/partial" "$W/apt/etc/preferences.d" "$W/apt/etc/apt.conf.d"
: > "$W/apt/status"
echo "deb [trusted=yes arch=arm64] file:$W/repo ./" > "$W/apt/etc/sources.list"
APTO=(-o Dir::Etc::sourcelist="$W/apt/etc/sources.list" -o Dir::Etc::sourceparts=/dev/null -o Dir::Etc::preferences="$W/apt/etc/preferences" -o Dir::Etc::preferencesparts="$W/apt/etc/preferences.d" -o Dir::Etc::parts="$W/apt/etc/apt.conf.d" -o Dir::State="$W/apt/state" -o Dir::State::status="$W/apt/status" -o Dir::Cache="$W/apt/cache" -o APT::Architecture=arm64 -o APT::Architectures=arm64 -o Debug::NoLocking=1 -o Acquire::AllowInsecureRepositories=true)
if ! apt-get "${APTO[@]}" update >"$W/update.log" 2>&1; then bad "fixture repository did not load" "$(tail -5 "$W/update.log")"; fi
closure() { apt-get "${APTO[@]}" install -s -y "$@" 2>&1; }

out="$(closure $(seeds "$SEEDS" | grep -E '^(linux-image-[0-9]|cixmini-boot$)') )"; rc=$?
if [ "$rc" -eq 0 ] && grep -q 'linux-image-' <<<"$out"; then ok "the current kernel seeds resolve as one closure"; else bad "the current kernel seeds do not resolve" "$(tail -6 <<<"$out")"; fi
out="$(closure linux-image-cixmini cixmini-boot)"; rc=$?
if [ "$rc" -ne 0 ] && grep -qiE 'no installation candidate|Unable to locate|virtual package' <<<"$out"; then ok "the retired seed linux-image-cixmini fails the closure (the 75a failure, reproduced)"; else bad "the retired seed should fail the closure (rc=$rc)" "$(tail -6 <<<"$out")"; fi


echo "== the reuse gate's boot handoff has a reviewed ledger row =="
# build/check-kernel-debs-versioned.sh expects cixmini-boot at 1.9+r<revision of PKG_next_arm64>. Without
# a ledger row for it the reviewed versioned kernel pair is rejected and stage 05 rebuilds it
# (new bytes, arm64 run 75a).
next_rev="$(sed -n 's/^PKG_next_arm64=.*+r\([0-9][0-9]*\)$/\1/p' "$LINES" | head -1)"
boot_ver="1.9+r${next_rev}"
rows="$(awk -F '\t' -v v="$boot_ver" '$1=="cixmini-boot" && $2==v && $3=="arm64" && $4 ~ /^[0-9a-f]{64}$/' "$ROOT/manifests/ncz-packages.tsv" | wc -l | tr -d ' ')"
if [ "$rows" = 1 ]; then ok "ledger has exactly one reviewed row for cixmini-boot $boot_ver"; else bad "ledger has $rows reviewed rows for cixmini-boot $boot_ver (want 1)"; fi

echo "== the versioned kernels stay co-installable =="
# Two lines coexist. A package that both Provides and Conflicts a name conflicts with every OTHER
# package providing it, so versioned images that Provide the retired linux-image-cixmini could never be
# installed together (held broken packages). The control emitters must not Provide the retired names.
prov="$(grep -c "printf 'Provides" "$ROOT/build/build-kernel-debs.sh" || true)"
if [ "$prov" = 0 ]; then ok "build-kernel-debs.sh emits no Provides of the retired kernel names"; else bad "build-kernel-debs.sh still emits $prov Provides line(s) in the versioned controls"; fi
mkdeb2() {  # name version depends extra-control-lines
    local d="$W/c-$1-$2"; mkdir -p "$d/DEBIAN"
    { printf 'Package: %s\nVersion: %s\nArchitecture: arm64\nMaintainer: t <t@t>\nDescription: fixture\n' "$1" "$2"
      [ -n "${3:-}" ] && printf 'Depends: %s\n' "$3"
      [ -n "${4:-}" ] && printf '%b' "$4"; } > "$d/DEBIAN/control"
    dpkg-deb --root-owner-group -b "$d" "$5/$1_$2_arm64.deb" >/dev/null
}
build_repo() {  # dir provides(yes|no)
    local r="$1" prov="$2" kv pkgver
    mkdir -p "$r"
    for kv in $kvers; do
        pkgver="$(sed -n "s/^PKG_\(stable\|next\)_arm64=\(.*\)$/\2/p" "$LINES" | grep "^${kv}+" | head -1)"; [ -n "$pkgver" ] || pkgver="${kv}+r1"
        imgx="Replaces: linux-image-cixmini, linux-image-cixmini-edge\nConflicts: linux-image-cixmini, linux-image-cixmini-edge\n"
        hdrx="Replaces: linux-headers-cixmini\nConflicts: linux-headers-cixmini\n"
        if [ "$prov" = yes ]; then imgx="${imgx}Provides: linux-image-cixmini, linux-image-cixmini-edge\n"; hdrx="${hdrx}Provides: linux-headers-cixmini\n"; fi
        mkdeb2 "linux-headers-$kv" "$pkgver" "cixmini-boot (>= $boot_ver), kmod, make" "$hdrx" "$r"
        mkdeb2 "linux-image-$kv" "$pkgver" "cixmini-boot (>= $boot_ver), linux-headers-$kv (= $pkgver), kmod, dracut | initramfs-tools | linux-initramfs-tool, systemd" "$imgx" "$r"
    done
    mkdeb2 cixmini-boot "$boot_ver" "ncz-usb-recovery" "" "$r"
    for x in ncz-usb-recovery kmod systemd dracut make; do mkdeb2 "$x" 1 "" "" "$r"; done
    ( cd "$r" && apt-ftparchive packages . > Packages )
}
apt_for() {  # repo dir -> sets APTR array
    local r="$1" a="$W/apt-$(basename "$1")"
    mkdir -p "$a/state/lists/partial" "$a/cache/archives/partial" "$a/etc/preferences.d" "$a/etc/apt.conf.d"; : > "$a/status"
    echo "deb [trusted=yes arch=arm64] file:$r ./" > "$a/etc/sources.list"
    APTR=(-o Dir::Etc::sourcelist="$a/etc/sources.list" -o Dir::Etc::sourceparts=/dev/null -o Dir::Etc::preferences="$a/etc/preferences" -o Dir::Etc::preferencesparts="$a/etc/preferences.d" -o Dir::Etc::parts="$a/etc/apt.conf.d" -o Dir::State="$a/state" -o Dir::State::status="$a/status" -o Dir::Cache="$a/cache" -o APT::Architecture=arm64 -o APT::Architectures=arm64 -o Debug::NoLocking=1 -o Acquire::AllowInsecureRepositories=true)
    apt-get "${APTR[@]}" update >/dev/null 2>&1
}
build_repo "$W/repo-ok" no;  apt_for "$W/repo-ok"
seedset="$(for kv in $kvers; do printf 'linux-image-%s ' "$kv"; done)cixmini-boot"
out="$(apt-get "${APTR[@]}" install -s -y $seedset 2>&1)"; rc=$?
if [ "$rc" -eq 0 ]; then ok "both kernel lines + the boot helper install together (emitted control shape, no Provides)"; else bad "the two lines are not co-installable" "$(tail -6 <<<"$out")"; fi
build_repo "$W/repo-prov" yes; apt_for "$W/repo-prov"
out="$(apt-get "${APTR[@]}" install -s -y $seedset 2>&1)"; rc=$?
if [ "$rc" -ne 0 ] && grep -qiE 'held broken|Unable to correct|Conflicts' <<<"$out"; then ok "versioned debs that Provide the retired names cannot coexist (the 75a closure failure, reproduced)"; else bad "the Provides shape should fail the two-line closure (rc=$rc)" "$(tail -6 <<<"$out")"; fi

echo; echo "installer-base kernel seeds: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
