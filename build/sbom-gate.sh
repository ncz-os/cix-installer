#!/usr/bin/env bash
# Generate and review SPDX inventories for each shipped filesystem layer.
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/.." && pwd)"
RUN_DIR="${NCZ_RUN_DIR:-${1:-}}"
LAYERS_DIR="${NCZ_LAYERS_DIR:-${2:-}}"
VARIANT="${NCZ_VARIANT:-desktop}"
ARCH="${NCZ_TARGET_ARCH:-${NCZ_REPRO_ARCH:-unknown}}"
[ -n "$RUN_DIR" ] && [ -n "$LAYERS_DIR" ] || { echo "sbom-gate: FAIL: run directory and layer directory are required" >&2; exit 1; }
mkdir -p "$RUN_DIR/sbom-work"
WORK="$RUN_DIR/sbom-work"
cleanup() { rm -rf "$WORK"; }
trap cleanup EXIT
SYFT="${NCZ_SYFT:-$(command -v syft || true)}"
GRYPE="${NCZ_GRYPE:-$(command -v grype || true)}"
UNSQUASHFS="${NCZ_UNSQUASHFS:-$(command -v unsquashfs || true)}"
fail() { echo "sbom-gate: FAIL: $*" >&2; exit 1; }
[ -x "$SYFT" ] || fail "syft is missing"
[ -x "$GRYPE" ] || fail "grype is missing"
[ -x "$UNSQUASHFS" ] || fail "unsquashfs is missing"
DB="$WORK/grype-db.json"
"$GRYPE" db status -o json >"$DB" 2>"$WORK/db-status.err" || fail "cannot read scanner database status"
python3 - "$DB" <<'PY' || fail "scanner database is older than seven days or its age is unknown"
import datetime,json,sys
d=json.load(open(sys.argv[1]))
def find(x):
 if isinstance(x,dict):
  for k,v in x.items():
   if k.lower() in ('built','builtat','built_at','updated') and isinstance(v,str):
    try:return datetime.datetime.fromisoformat(v.replace('Z','+00:00'))
    except ValueError:pass
   r=find(v)
   if r:return r
 if isinstance(x,list):
  for v in x:
   r=find(v)
   if r:return r
dt=find(d)
if not dt:sys.exit(1)
if dt.tzinfo is None:dt=dt.replace(tzinfo=datetime.timezone.utc)
sys.exit(0 if (datetime.datetime.now(datetime.timezone.utc)-dt).total_seconds() <= 7*86400 else 1)
PY
# The real accepted-risk list is private (per-package CVE reasons are not published).
# Order: explicit NCZ_SBOM_ACCEPTED_RISK, then the private ledger dir, then the empty
# stub in the repo (a clean public checkout therefore accepts nothing).
# An empty list fails closed: every scanner finding then counts as not accepted.
# The private ledger directory is host configuration: NCZ_PRIVATE_LEDGER_DIR, else
# the first line of ~/.config/ncz/private-ledger-dir (same site-file pattern as
# build-inputs-dir), else none.
LEDGER_SITE_CONF="${XDG_CONFIG_HOME:-$HOME/.config}/ncz/private-ledger-dir"
PRIV_LEDGERS="${NCZ_PRIVATE_LEDGER_DIR:-}"
if [ -z "$PRIV_LEDGERS" ] && [ -r "$LEDGER_SITE_CONF" ]; then
    PRIV_LEDGERS="$(head -n1 "$LEDGER_SITE_CONF" | tr -d '[:space:]')"
fi
if [ -n "${NCZ_SBOM_ACCEPTED_RISK:-}" ]; then ACCEPT="$NCZ_SBOM_ACCEPTED_RISK"
elif [ -n "$PRIV_LEDGERS" ] && [ -r "$PRIV_LEDGERS/sbom-accepted-risk.tsv" ]; then ACCEPT="$PRIV_LEDGERS/sbom-accepted-risk.tsv"
elif [ -n "${NCZ_PRIVATE_LEDGER_DIR:-}" ]; then
    fail "NCZ_PRIVATE_LEDGER_DIR is set but $NCZ_PRIVATE_LEDGER_DIR/sbom-accepted-risk.tsv is unreadable"
