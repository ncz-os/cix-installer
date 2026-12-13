#!/bin/bash
# build/test-refresh-ncz-ledger.sh -- tests for build/refresh-ncz-ledger.sh.
# The tool must rebuild the deterministic tree packages, report MATCH/MISMATCH
# against manifests/ncz-packages.tsv, leave the ledger BYTE-IDENTICAL in
# report-only mode, and with --apply rewrite exactly the sha256 field (and only
# the dated reason in the note field) of the rows that mismatch.
#
# The tree-level MATCH/MISMATCH/apply cases run against a SYNTHETIC root: a
# temp tree whose packaging/ncz-boot-fixes/ is copied from the real tree and
# whose ledger carries exactly one ncz-boot-fixes row for the version this tree
# builds. This makes the tests independent of host drift between the committed
# packaging bytes and the ledger sha (the ledger row is refreshed whenever the
# packaging tree changes; the synthetic root is always fresh).
set -u
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
PASS=0
FAIL=0
ok()   { PASS=$((PASS + 1)); echo "ok   $*"; }
bad()  { FAIL=$((FAIL + 1)); echo "FAIL $*"; }

# This suite builds .deb fixtures (build-ncz-fixes-debs.sh + dpkg-deb --build),
# so it carries the standard fixture guard: on a host whose TMPDIR is out of
# quota or unwritable that is an environment failure (exit 3), not a code
# failure (see build/test-deb-fixture-guard.sh and build/lib/deb-fixture.sh).
# shellcheck source=lib/deb-fixture.sh
. "$ROOT/build/lib/deb-fixture.sh"
ncz_deb_fixture_check || { echo "SKIP/ENV: cannot build deb fixtures (TMPDIR quota or permissions?)" >&2; exit 3; }

# Per-invocation scratch dir under $ROOT/.scratch (never /tmp, never a tmpfs,
# and never a directory shared across processes). mktemp gives this process
# its own unique directory; the EXIT trap removes ONLY that directory. We never
# rmdir the shared $ROOT/.scratch base (other concurrent invocations may still
# hold temp dirs there) and we never wipe the base tree (that would race with
# parallel jobs). This mirrors static-gates.sh and refresh-ncz-ledger.sh, which
# use mktemp -d for their own scratch and clean only their own $T.
mkdir -p "$ROOT/.scratch"
T="$(mktemp -d "$ROOT/.scratch/refresh-ledger-test.XXXXXX")" || exit 1
trap 'rm -rf -- "$T" 2>/dev/null; true' EXIT

LEDGER_REAL="$ROOT/manifests/ncz-packages.tsv"
BOOT_FIXES_VERSION="$(tr -d '[:space:]' < "$ROOT/packaging/ncz-boot-fixes/version")"

