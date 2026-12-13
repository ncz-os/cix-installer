#!/bin/bash
# shellcheck disable=SC1091,SC2329
# SC1091: kernel-lines.sh is sourced by path (not an input to shellcheck).
# SC2329: gate() is invoked indirectly, as expect()'s command argument.
# test-kernel-lifecycle.sh -- exercise build/check-kernel-lifecycle.py, the gate
# that keeps the TWO-LINE matrix honest: retired or too-old kernels can never
# be pinned again, PREVIOUS/STATE stay coherent per arch, the compatibility
# view matches KERNEL-LINES, and transitional (PREVIOUS / not-yet-staged) state
# WARNs in non-strict mode but fails closed in strict (build) mode.
#
# Fixture trees cover every refusal in both directions; the last block checks
# the real tree. No network, no host state; scratch stays under TMPDIR.
#
# Run: bash build/test-kernel-lifecycle.sh     Exit 0 = all cases pass.
set -uo pipefail
HERE="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
REPO="$(cd "$HERE/.." && pwd)"
GATE="$HERE/check-kernel-lifecycle.py"
command -v python3 >/dev/null 2>&1 || { echo "FAIL: python3 not available" >&2; exit 1; }
[ -f "$GATE" ] || { echo "FAIL: $GATE is missing"; exit 1; }

W_BASE="${TMPDIR:-$REPO/.scratch}"
mkdir -p "$W_BASE"
W="$(mktemp -d "$W_BASE/test-kernel-lifecycle.XXXXXX")"; trap 'rm -rf "$W"; rmdir "$W_BASE" 2>/dev/null; true' EXIT
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); echo "  PASS  $1"; }
bad() { FAIL=$((FAIL+1)); echo "  FAIL  $1"; [ -n "${2:-}" ] && printf '%s\n' "$2" | sed 's/^/        /'; }
# expect <label> <want-rc> <grep-pattern-or-empty> cmd...
expect() {
    local label="$1" want="$2" pat="$3" rc=0 out; shift 3
    out="$("$@" 2>&1)" || rc=$?
    if [ "$rc" != "$want" ]; then bad "$label: rc=$rc, wanted $want" "$out"; return; fi
    if [ -n "$pat" ] && ! printf '%s\n' "$out" | grep >/dev/null -E -- "$pat"; then
        bad "$label: output lacks /$pat/" "$out"; return
    fi
    ok "$label (rc=$rc)"
}

# Contract values, asked of the helper -- never hardcoded in the assertions.
export NCZ_KERNEL_LINES_FILE="$REPO/assets/kernel/KERNEL-LINES"
# shellcheck source=build/lib/kernel-lines.sh
. "$REPO/build/lib/kernel-lines.sh"
STABLE_AMD64="$(ncz_kl_kver stable amd64)"
NEXT_AMD64="$(ncz_kl_kver next amd64)"
STABLE_ARM64="$(ncz_kl_kver stable arm64)"
NEXT_ARM64="$(ncz_kl_kver next arm64)"
PKG_STABLE_AMD64="$(ncz_kl_pkg stable amd64)"
PKG_NEXT_AMD64="$(ncz_kl_pkg next amd64)"
PREV_ARM64="$(sed -nE 's/^PREVIOUS_arm64=([^[:space:]#]+).*/\1/p' "$REPO/assets/kernel/KERNEL-LIFECYCLE" | head -1)"
PREV_AMD64="$(sed -nE 's/^PREVIOUS_amd64=([^[:space:]#]+).*/\1/p' "$REPO/assets/kernel/KERNEL-LIFECYCLE" | head -1)"
PREV_STABLE_AMD64="$(sed -nE 's/^PREVIOUS_STABLE_amd64=([^[:space:]#,]+).*/\1/p' "$REPO/assets/kernel/KERNEL-LIFECYCLE" | head -1)"

