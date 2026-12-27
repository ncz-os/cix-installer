#!/bin/bash
# Exercise pin changes in a small disposable tree under this checkout.
set -u
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
BASE="$ROOT/.kernel-bump-test"
mkdir -p "$BASE" || exit 1
T="$(mktemp -d "$BASE/case.XXXXXX")" || exit 1
trap 'rm -rf "$T"; rmdir "$BASE" 2>/dev/null || true' EXIT
D="$T/tree"
mkdir -p "$D/build/lib" "$D/assets/kernel" "$D/packaging/ncz-boot-refresh" "$D/manifests"
cp "$ROOT/manifests/forky-snapshot.tsv" "$D/manifests/"
cp "$ROOT/build/kernel-bump.sh" "$D/build/"
cp "$ROOT/build/lib/kernel-bump.py" "$D/build/lib/"
cp "$ROOT/build/build-kernel-debs.sh" "$D/build/"
cp "$ROOT/assets/kernel/KERNEL-LINES" "$ROOT/assets/kernel/default-kernel.json" "$ROOT/assets/kernel/mainline.release" "$ROOT/assets/kernel/stable.release" "$D/assets/kernel/"
cp "$ROOT/packaging/ncz-boot-refresh/KERNEL-LINES" "$D/packaging/ncz-boot-refresh/"
# The cases below exercise the rc7 -> final transition and the legacy amd64 revision form, so
# each fixture tree is frozen at the 7.4.0-rc7 pin (T2 7.4.0-rc7-1, Sky1 +r321, boot r322)
# instead of following the live pin, which has since moved to 7.4.0 final.
freeze_rc7() {
    local kl
    for kl in "$1/assets/kernel/KERNEL-LINES" "$1/packaging/ncz-boot-refresh/KERNEL-LINES"; do
        sed -i -e 's/^KVER_next_amd64=.*/KVER_next_amd64=7.4.0-rc7-t2-ncz/' -e 's/^PKG_next_amd64=.*/PKG_next_amd64=7.4.0-rc7-1/' \
            -e 's/^KVER_next_arm64=.*/KVER_next_arm64=7.4.0-rc7-sky1-ncz/' -e 's/^PKG_next_arm64=.*/PKG_next_arm64=7.4.0-rc7-sky1-ncz+r321/' \
            -e 's/^BOOT_REV_arm64=.*/BOOT_REV_arm64=r322/' "$kl"
    done
    python3 - "$1/assets/kernel/default-kernel.json" <<'PY'
import json, sys
p = sys.argv[1]
d = json.load(open(p))
pins = {"7.4.0-t2-ncz": ("7.4.0-rc7-t2-ncz", "7.4.0-rc7-1"), "7.4.0-sky1-ncz": ("7.4.0-rc7-sky1-ncz", "7.4.0-rc7-sky1-ncz+r321")}
def walk(o):
    if isinstance(o, dict):
        if o.get("kver") in pins:
            o["kver"], o["pkgversion"] = pins[o["kver"]]
        for v in o.values():
            walk(v)
    elif isinstance(o, list):
        for v in o:
            walk(v)
walk(d)
open(p, "w").write(json.dumps(d, indent=2) + "\n")
PY
    printf 'r321-7.4.0-rc7-sky1-ncz-20261215\n' > "$1/assets/kernel/mainline.release"
}
freeze_rc7 "$D"
OLDREV="$(sed -n 's/^PKG_next_arm64=.*+\(r[0-9]*\)$/\1/p' "$D/assets/kernel/KERNEL-LINES")"
printf '%s\n' "$OLDREV" > "$D/assets/kernel/mainline.deb-revision"
KVER="$(sed -n 's/^KVER_next_arm64=//p' "$D/assets/kernel/KERNEL-LINES")"
STAGE="$T/r999999-$KVER-20261215"
mkdir -p "$STAGE" "$D/assets/kernel/mali/$KVER" "$D/assets/kernel/npu/$KVER" "$D/assets/kernel/vpu/$KVER"
printf '%s\n' "$KVER" > "$STAGE/KVER"
for item in mali/mali_kbase mali/memory_group_manager mali/protected_memory_allocator npu/aipu vpu/amvx; do
    driver="${item%%/*}"; module="${item#*/}"
    printf 'fixture\n' > "$D/assets/kernel/$driver/$KVER/$module.ko"