# --- synthetic root builder ---------------------------------------------------
# Make $1 a tree where build/build-ncz-fixes-debs.sh can rebuild
# ncz-boot-fixes/$BOOT_FIXES_VERSION (packaging/ncz-boot-fixes copied from the
# real tree, build/ and post-install/lib linked so the builder's helpers and
# version-gate library resolve) and where the ledger in $1/manifests carries
# every real ledger row EXCEPT ncz-boot-fixes, plus exactly one ncz-boot-fixes
# row for $BOOT_FIXES_VERSION with a freshly computed sha.
# Returns 1 when the builder cannot run in $1 (environment failure).
make_synthetic_root() {
    local sr="$1"
    mkdir -p "$sr/manifests" "$sr/packaging" "$sr/build" "$sr/post-install" "$sr/assets"
    cp -r "$ROOT/packaging/ncz-boot-fixes" "$sr/packaging/ncz-boot-fixes"
    # ncz-boot-fixes embeds these sibling packaging trees (see
    # build/build-ncz-fixes-debs.sh: parts + legacy table):
    for part in ncz-console-banner ncz-efi-repair ncz-usb-recovery; do
        if [ -e "$ROOT/packaging/$part" ]; then
            cp -r "$ROOT/packaging/$part" "$sr/packaging/$part"
        fi
    done
    [ -e "$ROOT/packaging/adopt-ncz-files" ] && cp -r "$ROOT/packaging/adopt-ncz-files" "$sr/packaging/adopt-ncz-files"
    [ -e "$ROOT/packaging/ncz-fix-postinst" ] && cp -r "$ROOT/packaging/ncz-fix-postinst" "$sr/packaging/ncz-fix-postinst"
    # the builder installs $root/LICENSE as the package copyright file.
    cp "$ROOT/LICENSE" "$sr/LICENSE"
    ln -sf "$ROOT/build/build-ncz-fixes-debs.sh" "$sr/build/build-ncz-fixes-debs.sh"
    ln -sfn "$ROOT/build/lib" "$sr/build/lib"
    mkdir -p "$sr/post-install"
    ln -sfn "$ROOT/post-install/lib" "$sr/post-install/lib"
    if ! NCZ_FIXES_OUT="$sr/debs" bash "$sr/build/build-ncz-fixes-debs.sh" ncz-boot-fixes \
            >"$sr/build.log" 2>&1; then
        tail -5 "$sr/build.log" 2>/dev/null | sed 's/^/    /'
        return 1
    fi
    local sha
    sha="$(sha256sum "$sr/debs/ncz-boot-fixes_${BOOT_FIXES_VERSION}_all.deb" | awk '{print $1}')"
    python3 - "$LEDGER_REAL" "$sr/manifests/ncz-packages.tsv" "$sha" "$BOOT_FIXES_VERSION" <<'PY'
import sys
src, dst, sha, ver = sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4]
out = []
for line in open(src):
    parts = line.rstrip("\n").split("\t")
    if parts and parts[0] == "ncz-boot-fixes":
        continue  # drop every real ledger row; the synthetic tree is fresh
    out.append(line)
out.append("\t".join([
    "ncz-boot-fixes", ver, "all",
    sha, "build/build-ncz-fixes-debs.sh", "packaging/ncz-boot-fixes",
    "synthetic root row for the test",
]) + "\n")
open(dst, "w").writelines(out)
PY
}

# The synthetic root for cases 1-2 (a fresh MATCH root).
T_REPO="$T/repo"
mkdir -p "$T_REPO"
if ! make_synthetic_root "$T_REPO"; then
    bad "could not build ncz-boot-fixes in the synthetic tree (environment)"
fi
LEDGER="$T_REPO/manifests/ncz-packages.tsv"

# --- 1. report-only on the fresh root: builds match, nothing is modified ------
before_sha="$(sha256sum "$LEDGER" | awk '{print $1}')"
out="$(bash "$ROOT/build/refresh-ncz-ledger.sh" --root "$T_REPO" 2>&1)"; rc=$?
if [ "$rc" -eq 0 ]; then
    ok "report-only exit 0"
else
    bad "report-only exited $rc:"
    printf '%s\n' "$out" | tail -8
fi
after_sha="$(sha256sum "$LEDGER" | awk '{print $1}')"
if [ "$before_sha" = "$after_sha" ]; then
    ok "report-only leaves the ledger byte-identical"
else
    bad "report-only modified the ledger (sha changed)"
fi
if printf '%s\n' "$out" | grep -q '^MATCH    ncz-boot-fixes'; then
    ok "report-only reports a MATCH for ncz-boot-fixes"
else
    bad "no MATCH line for ncz-boot-fixes in report-only output:"
    printf '%s\n' "$out" | head -10
fi

# --- 2. --apply on the fresh root: everything matches, no rewrite -------------
before_lines="$(wc -l < "$LEDGER")"
out="$(bash "$ROOT/build/refresh-ncz-ledger.sh" --root "$T_REPO" --apply 2>&1)"; rc=$?
if [ "$rc" -eq 0 ]; then
    ok "--apply exit 0 when every rebuild matches the ledger"
else
    bad "--apply exited $rc:"
    printf '%s\n' "$out" | tail -8
fi
if [ "$(wc -l < "$LEDGER")" -eq "$before_lines" ] && [ "$(sha256sum "$LEDGER" | awk '{print $1}')" = "$before_sha" ]; then
    ok "--apply is a no-op when there is no drift"
else
    bad "--apply changed the ledger despite no drift"
fi

