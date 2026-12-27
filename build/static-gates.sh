#!/bin/bash
# build/static-gates.sh -- the PRE-BUILD static gate runner.
#
# Real image builds kept failing one stage at a time (2026-11-23) on defects
# that cost 5-25 minutes of build time to discover, each of which is visible
# from the repository tree alone:
#   * ledger rows with 6 instead of 7 columns           (provenance-predict)
#   * regenerated assets/kernel-manifest.json with kernel_debs: []
#   * amd64 manifests missing identity.vmlinuz_sha256    (stage 09 installer-kernel gate)
#   * build/lint-platform.sh findings                    (only checked at stage 09)
#   * stale sha256 rows for packages built from this tree
#   * stale substrate pin                                (preflight)
#   * a payload deb without singularity-boot-splash or its patch queue
#
# This runner executes every static check the build performs from stage 03
# (refresh-substrate / preflight) onward that can run against the repo alone --
# NO build, NO container, NO network -- and prints one PASS/FAIL/SKIP line per
# check (with the failing file and line), running ALL of them and exiting
# non-zero on any FAIL. A check that cannot run on this host is a SKIP with
# the reason, never a silent pass.
#
# The list is derived from build/build-image.sh:
#   STAGES: preflight -> refresh-substrate -> stage-inputs -> provenance-predict
#           -> refresh-sources -> offline-mirror -> provenance-inputs -> static-gates
#           -> layers -> image ...
# and the scripts those stages call (check-substrate-pin.sh, gen-base-pin.sh,
# check-pin-coherence.sh, check-inputs-provenance.sh ledger shape,
# kernel-manifest.py, check-kernel-lifecycle.py, verify-kernel-default-policy.sh,
# build-installer-image.sh stage-09 gate inputs, lint-platform.sh,
# check-hook-registration.sh, gen-hooks-lists.sh --check, check-amd64-manifest.sh,
# check-singularity-shaders.sh + check-payload-ships-patches.sh on the staged
# payload deb, and the screensaver / ncz-fixes version-floor files).
#
# Usage:
#   build/static-gates.sh [--arch amd64|arm64|all] [--variant desktop|server] [--fast] [--root DIR]
#
#   --arch     restrict the arch-specific checks to one arch (default all)
#   --variant  informational only: the checks do not depend on the image flavour
#   --fast     skip check-amd64-manifest.sh (it re-hashes every staged amd64
#              pool deb; the manifest shape and identity-key checks still run)
#   --root     run against another checkout (default: this script's own tree)
#
# Exit: 0 every check PASS or SKIP; 1 at least one FAIL; 2 usage error.
set -uo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
ARCH="all"
NCZ_VARIANT="desktop"
FAST=0
while [ $# -gt 0 ]; do
    case "$1" in
        --arch)    ARCH="${2:?--arch needs amd64|arm64|all}"; shift 2 ;;
        --variant) NCZ_VARIANT="${2:?--variant needs desktop|server}"; shift 2 ;;
        --fast)    FAST=1; shift ;;
        --root)    ROOT="${2:?--root needs a directory}"; shift 2 ;;
        -h|--help) sed -n '2,44p' "${BASH_SOURCE[0]}"; exit 0 ;;
        *) echo "static-gates.sh: unknown argument: $1" >&2; exit 2 ;;
    esac
done
[ -d "$ROOT" ] || { echo "static-gates.sh: root not found: $ROOT" >&2; exit 2; }
ROOT="$(cd "$ROOT" && pwd)"
case "$ARCH" in amd64|arm64|all) ;; *) echo "static-gates.sh: arch must be amd64|arm64|all" >&2; exit 2 ;; esac
case "$NCZ_VARIANT" in desktop|server) ;; *) echo "static-gates.sh: variant must be desktop|server" >&2; exit 2 ;; esac

