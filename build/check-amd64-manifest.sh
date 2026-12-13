#!/bin/bash
# Fail-closed drift check: re-hash the staged amd64 pool debs for BOTH contract
# kernel lines (stable + next) against the sha256s recorded in
# manifests/ncz-packages.tsv (the hash authority; the tsv pins the artifacts)
# and assert build-level coherence across the pin files. CI / pre-image-build.
#
# Two-line staging (build/stage-amd64-kernel.sh): each line owns a pool directory
# assets/kernel/amd64-<line>/ holding exactly ONE linux-image-<KVER> and ONE
# linux-headers-<KVER> deb (named <package>_<PKGVERSION>_amd64.deb) plus the
# KVER/PKGVERSION sidecars. The debs are build-host-local (gitignored); a tree
# with nothing staged yet is BLOCKED (exit 2), never silently passed. Once any
# line is staged, BOTH lines must be complete or the check fails (exit 1).
#
# Test overrides: NCZ_AMD64_STAGE_ROOT (pool root), NCZ_AMD64_MANIFEST (ledger),
# NCZ_KERNEL_LINES_FILE (contract, via build/lib/kernel-lines.sh).
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
# shellcheck source=lib/kernel-lines.sh
source "$ROOT/build/lib/kernel-lines.sh"
# KERNEL-LINES is the single source: strict mode refuses a PENDING package pin.
NCZ_KL_STRICT=1
K_STABLE="$(ncz_kl_kver stable amd64)" || { echo "check-amd64-manifest: cannot resolve KVER_stable_amd64" >&2; exit 1; }
P_STABLE="$(ncz_kl_pkg stable amd64)" || { echo "check-amd64-manifest: cannot resolve PKG_stable_amd64 (PENDING?)" >&2; exit 1; }
K_NEXT="$(ncz_kl_kver next amd64)" || { echo "check-amd64-manifest: cannot resolve KVER_next_amd64" >&2; exit 1; }
P_NEXT="$(ncz_kl_pkg next amd64)" || { echo "check-amd64-manifest: cannot resolve PKG_next_amd64 (PENDING?)" >&2; exit 1; }
STAGE_ROOT="${NCZ_AMD64_STAGE_ROOT:-$ROOT/assets/kernel}"
LEDGER="${NCZ_AMD64_MANIFEST:-$ROOT/manifests/ncz-packages.tsv}"
python3 - "$ROOT" "$STAGE_ROOT" "$LEDGER" "$K_STABLE" "$P_STABLE" "$K_NEXT" "$P_NEXT" <<'PY'
import csv, glob, json, os, subprocess, sys
root, stage_root, ledger, k_stable, p_stable, k_next, p_next = sys.argv[1:8]
lines = {"stable": (k_stable, p_stable), "next": (k_next, p_next)}

m = json.load(open(os.path.join(root, "assets/kernel/amd64-stable-manifest.json")))
assert m["kver"] == k_stable, f"stable manifest kver {m['kver']} != KERNEL-LINES stable {k_stable}"
assert m["package_revision"] == p_stable, f"stable manifest package_revision {m['package_revision']} != KERNEL-LINES PKG_stable_amd64 {p_stable}"

pools = {}
for line, (kver, pkgv) in lines.items():
    d = os.path.join(stage_root, f"amd64-{line}")
    imgs = sorted(glob.glob(os.path.join(d, "linux-image-*.deb")))
    hdrs = sorted(glob.glob(os.path.join(d, "linux-headers-*.deb")))
    # pools[line] is a 5-tuple: (pool_dir, kver, pkgversion, image_debs, headers_debs).
    # The loops below unpack it as `for line, (d, kver, pkgv, imgs, hdrs)`.
    pools[line] = (d, kver, pkgv, imgs, hdrs)