# mktree <root>: a fully consistent, fully STAGED two-line fixture tree.
mktree() {
    python3 - "$1" "$REPO" "$STABLE_AMD64" "$NEXT_AMD64" "$STABLE_ARM64" "$NEXT_ARM64" "$PKG_STABLE_AMD64" "$PKG_NEXT_AMD64" <<'PY'
import json,os,shutil,sys
root,repo,sa,na,sarm,narm,pkg,pkg_next=sys.argv[1:9]
k=os.path.join(root,'assets/kernel')
os.makedirs(os.path.join(root,'build/lib'),exist_ok=True)
os.makedirs(os.path.join(k,'amd64-stable'),exist_ok=True)
os.makedirs(os.path.join(k,'amd64-next'),exist_ok=True)
os.makedirs(os.path.join(k,'installer'),exist_ok=True)
os.makedirs(os.path.join(k,'recovery'),exist_ok=True)
shutil.copy(repo+'/build/check-kernel-lifecycle.py',root+'/build/check-kernel-lifecycle.py')
shutil.copy(repo+'/build/lib/kernel-lines.sh',root+'/build/lib/kernel-lines.sh')
for f in ('KERNEL-LINES','KERNEL-POLICY','KERNEL-LIFECYCLE','default-kernel.json','mainline.release'):
    shutil.copy(repo+'/assets/kernel/'+f,k+'/'+f)
# A fully STAGED fixture has real package revisions on every line.  The
# fixture uses its OWN synthetic revisions (set unconditionally, so the
# fixture stays self-consistent whether the committed PKG values are PENDING
# or the real staged versions).
if pkg=='PENDING': pkg=sa.replace('-t2-ncz','')+'-1'
if pkg_next=='PENDING': pkg_next=na.replace('-t2-ncz','')+'-1'
lines=open(k+'/KERNEL-LINES').read()
import re
pkg_arm_next=narm.replace('-sky1-ncz','')+'-1'
pkg_arm_stable=sarm.replace('-sky1-ncz','')+'-1'
lines=re.sub(r'^PKG_stable_amd64=.*$','PKG_stable_amd64='+pkg,lines,flags=re.M)
lines=re.sub(r'^PKG_next_amd64=.*$','PKG_next_amd64='+pkg_next,lines,flags=re.M)
lines=re.sub(r'^PKG_stable_arm64=.*$','PKG_stable_arm64='+pkg_arm_stable,lines,flags=re.M)
lines=re.sub(r'^PKG_next_arm64=.*$','PKG_next_arm64='+pkg_arm_next,lines,flags=re.M)
open(k+'/KERNEL-LINES','w').write(lines)
view=json.load(open(k+'/default-kernel.json'))
view['amd64']['pkgversion']=pkg_next
view['arm64']['pkgversion']=pkg_arm_next
json.dump(view,open(k+'/default-kernel.json','w'),indent=2)
# Both amd64 line pointers are written from the contract (never copied), so the
# fixture is self-consistent regardless of the committed pin files.
open(k+'/amd64-stable/KVER','w').write(sa+'\n')
open(k+'/amd64-stable/PKGVERSION','w').write(pkg+'\n')
open(k+'/amd64-next/KVER','w').write(na+'\n')
open(k+'/amd64-next/PKGVERSION','w').write(pkg_next+'\n')
shutil.copy(repo+'/assets/kernel-manifest.json',root+'/assets/kernel-manifest.json')
sha='a'*64; shb='b'*64
def man(path,kver,pkgver,arch,sha,key):
    d={'schema':2,'arch':arch,'kver':kver,'package_revision':pkgver,
       'artifacts_status':'staged','staging_mode':'synthetic-fixture',
       'identity':{'kernel_release':kver,'vmlinuz_sha256':sha,
                   'image_deb_package':'linux-image-'+kver,
                   'headers_deb_package':'linux-headers-'+kver},
       key:{'linux-image-%s_%s_%s.deb'%(kver,pkgver,arch):{'sha256':sha},
            'linux-headers-%s_%s_%s.deb'%(kver,pkgver,arch):{'sha256':sha}}}
    if arch=='amd64':
        d['required_source']={'t2_cyclops_patch':
            '2010-vga-switcheroo-keep-boot-gpu-guard-on-non-t2-apple.patch'}
    json.dump(d,open(path,'w'),indent=2)
man(k+'/amd64-stable-manifest.json',sa,pkg,'amd64',sha,'artifacts')
man(k+'/amd64-next-manifest.json',na,pkg_next,'amd64',shb,'artifacts')
man(k+'/sky1-manifest.json',narm,'PENDING','arm64',shb,'debs')
man(k+'/sky1-stable-manifest.json',sarm,'PENDING','arm64',sha,'debs')
open(k+'/installer/KVER.amd64','w').write(sa+'\n')
open(k+'/installer/KVER.arm64','w').write(sarm+'\n')
open(k+'/recovery/KVER.amd64','w').write(sa+'\n')
open(k+'/recovery/KVER.arm64','w').write(sarm+'\n')
# The staged Sky1 pointers name the contract default line in a staged tree.
open(k+'/mainline.release','w').write('r400-%s-20261120\n'%narm)
km=json.load(open(root+'/assets/kernel-manifest.json'))
km.setdefault('variants',{}).setdefault('mainline',{})['kver']=narm
json.dump(km,open(root+'/assets/kernel-manifest.json','w'),indent=2)
PY
}
gate() { python3 "$1/build/check-kernel-lifecycle.py" --root "$1" "${@:2}"; }