else
    ACCEPT="$ROOT/build/sbom-accepted-risk.tsv"
    echo "sbom-gate: WARNING: private ledger not found at ${PRIV_LEDGERS:-<not configured>}; using the empty public stub, so no known issue is accepted" >&2
fi
[ -r "$ACCEPT" ] || fail "accepted-risk list is unreadable"
RECEIPT="$RUN_DIR/sbom-gate.receipt.json"
profile_docs=()
if [ "$VARIANT" = converged ]; then
    [ -s "$LAYERS_DIR/desktop.overlay-manifest" ] || fail "missing desktop.overlay-manifest"
    desktop_layers=(--desktop-layer "$LAYERS_DIR/desktop.squashfs")
    profile_docs=(base.spdx.json desktop-layer-1.spdx.json)
    if [ -e "$LAYERS_DIR/desktop-hotfix.squashfs" ] || [ -e "$LAYERS_DIR/desktop-hotfix.overlay-manifest" ]; then
        [ -s "$LAYERS_DIR/desktop-hotfix.squashfs" ] && [ -s "$LAYERS_DIR/desktop-hotfix.overlay-manifest" ] \
            || fail "incomplete desktop hotfix layer and overlay manifest"
        desktop_layers+=(--desktop-layer "$LAYERS_DIR/desktop-hotfix.squashfs")
        profile_docs+=(desktop-layer-2.spdx.json)
    fi
    # Review the raw syft inventories of *every* payload input. The composed
    # installed sets select dpkg identities and omit other file-based findings.
    profile_docs+=(server-asset-1.spdx.json server-pool-2.spdx.json)
    NCZ_SBOM_WORK_DIR="$WORK/profile-trees" bash "$HERE/sbom-profiles.sh" generate \
        --profiles desktop,server --arch "$ARCH" --base "$LAYERS_DIR/base.squashfs" \
        "${desktop_layers[@]}" --server-asset "$LAYERS_DIR/ncz-assets-$ARCH.tar.gz" \
        --server-pool "$LAYERS_DIR/ncz-pool-$ARCH.tar.gz" --out-dir "$RUN_DIR" --no-store \
        || fail "converged profile inventory or installed-set validation failed"
fi
SBOM_GATE_SELF="$HERE/sbom-gate.sh" python3 - "$RUN_DIR" "$LAYERS_DIR" "$VARIANT" "$ARCH" "$WORK" "$SYFT" "$GRYPE" "$UNSQUASHFS" "$ACCEPT" "$RECEIPT" \
    ${profile_docs[@]+"${profile_docs[@]}"} <<'PY'
import datetime,fnmatch,json,os,pathlib,subprocess,sys
run,layers,variant,arch,work,syft,grype,unsquash,accept,receipt,*profile_docs=sys.argv[1:]
sys.path.insert(0,os.path.join(os.environ.get('NCZ_SBOM_LIB',os.path.dirname(os.path.abspath(os.environ.get('SBOM_GATE_SELF','.')))),''))
from sbom_normalize import normalize_kernel_spdx
root=pathlib.Path(layers); work=pathlib.Path(work); components=[]; findings=[]
def inventories():
 if variant=='converged':
  for name in profile_docs:
   yield name,pathlib.Path(run)/name
  return
 names=['base.squashfs']
 if variant=='desktop': names += ['desktop.squashfs','desktop-hotfix.squashfs']
 for name in names:
  p=root/name
  if not p.exists():
   if name=='desktop-hotfix.squashfs': continue
   raise SystemExit(f'sbom-gate: FAIL: required image layer is missing: {p}')
  if not p.is_file() or not os.access(p,os.R_OK): raise SystemExit(f'sbom-gate: FAIL: unreadable image layer: {p}')
  tree=work/name.removesuffix('.squashfs'); tree.mkdir()
  subprocess.run([unsquash,'-no-xattrs','-f','-d',str(tree),'-excludes',str(p),'dev'],check=True,stdout=subprocess.DEVNULL)
  out=pathlib.Path(run)/(name+'.spdx.json')
  subprocess.run([syft,f'dir:{tree}','--exclude','./usr/share/nodejs/**/pnpm-lock.yaml','-o',f'spdx-json={out}'],check=True)
  yield name,out