done
pass=0; fail=0
ok() { echo "PASS: $1"; pass=$((pass + 1)); }
bad() { echo "FAIL: $1"; fail=$((fail + 1)); }
bump() { bash "$D/build/kernel-bump.sh" --line next --arch arm64 --kver "$KVER" --rev r999999 --epoch 1796083200 --staging "$STAGE" "$@"; }
snapshot() { ( cd "$D" && find . -type f -exec shasum -a 256 {} \; | sort ); }
snapshot > "$T/before"
if bump --check > "$T/plan" && [ -s "$T/plan" ] && snapshot | cmp -s "$T/before" -; then ok 'dry run prints plan and changes nothing'; else bad 'dry run'; fi
if bump --apply > "$T/apply"; then ok 'apply succeeds'; else bad 'apply succeeds'; fi
snapshot > "$T/after"
if python3 - "$T/before" "$T/after" <<'PY'
import sys

def paths(path):
    return {line.split('  ', 1)[1]: line.split('  ', 1)[0] for line in open(path).read().splitlines()}
a, b = map(paths, sys.argv[1:])
changed = {p for p in a.keys() | b.keys() if a.get(p) != b.get(p)}
expected = {'./assets/kernel/KERNEL-LINES', './packaging/ncz-boot-refresh/KERNEL-LINES', './assets/kernel/default-kernel.json', './assets/kernel/mainline.release', './assets/kernel/mainline.deb-revision', './build/build-kernel-debs.sh'}
if changed != expected:
    print('unexpected changed paths:', sorted(changed ^ expected))
    sys.exit(1)