# sky1_two_line <root>: rewrite the fixture's legacy single-line sky1 manifest
# into the P3b two-line shape (kernel_lines.stable + kernel_lines.next, joined
# top-level kver, versioned debs, identity) from the contract values.
sky1_two_line() {
    python3 - "$1" "$STABLE_ARM64" "$NEXT_ARM64" <<'PY'
import json,sys
root,sk,nk=sys.argv[1:4]
p=root+'/assets/kernel/sky1-manifest.json'
sp=sk.replace('-sky1-ncz','')+'-1'; np_=nk.replace('-sky1-ncz','')+'-1'
sha='a'*64; shb='b'*64
def line(k,pkg,sha):
    return {'kver':k,'package_version':pkg,
            'image_package':'linux-image-'+k,'headers_package':'linux-headers-'+k,
            'image_sha256':sha,'headers_sha256':sha}
d={'schema':2,'arch':'arm64',
   'kernel_lines':{'stable':line(sk,sp,sha),'next':line(nk,np_,shb)},
   'kver':sk+' + '+nk,
   'debs':{'linux-image-'+sk:{'sha256':sha,'version':sp},
           'linux-headers-'+sk:{'sha256':sha,'version':sp},
           'linux-image-'+nk:{'sha256':shb,'version':np_},
           'linux-headers-'+nk:{'sha256':shb,'version':np_}},
   'identity':{'kernel_release':nk,
               'installer_kernel':sk+' (resolved from assets/kernel/KERNEL-LINES)',
               'recovery_kernel':sk+' (resolved from assets/kernel/KERNEL-LINES)',
               'desktop_default':nk,'server_default':sk}}
json.dump(d,open(p,'w'),indent=2)
PY
}

echo "== fixture: the good matrix =="
T="$W/good"; mktree "$T"
expect "staged amd64 matrix passes" 0 "OK" gate "$T" --arch amd64
expect "staged arm64 matrix passes" 0 "OK" gate "$T" --arch arm64
expect "staged all-arch matrix passes" 0 "OK" gate "$T" --arch all
expect "staged matrix passes strict too" 0 "OK" gate "$T" --arch all --strict

echo "== refusals: retired / floor / lifecycle coherence =="
T="$W/retired"; mktree "$T"
sed -i "s/^RETIRED=\(.*\)/RETIRED=\1,$STABLE_AMD64/" "$T/assets/kernel/KERNEL-LIFECYCLE"
expect "retired CURRENT pin refused" 1 "retired" gate "$T" --arch amd64

T="$W/floor"; mktree "$T"
sed -i 's/^MIN_VERSION=.*/MIN_VERSION=7.4.0/' "$T/assets/kernel/KERNEL-LIFECYCLE"
expect "pin below MIN_VERSION refused" 1 "below MIN_VERSION" gate "$T" --arch amd64

T="$W/prev-current"; mktree "$T"
sed -i "s/^PREVIOUS_amd64=.*/PREVIOUS_amd64=$STABLE_AMD64/" "$T/assets/kernel/KERNEL-LIFECYCLE"
expect "PREVIOUS equal to a current line refused" 1 "equals a current line" gate "$T" --arch amd64

T="$W/prev-retired"; mktree "$T"
sed -i "s/^PREVIOUS_amd64=.*/PREVIOUS_amd64=7.3.0-t2-ncz/" "$T/assets/kernel/KERNEL-LIFECYCLE"
expect "retired PREVIOUS refused" 1 "PREVIOUS must be" gate "$T" --arch amd64

T="$W/state"; mktree "$T"
sed -i 's/^STATE_stable_amd64=.*/STATE_stable_amd64=retired/' "$T/assets/kernel/KERNEL-LIFECYCLE"
expect "STATE drift refused" 1 "STATE_stable_amd64" gate "$T" --arch amd64