# A scratch dir that lives on the job workspace's own filesystem, never on
# /tmp or any tmpfs (build-image.sh refuses tmpfs binds; mirror that rule).
# Force TMPDIR into the repo for the lifetime of this process so no child
# (the suites, python3, dpkg-deb) can write to /tmp or the caller's TMPDIR.
_scratch_parent="$ROOT/build/.scratch"
[ -d "$_scratch_parent" ] || mkdir -p "$_scratch_parent"
T="$(mktemp -d "$_scratch_parent/static-gates.XXXXXX" 2>/dev/null)" || T="$(mktemp -d "$_scratch_parent/static-gates.XXXXXX")"
export TMPDIR="$T"
trap 'rm -rf -- "$T" 2>/dev/null; true' EXIT

PASS=0
FAIL=0
SKIP=0
TOTAL=0
FAILED_NAMES=()

# run_check NAME CMD... -- run the command, stream output indented, record the
# result. The runner NEVER stops at the first failure.
run_check() {
    local name="$1"; shift
    TOTAL=$((TOTAL + 1))
    local log="$T/$name.log" rc out
    "$@" >"$log" 2>&1; rc=$?
    out="$(cat "$log" 2>/dev/null)"
    if [ "$rc" -eq 0 ]; then
        printf 'PASS %s\n' "$name"
        PASS=$((PASS + 1))
    else
        printf 'FAIL %s (rc=%s): %s\n' "$name" "$rc" "$(printf '%s' "$out" | grep -vE '^[[:space:]]*$' | tail -n 3 | sed 's/^/    /' | tr '\n' ' ')"
        FAILED_NAMES+=("$name")
        FAIL=$((FAIL + 1))
        printf '%s\n' "$out" | grep -E 'FAIL|ERROR|AssertionError|bad|missing|stale' | head -6 | sed 's/^/    /'
    fi
}

skip_check() {
    local name="$1" reason="$2"
    TOTAL=$((TOTAL + 1))
    printf 'SKIP %s: %s\n' "$name" "$reason"
    SKIP=$((SKIP + 1))
}

have() { command -v "$1" >/dev/null 2>&1; }
arch_list() { case "$ARCH" in amd64|arm64) echo "$ARCH" ;; all) echo "amd64 arm64" ;; esac; }

echo "== static-gates.sh: arch=$ARCH variant=$NCZ_VARIANT fast=$FAST root=$ROOT =="

# --- 1. the reviewed NCZ build ledger: 7 columns + 64-hex sha256 --------------
# Same logic as build/test-ncz-packages-columns.sh (the provenance-predict stage
# refuses a 6-column row; the 2026-11-23 build failed here after minutes).
run_check "ncz-packages.tsv-shape" bash "$ROOT/build/test-ncz-packages-columns.sh"

# --- 2. the determinism aggregate is fresh -----------------------------------
# build-image.sh preflight + provenance-inputs (gen-base-pin.sh --check).
run_check "gen-base-pin-fresh" bash "$ROOT/build/gen-base-pin.sh" --check

# --- 3. cross-file pin coherence (M3) ----------------------------------------
# build-image.sh preflight: snapshot, sid-exceptions, rootfs-inputs,
# kernel-revision, tracked-debs.
run_check "pin-coherence" bash "$ROOT/build/check-pin-coherence.sh"

# --- 4. kernel contract + lifecycle, per arch --------------------------------
for _a in $(arch_list); do
    run_check "kernel-default-policy($_a)" bash "$ROOT/build/verify-kernel-default-policy.sh" --root "$ROOT" --arch "$_a"
    run_check "kernel-lifecycle($_a)" python3 "$ROOT/build/check-kernel-lifecycle.py" --root "$ROOT" --arch "$_a" --strict
done

