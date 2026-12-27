#!/bin/bash
# test-kernel-default-policy.sh -- exercise build/verify-kernel-default-policy.sh,
# the MATRIX verifier of the TWO-LINE policy: contract consistency, policy
# rescission of the one-kernel rules, per-flavour defaults, installer/recovery
# = stable line, per-line manifest hashes, staged Sky1 pointers, lifecycle.
#
# Both directions for every gate: a fully consistent staged tree passes (also
# in strict mode); each broken variant fails. Transitional/PENDING state WARNs
# in non-strict mode and fails closed in strict (build) mode. The last block
# checks the real tree. No network; scratch stays under TMPDIR.
#
# Run: bash build/test-kernel-default-policy.sh     Exit 0 = all cases pass.
set -uo pipefail
HERE="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
REPO="$(cd "$HERE/.." && pwd)"
VERIFIER="$HERE/verify-kernel-default-policy.sh"
[ -f "$VERIFIER" ] || { echo "FAIL: $VERIFIER is missing"; exit 1; }

W_BASE="${TMPDIR:-$REPO/.scratch}"
mkdir -p "$W_BASE"
W="$(mktemp -d "$W_BASE/test-kernel-default-policy.XXXXXX")"; trap 'rm -rf "$W"; rmdir "$W_BASE" 2>/dev/null; true' EXIT
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); echo "  PASS  $1"; }
bad() { FAIL=$((FAIL+1)); echo "  FAIL  $1"; [ -n "${2:-}" ] && printf '%s\n' "$2" | sed 's/^/        /'; }
expect() {
    local label="$1" want="$2" pat="$3" rc=0 out; shift 3
    out="$("$@" 2>&1)" || rc=$?
    if [ "$rc" != "$want" ]; then bad "$label: rc=$rc, wanted $want" "$out"; return; fi
    if [ -n "$pat" ] && ! printf '%s\n' "$out" | grep >/dev/null -E -- "$pat"; then
        bad "$label: output lacks /$pat/" "$out"; return
    fi
    ok "$label (rc=$rc)"
}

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

# mktree <root>: fully consistent, fully STAGED two-line fixture (both arches).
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
for f in ('verify-kernel-default-policy.sh','check-kernel-lifecycle.py'):
    shutil.copy(repo+'/build/'+f,root+'/build/'+f)
shutil.copy(repo+'/build/lib/kernel-lines.sh',root+'/build/lib/kernel-lines.sh')
for f in ('KERNEL-LINES','KERNEL-POLICY','KERNEL-LIFECYCLE','default-kernel.json','mainline.release'):
    shutil.copy(repo+'/assets/kernel/'+f,k+'/'+f)
for f in ('KVER','PKGVERSION'):
    shutil.copy(repo+'/assets/kernel/amd64-stable/'+f,k+'/amd64-stable/'+f)
# The lifecycle gate checks BOTH amd64 lines: the next pointers must be present
# and consistent with KERNEL-LINES, exactly like the stable side.
open(k+'/amd64-next/KVER','w').write(na+'\n')
open(k+'/amd64-next/PKGVERSION','w').write(pkg_next+'\n')
shutil.copy(repo+'/assets/kernel-manifest.json',root+'/assets/kernel-manifest.json')
lines=open(k+'/KERNEL-LINES').read()
import re
pkg_arm_next=narm+'+r1'      # the arm64 revision format ncz_kl_validate requires
pkg_arm_stable=sarm+'+r1'
# Set the fixture's own synthetic arm64 revisions unconditionally: the
# committed PKG values may be PENDING or the real staged versions; the
# fixture must stay self-consistent either way.
lines=re.sub(r'^PKG_stable_arm64=.*$','PKG_stable_arm64='+pkg_arm_stable,lines,flags=re.M)
lines=re.sub(r'^PKG_next_arm64=.*$','PKG_next_arm64='+pkg_arm_next,lines,flags=re.M)
open(k+'/KERNEL-LINES','w').write(lines)
view=json.load(open(k+'/default-kernel.json'))
view['arm64']['pkgversion']=pkg_arm_next
json.dump(view,open(k+'/default-kernel.json','w'),indent=2)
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
man(k+'/sky1-manifest.json',narm,pkg_arm_next,'arm64',shb,'debs')
man(k+'/sky1-stable-manifest.json',sarm,pkg_arm_stable,'arm64',sha,'debs')
open(k+'/installer/KVER.amd64','w').write(sa+'\n')
open(k+'/installer/KVER.arm64','w').write(sarm+'\n')
open(k+'/recovery/KVER.amd64','w').write(sa+'\n')
open(k+'/recovery/KVER.arm64','w').write(sarm+'\n')
open(k+'/mainline.release','w').write('r400-%s-20261120\n'%narm)
# Staged Sky1 payload pointer (placeholder files; the real payload is derived
# on the build host by stage-arm64-kernel.sh).
ml=os.path.join(k,'mainline'); os.makedirs(ml,exist_ok=True)
open(ml+'/KVER','w').write(narm+'\n')
for f in ('Image-cixmini.bin','modules-cixmini.tgz','config-'+narm,'headers-'+narm+'.tar.zst'):
    open(ml+'/'+f,'wb').write(b'fixture-payload')