T="$W/schema1"; mktree "$T"
sed -i 's/^LIFECYCLE_SCHEMA=.*/LIFECYCLE_SCHEMA=1/' "$T/assets/kernel/KERNEL-LIFECYCLE"
expect "schema-1 lifecycle refused" 1 "LIFECYCLE_SCHEMA" gate "$T" --arch amd64

echo "== refusals: view / matrix metadata / pins =="
T="$W/view"; mktree "$T"
python3 - "$T/assets/kernel/default-kernel.json" "$STABLE_AMD64" <<'PY'
import json,sys
p=sys.argv[1]; d=json.load(open(p)); d['amd64']['kver']=sys.argv[2]
json.dump(d,open(p,'w'))
PY
expect "drifted compatibility view refused" 1 "default-kernel.json amd64.kver" gate "$T" --arch amd64

T="$W/matrix-meta"; mktree "$T"
python3 - "$T/assets/kernel/default-kernel.json" <<'PY'
import json,sys
p=sys.argv[1]; d=json.load(open(p)); d['matrix']['server']['default_line']='next'
json.dump(d,open(p,'w'))
PY
expect "drifted flavour matrix metadata refused" 1 "matrix.server.default_line" gate "$T" --arch amd64

T="$W/pin"; mktree "$T"
printf '%s\n' "$NEXT_AMD64" > "$T/assets/kernel/amd64-stable/KVER"
expect "amd64 stable pointer drift refused" 1 "amd64-stable/KVER" gate "$T" --arch amd64

T="$W/aman"; mktree "$T"
python3 - "$T/assets/kernel/amd64-stable-manifest.json" "$NEXT_AMD64" <<'PY'
import json,sys
p=sys.argv[1]; d=json.load(open(p)); d['kver']=sys.argv[2]
json.dump(d,open(p,'w'))
PY
expect "amd64 stable manifest kver drift refused" 1 "amd64-stable-manifest.json kver" gate "$T" --arch amd64

T="$W/sky"; mktree "$T"
python3 - "$T/assets/kernel/sky1-manifest.json" "$STABLE_ARM64" <<'PY'
import json,sys
p=sys.argv[1]; d=json.load(open(p)); d['identity']['kernel_release']=sys.argv[2]
json.dump(d,open(p,'w'))
PY
expect "sky1 manifest identity drift refused" 1 "identity.kernel_release" gate "$T" --arch arm64

T="$W/rel"; mktree "$T"
printf 'r101-7.2.12-sky1-ncz-20260101\n' > "$T/assets/kernel/mainline.release"
expect "release naming a foreign kernel refused" 1 "neither a KERNEL-LINES" gate "$T" --arch arm64

T="$W/inst"; mktree "$T"
printf '%s\n' "$NEXT_AMD64" > "$T/assets/kernel/installer/KVER.amd64"
expect "installer pin off the stable line refused" 1 "installer kernel pin" gate "$T" --arch amd64

echo "== refusals: contract / ledger =="
T="$W/contract"; mktree "$T"
sed -i 's/^EXTRA_LINE_desktop=.*/EXTRA_LINE_desktop=next/' "$T/assets/kernel/KERNEL-LINES"
expect "inconsistent contract refused" 1 "" gate "$T" --arch amd64

T="$W/ledger-retired"; mktree "$T"
mkdir -p "$T/manifests"
printf 'linux-image-7.3.0-t2-ncz\t7.3.0-1\tamd64\tkernel\tfixture\n' > "$T/manifests/ncz-packages.tsv"
expect "ledger row naming a retired kernel refused" 1 "retired" gate "$T" --arch amd64

T="$W/ledger-prev"; mktree "$T"
mkdir -p "$T/manifests"
printf 'linux-image-%s\t7.4.0-rc3-4\tamd64\tkernel\tfixture\n' "$PREV_AMD64" > "$T/manifests/ncz-packages.tsv"
expect "ledger superseded row WARNs non-strict" 0 "WARN" gate "$T" --arch amd64
# Changed: the respin keeps superseded builds as audit rows, so a ledger row
# recorded in PREVIOUS_<arch> is ACCEPTABLE in strict mode -- it must PASS (rc 0)
# and WARN, not fail closed (the old fail-closed expectation is now wrong).
expect "ledger superseded row passes strict with WARN" 0 "superseded kernel" gate "$T" --arch amd64 --strict
expect "ledger superseded row strict still WARNs (WARN line present)" 0 "WARN" gate "$T" --arch amd64 --strict

