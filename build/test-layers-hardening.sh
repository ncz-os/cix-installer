#!/bin/bash
# test-layers-hardening.sh -- both-direction tests for the hardened layer checks
# (DESIGN RULE 2026-10-10, "harden the layer checks"):
#   build/layers-preflight.sh  (pre-layer, fail-fast)
#   build/check-layers.sh      (per-layer post-checks)
#
# Every check is exercised with a crafted BAD fixture (must FAIL) and, where a
# positive case exists, a GOOD one (must PASS).  No squashfs toolchain required:
# the checks run against unpacked directory layers + stub tools.  The
# layer-ownership check reads file owners, so the fixtures must be root-owned:
# the test re-runs itself under fakeroot (no real root needed).
#
#   build/test-layers-hardening.sh      exit 0 all pass, 1 any FAIL
set -uo pipefail
export LC_ALL=C
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/.." && pwd)"
if [ "$(id -u)" != 0 ]; then
    if command -v fakeroot >/dev/null 2>&1 && [ -z "${NCZ_TLH_FAKEROOT:-}" ]; then
        NCZ_TLH_FAKEROOT=1 exec fakeroot bash "$0" "$@"
    fi
    echo "SKIP: test-layers-hardening needs root or fakeroot (layer-ownership reads file owners)"; exit 0
fi
PRE="$HERE/layers-preflight.sh"
CL="$HERE/check-layers.sh"

PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); printf 'ok   %s\n' "$*"; }
bad() { FAIL=$((FAIL+1)); printf 'FAIL %s\n' "$*"; }
check() { local want="$1" got="$2" what="$3"; [ "$want" = "$got" ] && ok "$what" || bad "$what (want $want got $got)"; }

T="$(mktemp -d "${TMPDIR:-/tmp}/ncz-layhard.XXXXXX")"
trap 'rm -rf "$T"' EXIT

mk_elf() { { printf '\177ELF'; printf '%s\n' "$1"; } > "$2"; }

# --- assert a check id's result in the TSV --------------------------------
lc() {  # <layer> [extra args...] -> TSV on stdout
    local layer="$1"; shift
    bash "$CL" "$layer" --arch amd64 --stage t "$@" 2>/dev/null
}
assert_check() {  # <tsv-text> <check-id> <PASS|FAIL|SKIP|WARN> <what>
    local text="$1" id="$2" want="$3" what="$4" got
    got="$(printf '%s\n' "$text" | awk -F'\t' -v i="$id" '$3==i{print $4; exit}')"
    check "$want" "$got" "$what"
}
lc_rc() { local layer="$1"; shift; bash "$CL" "$layer" --arch amd64 --stage t "$@" >/dev/null 2>&1; echo $?; }

# ===========================================================================
echo "== check-layers.sh: structural + package state =="
good="$T/good"; mkdir -p "$good/var/lib/dpkg"
printf 'Package: foo\nStatus: install ok installed\nVersion: 1\n\nPackage: bar\nStatus: install ok installed\nVersion: 2\n' \
    > "$good/var/lib/dpkg/status"
tsv="$(lc "$good")"
assert_check "$tsv" dpkg-status PASS "good layer: dpkg-status PASS"
assert_check "$tsv" no-build-leftovers PASS "good layer: no leftovers"
assert_check "$tsv" one-kernel PASS "good layer: one kernel (none)"
assert_check "$tsv" no-ubuntu PASS "good layer: no ubuntu"
check 0 "$(lc_rc "$good")" "good layer: check-layers rc=0"

# half-installed dpkg status -> FAIL
bad1="$T/bad-installed"; cp -a "$good" "$bad1"
printf 'Package: baz\nStatus: install ok unpacked\nVersion: 3\n' >> "$bad1/var/lib/dpkg/status"
tsv="$(lc "$bad1")"
assert_check "$tsv" dpkg-status FAIL "unpacked package: dpkg-status FAIL"
check 1 "$(lc_rc "$bad1")" "unpacked package: rc=1"

# build leftovers -> FAIL
bad2="$T/bad-leftovers"; cp -a "$good" "$bad2"; mkdir -p "$bad2/.git" "$bad2/tmp"; : > "$bad2/root/.bash_history"
tsv="$(lc "$bad2")"
assert_check "$tsv" no-build-leftovers FAIL "dirty layer: no-build-leftovers FAIL"