PY
then ok 'only expected derived files changed'; else bad 'only expected derived files changed'; fi
if cmp -s "$D/assets/kernel/KERNEL-LINES" "$D/packaging/ncz-boot-refresh/KERNEL-LINES"; then ok 'KERNEL-LINES copies identical'; else bad 'KERNEL-LINES copies differ'; fi
if [ "$(grep -c '^        \*+r999999)' "$D/build/build-kernel-debs.sh")" -eq 1 ]; then ok 'epoch case added exactly once'; else bad 'epoch case count'; fi
printf '{"file":"linux-image-%s_%s+r999999_arm64.deb"}\n' "$KVER" "$KVER" > "$D/assets/kernel-manifest.json"
snapshot > "$T/after"
if bump --apply > "$T/again" && snapshot | cmp -s "$T/after" -; then ok 'second apply idempotent with recorded manifest'; else bad 'idempotence'; fi
DOWNSTAGE="$T/$OLDREV-$KVER-20261215"
mkdir -p "$DOWNSTAGE"; printf '%s\n' "$KVER" > "$DOWNSTAGE/KVER"
if ! bash "$D/build/kernel-bump.sh" --line next --arch arm64 --kver "$KVER" --rev "$OLDREV" --epoch 1796083200 --staging "$DOWNSTAGE" --apply > "$T/down.log" 2>&1 && grep -q 'revision downgrade or reuse refused' "$T/down.log" && snapshot | cmp -s "$T/after" -; then ok 'revision downgrade refused'; else bad 'revision downgrade'; fi
OLD="$(sed -n 's/^KVER_stable_arm64=//p' "$D/assets/kernel/KERNEL-LINES")"
OLDSTAGE="$T/r1000000-$OLD-20261215"
mkdir -p "$OLDSTAGE"; printf '%s\n' "$OLD" > "$OLDSTAGE/KVER"
if ! bash "$D/build/kernel-bump.sh" --line next --arch arm64 --kver "$OLD" --rev r1000000 --epoch 1796083200 --staging "$OLDSTAGE" --apply > "$T/old.log" 2>&1 && grep -q 'kernel version downgrade refused' "$T/old.log" && snapshot | cmp -s "$T/after" -; then ok 'kernel version downgrade refused'; else bad 'kernel version downgrade'; fi
NEWSTAGE="$T/r1000000-$KVER-20261215"
mkdir -p "$NEWSTAGE"; printf '%s\n' "$KVER" > "$NEWSTAGE/KVER"
rm "$D/assets/kernel/npu/$KVER/aipu.ko"
snapshot > "$T/missing"
if ! bash "$D/build/kernel-bump.sh" --line next --arch arm64 --kver "$KVER" --rev r1000000 --epoch 1796083200 --staging "$NEWSTAGE" --apply > "$T/missing.log" 2>&1 && grep -q 'missing overlay for staged KVER' "$T/missing.log" && snapshot | cmp -s "$T/missing" -; then ok 'missing overlay refused'; else bad 'missing overlay'; fi
# A recorded historical revision with no epoch-table entry cannot be reused.
printf 'fixture\n' > "$D/assets/kernel/npu/$KVER/aipu.ko"
mkdir -p "$D/manifests"
printf 'linux-image-%s\t%s+r1000000\tarm64\tfixture\n' "$KVER" "$KVER" > "$D/manifests/ncz-packages.tsv"
snapshot > "$T/history"
if ! bash "$D/build/kernel-bump.sh" --line next --arch arm64 --kver "$KVER" --rev r1000000 --epoch 1796083200 --staging "$NEWSTAGE" --apply > "$T/history.log" 2>&1 && grep -q 'revision already recorded in a kernel ledger or manifest' "$T/history.log" && snapshot | cmp -s "$T/history" -; then ok 'historical ledger revision reuse refused'; else bad 'historical ledger revision reuse'; fi
# Independent fixture for the rc7 -> final transition.
F="$T/final-tree"; mkdir -p "$F/build/lib" "$F/assets/kernel" "$F/packaging/ncz-boot-refresh" "$F/manifests"
cp "$ROOT/build/kernel-bump.sh" "$ROOT/build/build-kernel-debs.sh" "$F/build/"
cp "$ROOT/build/lib/kernel-bump.py" "$F/build/lib/"
cp "$ROOT/manifests/base.pin" "$F/manifests/"
cp "$ROOT/assets/kernel/KERNEL-LINES" "$ROOT/assets/kernel/default-kernel.json" "$ROOT/assets/kernel/mainline.release" "$ROOT/assets/kernel/stable.release" "$F/assets/kernel/"
cp "$ROOT/packaging/ncz-boot-refresh/KERNEL-LINES" "$F/packaging/ncz-boot-refresh/"
freeze_rc7 "$F"
FK=7.4.0-sky1-ncz
for item in mali/mali_kbase mali/memory_group_manager mali/protected_memory_allocator npu/aipu vpu/amvx; do
    mkdir -p "$F/assets/kernel/${item%%/*}/$FK"; printf 'fixture\n' > "$F/assets/kernel/${item%%/*}/$FK/${item#*/}.ko"
