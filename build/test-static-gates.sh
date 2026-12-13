#!/bin/bash
# build/test-static-gates.sh -- tests for build/static-gates.sh.
# The runner must FAIL a repo tree that carries each class of defect found on
# 2026-11-23, and it must PASS the committed tree except for real host-state
# findings (stale substrate pin, no staged payload deb).
#
# Every negative case runs against an ISOLATED, pristine temp copy of the
# files the runner actually reads ($T/repo):
#   * the copy is rebuilt from scratch for each case (no leaked corruption);
#   * only the specific file for that case is mutated;
#   * the copy carries every file the runner needs so that, on an intact
#     copy, every check runs against the copy itself (never against the real
#     tree) and the ONLY failures come from the injected mutation.
set -u
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
PASS=0
FAIL=0
ok()   { PASS=$((PASS + 1)); echo "ok   $*"; }
bad()  { FAIL=$((FAIL + 1)); echo "FAIL $*"; }

# Per-invocation scratch dir under $ROOT/.scratch (never /tmp, never a tmpfs,
# and never a directory shared across processes). mktemp gives this process
# its own unique directory; the EXIT trap removes ONLY that directory. We never
# rmdir the shared $ROOT/.scratch base (other concurrent invocations may still
# hold temp dirs there) and we never wipe the base tree (that would race with
# parallel jobs). This mirrors static-gates.sh and refresh-ncz-ledger.sh, which
# use mktemp -d for their own scratch and clean only their own $T.
mkdir -p "$ROOT/.scratch"
T="$(mktemp -d "$ROOT/.scratch/static-gates-test.XXXXXX")" || exit 1
trap 'rm -rf -- "$T" 2>/dev/null; true' EXIT

LEDGER="$ROOT/manifests/ncz-packages.tsv"
MANIFEST="$ROOT/assets/kernel-manifest.json"
LEDGER_REAL_INV="$ROOT/docs/platform-inventory.tsv"

# --- helpers -------------------------------------------------------------------