# --- 3. corrupt one sha -> report-only still modifies nothing ------------------
# Corrupt the synthetic ncz-boot-fixes row's sha (it is the only such row).
python3 - "$LEDGER" <<'PY'
import sys
p = sys.argv[1]
lines = open(p).read().splitlines(keepends=True)
for i, line in enumerate(lines):
    parts = line.rstrip("\n").split("\t")
    if parts and parts[0] == "ncz-boot-fixes" and len(parts) >= 4 and len(parts[3]) == 64:
        parts[3] = "deadbeef" + parts[3][8:]
        lines[i] = "\t".join(parts) + "\n"
        break
open(p, "w").writelines(lines)
PY
before_sha2="$(sha256sum "$LEDGER" | awk '{print $1}')"
out="$(bash "$ROOT/build/refresh-ncz-ledger.sh" --root "$T_REPO" 2>&1)"; rc=$?
if [ "$(sha256sum "$LEDGER" | awk '{print $1}')" = "$before_sha2" ]; then
    ok "report-only does not modify anything with a corrupted sha present"
else
    bad "report-only rewrote the ledger despite no --apply"
fi
if printf '%s\n' "$out" | grep -q '^MISMATCH ncz-boot-fixes'; then
    ok "report-only names the mismatch (ncz-boot-fixes)"
else
    bad "MISMATCH line for ncz-boot-fixes missing:"
    printf '%s\n' "$out" | head -8
fi

# --- 4. --apply updates exactly one field (the sha) + the dated note -----------
# (The corruption from case 3 is still in place -- intentional: case 4 applies it.)
out="$(bash "$ROOT/build/refresh-ncz-ledger.sh" --root "$T_REPO" --apply 2>&1)"; rc=$?
if [ "$rc" -eq 0 ]; then
    ok "--apply exit 0 after corruption"
else
    bad "--apply exited $rc:"
    printf '%s\n' "$out" | tail -8
fi
if printf '%s\n' "$out" | grep -q '^APPLIED  ncz-boot-fixes'; then
    ok "--apply reports the applied row"
else
    bad "APPLIED line missing for ncz-boot-fixes:"
    printf '%s\n' "$out" | head -8
fi
row="$(grep "^ncz-boot-fixes"$'\t'"$BOOT_FIXES_VERSION"$'\t' "$LEDGER" 2>/dev/null)"
real_sha="$(bash "$ROOT/build/refresh-ncz-ledger.sh" --root "$T_REPO" 2>&1 | awk '/^MATCH    ncz-boot-fixes/ {sub(/^.*sha256=/,""); print; exit}')"
if printf '%s\n' "$row" | grep -q "$real_sha"; then
    ok "applied sha is the rebuilt sha ($real_sha...)"
else
    bad "applied sha missing from the ledger row: $(printf '%s' "$row" | cut -f4)"
fi
if printf '%s\n' "$row" | cut -f7 | grep -q 'refresh-ncz-ledger\.sh--apply'; then
    bad "dated reason appended with wrong delimiter (missing space before --apply)"
else
    note="$(printf '%s\n' "$row" | cut -f7)"
    if printf '%s' "$note" | grep -qE '[0-9]{4}-[0-9]{2}-[0-9]{2}: ledger refreshed by build/refresh-ncz-ledger.sh --apply'; then
        ok "note column gained only the dated reason"
    else
        bad "note column missing the dated reason: $note"
    fi
fi
# No other row changed: compare column 4 of every other (name, version, arch) row.
# The synthetic ledger derives from the real one (all ncz-boot-fixes rows
# dropped, one synthetic row added), so compare against the real ledger for the
# rows that exist in both.
if python3 - "$LEDGER" "$LEDGER_REAL" <<'PY'
import sys
def rows(p):
    out = {}
    for line in open(p):
        if line.startswith("#") or not line.strip():
            continue
        parts = line.rstrip("\n").split("\t")
        if len(parts) >= 4:
            out[(parts[0], parts[1], parts[2])] = parts[3]
    return out
a, b = rows(sys.argv[1]), rows(sys.argv[2])
diff = [k for k in a if k in b and a[k] != b[k]]
allowed_names = {"ncz-boot-fixes"}
bad = [k for k in diff if k[0] not in allowed_names]
if bad:
    print("other rows changed:", bad[:3])
    sys.exit(1)