done
for rev in r1 r2 r323; do mkdir -p "$T/$rev-$FK-20261216"; printf '%s\n' "$FK" > "$T/$rev-$FK-20261216/KVER"; done
fbump() { local rev="$1"; shift; bash "$F/build/kernel-bump.sh" --line next --arch arm64 --kver "$FK" --rev "$rev" --staging "$T/$rev-$FK-20261216" "$@"; }
if ! fbump r323 --check > /dev/null 2>&1 && fbump r323 --legacy-revision --check > /dev/null 2>&1; then ok 'final legacy global revision requires explicit flag'; else bad 'final legacy flag'; fi
printf 'cixmini-boot\t1.9+r323\tarm64\tfixture\n' > "$F/manifests/ncz-packages.tsv"
if ! fbump r1 --check > "$T/boot-old.log" 2>&1 && grep -q 'older than a recorded boot package' "$T/boot-old.log"; then ok 'boot pin behind ledger is refused'; else bad 'stale boot pin accepted'; fi
rm "$F/manifests/ncz-packages.tsv"
if fbump r1 --apply > "$T/final-arm.log" 2>&1 && grep -q '^PKG_next_arm64=7.4.0-sky1-ncz+r1$' "$F/assets/kernel/KERNEL-LINES" && grep -q '^BOOT_REV_arm64=r323$' "$F/assets/kernel/KERNEL-LINES"; then ok 'rc7 r321 to final r1 advances boot to r323'; else bad 'arm64 final transition'; cat "$T/final-arm.log"; fi
if fbump r1 --apply > /dev/null 2>&1 && grep -q '^BOOT_REV_arm64=r323$' "$F/assets/kernel/KERNEL-LINES"; then ok 'final apply is idempotent'; else bad 'final idempotence'; fi
if fbump r2 --apply > /dev/null 2>&1 && grep -q '^BOOT_REV_arm64=r324$' "$F/assets/kernel/KERNEL-LINES" && ! fbump r1 --check > /dev/null 2>&1; then ok 'final r1 to r2 and downgrade refusal'; else bad 'final revision increment'; fi
if command -v dpkg >/dev/null && dpkg --compare-versions "$FK+r2" gt "$FK+r1"; then ok 'dpkg orders same-package r2 above r1'; else bad 'dpkg same-package ordering'; fi
# AMD64 uses the explicit sidecar convention; it must not alter Sky1 release or epoch.
AKVER="$(sed -n 's/^KVER_next_amd64=//p' "$D/assets/kernel/KERNEL-LINES")"
APKG="$(sed -n 's/^PKG_next_amd64=//p' "$D/assets/kernel/KERNEL-LINES")"
AREV="$(( ${APKG##*-} + 1 ))"
ASTAGE="$T/amd64"; mkdir -p "$ASTAGE"
printf '%s\n' "$AKVER" > "$ASTAGE/KVER"
printf '%s-%s\n' "${AKVER%-t2-ncz}" "$AREV" > "$ASTAGE/PKGVERSION"
if ! bash "$D/build/kernel-bump.sh" --line next --arch amd64 --kver "$AKVER" --rev "r$AREV" --staging "$ASTAGE" --check > /dev/null 2>&1; then ok 'legacy requires explicit flag'; else bad 'legacy accepted without flag'; fi
cp "$D/build/build-kernel-debs.sh" "$T/epoch-before"
cp "$D/assets/kernel/mainline.release" "$T/release-before"
if bash "$D/build/kernel-bump.sh" --line next --arch amd64 --kver "$AKVER" --rev "r$AREV" --staging "$ASTAGE" --legacy-revision --apply > /dev/null && cmp -s "$T/epoch-before" "$D/build/build-kernel-debs.sh" && cmp -s "$T/release-before" "$D/assets/kernel/mainline.release"; then ok 'amd64 sidecars set pin without altering Sky1 files'; else bad 'amd64 update'; fi
# amd64 Debian revisions restart at -1 per upstream KVER: a new KVER at rev r1 is accepted,
# while reusing the pinned KVER's revision with different bytes' package is refused.
NAKVER="7.9.0-rc1-t2-ncz"; NASTAGE="$T/amd64-newup"; mkdir -p "$NASTAGE"
printf '%s\n' "$NAKVER" > "$NASTAGE/KVER"; printf '7.9.0-rc1-1\n' > "$NASTAGE/PKGVERSION"
if bash "$D/build/kernel-bump.sh" --line next --arch amd64 --kver "$NAKVER" --rev r1 --staging "$NASTAGE" --legacy-revision --apply > "$T/newup.log" 2>&1 \
    && grep -q '^PKG_next_amd64=7.9.0-rc1-1$' "$D/assets/kernel/KERNEL-LINES"; then ok 'amd64 new upstream KVER restarts at -1'; else bad 'amd64 new upstream KVER'; fi