# --- 5. assets/kernel-manifest.json shape + strict check ---------------------
# check --strict needs the kernel assets on disk (gitignored on a fresh clone);
# the SHAPE of the committed manifest (kernel_debs non-empty, arm64 variant
# hashes non-null, valid JSON) is always checked statically.
run_check "kernel-manifest-strict" python3 "$ROOT/build/kernel-manifest.py" check --strict
if python3 - "$ROOT/assets/kernel-manifest.json" <<'PY'
import json, sys
p = sys.argv[1]
try:
    m = json.load(open(p))
except Exception as e:
    print(f"FAIL kernel-manifest-shape: {p}: not valid JSON: {e}")
    sys.exit(1)
kdebs = m.get("kernel_debs")
if not isinstance(kdebs, list) or len(kdebs) == 0:
    print(f"FAIL kernel-manifest-shape: {p}: kernel_debs is empty or missing "
          "(a regenerated manifest must keep the staged kernel_debs pins)")
    sys.exit(1)
for i, d in enumerate(kdebs):
    if not d.get("file") or not d.get("sha256"):
        print(f"FAIL kernel-manifest-shape: {p}: kernel_debs[{i}] missing file/sha256")
        sys.exit(1)
arm = (m.get("variants") or {}).get("arm64")
if arm is not None:
    for part in ("image", "modules", "config"):
        v = arm.get(part)
        if v is None:
            continue
        if not isinstance(v, dict) or not v.get("sha256"):
            print(f"FAIL kernel-manifest-shape: {p}: arm64 variant part '{part}' has a null sha256")
            sys.exit(1)
print("kernel-manifest-shape: kernel_debs pinned, arm64 variant hashes present")
sys.exit(0)
PY
then
    printf 'PASS kernel-manifest-shape\n'; PASS=$((PASS + 1)); TOTAL=$((TOTAL + 1))
else
    printf 'FAIL kernel-manifest-shape\n'
    FAILED_NAMES+=("kernel-manifest-shape"); FAIL=$((FAIL + 1)); TOTAL=$((TOTAL + 1))
fi

# --- 6. the stage-09 installer-kernel gate inputs -----------------------------
# build/build-installer-image.sh (stage 09) reads these from the INSTALLER_LINE
# (stable) amd64 manifest; missing keys FATAL'd real builds.
for _a in $(arch_list); do
    if [ "$_a" = amd64 ]; then
        _man="$ROOT/assets/kernel/amd64-stable-manifest.json"
        if [ ! -f "$_man" ]; then
            skip_check "installer-kernel-gate(amd64)" "missing $_man"
            continue
        fi
        run_check "installer-kernel-gate(amd64)" python3 - "$_man" <<'PY'
import json, sys
m = json.load(open(sys.argv[1]))
errors = []
v = (m.get("identity") or {}).get("vmlinuz_sha256")
if not v:
    errors.append("identity.vmlinuz_sha256 missing or empty")
c = (m.get("required_source") or {}).get("t2_cyclops_patch")
if not c:
    errors.append("required_source.t2_cyclops_patch missing or empty")
if errors:
    for e in errors:
        print(f"FAIL installer-kernel-gate: {e}")
    sys.exit(1)
print(f"identity.vmlinuz_sha256={v[:12]}... t2_cyclops_patch={c}")
sys.exit(0)
PY
    else
        # arm64 stage-09 gate: the INSTALLER_LINE Sky1 pointer must exist and
        # carry an Image-cixmini.bin with the contract kver.
        . "$ROOT/build/lib/kernel-lines.sh"
        _ikv="$(ncz_kl_installer_kver arm64 2>/dev/null || true)"
        if [ -z "$_ikv" ]; then
            skip_check "installer-kernel-gate(arm64)" "KERNEL-LINES has no INSTALLER_LINE arm64 kver"
            continue
        fi
        _found=""
        for _cand in "$ROOT/assets/kernel/sky1-installer" "$ROOT/assets/kernel/sky1-stable" \
                     "$ROOT/assets/kernel/mainline" "$ROOT"/assets/kernel/r*-"$_ikv"-*; do
            if [ -d "$_cand" ] && [ -f "$_cand/Image-cixmini.bin" ]; then
                _kver_file="$_cand/KVER"
                if [ -f "$_kver_file" ] && [ "$(head -1 "$_kver_file")" = "$_ikv" ]; then
                    _found="$_cand"; break
                fi
            fi
        done
        if [ -z "$_found" ]; then
            skip_check "installer-kernel-gate(arm64)" "no staged Sky1 kernel assets for installer kernel $_ikv (INSTALLER_LINE) on this host"
        else
            printf 'PASS installer-kernel-gate(arm64): %s carries Image-cixmini.bin (%s)\n' "$_found" "$_ikv"
            PASS=$((PASS + 1)); TOTAL=$((TOTAL + 1))
        fi
    fi
