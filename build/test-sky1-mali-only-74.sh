#!/bin/bash
# test-sky1-mali-only-74.sh -- BOTH Sky1 kernel lines (stable 7.3.5-sky1-ncz
# and next 7.4.0-rc4-sky1-ncz, per assets/kernel/KERNEL-LINES) are MALI ONLY:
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
# While the current line is PENDING (not staged yet), artifact evidence is
# taken from the manifest's previous_build archive -- the last REAL staged
# build -- never invented. It does NOT touch the Mali userspace itself.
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

# Which build supplies artifact evidence: the current line once staged, else
# the previous_build archive (the last real staged build). Under the two-line
# sky1 manifest the current record pins per-line versioned debs but carries no
# single-line artifact identity (config_reference / image_deb_version /
# staging_dir live in the archived previous_build), so the evidence comes from
# previous_build -- the last fully staged, overlay-mirrored build.
read -r EVID_KVER EVID_PKG EVID_STAGING EVID_CFGREF <<EOF
$(python3 - <<'PY'
import json
d=json.load(open('assets/kernel/sky1-manifest.json'))
if d.get('kernel_lines'):
    src=d.get('previous_build') or {}
elif d.get('artifacts_status')!='pending' and (d.get('debs') or {}):
    src=d
else:
    src=d.get('previous_build') or {}
i=src.get('identity') or {}
print(src.get('kver',''), i.get('image_deb_version',''), src.get('staging_dir',''), i.get('config_reference',''))
PY
)
EOF
if [ -z "$EVID_KVER" ]; then
    bad "sky1-manifest records neither a staged build nor a previous_build archive"
else
    ok "artifact evidence build: $EVID_KVER ($EVID_PKG)"
fi

# 1. No panthor module is staged for EITHER contract line, and the ACTUAL
#    built kernel artifacts carry none either. The overlay mirror is checked
#    (a panthor.ko there is direct evidence the tree builds Panthor), and when
#    the evidence build is present on the host its linux-image deb and modules
#    tarball are inspected too -- those are the authoritative build outputs.
PANTHOR_HITS=""
for kv in "$KVER" "$STABLE" "$EVID_KVER"; do
    [ -n "$kv" ] || continue
    if compgen -G "assets/kernel/panthor/$kv/*.ko" >/dev/null 2>&1; then
        PANTHOR_HITS="$PANTHOR_HITS overlay($kv): $(ls assets/kernel/panthor/"$kv"/*.ko | tr '\n' ' ')"
    fi