printf '7.9.0-rc1-1\n' > "$NASTAGE/PKGVERSION"; printf '7.9.0-rc1-t2-ncz\n' > "$NASTAGE/KVER"; mkdir -p "$T/amd64-reuse"
printf '7.9.0-rc1-t2-ncz\n' > "$T/amd64-reuse/KVER"; printf '7.9.0-rc1-0\n' > "$T/amd64-reuse/PKGVERSION"
if ! bash "$D/build/kernel-bump.sh" --line next --arch amd64 --kver 7.9.0-rc1-t2-ncz --rev r0 --staging "$T/amd64-reuse" --legacy-revision --apply > /dev/null 2>&1; then ok 'amd64 same-KVER revision downgrade refused'; else bad 'amd64 same-KVER downgrade accepted'; fi
# An rc -> final step whose version sorts BELOW the pinned rc under dpkg (7.9.0-1 < 7.9.0-rc1-1) is refused.
mkdir -p "$T/amd64-final"; printf '7.9.0-t2-ncz\n' > "$T/amd64-final/KVER"; printf '7.9.0-1\n' > "$T/amd64-final/PKGVERSION"
if ! bash "$D/build/kernel-bump.sh" --line next --arch amd64 --kver 7.9.0-t2-ncz --rev r1 --staging "$T/amd64-final" --legacy-revision --apply > "$T/final.log" 2>&1 && grep -q 'sort above the pinned' "$T/final.log"; then ok 'amd64 rc-to-final that sorts below the rc is refused'; else bad 'amd64 rc-to-final accepted'; fi
# Transition from the legacy rc to the final plus-r scheme.
printf '%s\n' '7.9.0-t2-ncz+r1' > "$T/amd64-final/PKGVERSION"
if bash "$D/build/kernel-bump.sh" --line next --arch amd64 --kver 7.9.0-t2-ncz --rev r1 --staging "$T/amd64-final" --apply > "$T/plus.log" 2>&1 && grep -q '^PKG_next_amd64=7.9.0-t2-ncz+r1$' "$D/assets/kernel/KERNEL-LINES"; then ok 'amd64 legacy rc to final plus-r'; else bad 'amd64 legacy rc to final plus-r'; fi
printf '%s\n' '7.9.0-t2-ncz+r2' > "$T/amd64-final/PKGVERSION"
if bash "$D/build/kernel-bump.sh" --line next --arch amd64 --kver 7.9.0-t2-ncz --rev r2 --staging "$T/amd64-final" --apply > /dev/null 2>&1; then ok 'amd64 plus-r revision increases'; else bad 'amd64 plus-r revision increases'; fi
printf '%s\n' '7.9.0-t2-ncz+r1' > "$T/amd64-final/PKGVERSION"
if ! bash "$D/build/kernel-bump.sh" --line next --arch amd64 --kver 7.9.0-t2-ncz --rev r1 --staging "$T/amd64-final" --check > /dev/null 2>&1; then ok 'amd64 plus-r revision cannot decrease'; else bad 'amd64 plus-r downgrade'; fi
printf '%s\n' '7.9.0-3' > "$T/amd64-final/PKGVERSION"
if ! bash "$D/build/kernel-bump.sh" --line next --arch amd64 --kver 7.9.0-t2-ncz --rev r3 --staging "$T/amd64-final" --legacy-revision --check > /dev/null 2>&1; then ok 'legacy refused after plus-r'; else bad 'legacy accepted after plus-r'; fi
printf '%s\n' '7.9.1-t2-ncz' > "$T/amd64-final/KVER"; printf '%s\n' '7.9.1-t2-ncz+r1' > "$T/amd64-final/PKGVERSION"
if bash "$D/build/kernel-bump.sh" --line next --arch amd64 --kver 7.9.1-t2-ncz --rev r1 --staging "$T/amd64-final" --check > /dev/null 2>&1; then ok 'amd64 plus-r next KVER restarts revision'; else bad 'amd64 plus-r next KVER'; fi
# arm64 --epoch defaults to the pinned snapshot time when omitted (dry run prints it).
if bash "$D/build/kernel-bump.sh" --line next --arch arm64 --kver "$KVER" --rev r999999 --staging "$STAGE" --check 2>&1 | grep -q 'defaulted to the pinned snapshot'; then ok 'arm64 epoch defaults to the pinned snapshot'; else bad 'arm64 epoch default'; fi
# A stable bump to a genuinely newer KVER updates the stable release and the
# desktop view only when stable is selected as the desktop default.
S="$T/stable-tree"
mkdir -p "$S/build/lib" "$S/assets/kernel" "$S/packaging/ncz-boot-refresh"
cp "$ROOT/build/kernel-bump.sh" "$ROOT/build/build-kernel-debs.sh" "$S/build/"
cp "$ROOT/build/lib/kernel-bump.py" "$S/build/lib/"
cp "$ROOT/assets/kernel/KERNEL-LINES" "$ROOT/assets/kernel/default-kernel.json" "$ROOT/assets/kernel/mainline.release" "$ROOT/assets/kernel/stable.release" "$S/assets/kernel/"
cp "$ROOT/packaging/ncz-boot-refresh/KERNEL-LINES" "$S/packaging/ncz-boot-refresh/"
SKVER="$(python3 - "$S/assets/kernel/KERNEL-LINES" <<'PYCODE'
import re, sys
text = open(sys.argv[1]).read()
kver = re.search(r'^KVER_stable_arm64=(.+)$', text, re.M).group(1)
base = re.match(r'(\d+(?:\.\d+)+)', kver).group(1).split('.')
base[-1] = str(int(base[-1]) + 1)
print('.'.join(base) + '-sky1-ncz')
PYCODE
)"
SSTAGE="$T/r1000001-$SKVER-20261215"
mkdir -p "$SSTAGE" "$S/assets/kernel/mali/$SKVER" "$S/assets/kernel/npu/$SKVER" "$S/assets/kernel/vpu/$SKVER"
printf '%s\n' "$SKVER" > "$SSTAGE/KVER"
for item in mali/mali_kbase mali/memory_group_manager mali/protected_memory_allocator npu/aipu vpu/amvx; do
    driver="${item%%/*}"; module="${item#*/}"
    printf 'fixture\n' > "$S/assets/kernel/$driver/$SKVER/$module.ko"