km=json.load(open(root+'/assets/kernel-manifest.json'))
km.setdefault('variants',{}).setdefault('mainline',{})['kver']=narm
json.dump(km,open(root+'/assets/kernel-manifest.json','w'),indent=2)
PY
}
verify() { bash "$1/build/verify-kernel-default-policy.sh" --root "$1" "${@:2}"; }

echo "== fixture: the good matrix =="
T="$W/good"; mktree "$T"
expect "staged amd64 matrix passes" 0 "OK" verify "$T" --arch amd64
expect "staged arm64 matrix passes" 0 "OK" verify "$T" --arch arm64
expect "staged matrix passes strict too" 0 "OK" verify "$T" --arch amd64 --strict

echo "== policy rescission of the one-kernel rules =="
T="$W/rescue-same"; mktree "$T"
sed -i 's/^RESCUE_SAME_KERNEL=.*/RESCUE_SAME_KERNEL=1/' "$T/assets/kernel/KERNEL-POLICY"
expect "RESCUE_SAME_KERNEL=1 refused" 1 "RESCUE_SAME_KERNEL" verify "$T" --arch amd64

T="$W/edge"; mktree "$T"
sed -i 's/^EDGE_ENABLED=.*/EDGE_ENABLED=1/' "$T/assets/kernel/KERNEL-POLICY"
expect "EDGE_ENABLED=1 (apt channel) refused" 1 "EDGE_ENABLED" verify "$T" --arch amd64

T="$W/installer-line"; mktree "$T"
sed -i 's/^INSTALLER_LINE=.*/INSTALLER_LINE=next/' "$T/assets/kernel/KERNEL-POLICY"
expect "INSTALLER_LINE off the stable line refused" 1 "INSTALLER_LINE" verify "$T" --arch amd64

T="$W/rescue-line"; mktree "$T"
sed -i 's/^RESCUE_LINE=.*/RESCUE_LINE=next/' "$T/assets/kernel/KERNEL-POLICY"
expect "RESCUE_LINE off the recovery line refused" 1 "RESCUE_LINE" verify "$T" --arch amd64

echo "== contract / flavour matrix =="
T="$W/dup-line"; mktree "$T"
sed -i 's/^EXTRA_LINE_desktop=.*/EXTRA_LINE_desktop=next/' "$T/assets/kernel/KERNEL-LINES"
expect "duplicate default/extra line fails closed" 1 "ncz_kl_validate" verify "$T" --arch amd64

T="$W/no-label"; mktree "$T"
sed -i '/^EXTRA_LABEL_server=/d' "$T/assets/kernel/KERNEL-LINES"
expect "missing extra label refused" 1 "" verify "$T" --arch amd64

T="$W/view"; mktree "$T"
python3 - "$T/assets/kernel/default-kernel.json" "$STABLE_AMD64" <<'PY'
import json,sys
p=sys.argv[1]; d=json.load(open(p)); d['amd64']['kver']=sys.argv[2]
json.dump(d,open(p,'w'))
PY
expect "wrong desktop default in the view refused" 1 "default-kernel.json amd64.kver" verify "$T" --arch amd64