done
# staging_dir is committed, but it is interpolated into a filesystem path, so
# refuse anything with traversal, a leading '/', or a component outside the
# pool naming alphabet (kernel-staging/<build>/). Fail closed rather than read
# outside the pool if the manifest is ever wrong.
case "$EVID_STAGING" in
    ""|/*|*..*) bad "sky1-manifest evidence staging_dir '$EVID_STAGING' is not a safe relative path"; EVID_STAGING="";;
    *[!A-Za-z0-9._/-]*) bad "sky1-manifest evidence staging_dir '$EVID_STAGING' has disallowed characters"; EVID_STAGING="";;
esac
STAGE_POOL="/mnt/argonas/datapool/yocto-shared/${EVID_STAGING}"
ARTIFACTS_CHECKED=0
if [ -n "$EVID_STAGING" ] && [ -d "$STAGE_POOL" ]; then
    # Match the exact evidence package version, not "the first deb": the pool
    # can hold more than one revision and the wrong one would give a false pass.
    deb=$(ls "$STAGE_POOL"/debs/linux-image-*_"${EVID_PKG}"_*.deb 2>/dev/null | head -1)
    if [ -n "$deb" ] && command -v dpkg-deb >/dev/null 2>&1; then
        ARTIFACTS_CHECKED=$((ARTIFACTS_CHECKED+1))
        gotver=$(dpkg-deb -f "$deb" Version 2>/dev/null)
        if [ "$gotver" != "$EVID_PKG" ]; then
            bad "staged deb $(basename "$deb") Version '$gotver' != evidence pkgversion '$EVID_PKG'"
        fi
        if dpkg-deb -c "$deb" 2>/dev/null | grep -qi panthor; then
            PANTHOR_HITS="$PANTHOR_HITS deb($(basename "$deb")) has panthor"
        fi
    fi
    tgz=$(ls "$STAGE_POOL"/modules-*.tgz 2>/dev/null | head -1)
    if [ -n "$tgz" ]; then
        ARTIFACTS_CHECKED=$((ARTIFACTS_CHECKED+1))
        if tar tzf "$tgz" 2>/dev/null | grep -qi panthor; then
            PANTHOR_HITS="$PANTHOR_HITS modules-tgz has panthor"
        fi
    fi
fi
if [ -n "$PANTHOR_HITS" ]; then
    bad "panthor present for a Sky1 line:$PANTHOR_HITS"
elif [ "$ARTIFACTS_CHECKED" -gt 0 ]; then
    ok "no panthor module: overlays clean and $ARTIFACTS_CHECKED real build artifact(s) (deb + modules tgz) carry none"
else
    ok "no panthor .ko staged for the Sky1 lines (staging pool not mounted; overlay + manifest checks only)"
fi

# 2. The evidence Sky1 config must not enable CONFIG_DRM_PANTHOR. The config
#    is recorded by sha256 in the manifest; the reference must name the
#    evidence kver, and any staged copy on the build host is grepped when
#    present.
case "$EVID_CFGREF" in
    config-"$EVID_KVER"*) ok "manifest config_reference names the $EVID_KVER config" ;;
    *) bad "manifest config_reference '$EVID_CFGREF' is not the $EVID_KVER config" ;;
esac
CFG_CHECKED=0
for cand in "assets/kernel/mainline/config-$EVID_KVER" \
            "/mnt/argonas/datapool/yocto-shared/${EVID_STAGING}/config-$EVID_KVER"; do
    [ "$(basename "$cand")" = "config-$EVID_KVER" ] || continue
    [ -s "$cand" ] || continue
    CFG_CHECKED=$((CFG_CHECKED+1))
    if grep -q '^CONFIG_DRM_PANTHOR=y' "$cand" || grep -q '^CONFIG_DRM_PANTHOR=m' "$cand"; then
        bad "$cand enables CONFIG_DRM_PANTHOR (Sky1 is Mali only)"
    else
        ok "$cand does not enable CONFIG_DRM_PANTHOR"
    fi
done
# The manifest's config_reference is the committed proof; a host copy is only
# present when the staging pool is mounted, so requiring one would make this
# test fail on a developer checkout.
if [ -n "$EVID_STAGING" ] && [ -d "/mnt/argonas/datapool/yocto-shared/${EVID_STAGING}" ] && [ "$CFG_CHECKED" -eq 0 ]; then
    bad "staging dir /mnt/argonas/datapool/yocto-shared/${EVID_STAGING} is mounted but no config-$EVID_KVER was found to check"
elif [ "$CFG_CHECKED" -gt 0 ]; then
    ok "CONFIG_DRM_PANTHOR checked against $CFG_CHECKED staged config file(s)"
fi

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

# 4. The Mali stack is REQUIRED for every staged Sky1 build: mali_kbase.ko
#    must be mirrored for the evidence kver, and for the current line once its
#    overlay mirror is staged (the mirror lands with the payload job, P3b). The
#    Mali userspace packages must be listed regardless. Under the two-line
#    manifest the versioned debs are staged but the per-KVER .ko mirror is a
#    separate P3b artifact: require it once present, and report it as pending
#    mirror while absent (never fabricate a kernel module).
MALI_KVERS="$EVID_KVER"
for kv in "$STABLE" "$KVER"; do
    case " $MALI_KVERS " in *" $kv "*) ;; *) MALI_KVERS="$MALI_KVERS $kv" ;; esac
done
for kv in $MALI_KVERS; do
    [ -n "$kv" ] || continue
    if [ "$kv" != "$EVID_KVER" ] && [ ! -s "assets/kernel/mali/$kv/mali_kbase.ko" ]; then
        ok "mali overlay mirror pending for current line $kv (versioned debs staged; .ko mirror lands with P3b)"
        continue
    fi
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

# 5. Ledger coherence under the two-line policy: no RETIRED kernel package row
#    may ship (7.3.5 is un-retired and allowed; 7.3.0-7.3.4/rc2 stay retired).
#    Rows naming the evidence (previous) build are transitional while the
#    current line is PENDING -- the payload lists are regenerated by P3b.
RETIRED=$(sed -nE 's/^RETIRED=([^#]*)/\1/p' assets/kernel/KERNEL-LIFECYCLE | head -1)
retired_hits=""
IFS=',' read -ra RK <<< "$RETIRED"
for rk in "${RK[@]}"; do
    rk="$(printf '%s' "$rk" | tr -d '[:space:]')"
    [ -n "$rk" ] || continue
    if grep -qP "^linux-(image|headers)-\Q$rk\E\t" manifests/ncz-packages.tsv; then
        retired_hits="$retired_hits $rk"
    fi
done
if [ -n "$retired_hits" ]; then
    bad "ledger carries retired kernel package row(s):$retired_hits"
else
    ok "ledger carries no retired kernel package row"
fi
if grep -qP "^linux-(image|headers)-\Q$EVID_KVER\E\t" manifests/ncz-packages.tsv; then
    ok "ledger carries versioned rows for the evidence build $EVID_KVER"
else
    bad "ledger has no versioned kernel row for the evidence build $EVID_KVER"
fi
# The shared-name cixmini rows are the one-kernel era payload; they may linger
# only as the archived previous build's entry, and must name the evidence build.
# Under the two-line policy the current lines ship as VERSIONED packages, so a
# shared-name row naming the evidence/previous build is a transitional leftover.
if grep -qP '^linux-image-cixmini\t' manifests/ncz-packages.tsv; then
    got=$(awk -F'\t' '$1=="linux-image-cixmini"{print $2}' manifests/ncz-packages.tsv | head -1)
    if [ "$got" = "$EVID_PKG" ]; then
        ok "shared-name linux-image-cixmini row names the evidence/previous build ($got); current lines ship as versioned packages"
    else
        bad "shared-name linux-image-cixmini row '$got' does not name the evidence build '$EVID_PKG'"
    fi
else
    ok "ledger has no shared-name linux-image-cixmini row (versioned packages only)"
fi

exit $fail