done
cp "$S/assets/kernel/mainline.release" "$T/stable-mainline-before"
if bash "$S/build/kernel-bump.sh" --line stable --arch arm64 --kver "$SKVER" --rev r1000001 --epoch 1796083200 --staging "$SSTAGE" --apply > "$T/stable.log" 2>&1 \
    && [ "$(cat "$S/assets/kernel/stable.release")" = "$(basename "$SSTAGE")" ] \
    && cmp -s "$T/stable-mainline-before" "$S/assets/kernel/mainline.release" \
    && cmp -s "$S/assets/kernel/KERNEL-LINES" "$S/packaging/ncz-boot-refresh/KERNEL-LINES" \
    && python3 - "$S" <<'PYCODE'
import json, pathlib, sys
root = pathlib.Path(sys.argv[1])
values = dict(line.split('=', 1) for line in (root / 'assets/kernel/KERNEL-LINES').read_text().splitlines() if '=' in line and not line.startswith('#'))
view = json.loads((root / 'assets/kernel/default-kernel.json').read_text())['arm64']
line = values['DEFAULT_LINE_desktop']
sys.exit(0 if view == {'kver': values[f'KVER_{line}_arm64'], 'pkgversion': values[f'PKG_{line}_arm64']} else 1)
PYCODE
then ok 'newer stable KVER updates stable release and preserves desktop view'; else bad 'newer stable KVER'; fi
printf 'RESULT: %s passed, %s failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