if all(not imgs and not hdrs for (_, _, _, imgs, hdrs) in pools.values()) and not (m.get("artifacts") or {}):
    # Transitional-state rule: the debs are build-host-local (gitignored). With
    # nothing staged and no artifact hashes recorded, the build is not staged
    # yet -- BLOCKED, never a silent pass. Stage both lines before any image build.
    print(f"check-amd64-manifest: BLOCKED: neither amd64 kernel line is staged under {stage_root} "
          f"(stable {k_stable} {p_stable}, next {k_next} {p_next}) and the manifest records no deb sha256s.", file=sys.stderr)
    print("                    Run build/stage-amd64-kernel.sh (both lines) and record the hashes in "
          "manifests/ncz-packages.tsv before any image build.", file=sys.stderr)
    sys.exit(2)

for line, (d, kver, pkgv, imgs, hdrs) in pools.items():
    for sidecar, want in (("KVER", kver), ("PKGVERSION", pkgv)):
        f = os.path.join(d, sidecar)
        assert os.path.isfile(f), f"amd64-{line}: missing {sidecar} sidecar in {d} (run build/stage-amd64-kernel.sh)"
        got = open(f).read().strip()
        assert got == want, f"amd64-{line} {sidecar} file {got} != KERNEL-LINES {want}"
    assert len(imgs) == 1 and len(hdrs) == 1, \
        f"amd64-{line} pool must hold exactly 1 image + 1 headers deb (found {len(imgs)} / {len(hdrs)}) in {d}"
    want_img = os.path.join(d, f"linux-image-{kver}_{pkgv}_amd64.deb")
    want_hdr = os.path.join(d, f"linux-headers-{kver}_{pkgv}_amd64.deb")
    assert imgs[0] == want_img, f"amd64-{line} image deb {os.path.basename(imgs[0])} != pinned {os.path.basename(want_img)}"
    assert hdrs[0] == want_hdr, f"amd64-{line} headers deb {os.path.basename(hdrs[0])} != pinned {os.path.basename(want_hdr)}"

# The ledger keys rows by (name, version, arch): filter on all three so a
# same-name rebuild or the other arch can never leak its hash into the pin.
tsv = {}
with open(ledger) as f:
    for row in csv.reader(f, delimiter="\t"):
        if len(row) < 4 or row[2] != "amd64":
            continue
        for kver, pkgv in lines.values():
            if row[0] in (f"linux-image-{kver}", f"linux-headers-{kver}") and row[1] == pkgv:
                key = (row[0], row[1])
                if key in tsv:
                    assert tsv[key] == row[3], f"ledger disagrees with itself for {key[0]} {key[1]}"
                tsv[key] = row[3]
want_rows = {(f"linux-{kind}-{kver}", pkgv) for kver, pkgv in lines.values() for kind in ("image", "headers")}
assert set(tsv) == want_rows, f"tsv kernel rows incomplete: missing {sorted(want_rows - set(tsv))}"

for line, (d, kver, pkgv, imgs, hdrs) in pools.items():
    # Keys are built identically to the ledger parse above -- (package name,
    # version) with name = linux-{image,headers}-<KVER> -- and want_rows already
    # asserted all four are present. The explicit membership guard keeps a
    # stray/unpinned pool file from raising a bare KeyError: it fails with a
    # clear "not pinned in the ledger" message instead.
    for deb, key in ((imgs[0], (f"linux-image-{kver}", pkgv)), (hdrs[0], (f"linux-headers-{kver}", pkgv))):
        assert key in tsv, f"amd64-{line} pool deb {os.path.basename(deb)} is not pinned in the ledger ({key[0]} {key[1]} amd64)"
        got = subprocess.check_output(["sha256sum", deb]).decode().split()[0]
        assert got == tsv[key], f"sha256 drift for {deb}: tsv {tsv[key]} != pool {got}"

# Once the stable manifest records artifact hashes for the pinned debs they
# must agree with the ledger (the ledger stays the hash authority).
arts = m.get("artifacts") or {}
for (name, ver), sha in tsv.items():
    fn = f"{name}_{ver}_amd64.deb"
    if fn in arts:
        assert arts[fn].get("sha256") == sha, f"stable manifest artifact {fn} sha256 != ledger {sha}"

print("check-amd64-manifest: PASS (2 lines x 1 image + 1 headers, sha256s + version coherence)")
PY