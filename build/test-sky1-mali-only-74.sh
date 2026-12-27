#!/bin/bash
# test-sky1-mali-only-74.sh -- BOTH Sky1 kernel lines (stable and next, per
# assets/kernel/KERNEL-LINES) are MALI ONLY:
# CONFIG_DRM_PANTHOR off, no panthor module or package, vendor Mali stack
# present. Rescinds the one-kernel framing of 2026-11-16; the Mali-only rule
# itself is unchanged and now applies per line.
#
# Every assertion is made against the COMMITTED pins and asset trees, so it
# fails closed for any future arm64 pin that re-introduces Panthor (a config
# that enables CONFIG_DRM_PANTHOR, a panthor module/firmware package in the
# image payload, or a staged panthor.ko for a contract kver), and it fails if
# the vendor Mali stack (mali_kbase + the Mali userspace) disappears.
#
# The evidence is each line's own staged build: its kernel_lines record in
# sky1-manifest.json and, where the staging pool is mounted, its deb, module
# archive and config. It does NOT touch the Mali userspace itself.
set -u
cd "$(dirname "$0")/.." || exit 1
fail=0; bad() { echo "FAIL: $*"; fail=1; }; ok() { echo "ok:   $*"; }

# Contract values, asked of the helper -- never hardcoded.
export NCZ_KERNEL_LINES_FILE="$PWD/assets/kernel/KERNEL-LINES"
# shellcheck source=build/lib/kernel-lines.sh
. build/lib/kernel-lines.sh
KVER="$(ncz_kl_default_kver desktop arm64)"     # the arm64 default (next) line
STABLE="$(ncz_kl_kver stable arm64)"
PREV="$(sed -nE 's/^PREVIOUS_arm64=([^[:space:]#]+).*/\1/p' assets/kernel/KERNEL-LIFECYCLE | head -1)"
MKVER=$(python3 -c 'import json,sys;print(json.load(open(sys.argv[1]))["variants"]["mainline"]["kver"])' assets/kernel-manifest.json)
SKVER=$(python3 -c 'import json,sys;print(json.load(open(sys.argv[1]))["kver"])' assets/kernel/sky1-manifest.json)

# Two-line sky1 manifest (P3b payload): the top-level kver is the joined
# "stable + next" summary, not a single release. Accept that shape; the legacy
# single-line manifest still names just the arm64 default line.
if python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); sys.exit(0 if d.get("kernel_lines") else 1)' assets/kernel/sky1-manifest.json; then
    JOINED="$STABLE + $KVER"
    [ "$SKVER" = "$JOINED" ] && ok "sky1-manifest kver is the two-line summary ($SKVER)" || bad "sky1-manifest kver '$SKVER' != the two-line summary '$JOINED'"
else
    [ "$SKVER" = "$KVER" ] && ok "sky1-manifest kver == the KERNEL-LINES arm64 default ($KVER)" || bad "sky1-manifest kver '$SKVER' != '$KVER'"
fi
case "$MKVER" in
    "$KVER"|"$STABLE") ok "kernel-manifest variants.mainline.kver is a contract line ($MKVER)" ;;
    "$PREV") ok "kernel-manifest mainline still names the PREVIOUS build ($MKVER) -- transitional while the new lines are staged" ;;
    *) bad "kernel-manifest mainline kver '$MKVER' is neither a contract line nor PREVIOUS_arm64 '$PREV'" ;;
esac

# 1 + 2. Each contract line: its manifest record, no panthor overlay, and no
#    Panthor in the real build outputs when the staging pool is mounted.
#    <line> <kver> <package version> <staging dir> <gpu note>
LINES_TSV="$(python3 - <<'PY'
import json
d=json.load(open('assets/kernel/sky1-manifest.json'))
for line in ('stable','next'):
    r=(d.get('kernel_lines') or {}).get(line) or {}
    print('\t'.join([line]+[str(r.get(k) or '-') for k in ('kver','package_version','staging','gpu')]))