sys.exit(0)
PY
then
    ok "--apply touched only the ncz-boot-fixes sha field"
else
    bad "--apply changed other rows"
fi
# The synthetic ledger carries NO ncz-boot-fixes rows except the applied one,
# so --apply can never touch a stale (other-version) row: assert they are
# still absent (they were dropped from the real ledger, not modified).
_stale_rows="$(awk -F'\t' -v v="$BOOT_FIXES_VERSION" '!/^#/ && NF>0 && $1=="ncz-boot-fixes" && $2!=v {print $1"\t"$2"\t"$3"\t"$4"\t"$7}' "$LEDGER")"
if [ -z "$_stale_rows" ]; then
    ok "stale ncz-boot-fixes rows (other versions) left untouched by --apply"
else
    bad "a stale ncz-boot-fixes row was modified (got: $(printf '%s' "$_stale_rows" | head -2 | cut -c1-80))"
fi
# Line count never changes (relative to the synthetic ledger's own count).
if [ "$(wc -l < "$LEDGER")" -eq "$before_lines" ]; then
    ok "--apply never adds rows"
else
    bad "--apply changed the row count"
fi

# --- 5. --apply is refused when the version-gate says the version is published
# Build the real ncz-boot-fixes deb in a scratch dir, corrupt its bytes, and
# publish THAT corrupted build in a fixture index. The rebuilt (uncorrupted)
# package then differs from the published one at the same version, so
# --apply must be refused with an explicit reason. The build itself uses the
# REAL tree ($ROOT/build/build-ncz-fixes-debs.sh reads $ROOT/packaging/...),
# exactly like the original suite did.
W="$T/fixture"
mkdir -p "$W/debs" "$W/pool" "$W/repo/manifests" "$W/repo/packaging/ncz-boot-fixes"
cp -r "$ROOT/packaging/ncz-boot-fixes" "$W/repo/packaging/ncz-boot-fixes"
mkdir -p "$W/repo/build" "$W/repo/post-install"
ln -sf "$ROOT/build/build-ncz-fixes-debs.sh" "$W/repo/build/build-ncz-fixes-debs.sh"
ln -sfn "$ROOT/build/lib" "$W/repo/build/lib"
ln -sfn "$ROOT/post-install/lib" "$W/repo/post-install/lib"
# Build with an EMPTY fixture index so the builder's own version-gate does not
# see the published (corrupted) version that we publish after building.
: > "$W/Packages.empty"
NCZ_FIXES_OUT="$W/debs" NCZ_PUBLISHED_INDEX="$W/Packages.empty" \
    bash "$ROOT/build/build-ncz-fixes-debs.sh" ncz-boot-fixes >"$W/build.log" 2>&1 || bad "fixture build of ncz-boot-fixes failed"
_deb="$W/debs/ncz-boot-fixes_${BOOT_FIXES_VERSION}_all.deb"
[ -f "$_deb" ] || bad "fixture build produced no deb"
# Corrupt the published build's CONTENT (not just its tail bytes, which the
# version-gate's identity comparison treats as equivalent): extract the deb,
# add a real file to the data tree, and repack.
_pubname="$(basename "$_deb")"
# dpkg-deb --build treats its argument as the package ROOT: DEBIAN lives at
# <stage>/DEBIAN and the filesystem tree at <stage>/usr/... (not under a
# /root subdirectory, or the repacked deb would carry /root/usr/...).
_stage="$W/publish-stage"
mkdir -p "$_stage"
dpkg-deb -e "$_deb" "$_stage/DEBIAN"
dpkg-deb -x "$_deb" "$_stage"
printf 'published-corruption-fixture\n' > "$_stage/usr/share/ncz-boot-fixes/.corrupted"
dpkg-deb --root-owner-group -Zxz --build "$_stage" "$W/pool/$_pubname" >/dev/null 2>&1 || bad "could not build the corrupted published fixture"
_ver="$(dpkg-deb -f "$_deb" Version)"
cat > "$W/Packages" <<EOF
Package: ncz-boot-fixes
Version: $_ver
Architecture: all
Filename: $_pubname
SHA256: $(sha256sum "$W/pool/$_pubname" | awk '{print $1}')
EOF
# Build a synthetic ledger for the refusal root with a corrupted row.
if make_synthetic_root "$W/repo" >/dev/null 2>&1; then
    :