# Debian kernel present -> FAIL
bad3="$T/bad-debiankernel"; cp -a "$good" "$bad3"; mkdir -p "$bad3/var/lib/dpkg/info"
: > "$bad3/var/lib/dpkg/info/linux-image-7.1.0-test.list"
tsv="$(lc "$bad3")"
assert_check "$tsv" one-kernel FAIL "Debian 7.1 kernel: one-kernel FAIL"

# Ubuntu origin -> FAIL
bad4="$T/bad-ubuntu"; cp -a "$good" "$bad4"
printf 'Package: snapd\nStatus: install ok installed\nVersion: 1\nOrigin: Ubuntu\n' >> "$bad4/var/lib/dpkg/status"
tsv="$(lc "$bad4")"
assert_check "$tsv" no-ubuntu FAIL "Ubuntu origin: no-ubuntu FAIL"

# braille stack -> FAIL (files, then a package record alone); good layer PASS
assert_check "$(lc "$good")" no-braille PASS "good layer: no braille"
bb1="$T/bad-brltty-files"; cp -a "$good" "$bb1"; mkdir -p "$bb1/usr/bin" "$bb1/usr/lib/udev/rules.d"
: > "$bb1/usr/bin/brltty"; : > "$bb1/usr/lib/udev/rules.d/85-brltty.rules"
tsv="$(lc "$bb1")"
assert_check "$tsv" no-braille FAIL "brltty daemon + udev rule: no-braille FAIL"
bb2="$T/bad-brlapi-pkg"; cp -a "$good" "$bb2"
printf '\nPackage: libbrlapi0.8\nStatus: install ok installed\nVersion: 6.9.1\n' >> "$bb2/var/lib/dpkg/status"
tsv="$(lc "$bb2")"
assert_check "$tsv" no-braille FAIL "libbrlapi package record: no-braille FAIL"
for state in unpacked config-files; do
    bb="$T/bad-brltty-$state"; cp -a "$good" "$bb"
    printf '\nPackage: brltty\nStatus: install ok %s\nVersion: 6.9.1\n' "$state" >> "$bb/var/lib/dpkg/status"
    assert_check "$(lc "$bb")" no-braille FAIL "brltty $state record: no-braille FAIL"
done
bb3="$T/ok-brltty-word"; cp -a "$good" "$bb3"; mkdir -p "$bb3/usr/share/doc/foo"
: > "$bb3/usr/share/doc/foo/notes-about-brltty-support.txt"
tsv="$(lc "$bb3")"
assert_check "$tsv" no-braille PASS "an unrelated doc file naming brltty: no-braille PASS"

# manifest mismatch -> FAIL (both directions: missing + extra)
mf="$T/manifest.tsv"; printf 'foo\t1\nbar\t2\n' > "$mf"
tsv="$(lc "$good" --manifest "$mf")"
assert_check "$tsv" pkg-set-manifest PASS "manifest matches: pkg-set-manifest PASS"
printf 'foo\t1\nbar\t2\nqux\t9\n' > "$mf"
tsv="$(lc "$good" --manifest "$mf")"
assert_check "$tsv" pkg-set-manifest FAIL "manifest missing qux: pkg-set-manifest FAIL"

# quoted #error labwc -> FAIL; clean labwc -> PASS
cl_bad="$T/cl-bad"; cp -a "$good" "$cl_bad"; mkdir -p "$cl_bad/opt/singularity/bin"
mk_elf '#error "Missing shader preamble"' "$cl_bad/opt/singularity/bin/labwc"
tsv="$(lc "$cl_bad")"
assert_check "$tsv" labwc-shader-gate FAIL "quoted #error labwc: shader gate FAIL"
cl_ok="$T/cl-ok"; cp -a "$good" "$cl_ok"; mkdir -p "$cl_ok/opt/singularity/bin"
mk_elf '#error Missing shader preamble' "$cl_ok/opt/singularity/bin/labwc"
tsv="$(lc "$cl_ok")"
assert_check "$tsv" labwc-shader-gate PASS "clean labwc: shader gate PASS"