PY
)"
POOL=/mnt/argonas/datapool/yocto-shared
[ -n "${NCZ_TEST_KERNEL_POOL:-}" ] && POOL="$NCZ_TEST_KERNEL_POOL"
config_ok() {  # config_ok <label> <file>
    if grep -qE '^CONFIG_DRM_PANTHOR=[ym]' "$2"; then
        bad "$1 enables CONFIG_DRM_PANTHOR (Sky1 is Mali only)"
    elif ! grep -q '^CONFIG_DRM=y' "$2"; then
        bad "$1 is not a readable kernel config"
    else
        ok "$1 does not enable CONFIG_DRM_PANTHOR"
    fi
}
while IFS=$'\t' read -r line kv pkg staging gpu; do
    want="$(ncz_kl_kver "$line" arm64)"
    [ "$kv" = "$want" ] && ok "$line line record names $want" || bad "$line line record names '$kv', not '$want'"
    want="$(ncz_kl_pkg "$line" arm64)"
    [ "$pkg" = "$want" ] && ok "$line line package is $want" || bad "$line line package is '$pkg', not '$want'"
    case "$gpu" in "Mali only"*) ok "$line line is recorded Mali only" ;; *) bad "$line line gpu record is '$gpu', not Mali only" ;; esac
    if compgen -G "assets/kernel/panthor/$kv/*.ko" >/dev/null 2>&1; then
        bad "panthor overlay staged for $kv"
    else
        ok "no panthor overlay for $kv"
    fi
    # The path comes from the manifest: refuse anything that could leave the pool.
    case "$staging" in
        /*|*..*|*[!A-Za-z0-9._/-]*) bad "$line staging '$staging' is not a safe relative path"; continue ;;
        kernel-staging/*/debs) ;;
        *) bad "$line staging '$staging' is not kernel-staging/<build>/debs"; continue ;;
    esac
    [ -d "$POOL" ] || { ok "$line: staging pool not mounted; manifest and overlay checks only"; continue; }
    deb="$POOL/$staging/linux-image-${kv}_${pkg}_arm64.deb"; stage="$POOL/${staging%/debs}"
    if [ ! -s "$deb" ]; then bad "$line: $deb is missing from the staging pool"; continue; fi
    listing="$(dpkg-deb -c "$deb")" || { bad "$line: cannot read $deb"; continue; }
    grep -qi 'panthor' <<<"$listing" && bad "$line: $(basename "$deb") carries panthor" || ok "$line: $(basename "$deb") carries no panthor"
    if [ -s "$stage/modules-cixmini.tgz" ] && listing="$(tar tzf "$stage/modules-cixmini.tgz")"; then
        grep -qi 'panthor' <<<"$listing" && bad "$line: the module archive carries panthor" || ok "$line: the module archive carries no panthor"
    else
        bad "$line: no readable module archive in $stage"
    fi
    if [ -s "$stage/config-$kv" ]; then config_ok "config-$kv" "$stage/config-$kv"; else bad "$line: no config-$kv in $stage"; fi
done <<<"$LINES_TSV"

# 3. No panthor package in the image payload lists or the reviewed ledger.
for f in manifests/ncz-packages.tsv manifests/components.tsv manifests/desktop.pkgs \
         manifests/install-extra.pkgs manifests/server.pkgs; do
    [ -f "$f" ] || continue
    # Match only a package whose NAME (first TSV field, or the whole line for
    # .pkgs lists) is a panthor driver/firmware package. A substring mention
    # ('some-panthor-package') or prose note is not a panthor package.
    if awk -F'\t' '
        { name = (NF > 1 ? $1 : $0); sub(/^[[:space:]]+/, "", name); sub(/[[:space:]].*$/, "", name) }
        name ~ /^panthor(-|$)/ || name == "panthor-cix" || name == "panthor-firmware" || name == "linux-panthor" { found = 1 }
        END { exit !found }
    ' "$f"; then
        bad "$f names a panthor package/module"
    else
        ok "$f has no panthor entry"
    fi