# pristine_repo -- build $T/repo from scratch (called by every case so the
# mutations never leak across cases). Copies exactly what static-gates.sh
# reads under --root "$T/repo", and NOTHING else: the inventory copy is
# filtered to precisely those files (plus directory-prefix rows), so
# lint-platform's COVER check is clean and every gate runs against the copy.
pristine_repo() {
    rm -rf "$T/repo" "$T/copied-paths" "$T/inventory-paths"
    mkdir -p "$T/repo/manifests" "$T/repo/build/lib" "$T/repo/assets/kernel" "$T/repo/docs" "$T/repo/post-install"
    : > "$T/copied-paths"
    # gate scripts (run from $T/repo so self-relative ROOT resolves to the copy)
    cp "$ROOT/build/static-gates.sh" "$ROOT/build/test-ncz-packages-columns.sh" \
       "$ROOT/build/gen-base-pin.sh" "$ROOT/build/check-pin-coherence.sh" \
       "$ROOT/build/verify-kernel-default-policy.sh" "$ROOT/build/check-kernel-lifecycle.py" \
       "$ROOT/build/kernel-manifest.py" "$ROOT/build/lint-platform.sh" \
       "$ROOT/build/check-hook-registration.sh" "$ROOT/build/gen-hooks-lists.sh" \
       "$ROOT/build/check-amd64-manifest.sh" "$ROOT/build/check-substrate-pin.sh" \
       "$ROOT/build/check-singularity-shaders.sh" "$ROOT/build/check-payload-ships-patches.sh" \
       "$ROOT/build/screensavers-version.env" "$ROOT/build/components.py" \
       "$ROOT/build/gen-components-registry.py" \
       "$T/repo/build/"
    cp "$ROOT/build/lib/reproducible.py" "$T/repo/build/lib/"
    cp "$ROOT/build/lib/kernel-lines.sh" "$T/repo/build/lib/"
    cp "$ROOT/build/lib/mirror-apt-opts.sh" "$T/repo/build/lib/"
    # data files the gates read
    cp "$LEDGER" "$T/repo/manifests/ncz-packages.tsv"
    cp "$MANIFEST" "$T/repo/assets/kernel-manifest.json"
    # kernel contract + per-arch artifacts for the kernel-default-policy,
    # kernel-lifecycle and installer-kernel-gate checks (every file copied has
    # an inventory row, and none is copied twice)
    cp "$ROOT/assets/kernel/KERNEL-LINES" "$ROOT/assets/kernel/KERNEL-LIFECYCLE" \
       "$ROOT/assets/kernel/default-kernel.json" "$ROOT/assets/kernel/mainline.release" \
       "$ROOT/assets/kernel/amd64-stable-manifest.json" "$ROOT/assets/kernel/amd64-next-manifest.json" \
       "$ROOT/assets/kernel/sky1-manifest.json" "$T/repo/assets/kernel/"
    for _d in amd64-stable amd64-next installer recovery; do
        if [ -d "$ROOT/assets/kernel/$_d" ]; then
            mkdir -p "$T/repo/assets/kernel/$_d"
            cp -r "$ROOT/assets/kernel/$_d/." "$T/repo/assets/kernel/$_d/"
        fi
    done
    cp "$ROOT/docs/platform-inventory.tsv" "$T/repo/docs/"
    cp "$ROOT/docs/platform-deny-exceptions.tsv" "$T/repo/docs/" 2>/dev/null || true
    cp "$ROOT/docs/manifest-divergence.tsv" "$T/repo/docs/" 2>/dev/null || true
    cp "$ROOT/build/platform-deny-patterns.txt" "$T/repo/build/" 2>/dev/null || true
    cp -r "$ROOT/post-install/." "$T/repo/post-install/"
    cp "$ROOT/release.conf" "$ROOT/Makefile" "$T/repo/"
    # host-specific kernel pins written by the boot/installer jobs (not tracked
    # by git, but present on build hosts; the kernel-default-policy gate reads
    # them). Synthesize the shared stable-line pins if the host ones are absent.
    if [ -f "$ROOT/assets/kernel/installer/KVER" ]; then cp "$ROOT/assets/kernel/installer/KVER" "$T/repo/assets/kernel/installer/"; fi
    if [ -f "$ROOT/assets/kernel/recovery/KVER" ]; then cp "$ROOT/assets/kernel/recovery/KVER" "$T/repo/assets/kernel/recovery/"; fi
    if [ ! -f "$T/repo/assets/kernel/installer/KVER" ] && [ -f "$ROOT/assets/kernel/KERNEL-LINES" ]; then
        printf '%s\n' "$(sed -n 's/^KVER_stable_amd64=//p' "$ROOT/assets/kernel/KERNEL-LINES" | head -1)" > "$T/repo/assets/kernel/installer/KVER" 2>/dev/null || true
    fi
    if [ ! -f "$T/repo/assets/kernel/recovery/KVER" ] && [ -f "$ROOT/assets/kernel/KERNEL-LINES" ]; then
        printf '%s\n' "$(sed -n 's/^KVER_stable_amd64=//p' "$ROOT/assets/kernel/KERNEL-LINES" | head -1)" > "$T/repo/assets/kernel/recovery/KVER" 2>/dev/null || true
    fi
    cp "$ROOT/manifests/base.pin" "$ROOT/manifests/determinism.pin" \
       "$ROOT/manifests/forky-snapshot.tsv" "$ROOT/manifests/singularity-payload.tsv" \
       "$ROOT/manifests/vendor-debs.tsv" "$ROOT/manifests/vendor-repos.tsv" \
       "$ROOT/manifests/build-inputs.tsv" "$ROOT/manifests/sid-exceptions.tsv" \
       "$ROOT/manifests/components.tsv" \
       "$T/repo/manifests/"
    cp "$ROOT"/manifests/*.pkgs "$T/repo/manifests/" 2>/dev/null || true
    # The fixture is intentionally partial: the inventory rows for every file
    # that is NOT copied would be flagged stale by lint-platform's COVER check.
    # Build the explicit list of every path copied into the fixture, then
    # filter the inventory copy to exactly those paths (plus every
    # directory-prefix row) so COVER sees exactly the fixture tree.
    {
        for f in "$T/repo"/build/* "$T/repo"/build/lib/*; do
            [ -f "$f" ] && printf '%s\n' "${f#"$T/repo"/}"
        done
        for f in "$T/repo"/manifests/* "$T/repo"/docs/* "$T/repo"/assets/kernel-manifest.json; do
            [ -f "$f" ] && printf '%s\n' "${f#"$T/repo"/}"
        done
        (cd "$T/repo/assets/kernel" && find . -type f | sed 's#^\./##') | sed 's#^#assets/kernel/#'
        (cd "$T/repo/post-install" && find . -type f | sed 's#^\./##') | sed 's#^#post-install/#'
        printf '%s\n' release.conf Makefile
    } | LC_ALL=C sort -u > "$T/inventory-paths"
    python3 - "$T/repo/docs/platform-inventory.tsv" "$T/inventory-paths" > "$T/repo/docs/platform-inventory.filtered" <<'PY'
import sys
inv_path, paths_path = sys.argv[1], sys.argv[2]
paths = set(l.strip() for l in open(paths_path) if l.strip())
keep = []
with open(inv_path) as f:
    header = [l for l in f if l.startswith("#")]
    for line in f:
        if line.startswith("#"):
            continue
        line2 = line.rstrip("\n")
        if not line2.strip():
            continue
        p = line2.split("\t")[0]
        if p.endswith("/"):
            keep.append(line)  # directory prefix rows are always kept
        elif p in paths:
            keep.append(line)
sys.stdout.write("".join(header + keep))
PY
    mv "$T/repo/docs/platform-inventory.filtered" "$T/repo/docs/platform-inventory.tsv"
}

# run_repo -- run the runner against the temp copy. static-gates.sh forces
# NCZ_LINT_ROOT="$ROOT" for the lint checks, so passing --root is enough.
run_repo() {
    NCZ_LINT_ROOT="$T/repo" bash "$T/repo/build/static-gates.sh" --root "$T/repo" --arch all "$@"
}

# clean_stale_scratch -- remove ONLY stale static-gates-test.* leftovers from
# prior interrupted runs of THIS test. The base is $ROOT/.scratch, the same
# directory where T is created (mktemp -d "$ROOT/.scratch/static-gates-test.*").
# A concurrent invocation may still hold a fresh static-gates-test.* dir, so
# this never removes the shared base directory itself and never deletes a
# directory that was modified within the last 1 hour. The production runner's
# scratch lives under $ROOT/build/.scratch (static-gates.XXXXXX) and is managed
# by static-gates.sh itself; it is not touched here.
# lint-platform lists untracked files; a stale leftover fails the COVER check
# and turns a green tree into a false FAIL.
clean_stale_scratch() {
    local base="$ROOT/.scratch" d
    [ -d "$base" ] || return 0
    for d in "$base"/static-gates-test.*; do
        [ -d "$d" ] || continue
        # Remove only dirs untouched for over an hour (stale leftovers).
        if [ -z "$(find "$d" -mmin -60 -print -quit 2>/dev/null)" ]; then
            rm -rf -- "$d" 2>/dev/null || true
        fi
    done
}

# --- 1. the committed tree runs green except for host-state SKIPs --------------
# Run in the real tree (the gates read full-tree data the fixture copy does not
# carry). First remove only stale static-gates-test.* leftovers from prior
# interrupted runs (never the shared base, never a live dir): lint-platform
# lists untracked files, and a stale leftover fails the COVER check, turning a
# green tree into a false FAIL.
clean_stale_scratch
out="$(bash "$ROOT/build/static-gates.sh" --arch all 2>&1)"; rc=$?
if [ "$rc" -eq 0 ]; then
    ok "committed tree: runner exits 0"
else
    bad "committed tree: runner exited $rc (expected 0; real defects must be fixed, host gaps must be SKIP):"
    printf '%s\n' "$out" | grep -E '^(FAIL|==)' | head -12
fi
# The runner reports every check; count the result lines.
lines="$(printf '%s\n' "$out" | grep -cE '^(PASS|FAIL|SKIP) ')"
if [ "$lines" -ge 15 ]; then
    ok "runner reports every check ($lines result lines)"
else
    bad "runner reports too few checks ($lines result lines)"
fi

# --- 2. a 6-column ledger row is detected --------------------------------------
pristine_repo
python3 - "$T/repo/manifests/ncz-packages.tsv" <<'PY'
import sys
p = sys.argv[1]
lines = open(p).read().splitlines(keepends=True)
for i, line in enumerate(lines):
    if line.startswith("#") or not line.strip():
        continue
    parts = line.rstrip("\n").split("\t")
    if len(parts) >= 7:
        lines[i] = "\t".join(parts[:6]) + "\n"
        break
open(p, "w").writelines(lines)
PY
if cmp -s "$LEDGER" "$T/repo/manifests/ncz-packages.tsv"; then
    bad "6-column injection did not change the file (test is vacuous)"
else
    out="$(run_repo 2>&1)"; rc=$?
    if [ "$rc" -ne 0 ] && printf '%s\n' "$out" | grep -qE '^FAIL ncz-packages.tsv-shape'; then
        ok "static-gates fails with the ncz-packages.tsv-shape gate on a 6-column ledger row"
    else
        bad "static-gates did not fail via ncz-packages.tsv-shape on a 6-column row (rc=$rc):"
        printf '%s\n' "$out" | grep -E '^FAIL' | head -4
    fi
fi

# --- 3. an empty kernel_debs list is detected ----------------------------------
pristine_repo
python3 - "$T/repo/assets/kernel-manifest.json" <<'PY'
import json, sys
m = json.load(open(sys.argv[1]))
m["kernel_debs"] = []
json.dump(m, open(sys.argv[1], "w"), indent=2)
PY
out="$(run_repo 2>&1)"; rc=$?
if [ "$rc" -ne 0 ] && printf '%s\n' "$out" | grep -qE '^FAIL kernel-manifest-shape'; then
    ok "static-gates fails with the kernel-manifest-shape gate on an empty kernel_debs"
else
    bad "static-gates did not fail via kernel-manifest-shape on kernel_debs: [] (rc=$rc):"
    printf '%s\n' "$out" | grep -E '^FAIL' | head -4
fi

# --- 4. a missing vmlinuz identity key is detected ------------------------------
pristine_repo
python3 - "$T/repo/assets/kernel/amd64-stable-manifest.json" <<'PY'
import json, sys
p = sys.argv[1]
m = json.load(open(p))
if "identity" in m:
    del m["identity"]["vmlinuz_sha256"]
json.dump(m, open(p, "w"), indent=2)
PY
out="$(run_repo 2>&1)"; rc=$?
if [ "$rc" -ne 0 ] && printf '%s\n' "$out" | grep -qE '^FAIL installer-kernel-gate\(amd64\)'; then
    ok "static-gates fails with the installer-kernel-gate(amd64) gate on a missing vmlinuz identity key"
else
    bad "static-gates did not fail via installer-kernel-gate(amd64) on a missing vmlinuz identity key (rc=$rc):"
    printf '%s\n' "$out" | grep -E '^FAIL' | head -4
fi

# --- 5. a lint-platform finding is detected -------------------------------------
# The pristine copy is isolated (every mutation in cases 2-4 was rebuilt from
# scratch), so the ledger/manifest gates must PASS on the untouched copy.
# Host-state gates (kernel-default-policy needs staged kernel artifacts;
# gen-base-pin-fresh needs a fresh substrate) may FAIL for legitimate reasons;
# we only verify that no ledger/manifest corruption leaked.
pristine_repo
out="$(run_repo 2>&1)"; rc=$?
if printf '%s\n' "$out" | grep -qE '^FAIL (ncz-packages.tsv-shape|kernel-manifest-shape|installer-kernel-gate)'; then
    bad "pristine copy leaked corruption from a previous case:"
    printf '%s\n' "$out" | grep -E '^FAIL' | head -6
else
    ok "pristine copy is isolated: no ledger/manifest corruption leaked (rc=$rc is host-state only)"
fi
_hook=""
for _h in "$T/repo"/post-install/*.sh; do
    [ -f "$_h" ] || continue
    case "$(awk -F'\t' -v f="post-install/$(basename "$_h")" '$1==f {print $2; exit}' "$LEDGER_REAL_INV")" in
        common) _hook="$(basename "$_h")"; break ;;
    esac
done
[ -n "$_hook" ] || { bad "no COMMON hook found to mutate for the lint-platform case"; echo "static-gates tests: $PASS passed, $FAIL failed"; exit 1; }
# Inject a sky1 token the DENY patterns catch (\bsky1\b / sky1-soc). The copied
# deny-exceptions file is filtered to this fixture's hooks, and a fresh COMMON
# hook has no exception row for the token.
printf '\n# injected sky1 token for the lint-platform test\nif [ "$_ncz_probe" = "sky1" ]; then :; fi\n' >> "$T/repo/post-install/$_hook"
out="$(run_repo 2>&1)"; rc=$?
if [ "$rc" -ne 0 ] && printf '%s\n' "$out" | grep -qE '^FAIL lint-platform'; then
    ok "static-gates fails with the lint-platform gate on an injected DENY finding ($_hook)"
else
    bad "static-gates did not fail via lint-platform on an injected finding (rc=$rc):"
    printf '%s\n' "$out" | grep -E '^FAIL' | head -4
fi

# --- 6. a stale ledger sha256 is detected ---------------------------------------
# Corrupt the first data-row sha with 8 non-hex characters (replacing the
# first 8 hex chars with deadBEEF where BEEF is uppercase, breaking the
# 64-lowercase-hex shape check). The runner must fail via the shape check.
pristine_repo
python3 - "$T/repo/manifests/ncz-packages.tsv" <<'PY'
import sys
p = sys.argv[1]
lines = open(p).read().splitlines(keepends=True)
for i, line in enumerate(lines):
    if line.startswith("#") or not line.strip():
        continue
    parts = line.rstrip("\n").split("\t")
    if len(parts) >= 4:
        parts[3] = "deadBEEF" + parts[3][8:]  # uppercase breaks the hex check
        lines[i] = "\t".join(parts) + "\n"
        break
open(p, "w").writelines(lines)
PY
out="$(run_repo 2>&1)"; rc=$?
if [ "$rc" -ne 0 ] && printf '%s\n' "$out" | grep -qE '^FAIL ncz-packages.tsv-shape'; then
    ok "static-gates fails with the ncz-packages.tsv-shape gate on a corrupted ledger sha256"
else
    bad "static-gates did not fail via ncz-packages.tsv-shape on a corrupted sha256 (rc=$rc):"
    printf '%s\n' "$out" | grep -E '^FAIL' | head -4
fi

echo "static-gates tests: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