# layer chain: expected parent sha mismatch -> FAIL, match -> PASS
chain="$T/chain.tsv"; : > "$chain"
chainlayer="$T/chainlayer"; mkdir -p "$chainlayer"; printf 'x' > "$chainlayer/one"
# dir layers have no whole-file sha -> chain SKIP (documented); use a file layer
printf 'layer-bytes' > "$T/test.squashfs"   # not a real squashfs, but _sha_file works on files
printf 'parent-bytes' > "$T/base.squashfs"
goodsha="$(sha256sum "$T/base.squashfs" | awk '{print $1}')"
tsv="$(lc "$T/test.squashfs" --chain "$chain" --lower "$T/base.squashfs" --expect-parent "base:$goodsha")"
assert_check "$tsv" layer-chain PASS "layer chain: matching parent sha PASS"
tsv="$(lc "$T/test.squashfs" --chain "$chain" --lower "$T/base.squashfs" --expect-parent "base:deadbeef")"
assert_check "$tsv" layer-chain FAIL "layer chain: mismatched parent sha FAIL"

# stale reuse stamp / determinism member-list: prev differs -> WARN
prev="$T/prev"; cp -a "$good" "$prev"; printf 'extra' > "$prev/extra-file"
tsv="$(lc "$good" --prev "$prev")"
assert_check "$tsv" member-list-determinism WARN "member list differs from prev: WARN"

# ===========================================================================
echo "== check-layers.sh: one-kernel, two-line arm64 contract =="
# arm64 base carries BOTH NCZ lines (stable + next, KERNEL-LINES): exactly that pair passes,
# a third tree / a missing line / a stale rc fails. amd64 keeps the single-tree rule.
KSTABLE="$(. "$ROOT/build/lib/kernel-lines.sh" && ncz_kl_kver stable arm64)"
KNEXT="$(. "$ROOT/build/lib/kernel-lines.sh" && ncz_kl_kver next arm64)"
AMD_STABLE="$(tr -d '[:space:]' < "$ROOT/assets/kernel/amd64-stable/KVER")"
lc_arch() {  # <arch> <layer> -> TSV
    local a="$1" layer="$2"; shift 2
    bash "$CL" "$layer" --arch "$a" --stage t "$@" 2>/dev/null
}
mk_kl() {  # <name> <kver>... -> layer dir with those module trees
    local d="$T/$1"; shift; cp -a "$good" "$d"
    local k; for k in "$@"; do mkdir -p "$d/usr/lib/modules/$k"; : > "$d/usr/lib/modules/$k/modules.dep"; done
    printf '%s' "$d"
}
a_pair="$(mk_kl a-pair "$KSTABLE" "$KNEXT")"
assert_check "$(lc_arch arm64 "$a_pair")" one-kernel PASS "arm64 base with stable+next trees: one-kernel PASS"
assert_check "$(lc_arch arm64 "$good")" one-kernel PASS "arm64 layer with no module tree (overlay): PASS"
a_third="$(mk_kl a-third "$KSTABLE" "$KNEXT" 7.2.7-sky1-ncz)"
assert_check "$(lc_arch arm64 "$a_third")" one-kernel FAIL "arm64 third module tree: FAIL"
a_miss="$(mk_kl a-miss "$KNEXT")"
assert_check "$(lc_arch arm64 "$a_miss")" one-kernel FAIL "arm64 missing the stable line: FAIL"
a_rc="$(mk_kl a-rc "$KSTABLE" 7.4.0-rc3-sky1-ncz)"
assert_check "$(lc_arch arm64 "$a_rc")" one-kernel FAIL "arm64 stale rc instead of the next line: FAIL"
grep -q "unexpected: 7.2.7-sky1-ncz" <<< "$(lc_arch arm64 "$a_third")" \
    && ok "arm64 failure names the unexpected tree" || bad "arm64 failure does not name the unexpected tree"
# amd64: one or both contract lines pass, a third or stale tree fails
m_one="$(mk_kl m-one "$AMD_STABLE")"
assert_check "$(lc_arch amd64 "$m_one")" one-kernel PASS "amd64 single expected tree: PASS"
AMD_NEXT="$(. "$ROOT/build/lib/kernel-lines.sh" && ncz_kl_kver next amd64)"
m_two="$(mk_kl m-two "$AMD_STABLE" "$AMD_NEXT")"
assert_check "$(lc_arch amd64 "$m_two")" one-kernel PASS "amd64 stable+next trees (hook helper staged, both lines installed): PASS"
m_third="$(mk_kl m-third "$AMD_STABLE" "$AMD_NEXT" 7.2.7-t2-ncz)"
assert_check "$(lc_arch amd64 "$m_third")" one-kernel FAIL "amd64 third tree: FAIL"
m_stale="$(mk_kl m-stale "$AMD_STABLE" 7.4.0-rc3-t2-ncz)"
assert_check "$(lc_arch amd64 "$m_stale")" one-kernel FAIL "amd64 stale rc next to stable: FAIL"
m_wrong="$(mk_kl m-wrong 7.0.1-t2-ncz)"
assert_check "$(lc_arch amd64 "$m_wrong")" one-kernel FAIL "amd64 wrong KVER: FAIL"