# A ledger row whose build is recorded in PREVIOUS_STABLE_<arch> (the respin's
# other superseded build) is equally acceptable in strict mode: WARN, rc 0.
T="$W/ledger-prev-stable"; mktree "$T"
mkdir -p "$T/manifests"
printf 'linux-image-%s\t%s-1\tamd64\tkernel\tfixture\n' "$PREV_STABLE_AMD64" "$PREV_STABLE_AMD64" > "$T/manifests/ncz-packages.tsv"
expect "ledger PREVIOUS_STABLE row passes strict with WARN" 0 "superseded kernel" gate "$T" --arch amd64 --strict

# PREVIOUS_STABLE_<arch> lists every superseded stable build, newest first: a ledger row
# naming a LATER entry of the list is accepted the same way (the ledger is append-only).
PREV_STABLE_OLDER_AMD64="$(sed -nE 's/^PREVIOUS_STABLE_amd64=[^,[:space:]#]+,([^,[:space:]#]+).*/\1/p' "$REPO/assets/kernel/KERNEL-LIFECYCLE" | head -1)"
if [ -n "$PREV_STABLE_OLDER_AMD64" ]; then
    T="$W/ledger-prev-stable-older"; mktree "$T"
    mkdir -p "$T/manifests"
    printf 'linux-image-%s\t%s-1\tamd64\tkernel\tfixture\n' "$PREV_STABLE_OLDER_AMD64" "$PREV_STABLE_OLDER_AMD64" > "$T/manifests/ncz-packages.tsv"
    expect "ledger row naming an older PREVIOUS_STABLE entry passes strict with WARN" 0 "superseded kernel" gate "$T" --arch amd64 --strict
fi

# (2) The flip side, kept strict: a ledger row naming a retired/unknown kernel
# that is NOT recorded as superseded must still FAIL closed in strict mode.
# Fixture proof first: amd64-stable ledger absent -> strict rc 0, then a
# retired-but-not-superseded row -> strict rc 1 naming it.
T="$W/ledger-retired-strict"; mktree "$T"
expect "no ledger, strict clean before planted row" 0 "OK" gate "$T" --arch amd64 --strict
mkdir -p "$T/manifests"
# 7.3.1-t2-ncz is RETIRED and is neither PREVIOUS_amd64 nor PREVIOUS_STABLE_amd64
# (not superseded), so the gate must refuse it in strict mode.
printf 'linux-image-7.3.1-t2-ncz\t7.3.1-1\tamd64\tkernel\tfixture\n' > "$T/manifests/ncz-packages.tsv"
expect "retired non-superseded ledger row fails closed strict" 1 "7.3.1-t2-ncz" gate "$T" --arch amd64 --strict

echo "== regressions: amd64 NEXT line is checked (schema 2) =="
T="$W/next-pin"; mktree "$T"
printf '%s\n' "$STABLE_AMD64" > "$T/assets/kernel/amd64-next/KVER"
expect "amd64 next pointer drift refused" 1 "amd64-next/KVER" gate "$T" --arch amd64

T="$W/next-pkg"; mktree "$T"
printf '%s\n' "9.9.9-9" > "$T/assets/kernel/amd64-next/PKGVERSION"
expect "amd64 next PKGVERSION drift refused" 1 "amd64-next/PKGVERSION" gate "$T" --arch amd64

T="$W/next-man"; mktree "$T"
python3 - "$T/assets/kernel/amd64-next-manifest.json" "$STABLE_AMD64" <<'PY'
import json,sys
p=sys.argv[1]; d=json.load(open(p)); d['kver']=sys.argv[2]
json.dump(d,open(p,'w'))
PY
expect "amd64 next manifest kver drift refused" 1 "amd64-next-manifest.json kver" gate "$T" --arch amd64

T="$W/next-man-rev"; mktree "$T"
python3 - "$T/assets/kernel/amd64-next-manifest.json" <<'PY'
import json,sys
p=sys.argv[1]; d=json.load(open(p)); d['package_revision']='9.9.9-9'
json.dump(d,open(p,'w'))
PY
expect "amd64 next manifest package_revision drift refused" 1 "package_revision" gate "$T" --arch amd64