for name,out in inventories():
 scan=work/(name+'.scan.spdx.json')
 orig_kernel=normalize_kernel_spdx(out,scan)
 raw=subprocess.check_output([grype,f'sbom:{scan}','--only-fixed','-o','json'])
 data=json.loads(raw); components.append(str(out))
 spdx=json.loads(out.read_text())
 source_info={p.get('name'):p.get('sourceInfo','') for p in spdx.get('packages',[])}
 for m in data.get('matches',[]):
  vuln=m.get('vulnerability',{}); art=m.get('artifact',{})
  fix=vuln.get('fix',{}); versions=fix.get('versions') or []
  if not versions: continue
  src=art.get('source',{}) or {}; path=source_info.get(art.get('name')) or src.get('path') or src.get('target') or ''
  findings.append({'component':name,'package':art.get('name',''),'installed_version':orig_kernel.get(art.get('version',''),art.get('version','')) if art.get('name')=='linux-kernel' else art.get('version',''),
   'fixed_version':versions[0],'severity':vuln.get('severity','Unknown').title(),
   'vulnerability_id':vuln.get('id',''),'source_path':path})
entries=[]
for line in pathlib.Path(accept).read_text().splitlines():
 if not line.strip() or line.lstrip().startswith('#') or line.startswith('package\t'):continue
 cols=line.split('\t')
 if len(cols)!=5:raise SystemExit(f'sbom-gate: FAIL: malformed accepted-risk row: {line}')
 pkg,glob,vid,reason,review=cols
 try: expired=datetime.date.fromisoformat(review)<datetime.date.today()
 except ValueError:raise SystemExit(f'sbom-gate: FAIL: invalid review-by date: {review}')
 entries.append((pkg,glob,vid,reason,review,expired))
expired=[e for e in entries if e[5]]
if expired: raise SystemExit('sbom-gate: FAIL: accepted-risk entry past review-by date: '+', '.join(f'{e[0]} {e[1]} {e[2]}' for e in expired))
for f in findings:
 f['accepted']=any((e[0]=='*' or e[0]==f['package']) and fnmatch.fnmatchcase(f['installed_version'],e[1]) and (e[2]=='*' or e[2]==f['vulnerability_id']) for e in entries)
high=[f for f in findings if f['severity'] in ('Critical','High') and not f['accepted']]
counts={s:sum(1 for f in findings if f['severity']==s) for s in ('Critical','High','Medium','Low','Unknown')}
doc={'schema_version':1,'result':'FAIL' if high else 'PASS','variant':variant,'arch':arch,'components':components,'counts_by_severity':counts,'fixable_critical_high':high,'accepted_risk_matches':[f for f in findings if f['accepted']],'findings':findings}
pathlib.Path(receipt).write_text(json.dumps(doc,indent=2)+'\n'); os.chmod(receipt,0o600)
for f in high:
 hint='advance the substrate snapshot pin (bump to the newest snapshot) and rebuild' if f['source_path'].startswith('/usr') else 'bump the pinned version + sha256'
 print(f"sbom-gate: FAIL: {f['package']} {f['installed_version']} -> {f['fixed_version']} ({f['severity']}); {hint}",file=sys.stderr)
print(f"sbom-gate: {doc['result']}; counts={counts}; receipt={receipt}")
if high:sys.exit(1)
PY
rc=$?
[ "$rc" -eq 0 ] || exit "$rc"
printf 'gate=sbom-gate\nresult=PASS\nreceipt=%s\n' "$RECEIPT" > "$RUN_DIR/sbom-gate.result"
if [ "$VARIANT" = converged ]; then exit 0; fi
STORE="${NCZ_SBOM_STORE:-}"
if [ -z "${NCZ_SBOM_STORE+x}" ] && mountpoint -q /mnt/argonas 2>/dev/null; then STORE=/mnt/argonas/datapool/projects/studio-ops/sbom-store; fi
if [ -z "$STORE" ]; then echo 'sbom-gate: SBOM store not mounted; SPDX files remain in the run directory'; else
 day="$(date -u +%Y%m%d)"; dest="$STORE/$VARIANT"; mkdir -p "$dest/$day" || fail "cannot create SBOM store"
 for f in "$RUN_DIR"/*.squashfs.spdx.json; do [ -f "$f" ] || continue; chmod 600 "$f"; cp "$f" "$dest/$day/" || fail "cannot store SPDX file"; cp "$f" "$dest/latest.spdx.json" || fail "cannot update latest SPDX file"; done
fi