echo "== check-layers.sh: hook helper libs staged beside the post-install hooks =="
META="usr/local/lib/cix-installer"
h_ok="$T/hl-ok"; cp -a "$good" "$h_ok"; mkdir -p "$h_ok/$META/post-install/lib" "$h_ok/$META/build/lib" "$h_ok/$META/assets/kernel"
: > "$h_ok/$META/post-install/10-our-kernel.sh"; printf '# lib\n' > "$h_ok/$META/build/lib/kernel-lines.sh"; printf '# lib\n' > "$h_ok/$META/post-install/lib/kernel-lines.sh"; printf 'LINES_SCHEMA=1\n' > "$h_ok/$META/assets/kernel/KERNEL-LINES"
for a in amd64 arm64; do assert_check "$(lc_arch $a "$h_ok")" hook-libs PASS "$a layer with hooks + helper + KERNEL-LINES: hook-libs PASS"; done
h_nolib="$T/hl-nolib"; cp -a "$good" "$h_nolib"; mkdir -p "$h_nolib/$META/post-install"; : > "$h_nolib/$META/post-install/10-our-kernel.sh"
for a in amd64 arm64; do assert_check "$(lc_arch $a "$h_nolib")" hook-libs FAIL "$a layer with hooks but no helper: hook-libs FAIL"; done
grep -q "kernel-lines.sh" <<< "$(lc_arch arm64 "$h_nolib")" && ok "hook-libs failure names the missing helper" || bad "hook-libs failure does not name the helper"
h_nopi="$T/hl-nopi"; cp -a "$h_ok" "$h_nopi"; rm -f "$h_nopi/$META/post-install/lib/kernel-lines.sh"
assert_check "$(lc_arch arm64 "$h_nopi")" hook-libs FAIL "helper only under build/lib, not post-install/lib (the 56-t2-dkms lookup): hook-libs FAIL"
h_nokl="$T/hl-nokl"; cp -a "$h_ok" "$h_nokl"; rm -f "$h_nokl/$META/assets/kernel/KERNEL-LINES"
assert_check "$(lc_arch arm64 "$h_nokl")" hook-libs FAIL "helper without KERNEL-LINES: hook-libs FAIL"
assert_check "$(lc_arch arm64 "$good")" hook-libs SKIP "layer without post-install hooks: hook-libs SKIP"
h_delta="$T/hl-delta"; cp -a "$good" "$h_delta"; mkdir -p "$h_delta/$META/post-install"; : > "$h_delta/$META/post-install/58-screensaver-shader.sh"
assert_check "$(lc_arch arm64 "$h_delta" --lower "$h_ok")" hook-libs PASS "overlay delta finds the helper in its lower layer"

mkdir -p "$T/desktop-hotfix/opt/singularity/bin"
touch "$T/desktop-hotfix/opt/singularity/bin/singularity-desktop"
assert_check "$(lc "$T/desktop-hotfix" --lower "$h_ok")" content-assertions SKIP "payload-only hotfix does not inherit /usr for desktop checks"