T="$W/next-sha"; mktree "$T"
# mktree() stages a synthetic revision when the committed PKG_next_amd64 is
# PENDING; mutate the revision the fixture ACTUALLY carries (the PKGVERSION
# pointer mktree wrote from that same PENDING-safe value). Using the raw
# committed PKG here KeyError'd under PENDING: the mutation never landed and
# the unmutated fixture silently passed the gate.
python3 - "$T/assets/kernel/amd64-next-manifest.json" "$NEXT_AMD64" "$(head -n1 "$T/assets/kernel/amd64-next/PKGVERSION")" <<'PY'
import json,sys
p,kver,pkg=sys.argv[1:4]; d=json.load(open(p))
d['artifacts']['linux-image-%s_%s_amd64.deb'%(kver,pkg)]['sha256']='not-a-sha'
json.dump(d,open(p,'w'))
PY
expect "amd64 next manifest bad sha256 refused" 1 "no valid sha256" gate "$T" --arch amd64

T="$W/next-missing-deb"; mktree "$T"
# Same PENDING-safe revision as next-sha (and as mktree() itself).
python3 - "$T/assets/kernel/amd64-next-manifest.json" "$NEXT_AMD64" "$(head -n1 "$T/assets/kernel/amd64-next/PKGVERSION")" <<'PY'
import json,sys
p,kver,pkg=sys.argv[1:4]; d=json.load(open(p))
del d['artifacts']['linux-image-%s_%s_amd64.deb'%(kver,pkg)]
json.dump(d,open(p,'w'))
PY
expect "amd64 next manifest missing image deb refused" 1 "artifacts missing" gate "$T" --arch amd64

echo "== regressions: PENDING next revision uses mktree's synthetic pin =="
# When the committed PKG_next_amd64 is PENDING, mktree() stages a synthetic
# revision; the sha / missing-deb mutations must target the revision the
# fixture ACTUALLY carries (its PKGVERSION pointer), never the raw PENDING
# string (which KeyError'd and left the fixture unmutated -> silent pass).
T="$W/next-sha-pending"
( PKG_NEXT_AMD64=PENDING; mktree "$T" )
python3 - "$T/assets/kernel/amd64-next-manifest.json" "$NEXT_AMD64" "$(head -n1 "$T/assets/kernel/amd64-next/PKGVERSION")" <<'PY'
import json,sys
p,kver,pkg=sys.argv[1:4]; d=json.load(open(p))
d['artifacts']['linux-image-%s_%s_amd64.deb'%(kver,pkg)]['sha256']='not-a-sha'
json.dump(d,open(p,'w'))
PY
expect "PENDING-contract next bad sha256 refused" 1 "no valid sha256" gate "$T" --arch amd64

T="$W/next-missing-deb-pending"
( PKG_NEXT_AMD64=PENDING; mktree "$T" )
python3 - "$T/assets/kernel/amd64-next-manifest.json" "$NEXT_AMD64" "$(head -n1 "$T/assets/kernel/amd64-next/PKGVERSION")" <<'PY'
import json,sys
p,kver,pkg=sys.argv[1:4]; d=json.load(open(p))
del d['artifacts']['linux-image-%s_%s_amd64.deb'%(kver,pkg)]
json.dump(d,open(p,'w'))
PY
expect "PENDING-contract next missing image deb refused" 1 "artifacts missing" gate "$T" --arch amd64

T="$W/next-man-missing"; mktree "$T"
rm "$T/assets/kernel/amd64-next-manifest.json"
expect "amd64 next manifest missing refused" 1 "amd64-next-manifest.json missing" gate "$T" --arch amd64

T="$W/next-pending"; mktree "$T"
python3 - "$T/assets/kernel/amd64-next-manifest.json" <<'PY'
import json,sys
p=sys.argv[1]; d=json.load(open(p)); d['artifacts_status']='pending'; d['artifacts']={}
json.dump(d,open(p,'w'))
PY
expect "pending next line WARNs non-strict" 0 "WARN" gate "$T" --arch amd64
expect "pending next line fails closed strict" 1 "strict" gate "$T" --arch amd64 --strict

echo "== regressions: fail closed on empty records =="
T="$W/sky-empty"; mktree "$T"
printf '{}\n' > "$T/assets/kernel/sky1-manifest.json"
expect "empty sky1 manifest fails closed non-strict" 1 "empty object" gate "$T" --arch arm64
expect "empty sky1 manifest fails closed strict" 1 "empty object" gate "$T" --arch arm64 --strict

T="$W/lc-empty"; mktree "$T"
: > "$T/assets/kernel/KERNEL-LIFECYCLE"
expect "empty lifecycle fails closed (no KeyError)" 1 "KERNEL-LIFECYCLE is empty" gate "$T" --arch amd64