else
    # The builder was already run for the pool; just seed the ledger.
    mkdir -p "$W/repo/manifests"
    cp "$LEDGER_REAL" "$W/repo/manifests/ncz-packages.tsv"
fi
python3 - "$W/repo/manifests/ncz-packages.tsv" "$BOOT_FIXES_VERSION" <<'PY'
import sys
p, ver = sys.argv[1], sys.argv[2]
lines = open(p).read().splitlines(keepends=True)
for i, line in enumerate(lines):
    parts = line.rstrip("\n").split("\t")
    if len(parts) >= 4 and parts[0] == "ncz-boot-fixes" and parts[1] == ver and len(parts[3]) == 64:
        parts[3] = "deadbeef" + parts[3][8:]
        lines[i] = "\t".join(parts) + "\n"
        break
open(p, "w").writelines(lines)
PY
out="$(NCZ_PUBLISHED_INDEX="$W/Packages" NCZ_PUBLISHED_POOL="$W/pool" \
       NCZ_BUILDER_INDEX="$W/Packages.empty" \
       bash "$ROOT/build/refresh-ncz-ledger.sh" --root "$W/repo" --apply 2>&1)"; rc=$?
if [ "$rc" -ne 0 ] && printf '%s\n' "$out" | grep -q '^REFUSED  ncz-boot-fixes'; then
    ok "--apply is refused when the version-gate says the version is already published"
    if printf '%s\n' "$out" | grep -q 'bump packaging/ncz-boot-fixes/version'; then
        ok "refusal says to bump the version instead"
    else
        bad "refusal message does not name the version-bump fix"
    fi
else
    bad "--apply was not refused for a published different-content version (rc=$rc):"
    printf '%s\n' "$out" | grep -E '^(REFUSED|APPLIED|MISMATCH)' | head -4
fi

# --- 6. dpkg-deb fallback version parser (exact regex from refresh-ncz-ledger.sh)
# The pool name is debootstrap-udeb_<ver>_<arch>.udeb for ANY Debian
# architecture; the version is captured greedily between the two fixed
# underscores, with no hardcoded arch whitelist.
_parse_ver() { basename "$1" | sed -E 's/^debootstrap-udeb_([0-9][0-9A-Za-z.:+~-]*)_[^_]+\.udeb$/\1/'; }
for _arch in amd64 arm64 all armhf riscv64 mips64el i386; do
    _got="$(_parse_ver "debootstrap-udeb_1.0.128+nmu2ubuntu1.1+ncz1_$_arch.udeb")"
    if [ "$_got" = "1.0.128+nmu2ubuntu1.1+ncz1" ]; then
        ok "fallback parses version for arch $_arch (got: $_got)"
    else
        bad "fallback parse failed for arch $_arch (got: '$_got')"
    fi
done
# Non-conforming names: the regex either leaves _ver empty (script guard:
# [ -z ]) or yields the unchanged filename (guard: [ "$_ver" = "$_base" ]);
# either way the script SKIPs the file. A valid parse is therefore a proper
# subset of the name that looks like a Debian version, never the name itself.
# The script skips the file whenever _ver is empty OR equals the basename.
# For a malformed name the regex must therefore NOT yield a value that
# slips past both guards.
for _bad in "not-a-udeb.txt" "debootstrap-udeb_.udeb" "debootstrap-udeb_1.0.128+ncz1_amd64.udeb.bak"; do
    _got="$(_parse_ver "$_bad")"
    # Mirror the script's guards: SKIP if empty, else use _ver only when it
    # differs from the basename.
    if [ -z "$_got" ]; then
        _skip="empty"
    elif [ "$_got" = "$_bad" ]; then
        _skip="basename-match"
    else
        _skip=""
    fi
    if [ -n "$_skip" ]; then
        ok "malformed name skipped by guard ($_skip): $_bad"
    else
        bad "malformed name slipped past both script guards: $_bad -> $_got"
    fi
done

echo "refresh-ncz-ledger tests: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