echo "== check-layers.sh: amd64 base carries both kernel lines' staged debs =="
KS="$(. "$ROOT/build/lib/kernel-lines.sh" && ncz_kl_kver stable amd64)"; PS="$(. "$ROOT/build/lib/kernel-lines.sh" && ncz_kl_pkg stable amd64)"
KN="$(. "$ROOT/build/lib/kernel-lines.sh" && ncz_kl_kver next amd64)"; PN="$(. "$ROOT/build/lib/kernel-lines.sh" && ncz_kl_pkg next amd64)"
mk_ka() {  # <name> -> hook layer with all four debs
    local d="$T/$1" a="$T/$1/$META/assets/kernel"; cp -a "$good" "$d"; mkdir -p "$d/$META/post-install" "$a/amd64-stable" "$a/amd64-next"
    : > "$d/$META/post-install/10-amd64-kernel.sh"
    : > "$a/amd64-stable/linux-image-${KS}_${PS}_amd64.deb"; : > "$a/amd64-stable/linux-headers-${KS}_${PS}_amd64.deb"
    : > "$a/amd64-next/linux-image-${KN}_${PN}_amd64.deb"; : > "$a/amd64-next/linux-headers-${KN}_${PN}_amd64.deb"
    printf '%s' "$d"
}
ka_ok="$(mk_ka ka-ok)"
assert_check "$(lc_arch amd64 "$ka_ok")" amd64-kernel-assets PASS "amd64 layer with both lines (image+headers): PASS"
ka_nonext="$(mk_ka ka-nonext)"; rm -rf "$ka_nonext/$META/assets/kernel/amd64-next"
assert_check "$(lc_arch amd64 "$ka_nonext")" amd64-kernel-assets FAIL "amd64 base without amd64-next: FAIL"
grep -q "amd64-next/linux-image-" <<< "$(lc_arch amd64 "$ka_nonext")" && ok "failure names the missing amd64-next image deb" || bad "failure does not name the missing deb"
ka_nohdr="$(mk_ka ka-nohdr)"; rm -f "$ka_nohdr/$META/assets/kernel/amd64-stable/linux-headers-${KS}_${PS}_amd64.deb"
assert_check "$(lc_arch amd64 "$ka_nohdr")" amd64-kernel-assets FAIL "amd64 base without the stable headers deb: FAIL"
ka_wrongpkg="$(mk_ka ka-wrong)"; mv "$ka_wrongpkg/$META/assets/kernel/amd64-next/linux-image-${KN}_${PN}_amd64.deb" "$ka_wrongpkg/$META/assets/kernel/amd64-next/linux-image-${KN}_0.0-1_amd64.deb"
assert_check "$(lc_arch amd64 "$ka_wrongpkg")" amd64-kernel-assets FAIL "amd64 next deb at the wrong package version: FAIL"
assert_check "$(lc_arch amd64 "$good")" amd64-kernel-assets SKIP "amd64 layer without hooks: SKIP"
ka_delta="$T/ka-delta"; cp -a "$good" "$ka_delta"; mkdir -p "$ka_delta/$META/post-install"; : > "$ka_delta/$META/post-install/58-screensaver-shader.sh"
assert_check "$(lc_arch amd64 "$ka_delta" --lower "$ka_ok")" amd64-kernel-assets PASS "overlay delta finds both lines in its lower layer"
[ -z "$(lc_arch arm64 "$ka_nonext" | awk -F'\t' '$3=="amd64-kernel-assets"')" ] && ok "arm64 layers are not asked for amd64 kernel debs" || bad "arm64 layer got an amd64-kernel-assets row"

echo "== layers-preflight.sh =="
PFCHK="$T/pf-checks.tsv"
PF() {  # [args...] -> writes the TSV to $PFCHK; echoes the human log
    : > "$PFCHK"
    bash "$PRE" --arch amd64 --root "$ROOT" --checks-out "$PFCHK" "$@" 2>&1
}
assert_pre() {  # <unused> <check-id> <PASS|FAIL|SKIP|WARN> <what>
    local id="$2" want="$3" what="$4" got
    got="$(awk -F'\t' -v i="$id" '$3==i{print $4; exit}' "$PFCHK" 2>/dev/null)"
    check "$want" "$got" "$what"
}
# a fake `df` fixture that always shows plenty of space
dfok="$T/df-ok"; printf 'Filesystem 1024-blocks Used Available Capacity Mounted on\n/dev/x 100 1 %d 1%% /\n' $((200*1024*1024)) > "$dfok"
dflow="$T/df-low"; printf 'Filesystem 1024-blocks Used Available Capacity Mounted on\n/dev/x 100 1 %d 1%% /\n' $((5*1024*1024)) > "$dflow"

# (1) missing frozen deb -> FAIL
out="$(PF --run-dir "$T/r1" --no-payload --df-fixture "$dfok" --scratch "$T/scratch-none")"
str="$out"; mkdir -p "$T/r1"; out="$(PF --run-dir "$T/r1" --df-fixture "$dfok" --scratch "$T/scratch-none")"
assert_pre "$out" frozen-deb FAIL "missing frozen deb -> frozen-deb FAIL"