echo "== rc allowance =="
# set_next_amd64 <root> <kver>: rename the amd64 next line everywhere, so both
# rc cases run whether the committed pin is an -rcN or a final release.
set_next_amd64() {
    python3 - "$1" "$NEXT_AMD64" "$2" <<'PY'
import json,sys
root,old,new=sys.argv[1:4]
k=root+'/assets/kernel/'
pkg=new+'+r1'
lines=open(k+'KERNEL-LINES').read().splitlines()
lines=[{'KVER_next_amd64':'KVER_next_amd64='+new,'PKG_next_amd64':'PKG_next_amd64='+pkg}
       .get(l.split('=')[0],l) for l in lines]
open(k+'KERNEL-LINES','w').write('\n'.join(lines)+'\n')
open(k+'amd64-next/KVER','w').write(new+'\n')
open(k+'amd64-next/PKGVERSION','w').write(pkg+'\n')
v=json.load(open(k+'default-kernel.json')); v['amd64']['kver']=new; v['amd64']['pkgversion']=pkg
json.dump(v,open(k+'default-kernel.json','w'))
m=json.load(open(k+'amd64-next-manifest.json')); m['kver']=new; m['package_revision']=pkg
m['identity'].update(kernel_release=new,image_deb_package='linux-image-'+new,
                     headers_deb_package='linux-headers-'+new)
sha=m['identity']['vmlinuz_sha256']
m['artifacts']={'linux-%s-%s_%s_amd64.deb'%(t,new,pkg):{'sha256':sha} for t in ('image','headers')}
json.dump(m,open(k+'amd64-next-manifest.json','w'))
PY
}
NEXT_FINAL="$(printf '%s' "$NEXT_AMD64" | sed -E 's/-rc[0-9]+//')"
NEXT_RC="${NEXT_FINAL%-t2-ncz}-rc9-t2-ncz"

T="$W/rc-on"; mktree "$T"; set_next_amd64 "$T" "$NEXT_RC"
sed -i 's/^RC_DEFAULT_ALLOWED=.*/RC_DEFAULT_ALLOWED=1/' "$T/assets/kernel/KERNEL-POLICY"
expect "rc default with the allowance passes" 0 "OK" verify "$T" --arch amd64

T="$W/rc-off"; mktree "$T"; set_next_amd64 "$T" "$NEXT_RC"
sed -i 's/^RC_DEFAULT_ALLOWED=.*/RC_DEFAULT_ALLOWED=0/' "$T/assets/kernel/KERNEL-POLICY"
expect "rc default without allowance refused" 1 "RC_DEFAULT_ALLOWED" verify "$T" --arch amd64

T="$W/rc-stale"; mktree "$T"; set_next_amd64 "$T" "$NEXT_FINAL"
sed -i 's/^RC_DEFAULT_ALLOWED=.*/RC_DEFAULT_ALLOWED=1/' "$T/assets/kernel/KERNEL-POLICY"
expect "stale RC_DEFAULT_ALLOWED on a final release refused" 1 "stale" verify "$T" --arch amd64

echo "== pins / manifests =="
T="$W/retired-pin"; mktree "$T"
printf '7.3.0-t2-ncz\n' > "$T/assets/kernel/amd64-stable/KVER"
expect "retired amd64 pin refused" 1 "" verify "$T" --arch amd64

T="$W/recovery-pin"; mktree "$T"
printf '%s\n' "$NEXT_AMD64" > "$T/assets/kernel/recovery/KVER.amd64"
expect "recovery pin off the stable line refused" 1 "RECOVERY kernel pin" verify "$T" --arch amd64

T="$W/pending"; mktree "$T"
python3 - "$T/assets/kernel/amd64-stable-manifest.json" <<'PY'
import json,sys
p=sys.argv[1]; d=json.load(open(p)); d['artifacts_status']='pending'; d['artifacts']={}
json.dump(d,open(p,'w'))
PY
expect "PENDING stable line WARNs non-strict" 0 "WARN" verify "$T" --arch amd64
expect "PENDING stable line fails closed strict" 1 "strict" verify "$T" --arch amd64 --strict