T="$W/lc-comments"; mktree "$T"
printf '# only a comment\n\n' > "$T/assets/kernel/KERNEL-LIFECYCLE"
expect "comment-only lifecycle fails closed" 1 "KERNEL-LIFECYCLE is empty" gate "$T" --arch all

T="$W/rel-empty"; mktree "$T"
: > "$T/assets/kernel/mainline.release"
expect "empty mainline.release fails closed" 1 "mainline.release is empty" gate "$T" --arch arm64

echo "== regressions: strict PENDING diagnosed as PENDING =="
T="$W/pkg-pending"; mktree "$T"
sed -i 's/^PKG_next_amd64=.*/PKG_next_amd64=PENDING/' "$T/assets/kernel/KERNEL-LINES"
expect "strict PENDING is PENDING, not unreadable" 1 "PKG_next_amd64 is PENDING" gate "$T" --arch amd64 --strict

echo "== regressions: installer/recovery follow KERNEL-LINES lines =="
T="$W/inst-line"; mktree "$T"
sed -i 's/^INSTALLER_LINE=.*/INSTALLER_LINE=next/' "$T/assets/kernel/KERNEL-LINES"
python3 - "$T/assets/kernel/default-kernel.json" <<'PY'
import json,sys
p=sys.argv[1]; d=json.load(open(p)); d['matrix']['installer_line']='next'
json.dump(d,open(p,'w'))
PY
printf '%s\n' "$NEXT_AMD64" > "$T/assets/kernel/installer/KVER.amd64"
expect "installer pin follows INSTALLER_LINE=next" 0 "OK" gate "$T" --arch amd64

T="$W/inst-line-drift"; mktree "$T"
sed -i 's/^INSTALLER_LINE=.*/INSTALLER_LINE=next/' "$T/assets/kernel/KERNEL-LINES"
python3 - "$T/assets/kernel/default-kernel.json" <<'PY'
import json,sys
p=sys.argv[1]; d=json.load(open(p)); d['matrix']['installer_line']='next'
json.dump(d,open(p,'w'))
PY
expect "installer pin off the resolved INSTALLER_LINE refused" 1 "installer kernel pin" gate "$T" --arch amd64

T="$W/recov-line"; mktree "$T"
sed -i 's/^RECOVERY_LINE=.*/RECOVERY_LINE=next/' "$T/assets/kernel/KERNEL-LINES"
python3 - "$T/assets/kernel/default-kernel.json" <<'PY'
import json,sys
p=sys.argv[1]; d=json.load(open(p)); d['matrix']['recovery_line']='next'
json.dump(d,open(p,'w'))
PY
printf '%s\n' "$NEXT_AMD64" > "$T/assets/kernel/recovery/KVER.amd64"
expect "recovery pin follows RECOVERY_LINE=next" 0 "OK" gate "$T" --arch amd64

T="$W/sky2-ident"; mktree "$T"; sky1_two_line "$T"
expect "two-line sky1 identity passes" 0 "OK" gate "$T" --arch arm64

T="$W/sky2-recov-line"; mktree "$T"; sky1_two_line "$T"
sed -i 's/^RECOVERY_LINE=.*/RECOVERY_LINE=next/' "$T/assets/kernel/KERNEL-LINES"
python3 - "$T/assets/kernel/default-kernel.json" "$T/assets/kernel/sky1-manifest.json" "$NEXT_ARM64" <<'PY'
import json,sys
vp,sp,nk=sys.argv[1:4]
v=json.load(open(vp)); v['matrix']['recovery_line']='next'
json.dump(v,open(vp,'w'))
s=json.load(open(sp)); s['identity']['recovery_kernel']=nk+' (resolved from assets/kernel/KERNEL-LINES)'
json.dump(s,open(sp,'w'))
PY
printf '%s\n' "$NEXT_ARM64" > "$T/assets/kernel/recovery/KVER.arm64"
expect "two-line sky1 recovery identity follows RECOVERY_LINE" 0 "OK" gate "$T" --arch arm64

echo "== transitional states: PENDING semantics =="
T="$W/pending"; mktree "$T"
python3 - "$T/assets/kernel/amd64-stable-manifest.json" <<'PY'
import json,sys
p=sys.argv[1]; d=json.load(open(p))
d['artifacts_status']='pending'; d['artifacts']={}
json.dump(d,open(p,'w'))
PY
expect "pending stable line WARNs non-strict" 0 "WARN" gate "$T" --arch amd64
expect "pending stable line fails closed strict" 1 "strict" gate "$T" --arch amd64 --strict