# (2) frozen deb sha mismatch -> FAIL
mkdir -p "$T/debs" "$T/r2/singularity-sources/out"
printf 'not-a-deb' > "$T/r2/singularity-sources/out/ncz-singularity-desktop_1_amd64.deb"
out="$(PF --run-dir "$T/r2" --payload-deb "$T/r2/singularity-sources/out/ncz-singularity-desktop_1_amd64.deb" \
        --df-fixture "$dfok" --scratch "$T/scratch-none" --deb-dir "$T/debs" --prov-check "$T/prov-ok.sh" 2>&1)"
# no recorded sha256 -> FAIL
assert_pre "$out" frozen-deb FAIL "frozen deb without recorded sha -> FAIL"

# (3) low disk -> resources FAIL
out="$(PF --run-dir "$T/r1" --no-payload --df-fixture "$dflow" --scratch "$T/scratch-none" 2>&1)"
assert_pre "$out" resources FAIL "low disk (<60GB) -> resources FAIL"

# (4) tmpfs build fs is not testable here (needs findmnt); assert the df line works on good
out="$(PF --run-dir "$T/r1" --no-payload --df-fixture "$dfok" --scratch "$T/scratch-none" 2>&1)"
assert_pre "$out" resources PASS "plenty of disk -> resources (disk) no FAIL"

# (5) dirty subproject scratch -> clean-tree FAIL; clean -> PASS
mkdir -p "$T/scratch-dirty/singularity-desktop/subprojects"
out="$(PF --run-dir "$T/r1" --no-payload --df-fixture "$dfok" --scratch "$T/scratch-dirty" 2>&1)"
assert_pre "$out" clean-tree FAIL "leftover singularity-desktop -> clean-tree FAIL"
mkdir -p "$T/scratch-clean"
out="$(PF --run-dir "$T/r1" --no-payload --df-fixture "$dfok" --scratch "$T/scratch-clean" 2>&1)"
assert_pre "$out" clean-tree PASS "clean scratch -> clean-tree PASS"
# --quarantine moves it aside and passes
out="$(PF --run-dir "$T/r1" --no-payload --df-fixture "$dfok" --scratch "$T/scratch-dirty" --quarantine 2>&1)"
assert_pre "$out" clean-tree PASS "--quarantine clears the leftover -> clean-tree PASS"

# (6) SDE unset -> resources FAIL (assert the exact finding, not the first row)
out="$(PF --run-dir "$T/r1" --no-payload --df-fixture "$dfok" --scratch "$T/scratch-clean" 2>&1)"
grep -q 'SOURCE_DATE_EPOCH is not set' <<<"$out" && ok "SOURCE_DATE_EPOCH unset -> resources FAIL" \
    || bad "SOURCE_DATE_EPOCH unset not detected"

# (6b) build-lock ownership: our own build's lock is expected (PASS), a foreign
# live holder FAILS
lockf="$T/r1-lock"; printf '%s\n' "$$" > "$lockf"
out="$(PF --run-dir "$T/r1" --no-payload --df-fixture "$dfok" --scratch "$T/scratch-clean" --lock-file "$lockf" --lock-owner "$$" 2>&1)"
grep -q 'this build holds the lock' <<<"$out" && ok "own build lock recognized (--lock-owner)" || bad "own build lock flagged as foreign"
sleep 300 & extpid=$!
printf '%s\n' "$extpid" > "$lockf"
out="$(PF --run-dir "$T/r1" --no-payload --df-fixture "$dfok" --scratch "$T/scratch-clean" --lock-file "$lockf" 2>&1)"
grep -q 'another build holds the lock' <<<"$out" && ok "a foreign live lock FAILS" || bad "foreign lock not detected"
kill "$extpid" 2>/dev/null

# (7) inputs: duplicate versions -> FAIL; prov tool rejecting -> inputs-unique FAIL
mk_debdir() {  # dir, name, version
    local d="$1" n="$2" v="$3"; mkdir -p "$d"
    # a .deb-shaped file whose Architecture field parses via a stub dpkg-deb
    printf '%s %s' "$n" "$v" > "$d/${n}_${v}_amd64.deb"
}
# stub dpkg-deb so the preflight can read Architecture/Package/Version
STUB="$T/bin"; mkdir -p "$STUB"
cat > "$STUB/dpkg-deb" <<'EOF'
#!/bin/bash
# minimal dpkg-deb -f <deb> <Field> for the test fixtures: fields encoded in the name
deb="$2"; field="$3"
case "$field" in
  Architecture) printf 'amd64\n' ;;
  Package) printf '%s\n' "$(basename "$deb" | sed -E 's/_[^_]+_[^_]+\.deb$//')" ;;
  Version) printf '%s\n' "$(basename "$deb" | sed -E 's/^[^_]+_([^_]+)_.*$/\1/')" ;;