T="$W/pending-with-artifacts"; mktree "$T"
python3 - "$T/assets/kernel/amd64-stable-manifest.json" <<'PY'
import json,sys
p=sys.argv[1]; d=json.load(open(p)); d['artifacts_status']='pending'
json.dump(d,open(p,'w'))
PY
expect "pending marker with recorded artifacts refused" 1 "records artifacts" verify "$T" --arch amd64

T="$W/bad-json"; mktree "$T"
printf '{ not json' > "$T/assets/kernel/amd64-stable-manifest.json"
expect "malformed manifest refused (not PENDING)" 1 "not valid JSON" verify "$T" --arch amd64

T="$W/no-sha"; mktree "$T"
python3 - "$T/assets/kernel/amd64-stable-manifest.json" <<'PY'
import json,sys
p=sys.argv[1]; d=json.load(open(p))
for e in d['artifacts'].values(): e['sha256']=''
json.dump(d,open(p,'w'))
PY
expect "staged artifact without sha256 refused" 1 "sha256" verify "$T" --arch amd64

T="$W/next-drift"; mktree "$T"
python3 - "$T/assets/kernel/amd64-next-manifest.json" "$STABLE_AMD64" <<'PY'
import json,sys
p=sys.argv[1]; d=json.load(open(p)); d['kver']=sys.argv[2]
json.dump(d,open(p,'w'))
PY
expect "amd64 next manifest kver drift refused" 1 "amd64-next-manifest.json kver" verify "$T" --arch amd64

echo "== staged Sky1 pointers =="
T="$W/sky-foreign"; mktree "$T"
printf 'r101-7.2.12-sky1-ncz-20260101\n' > "$T/assets/kernel/mainline.release"
expect "Sky1 release naming a foreign kernel refused" 1 "" verify "$T" --arch arm64

T="$W/sky-prev"; mktree "$T"
printf 'r303-%s-20261109\n' "$PREV_ARM64" > "$T/assets/kernel/mainline.release"
expect "Sky1 PREVIOUS release WARNs non-strict" 0 "WARN" verify "$T" --arch arm64
expect "Sky1 PREVIOUS release fails closed strict" 1 "strict" verify "$T" --arch arm64 --strict

echo "== misuse =="
expect "unsupported arch refused" 2 "" bash "$VERIFIER" --root "$W/good" --arch sparc

echo "== real tree =="
expect "real tree amd64 passes non-strict" 0 "OK" bash "$VERIFIER" --root "$REPO" --arch amd64
expect "real tree arm64 passes non-strict" 0 "OK" bash "$VERIFIER" --root "$REPO" --arch arm64
# All four kernel lines are staged and recorded (real hashes, KVM kernel gate
# PASS), so the committed tree passes strict mode. The one input a clean
# checkout lacks is assets/kernel/mainline: git ignores it, and
# stage-arm64-kernel.sh derives it on a build host. Without it, strict mode must
# refuse the tree for that reason and for no other.
strict_real() {  # strict_real <arch>
    local out rc=0 other
    out="$(bash "$VERIFIER" --root "$REPO" --arch "$1" --strict 2>&1)" || rc=$?
    if [ -e "$REPO/assets/kernel/mainline" ]; then
        [ "$rc" = 0 ] && ok "real tree $1 passes strict (lines staged)" || bad "real tree $1 strict: rc=$rc, wanted 0" "$out"
        return
    fi
    other="$(grep 'FAIL:' <<<"$out" | grep -v 'assets/kernel/mainline absent' || true)"
    if [ "$rc" = 1 ] && [ -z "$other" ] && grep -q 'FAIL: assets/kernel/mainline absent' <<<"$out"; then
        ok "real tree $1 strict: refused only for the underived mainline payload"
    else
        bad "real tree $1 strict: rc=$rc, wanted only the mainline payload refused" "$out"
    fi
}
strict_real amd64
strict_real arm64

echo
echo "RESULT: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ] || exit 1
exit 0