done

# --- 7. platform lint + hook registration + generated hook lists -------------
# lint-platform.sh is only run at stage 09 (image); running it pre-build is the
# whole point. check-hook-registration.sh + gen-hooks-lists.sh --check cover the
# MACHINE_HOOKS_RE registration contract. NCZ_LINT_ROOT is forced to $ROOT so a
# --root fixture tree is linted against ITSELF and a caller's exported
# NCZ_LINT_ROOT never redirects the check to a different tree.
run_check "lint-platform" env NCZ_LINT_ROOT="$ROOT" bash "$ROOT/build/lint-platform.sh"
run_check "hook-registration" bash "$ROOT/build/check-hook-registration.sh"
run_check "hooks-lists-current" env NCZ_LINT_ROOT="$ROOT" bash "$ROOT/build/gen-hooks-lists.sh" --check

# --- 8. amd64 staged pool coherence -------------------------------------------
# check-amd64-manifest.sh re-hashes the staged pool debs against the ledger.
# When nothing is staged it BLOCKS (exit 2): on this host that is a SKIP.
for _a in $(arch_list); do
    if [ "$_a" = amd64 ]; then
        if [ "$FAST" = 1 ]; then
            skip_check "amd64-manifest-pool" "--fast: pool deb re-hash skipped (manifest shape checks above still ran)"
            continue
        fi
        if bash "$ROOT/build/check-amd64-manifest.sh" >"$T/amd64-pool.log" 2>&1; then
            printf 'PASS amd64-manifest-pool\n'; PASS=$((PASS + 1)); TOTAL=$((TOTAL + 1))
        else
            _rc=$?
            _out="$(cat "$T/amd64-pool.log" 2>/dev/null)"
            if [ "$_rc" -eq 2 ] || printf '%s' "$_out" | grep -q 'not staged yet\|found 0 / 0'; then
                printf 'SKIP amd64-manifest-pool: no amd64 kernel debs staged in assets/kernel/amd64-{stable,next} on this host\n'
                SKIP=$((SKIP + 1)); TOTAL=$((TOTAL + 1))
            else
                printf 'FAIL amd64-manifest-pool (rc=%s): %s\n' "$_rc" "$(printf '%s' "$_out" | tail -3 | sed 's/^/    /' | tr '\n' ' ')"
                FAILED_NAMES+=("amd64-manifest-pool"); FAIL=$((FAIL + 1)); TOTAL=$((TOTAL + 1))
            fi
        fi
    fi
done