# A pending status must not mask a garbage package_revision: it must be the
# PENDING placeholder or the expected contract revision, else fail closed.
T="$W/pend-rev"; mktree "$T"
python3 - "$T/assets/kernel/amd64-stable-manifest.json" <<'PY'
import json,sys
p=sys.argv[1]; d=json.load(open(p))
d['artifacts_status']='pending'; d['artifacts']={}; d['package_revision']='9.9.9-9'
json.dump(d,open(p,'w'))
PY
expect "pending stable garbage package_revision refused" 1 "package_revision" gate "$T" --arch amd64
python3 - "$T/assets/kernel/amd64-stable-manifest.json" <<'PY'
import json,sys
p=sys.argv[1]; d=json.load(open(p)); d['package_revision']='PENDING'
json.dump(d,open(p,'w'))
PY
expect "pending stable PENDING placeholder WARNs non-strict" 0 "WARN" gate "$T" --arch amd64

T="$W/pend-rev-next"; mktree "$T"
python3 - "$T/assets/kernel/amd64-next-manifest.json" <<'PY'
import json,sys
p=sys.argv[1]; d=json.load(open(p))
d['artifacts_status']='pending'; d['artifacts']={}; d['package_revision']='9.9.9-9'
json.dump(d,open(p,'w'))
PY
expect "pending next garbage package_revision refused" 1 "package_revision" gate "$T" --arch amd64

T="$W/rel-prev"; mktree "$T"
printf 'r303-%s-20261109\n' "$PREV_ARM64" > "$T/assets/kernel/mainline.release"
expect "PREVIOUS release WARNs non-strict" 0 "WARN" gate "$T" --arch arm64
expect "PREVIOUS release fails closed strict" 1 "strict" gate "$T" --arch arm64 --strict

echo "== misuse =="
expect "missing --arch refused" 2 "" python3 "$GATE" --root "$W/good"

echo "== real tree =="
expect "real tree amd64 passes non-strict" 0 "OK" python3 "$GATE" --root "$REPO" --arch amd64
expect "real tree arm64 passes non-strict" 0 "OK" python3 "$GATE" --root "$REPO" --arch arm64
# Changed: the respin keeps the superseded builds as audit rows, so strict now
# PASSES (rc 0) on the real tree and WARNs for those ledger rows rather than
# failing closed (the old fail-closed expectation is now wrong).
expect "real tree strict passes on superseded ledger rows" 0 "superseded kernel" python3 "$GATE" --root "$REPO" --arch all --strict

echo "== real tree: transitional ledger rows of the superseded builds =="
# The 2026-11-29 respin supersedes 7.3.5-t2-ncz (stable) and 7.4.0-rc4-t2-ncz
# (next) on amd64. Old ledger rows for both stay in the TSV (append-only);
# they WARN non-strict AND strict alike, and are acceptable in strict (build)
# mode -- the versioned per-line packages replace them. Capture the full output
# first and match it, rather than a `grep -q` in a pipe (which can SIGPIPE the
# gate under `set -o pipefail` and skew the exit status).
out_amd64="$(python3 "$GATE" --root "$REPO" --arch amd64 2>&1)"
if printf '%s\n' "$out_amd64" | grep "superseded kernel" >/dev/null; then
    ok "real tree ledger WARNs on superseded builds non-strict"
else
    bad "real tree ledger did not WARN on superseded builds" "$out_amd64"
fi
# Changed: strict accepts (rc 0) the superseded rows while still WARNing; this
# asserts rc 0 AND that the WARN lines are present, not the obsolete fail-closed.
out_amd64_strict="$(python3 "$GATE" --root "$REPO" --arch amd64 --strict 2>&1)"; rc_amd64_strict=$?
[ "$rc_amd64_strict" = 0 ] && ok "real tree ledger strict accepts superseded rows (rc=0)" \
    || bad "real tree ledger strict wanted rc=0, got rc=$rc_amd64_strict" "$out_amd64_strict"
if printf '%s\n' "$out_amd64_strict" | grep "superseded kernel" >/dev/null; then
    ok "real tree ledger strict still WARNs on superseded rows"
else
    bad "real tree ledger strict did not WARN on superseded rows" "$out_amd64_strict"
fi

echo
echo "RESULT: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ] || exit 1
exit 0