esac
EOF
chmod +x "$STUB/dpkg-deb"
provok="$T/prov-ok.sh"; printf '#!/bin/bash\nexit 0\n' > "$provok"; chmod +x "$provok"
provfail="$T/prov-fail.sh"; printf '#!/bin/bash\nexit 1\n' > "$provfail"; chmod +x "$provfail"
dupdir="$T/dups"; mk_debdir "$dupdir" ncz-foo 1.0; mk_debdir "$dupdir" ncz-foo 2.0
PATH="$STUB:$PATH" out="$(PF --run-dir "$T/r1" --no-payload --df-fixture "$dfok" --scratch "$T/scratch-clean" --deb-dir "$dupdir" --prov-check "$provok" 2>&1)"
assert_pre "$out" inputs-unique FAIL "duplicate package versions -> inputs-unique FAIL"
onedir="$T/one"; mk_debdir "$onedir" ncz-foo 1.0
PATH="$STUB:$PATH" out="$(PF --run-dir "$T/r1" --no-payload --df-fixture "$dfok" --scratch "$T/scratch-clean" --deb-dir "$onedir" --prov-check "$provok" 2>&1)"
assert_pre "$out" inputs-ledger PASS "one version, prov OK -> inputs-ledger PASS"
PATH="$STUB:$PATH" out="$(PF --run-dir "$T/r1" --no-payload --df-fixture "$dfok" --scratch "$T/scratch-clean" --deb-dir "$onedir" --prov-check "$provfail" 2>&1)"
assert_pre "$out" inputs-ledger FAIL "prov tool rejects -> inputs-ledger FAIL"

# (8) pins: determinism.pin freshness is a real repo check -> expect no FAIL on this tree
out="$(PF --run-dir "$T/r1" --no-payload --df-fixture "$dfok" --scratch "$T/scratch-clean" 2>&1)"
assert_pre "$out" pins PASS "pin consistency on this tree -> pins PASS"

# (9) overall exit code: a FAIL makes preflight exit non-zero
PATH="$STUB:$PATH" bash "$PRE" --arch amd64 --root "$ROOT" --run-dir "$T/r1" --no-payload \
    --df-fixture "$dflow" --scratch "$T/scratch-clean" --deb-dir "$onedir" --prov-check "$provok" >/dev/null 2>&1
check 1 "$?" "a FAIL makes layers-preflight exit non-zero"

# (10) result file written for the receipt
[ -f "$T/r1/layers-preflight.result" ] && ok "layers-preflight.result written" || bad "layers-preflight.result missing"

# ===========================================================================
echo "== build-image.sh integration =="
# --layers-check-only runs the post-checks against a dir of layers and exits
LONLY="$T/lonly"; mkdir -p "$LONLY"; cp -a "$good" "$LONLY/base.dir"
# (a dir of *.squashfs is required; make one nominal squashfs file -> integrity FAIL)
: > "$LONLY/base.squashfs"
bash "$ROOT/build/build-image.sh" --arch amd64 --layers-check-only "$LONLY" >/dev/null 2>&1
check 1 "$?" "--layers-check-only on an invalid squashfs -> rc=1"
# bad --arch rejected
bash "$ROOT/build/build-image.sh" --arch riscv --layers-check-only "$LONLY" >/dev/null 2>&1
check 2 "$?" "--layers-check-only with bad arch -> usage rc=2"

# plan mentions the new checks
plan="$(bash "$ROOT/build/build-image.sh" --arch amd64 --full --dry-run 2>/dev/null)"
grep -q 'layers-preflight' <<<"$plan" && ok "plan names layers-preflight" || bad "plan omits layers-preflight"
grep -q 'check-layers.sh' <<<"$plan" && ok "plan names the post-checks" || bad "plan omits the post-checks"
grep -q 'layer-checks.tsv' <<<"$plan" && ok "plan names the findings TSV" || bad "plan omits the findings TSV"

echo
printf '== layers-hardening tests: %d passed, %d failed ==\n' "$PASS" "$FAIL"
[ "$FAIL" = 0 ]