done

# 4. The Mali stack is REQUIRED for both lines: the per-KVER overlay modules
#    must be mirrored, and the Mali userspace packages must be listed.
for kv in "$STABLE" "$KVER"; do
    for ko in mali_kbase.ko memory_group_manager.ko protected_memory_allocator.ko; do
        [ -s "assets/kernel/mali/$kv/$ko" ] && ok "mali overlay $ko staged for $kv" || bad "mali overlay $ko missing for $kv"
    done
done
# The Mali userspace ships as the vendor cix-gpu-umd deb (libmali + its OpenCL
# ICD), registered in the component registry for every arm64 variant.
grep -qP '^cix-gpu-umd\t' manifests/components.tsv \
    && ok "components registry carries the Mali userspace (cix-gpu-umd)" || bad "components registry lacks cix-gpu-umd"
awk -F'\t' '$1=="cix-gpu-umd" && $4=="arm64" && $5 ~ /desktop/ && $5 ~ /server/ {found=1} END{exit !found}' manifests/components.tsv \
    && ok "cix-gpu-umd is arm64 + desktop + server" || bad "cix-gpu-umd is not registered for arm64 desktop and server"
grep -q '^ocl-icd-libopencl1$' manifests/desktop.pkgs && ok "desktop lists ocl-icd-libopencl1 (Mali OpenCL runtime)" || bad "desktop lacks ocl-icd-libopencl1"

# 5. Ledger coherence under the two-line policy. The ledger is append-only: a
#    superseded build keeps its audit row (check-kernel-lifecycle.py warns), so
#    a RETIRED kernel is accepted there only when KERNEL-LIFECYCLE records it as
#    superseded. The packages an image ships, kernel-manifest.json, may name the
#    two contract lines only.
lc() { sed -nE "s/^$1=([^#[:space:]]*).*/\1/p" assets/kernel/KERNEL-LIFECYCLE | tr ',' '\n'; }
SUPERSEDED="$(for a in amd64 arm64; do lc "PREVIOUS_$a"; lc "PREVIOUS_STABLE_$a"; done)"
retired_hits=""
for rk in $(lc RETIRED); do
    if grep -qP "^linux-(image|headers)-\Q$rk\E\t" manifests/ncz-packages.tsv && ! grep -qxF "$rk" <<<"$SUPERSEDED"; then
        retired_hits="$retired_hits $rk"
    fi
done
[ -z "$retired_hits" ] && ok "every retired kernel row in the ledger is a recorded superseded build" \
    || bad "ledger carries retired kernel package row(s) that are not recorded as superseded:$retired_hits"
foreign="$(python3 - "$STABLE" "$KVER" <<'PY'
import json,re,sys
for e in json.load(open('assets/kernel-manifest.json'))['kernel_debs']:
    m=re.match(r'linux-(?:image|headers)-([^_]+)_',e['file'].rsplit('/',1)[-1])
    if m and m[1] not in sys.argv[1:]: print(e['file'])
PY
)" || foreign="kernel-manifest.json could not be read"
[ -z "$foreign" ] && ok "the image ships the two contract kernels only" || bad "the image ships other kernels: $foreign"
for line in stable next; do
    kv="$(ncz_kl_kver "$line" arm64)"; pkg="$(ncz_kl_pkg "$line" arm64)"
    for t in image headers; do
        grep -qP "^linux-$t-\Q$kv\E\t\Q$pkg\E\tarm64\t" manifests/ncz-packages.tsv \
            && ok "ledger has linux-$t-$kv $pkg" || bad "ledger lacks linux-$t-$kv $pkg"
    done
done
grep -qP '^linux-image-cixmini\t' manifests/ncz-packages.tsv \
    && bad "ledger has a shared-name linux-image-cixmini row; the lines ship as versioned packages" \
    || ok "ledger has no shared-name linux-image-cixmini row (versioned packages only)"

exit $fail