# --- 9. the staged singularity payload deb -------------------------------------
# If assets/cix-debs/ holds a payload deb for this arch, run the shader gate
# (stage provenance-inputs), the patch-queue gate and the boot-splash presence
# check. When no deb is reachable on this host, a clear SKIP -- never a silent
# pass.
for _a in $(arch_list); do
    _deb="$(ls -1 "$ROOT/assets/cix-debs/ncz-singularity-desktop_"*_"$_a".deb 2>/dev/null | sort -V | tail -1 || true)"
    if [ -z "$_deb" ]; then
        skip_check "payload-deb($_a)" "no ncz-singularity-desktop_*$_a.deb staged in assets/cix-debs/ on this host"
        continue
    fi
    if ! have dpkg-deb; then
        skip_check "payload-deb($_a)" "dpkg-deb not available on this host"
        continue
    fi
    _x="$T/payload-$_a"; mkdir -p "$_x"
    if ! dpkg-deb -x "$_deb" "$_x" 2>"$T/payload-extract.log"; then
        printf 'FAIL payload-deb(%s): could not extract %s\n' "$_a" "$(basename "$_deb")"
        FAILED_NAMES+=("payload-deb($_a)"); FAIL=$((FAIL + 1)); TOTAL=$((TOTAL + 1)); continue
    fi
    _lw="$_x/opt/singularity/bin/labwc"
    if [ -f "$_lw" ]; then
        if bash "$ROOT/build/check-singularity-shaders.sh" "$_lw" >"$T/shaders-$_a.log" 2>&1; then
            printf 'PASS payload-deb-shaders(%s)\n' "$_a"; PASS=$((PASS + 1)); TOTAL=$((TOTAL + 1))
        else
            printf 'FAIL payload-deb-shaders(%s): %s\n' "$_a" "$(tail -3 "$T/shaders-$_a.log" | sed 's/^/    /' | tr '\n' ' ')"
            FAILED_NAMES+=("payload-deb-shaders($_a)"); FAIL=$((FAIL + 1)); TOTAL=$((TOTAL + 1))
        fi
    else
        printf 'FAIL payload-deb-shaders(%s): %s missing opt/singularity/bin/labwc\n' "$_a" "$(basename "$_deb")"
        FAILED_NAMES+=("payload-deb-shaders($_a)"); FAIL=$((FAIL + 1)); TOTAL=$((TOTAL + 1))
    fi
    if bash "$ROOT/build/check-payload-ships-patches.sh" "$_deb" >"$T/patches-$_a.log" 2>&1; then
        printf 'PASS payload-deb-patches(%s)\n' "$_a"; PASS=$((PASS + 1)); TOTAL=$((TOTAL + 1))
    else
        printf 'FAIL payload-deb-patches(%s): %s\n' "$_a" "$(grep -E 'FAIL' "$T/patches-$_a.log" | head -3 | sed 's/^/    /' | tr '\n' ' ')"
        FAILED_NAMES+=("payload-deb-patches($_a)"); FAIL=$((FAIL + 1)); TOTAL=$((TOTAL + 1))
    fi
    # List to a file first: under pipefail an early-exiting grep -q kills dpkg-deb
    # with SIGPIPE and reports a present file as missing.
    if dpkg-deb -c "$_deb" >"$T/contents-$_a.log" 2>/dev/null &&
       grep -q 'singularity-boot-splash' "$T/contents-$_a.log"; then
        printf 'PASS payload-deb-boot-splash(%s)\n' "$_a"; PASS=$((PASS + 1)); TOTAL=$((TOTAL + 1))
    else
        printf 'FAIL payload-deb-boot-splash(%s): %s does not contain singularity-boot-splash\n' "$_a" "$(basename "$_deb")"
        FAILED_NAMES+=("payload-deb-boot-splash($_a)"); FAIL=$((FAIL + 1)); TOTAL=$((TOTAL + 1))
    fi
done

# --- 10. substrate pin freshness (preflight) ----------------------------------
# A stale substrate (archive older than NCZ_SUBSTRATE_MAX_AGE_DAYS, default 8)
# requires build/refresh-substrate.sh, which is a network/pipeline action, NOT a
# repo edit. On a checkout made before the pin went stale that is a host-state
# gap: report it as SKIP with the reason, never as a silent pass and never as a
# repo-tree FAIL.
for _a in $(arch_list); do
    if bash "$ROOT/build/check-substrate-pin.sh" "$_a" >"$T/substrate-$_a.log" 2>&1; then
        printf 'PASS substrate-pin(%s)\n' "$_a"
        PASS=$((PASS + 1)); TOTAL=$((TOTAL + 1))
    else
        _out="$(cat "$T/substrate-$_a.log" 2>/dev/null)"
        if printf '%s\n' "$_out" | grep -qE 'is [0-9]+d old'; then
            _stale="$(printf '%s\n' "$_out" | grep -E 'is [0-9]+d old' | head -1 | sed 's/^ *//')"
            printf 'SKIP substrate-pin(%s): %s -- run build/refresh-substrate.sh --arch %s (network/pipeline action; not a repo-tree defect)\n' "$_a" "$_stale" "$_a"
            SKIP=$((SKIP + 1)); TOTAL=$((TOTAL + 1))
        else
            printf 'FAIL substrate-pin(%s): %s\n' "$_a" "$(printf '%s\n' "$_out" | grep FAIL | head -2 | sed 's/^ *//;s/^/    /' | tr '\n' ' ')"
            FAILED_NAMES+=("substrate-pin($_a)"); FAIL=$((FAIL + 1)); TOTAL=$((TOTAL + 1))
        fi
    fi
done

# --- 11. version-floor files ---------------------------------------------------
# The screensaver floor (build/screensavers-version.env) is the single source
# for post-install/59-ncz-screensavers-pkg.sh, build-desktop-mirror.sh and
# build-squashfs-layers.sh; the ncz-fixes floors live in
# manifests/components.tsv (kind staged-deb rows).
_ss_env="$ROOT/build/screensavers-version.env"
if [ ! -f "$_ss_env" ]; then
    printf 'FAIL screensaver-version-floor: missing build/screensavers-version.env\n'
    FAILED_NAMES+=("screensaver-version-floor"); FAIL=$((FAIL + 1)); TOTAL=$((TOTAL + 1))
elif ! bash -c "set -u; . \"$_ss_env\"; [ -n \"\${NCZ_SCREENSAVERS_MIN_VERSION:-}\" ]" 2>/dev/null; then
    printf 'FAIL screensaver-version-floor: NCZ_SCREENSAVERS_MIN_VERSION empty in build/screensavers-version.env\n'
    FAILED_NAMES+=("screensaver-version-floor"); FAIL=$((FAIL + 1)); TOTAL=$((TOTAL + 1))
else
    printf 'PASS screensaver-version-floor: NCZ_SCREENSAVERS_MIN_VERSION=%s\n' "$(bash -c "set -u; . \"$_ss_env\"; printf %s \"\${NCZ_SCREENSAVERS_MIN_VERSION:-}\"")"
    PASS=$((PASS + 1)); TOTAL=$((TOTAL + 1))
fi
# --root is a global argument of components.py (before the subcommand).
if python3 "$ROOT/build/components.py" --root "$ROOT" check >"$T/components.log" 2>&1; then
    printf 'PASS ncz-fixes-version-floor: manifests/components.tsv registry valid (version_floor invariants hold)\n'
    PASS=$((PASS + 1)); TOTAL=$((TOTAL + 1))
else
    printf 'FAIL ncz-fixes-version-floor: %s\n' "$(grep -E 'ERROR|error' "$T/components.log" | head -4 | sed 's/^/    /' | tr '\n' ' ')"
    FAILED_NAMES+=("ncz-fixes-version-floor"); FAIL=$((FAIL + 1)); TOTAL=$((TOTAL + 1))
fi

# -----------------------------------------------------------------------------
printf '\n== static-gates.sh: %d checks: %d PASS, %d FAIL, %d SKIP ==\n' "$TOTAL" "$PASS" "$FAIL" "$SKIP"
if [ "$FAIL" -gt 0 ]; then
    printf 'FAILED checks: %s\n' "$(printf '%s ' "${FAILED_NAMES[@]}")"
    exit 1
fi
exit 0
