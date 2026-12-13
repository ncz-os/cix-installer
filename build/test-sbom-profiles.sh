#!/usr/bin/env bash
# test-sbom-profiles.sh -- prove build/sbom-profiles.sh's SPDX rules.
#
# WHAT THIS PROVES.  The script has two halves and each half is driven with
# real data:
#
#   1. the VALIDATOR (build/sbom-profiles.sh validate) reads real SPDX 2.3
#      documents -- the small committed fixtures in
#      build/fixtures/sbom-profiles/ -- and decides correctly:
#        * a clean desktop/server pair PASSES;
#        * a server installed set that carries a DESKTOP-LAYER package FAILS
#          (this is the guard the brief names);
#        * a server installed set that carries a desktop-only package from the
#          committed desktop package list FAILS;
#        * an installed set that cannot be reconstructed from its base and
#          layer SBOMs FAILS;
#        * a document that is not SPDX 2.3 is REFUSED.
#
#   2. the GENERATOR (build/sbom-profiles.sh generate) is driven with a stub
#      syft and a stub unsquashfs, so the whole pipeline runs without a
#      network, without an image build and without syft installed:
#        * it produces one SPDX document for the base, one per profile layer
#          set and one installed set per profile;
#        * the installed set is the base plus precisely the selected layers;
#        * the store layout is <profile>-<arch>/{<date>,latest}.spdx.json with
#          mode 0600;
#        * a missing syft FAILS (fail-closed tool check).
#
# The generator half builds the installed set from the STUB's output, so the
# documents it validates are the documents it wrote: the rules are exercised
# end to end, not only against hand-made documents.
#
# Run: bash build/test-sbom-profiles.sh
# Exit 0 = every case passed; 1 = at least one failed.
set -uo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SCRIPT="$ROOT/build/sbom-profiles.sh"
FIXTURES="$ROOT/build/fixtures/sbom-profiles"
[ -r "$SCRIPT" ] || { echo "FATAL: cannot read $SCRIPT" >&2; exit 2; }
[ -r "$FIXTURES/base.spdx.json" ] || {
    echo "FATAL: the SPDX fixtures are missing ($FIXTURES)" >&2; exit 2; }

# The generator unpacks the layers with the real unsquashfs.
UNSQUASHFS="$(command -v unsquashfs || true)"
[ -n "$UNSQUASHFS" ] || { echo "FATAL: unsquashfs is not installed" >&2; exit 2; }

# Scratch lives in the git dir: never a tmpfs, never the tracked tree.
GITDIR="$(git -C "$ROOT" rev-parse --git-dir 2>/dev/null || echo "$ROOT/.git")"
case "$GITDIR" in /*) ;; *) GITDIR="$ROOT/$GITDIR" ;; esac
if [ ! -d "$GITDIR" ]; then
    GITDIR="${XDG_CACHE_HOME:-${HOME:-}/.cache}/ncz-sbom-profiles"
    mkdir -p "$GITDIR" || { echo "FATAL: cannot create $GITDIR" >&2; exit 2; }
fi
WORK="$(mktemp -d "$GITDIR/ncz-sbom-profiles.XXXXXX")"
cleanup() { chmod -R u+rwX "$WORK" 2>/dev/null || true; rm -rf "$WORK" 2>/dev/null || true; }
trap cleanup EXIT HUP INT TERM

PASS=0
FAIL=0
ok() { PASS=$((PASS + 1)); echo "ok $1"; }
bad() { FAIL=$((FAIL + 1)); echo "FAIL $1"; [ -n "${2:-}" ] && printf '%s\n' "$2" | sed 's/^/      /'; }

# A package list for the desktop profile.  It names one desktop package the
# layer set does NOT carry (greetd is in both; list-only-package is in the
# list only), so each of the two server rules can be exercised on its own.
DESKTOP_PKGS="$WORK/desktop.pkgs"
cat > "$DESKTOP_PKGS" <<'EOF'
# the desktop-only packages of the fixture profile
greetd
libgtk-4-1
ncz-singularity-desktop
list-only-package
EOF

# --------------------------------------------------------------------------
# helpers
# --------------------------------------------------------------------------

# spdx_packages <file> -> the installed (dpkg) packages as "name version arch"
spdx_packages() {
    python3 - "$1" <<'PY'
import json, sys, urllib.parse
doc = json.load(open(sys.argv[1]))
for pkg in doc.get("packages") or []:
    if "DPKG DB" not in (pkg.get("sourceInfo") or ""):
        continue
    arch = ""
    for ref in pkg.get("externalRefs") or []:
        if ref.get("referenceType") == "purl":
            q = urllib.parse.parse_qs(urllib.parse.urlparse(ref["referenceLocator"]).query)
            arch = q.get("arch", [""])[0]
    print(f"{pkg['name']} {pkg.get('versionInfo','')} {arch}")
PY
}

# compose_fixture <base> <layers> <out> -- the installed set of a profile,
# built exactly the way build/sbom-profiles.sh composes it.
compose_fixture() {
    python3 - "$1" "$2" "$3" <<'PY'
import json, sys
base = json.load(open(sys.argv[1]))
layers = json.load(open(sys.argv[2]))
out = sys.argv[3]
merged = {}
for doc in (base, layers):
    for pkg in doc.get("packages") or []:
        merged[pkg["name"]] = pkg
doc = {
    "spdxVersion": "SPDX-2.3",
    "dataLicense": "CC0-1.0",
    "SPDXID": "SPDXRef-DOCUMENT",
    "name": out,
    "documentNamespace": "https://ncz-os.invalid/spdx/" + out,
    "creationInfo": {"creators": ["Tool: fixture"], "created": "2026-11-28T00:00:00Z"},
    "packages": [merged[k] for k in sorted(merged)],
}
with open(out, "w", encoding="utf-8") as fh:
    json.dump(doc, fh, indent=1, sort_keys=True)
    fh.write("\n")
PY
}

# add_package <file> <name> [version] -- add one desktop package to a
# document.  The version defaults to 1.0-1; pass one to place the package
# at a specific version, which is what the identity rules need.
add_package() {
    python3 - "$1" "$2" "${3:-1.0-1}" <<'PY'
import json, sys
path, name, version = sys.argv[1], sys.argv[2], sys.argv[3]
doc = json.load(open(path))
doc["packages"].append({
    "name": name,
    "SPDXID": "SPDXRef-Package-deb-" + name,
    "versionInfo": version,
    "downloadLocation": "NOASSERTION",
    "filesAnalyzed": False,
    "sourceInfo": "acquired package info from DPKG DB: /var/lib/dpkg/status",
    "licenseConcluded": "NOASSERTION",
    "licenseDeclared": "NOASSERTION",
    "copyrightText": "NOASSERTION",
    "externalRefs": [{
        "referenceCategory": "PACKAGE-MANAGER",
        "referenceType": "purl",
        "referenceLocator": f"pkg:deb/ncz/{name}@{version}?arch=amd64&distro=ncz-26.10",
    }],
})
with open(path, "w", encoding="utf-8") as fh:
    json.dump(doc, fh, indent=1, sort_keys=True)
    fh.write("\n")
PY
}

validate() {
    bash "$SCRIPT" validate \
        --arch amd64 \
        --base-spdx "$FIXTURES/base.spdx.json" \
        --desktop-layers-spdx "$FIXTURES/desktop-layers.spdx.json" \
        --server-layers-spdx "$FIXTURES/server-layers.spdx.json" \
        --desktop-installed-spdx "$1" \
        --server-installed-spdx "$2" \
        --desktop-packages "$DESKTOP_PKGS" \
        --out-dir "$WORK/receipt" >"$WORK/validate.out" 2>&1
}

# --------------------------------------------------------------------------
# 1. the validator, driven with the committed fixtures
# --------------------------------------------------------------------------
V="$WORK/validate"
mkdir -p "$V"
compose_fixture "$FIXTURES/base.spdx.json" "$FIXTURES/desktop-layers.spdx.json" "$V/desktop.json"
compose_fixture "$FIXTURES/base.spdx.json" "$FIXTURES/server-layers.spdx.json" "$V/server.json"

if validate "$V/desktop.json" "$V/server.json"; then
    ok "a clean desktop/server installed set passes both rules"
else
    bad "a clean desktop/server installed set passes both rules" "$(cat "$WORK/validate.out")"
fi

# The guard the brief names: a server installed set that carries a desktop
# package must fail.
cp "$V/server.json" "$V/server-leaky.json"
add_package "$V/server-leaky.json" "ncz-singularity-desktop"
if validate "$V/desktop.json" "$V/server-leaky.json"; then
    bad "a server installed set carrying a desktop-layer package is refused" \
        "$(cat "$WORK/validate.out")"
else
    if grep -q "server-no-desktop-layer-packages" "$WORK/validate.out" \
       && grep -q "FAIL" "$WORK/validate.out"; then
        ok "a server installed set carrying a desktop-layer package is refused"
    else
        bad "the leak is reported as a desktop-layer package" "$(cat "$WORK/validate.out")"
    fi
fi

# A desktop-only package from the committed package list (one the layer set
# does not carry) must fail too.
cp "$V/server.json" "$V/server-seed-leak.json"
add_package "$V/server-seed-leak.json" "list-only-package"
if validate "$V/desktop.json" "$V/server-seed-leak.json"; then
    bad "a server installed set carrying a desktop-list package is refused" \
        "$(cat "$WORK/validate.out")"
else
    if grep -q "server-no-desktop-packages" "$WORK/validate.out"; then
        ok "a server installed set carrying a desktop-list package is refused"
    else
        bad "the leak is reported as a desktop package" "$(cat "$WORK/validate.out")"
    fi
fi

# Each rule must be load-bearing ON ITS OWN, not only through the other.
# The layer-set rule is isolated by leaking "layer-only-package": the
# desktop layer set carries it but the committed desktop package list does
# NOT name it, so only server-no-desktop-layer-packages can catch it.
# The leak is placed at the layer's OWN version, so the rule has to compare
# the full identity (name, version, architecture) to see it.
cp "$V/server.json" "$V/server-layer-only-leak.json"
add_package "$V/server-layer-only-leak.json" "layer-only-package" "0.1-1"
if validate "$V/desktop.json" "$V/server-layer-only-leak.json"; then
    bad "the desktop-layer rule fires on its own" "$(cat "$WORK/validate.out")"
else
    if grep -q "FAIL: server-no-desktop-layer-packages" "$WORK/validate.out" \
       && grep -q "PASS: server-no-desktop-packages" "$WORK/validate.out"; then
        ok "the desktop-layer rule fires on its own"
    else
        bad "the desktop-layer rule fires on its own" "$(cat "$WORK/validate.out")"
    fi
fi

# The desktop layer replaces a package the base also carries, at a version
# of its own.  The base provides that package NAME, so a name-only rule
# would call it "provided by the base" and let the desktop layer's version
# through.  The server must be refused for carrying it.
cp "$V/server.json" "$V/server-replaced-leak.json"
add_package "$V/server-replaced-leak.json" "shared-pkg" "2.0-1"
if validate "$V/desktop.json" "$V/server-replaced-leak.json"; then
    bad "a server set carrying the desktop layer's version of a shared package is refused" \
        "$(cat "$WORK/validate.out")"
else
    if grep -q "FAIL: server-no-desktop-layer-packages" "$WORK/validate.out"; then
        ok "a server set carrying the desktop layer's version of a shared package is refused"
    else
        bad "the shared-package leak is reported as a desktop-layer package" \
            "$(cat "$WORK/validate.out")"
    fi
fi

# A desktop-layer package the base does NOT provide, carried by the server
# at a version the desktop layer never carried.  Neither the base nor the
# server layer set provides that version, and the desktop layer's own
# version is not what the server carries, so only a comparison on the NAME
# catches it.
cp "$V/server.json" "$V/server-other-version-leak.json"
add_package "$V/server-other-version-leak.json" "layer-only-package" "9.9-9"
if validate "$V/desktop.json" "$V/server-other-version-leak.json"; then
    bad "a server set carrying a desktop package at another version is refused" \
        "$(cat "$WORK/validate.out")"
else
    if grep -q "FAIL: server-no-desktop-layer-packages" "$WORK/validate.out"; then
        ok "a server set carrying a desktop package at another version is refused"
    else
        bad "the other-version leak is reported as a desktop-layer package" \
            "$(cat "$WORK/validate.out")"
    fi
fi

# The same package at the BASE's version is not a desktop leak: the base
# provides it, so both profiles carry it legitimately.
cp "$V/server.json" "$V/server-shared-ok.json"
add_package "$V/server-shared-ok.json" "shared-pkg" "1.0-1"
if validate "$V/desktop.json" "$V/server-shared-ok.json"; then
    ok "a server set carrying the base's version of a shared package is accepted"
else
    bad "a server set carrying the base's version of a shared package is accepted" \
        "$(cat "$WORK/validate.out")"
fi

# The package-list rule is isolated the other way: "list-only-package" is
# named by the committed desktop package list but the desktop layer set
# does NOT carry it, so only server-no-desktop-packages can catch it.
cp "$V/server.json" "$V/server-list-only-leak.json"
add_package "$V/server-list-only-leak.json" "list-only-package"
if validate "$V/desktop.json" "$V/server-list-only-leak.json"; then
    bad "the desktop-package-list rule fires on its own" "$(cat "$WORK/validate.out")"
else
    if grep -q "FAIL: server-no-desktop-packages" "$WORK/validate.out" \
       && grep -q "PASS: server-no-desktop-layer-packages" "$WORK/validate.out"; then
        ok "the desktop-package-list rule fires on its own"
    else
        bad "the desktop-package-list rule fires on its own" "$(cat "$WORK/validate.out")"
    fi
fi

# An installed set that is not reconstructible from base + layers must fail.
cp "$V/desktop.json" "$V/desktop-extra.json"
add_package "$V/desktop-extra.json" "not-in-any-layer"
if validate "$V/desktop-extra.json" "$V/server.json"; then
    bad "an installed set with an extra package is refused" "$(cat "$WORK/validate.out")"
else
    if grep -q "desktop-installed-set-reconstructible" "$WORK/validate.out"; then
        ok "an installed set with an extra package is refused"
    else
        bad "the reconstruction check names the desktop set" "$(cat "$WORK/validate.out")"
    fi
fi

# A document that is not SPDX must be refused.
printf '{"bomFormat":"CycloneDX","specVersion":"1.5","components":[]}\n' > "$V/not-spdx.json"
out="$(bash "$SCRIPT" validate --arch amd64 \
        --base-spdx "$FIXTURES/base.spdx.json" \
        --desktop-layers-spdx "$FIXTURES/desktop-layers.spdx.json" \
        --server-layers-spdx "$FIXTURES/server-layers.spdx.json" \
        --desktop-installed-spdx "$V/desktop.json" \
        --server-installed-spdx "$V/not-spdx.json" \
        --desktop-packages "$DESKTOP_PKGS" 2>&1)"
rc=$?
if [ "$rc" -ne 0 ] && printf '%s' "$out" | grep -q "SPDX 2.3"; then
    ok "a document that is not SPDX 2.3 is refused"
else
    bad "a document that is not SPDX 2.3 is refused" "$out"
fi

# The receipt records the verdict and the documents it read.
#
# The receipt must name EXACTLY the rules the validator checks -- no more
# and no fewer.  A subset test would let a rule silently stop being
# recorded and still pass, which is how a guard goes missing without
# anyone noticing.
if [ -f "$WORK/receipt/sbom-profiles.receipt.json" ]; then
    if python3 -c '
import json, sys
d = json.load(open(sys.argv[1]))
ids = {c["id"] for c in d["checks"]}
need = {"server-no-desktop-layer-packages", "server-no-desktop-packages",
        "desktop-installed-set-reconstructible", "server-installed-set-reconstructible"}
# Every rule the validator checks must be recorded, and nothing else:
# a rule that stops being recorded is a guard that has gone missing.
sys.exit(0 if ids == need and d["schema"] == "ncz-sbom-profiles/v1" else 1)
' "$WORK/receipt/sbom-profiles.receipt.json"; then
        ok "the receipt names every rule it checked"
    else
        bad "the receipt names every rule it checked" \
            "$(cat "$WORK/receipt/sbom-profiles.receipt.json" 2>/dev/null)"
    fi
else
    bad "the receipt is written"
fi

# --------------------------------------------------------------------------
# 2. the generator, driven with a stub syft and a stub unsquashfs
# --------------------------------------------------------------------------
G="$WORK/generate"
mkdir -p "$G/tools" "$G/layers"

# The stub syft reads the tree it is pointed at and writes an SPDX document
# for the packages it finds in a fixture index. The index maps a file the
# stub drops into the tree to the package it stands for.
cat > "$G/tools/syft" <<EOF
#!/usr/bin/env python3
"""Stub syft: emit an SPDX document for the tree it was pointed at."""
import json, os, sys

open("$G/syft.argv", "a").write(" ".join(sys.argv[1:]) + "\n")

out = None
target = None
for arg in sys.argv[1:]:
    if arg.startswith("spdx-json="):
        out = arg.split("=", 1)[1]
    elif arg.startswith("dir:"):
        target = arg[4:]
if not out or not target:
    sys.exit("stub syft: bad arguments")
index = json.load(open("$G/index.json"))
packages = []
for entry in index:
    marker = os.path.join(target, entry["marker"])
    if not os.path.exists(marker):
        continue
    packages.append({
        "name": entry["name"],
        "SPDXID": "SPDXRef-Package-deb-%s" % entry["name"],
        "versionInfo": entry["version"],
        "downloadLocation": "NOASSERTION",
        "filesAnalyzed": False,
        "sourceInfo": "acquired package info from DPKG DB: /var/lib/dpkg/status",
        "licenseConcluded": "NOASSERTION",
        "licenseDeclared": "NOASSERTION",
        "copyrightText": "NOASSERTION",
        "externalRefs": [{
            "referenceCategory": "PACKAGE-MANAGER",
            "referenceType": "purl",
            "referenceLocator": "pkg:deb/ncz/%s@%s?arch=amd64&distro=ncz-26.10"
                                % (entry["name"], entry["version"]),
        }],
    })
doc = {
    "spdxVersion": "SPDX-2.3",
    "dataLicense": "CC0-1.0",
    "SPDXID": "SPDXRef-DOCUMENT",
    "name": target,
    "documentNamespace": "https://ncz-os.invalid/spdx/" + target,
    "creationInfo": {"creators": ["Tool: stub-syft"], "created": "2026-11-28T00:00:00Z"},
    "packages": packages,
}
with open(out, "w", encoding="utf-8") as fh:
    json.dump(doc, fh, indent=1, sort_keys=True)
    fh.write("\n")
EOF
chmod +x "$G/tools/syft"

# The stub unsquashfs is not used: the fixture layers are REAL squashfs
# images (mksquashfs), so the unpack step in the generator is exercised
# against the same tool the build uses.  mksquashfs is part of
# squashfs-tools, the same package that provides unsquashfs; when it is
# absent the test falls back to the real unsquashfs on a tar-shaped layer is
# NOT acceptable, so the case is skipped with a printed reason.
HAVE_MKSQUASHFS=0
command -v mksquashfs >/dev/null 2>&1 && HAVE_MKSQUASHFS=1

# The fixture layers: each carries one marker file per package it adds.
mkdir -p "$G/stage/base" "$G/stage/desktop" "$G/stage/server"
for p in base-files base-utils libc6; do : > "$G/stage/base/$p.marker"; done
for p in ncz-singularity-desktop greetd libgtk-4-1; do : > "$G/stage/desktop/$p.marker"; done
for p in ncz-console-saver systemd-container; do : > "$G/stage/server/$p.marker"; done
if [ "$HAVE_MKSQUASHFS" = 1 ]; then
    mksquashfs "$G/stage/base" "$G/layers/base.squashfs" -noappend -no-progress \
        >/dev/null 2>&1 || { echo "FATAL: cannot build the fixture squashfs" >&2; exit 2; }
    mksquashfs "$G/stage/desktop" "$G/layers/desktop.squashfs" -noappend -no-progress \
        >/dev/null 2>&1 || { echo "FATAL: cannot build the fixture squashfs" >&2; exit 2; }
    tar -czf "$G/layers/ncz-assets-amd64.tar.gz" -C "$G/stage/server" .
else
    echo "skip: mksquashfs is not installed; the generator half needs it"
    printf '%s passed, %s failed (the generator half was skipped)\n' "$PASS" "$FAIL"
    [ "$FAIL" -eq 0 ]
    exit $?
fi

cat > "$G/index.json" <<'EOF'
[
 {"marker": "base-files.marker", "name": "base-files", "version": "1.0-1"},
 {"marker": "base-utils.marker", "name": "base-utils", "version": "2.3-1"},
 {"marker": "libc6.marker", "name": "libc6", "version": "2.41-1"},
 {"marker": "ncz-singularity-desktop.marker", "name": "ncz-singularity-desktop", "version": "1.2-3"},
 {"marker": "greetd.marker", "name": "greetd", "version": "1.4-2"},
 {"marker": "libgtk-4-1.marker", "name": "libgtk-4-1", "version": "4.20-1"},
 {"marker": "ncz-console-saver.marker", "name": "ncz-console-saver", "version": "0.8.18-1"},
 {"marker": "systemd-container.marker", "name": "systemd-container", "version": "257.5-1"}
]
EOF

STORE="$G/store"
OUT="$G/out"
mkdir -p "$OUT"

gen() {
    NCZ_SYFT="$G/tools/syft" \
    NCZ_UNSQUASHFS="$UNSQUASHFS" \
    NCZ_SBOM_WORK_DIR="$G/work" \
    bash "$SCRIPT" generate \
        --arch amd64 \
        --base "$G/layers/base.squashfs" \
        --desktop-layer "$G/layers/desktop.squashfs" \
        --server-asset "$G/layers/ncz-assets-amd64.tar.gz" \
        --out-dir "$OUT" \
        --store "$STORE" \
        --date 20261128 \
        >"$G/generate.out" 2>&1
}

if gen; then
    ok "the generator runs with a stub syft and a stub unsquashfs"
    # Every scan must carry the same pnpm-lockfile exclusion as build/sbom-gate.sh, or Debian's shipped lockfiles are
    # reported as installed dev-tool packages (11-29 converged amd64 run: 17 false High/Critical findings).
    if [ -s "$G/syft.argv" ] \
       && ! grep -F -v -- "--exclude ./usr/share/nodejs/**/pnpm-lock.yaml" "$G/syft.argv" | grep -q .; then
        ok "every syft scan excludes the Debian pnpm lockfiles like sbom-gate.sh"
    else
        bad "every syft scan excludes the Debian pnpm lockfiles like sbom-gate.sh" "$(cat "$G/syft.argv" 2>/dev/null)"
    fi
else
    bad "the generator runs with a stub syft and a stub unsquashfs" "$(cat "$G/generate.out")"
fi

for f in base.spdx.json desktop-layers.spdx.json server-layers.spdx.json \
         installed-desktop-amd64.spdx.json installed-server-amd64.spdx.json; do
    if [ -s "$OUT/$f" ]; then
        ok "the generator wrote $f"
    else
        bad "the generator wrote $f" "$(cat "$G/generate.out")"
    fi
done

# Every document is SPDX 2.3 and nothing else.
if python3 - "$OUT" <<'PY'
import glob, json, os, sys
bad = []
for path in sorted(glob.glob(os.path.join(sys.argv[1], "*.spdx.json"))):
    doc = json.load(open(path))
    if doc.get("spdxVersion") != "SPDX-2.3":
        bad.append(f"{path}: spdxVersion={doc.get('spdxVersion')!r}")
    if "bomFormat" in doc:
        bad.append(f"{path}: carries a bomFormat field (not SPDX)")
sys.exit(1 if bad else 0)
PY
then
    ok "every document the generator wrote is SPDX 2.3"
else
    bad "every document the generator wrote is SPDX 2.3"
fi

# The installed set is the base plus precisely the selected layers.
desktop_pkgs="$(spdx_packages "$OUT/installed-desktop-amd64.spdx.json" | sort)"
want_desktop="$(printf '%s\n' \
    "base-files 1.0-1 amd64" "base-utils 2.3-1 amd64" "greetd 1.4-2 amd64" \
    "libc6 2.41-1 amd64" "libgtk-4-1 4.20-1 amd64" \
    "ncz-singularity-desktop 1.2-3 amd64" | sort)"
if [ "$desktop_pkgs" = "$want_desktop" ]; then
    ok "the desktop installed set is the base plus precisely the desktop layer"
else
    bad "the desktop installed set is the base plus precisely the desktop layer" \
        "got: $desktop_pkgs"
fi

server_pkgs="$(spdx_packages "$OUT/installed-server-amd64.spdx.json" | sort)"
want_server="$(printf '%s\n' \
    "base-files 1.0-1 amd64" "base-utils 2.3-1 amd64" "libc6 2.41-1 amd64" \
    "ncz-console-saver 0.8.18-1 amd64" "systemd-container 257.5-1 amd64" | sort)"
if [ "$server_pkgs" = "$want_server" ]; then
    ok "the server installed set is the base plus precisely the server layer"
else
    bad "the server installed set is the base plus precisely the server layer" \
        "got: $server_pkgs"
fi

# The server installed set carries no desktop package.
if printf '%s\n' "$server_pkgs" | grep -qE '^(greetd|libgtk-4-1|ncz-singularity-desktop) '; then
    bad "the server installed set carries no desktop package"
else
    ok "the server installed set carries no desktop package"
fi

# The store layout and mode.
for profile in desktop server; do
    dir="$STORE/$profile-amd64"
    for f in 20261128.spdx.json latest.spdx.json; do
        if [ -f "$dir/$f" ]; then
            mode="$(stat -c '%a' "$dir/$f")"
            if [ "$mode" = "600" ]; then
                ok "the store wrote $profile-amd64/$f with mode 0600"
            else
                bad "the store wrote $profile-amd64/$f with mode 0600" "mode=$mode"
            fi
        else
            bad "the store wrote $profile-amd64/$f"
        fi
    done
done

# The dated and the latest document are the same bytes.
if cmp -s "$STORE/desktop-amd64/20261128.spdx.json" "$STORE/desktop-amd64/latest.spdx.json"; then
    ok "the dated and the latest stored document are the same bytes"
else
    bad "the dated and the latest stored document are the same bytes"
fi

# The generator's own receipt and result file.
if [ -s "$OUT/sbom-profiles.receipt.json" ] && grep -q "^result=PASS" "$OUT/sbom-profiles.result"; then
    ok "the generator wrote its receipt and result file"
else
    bad "the generator wrote its receipt and result file" "$(cat "$G/generate.out")"
fi

# A missing syft must fail closed.
if NCZ_SYFT="$G/tools/missing" NCZ_UNSQUASHFS="$UNSQUASHFS" \
   NCZ_SBOM_WORK_DIR="$G/work2" \
   bash "$SCRIPT" generate --arch amd64 --base "$G/layers/base.squashfs" \
       --desktop-layer "$G/layers/desktop.squashfs" --out-dir "$G/out2" \
       >"$G/nosyft.out" 2>&1; then
    bad "a missing syft fails closed"
else
    if grep -q "syft is missing" "$G/nosyft.out"; then
        ok "a missing syft fails closed"
    else
        bad "a missing syft fails closed" "$(cat "$G/nosyft.out")"
    fi
fi

# A store that is not mounted must not be written to: the documents stay in
# the output directory and the run still passes.
if NCZ_SYFT="$G/tools/syft" NCZ_UNSQUASHFS="$UNSQUASHFS" \
   NCZ_SBOM_WORK_DIR="$G/work3" NCZ_SBOM_STORE="" \
   bash "$SCRIPT" generate --arch amd64 --base "$G/layers/base.squashfs" \
       --desktop-layer "$G/layers/desktop.squashfs" --out-dir "$G/out3" \
       >"$G/nostore.out" 2>&1; then
    if [ -s "$G/out3/installed-desktop-amd64.spdx.json" ]; then
        ok "an unmounted store leaves the documents in the output directory"
    else
        bad "an unmounted store leaves the documents in the output directory" \
            "$(cat "$G/nostore.out")"
    fi
else
    bad "an unmounted store leaves the documents in the output directory" \
        "$(cat "$G/nostore.out")"
fi

# --------------------------------------------------------------------------
# 3. the merged layer set lets a LATER layer replace an earlier one
# --------------------------------------------------------------------------
# The parts of a layer set are the layers of one profile, in the order the
# profile installs them.  A layer replaces the entry of the layer before it
# for a package NAME, the same rule compose() applies between the base and
# the layers.
#
# Merging by identity instead would keep BOTH versions of the package, and
# the layer set would then disagree with the installed set the same layers
# compose to.
M="$WORK/merge"
mkdir -p "$M"
python3 - "$M" <<'PY'
import json, os, sys
out = sys.argv[1]

def pkg(name, version):
    return {
        "name": name,
        "SPDXID": "SPDXRef-Package-deb-" + name,
        "versionInfo": version,
        "downloadLocation": "NOASSERTION",
        "filesAnalyzed": False,
        "sourceInfo": "acquired package info from DPKG DB: /var/lib/dpkg/status",
        "licenseConcluded": "NOASSERTION",
        "licenseDeclared": "NOASSERTION",
        "copyrightText": "NOASSERTION",
        "externalRefs": [{
            "referenceCategory": "PACKAGE-MANAGER",
            "referenceType": "purl",
            "referenceLocator":
                f"pkg:deb/ncz/{name}@{version}?arch=amd64&distro=ncz-26.10",
        }],
    }

def doc(name, packages):
    return {
        "spdxVersion": "SPDX-2.3",
        "dataLicense": "CC0-1.0",
        "SPDXID": "SPDXRef-DOCUMENT",
        "name": name,
        "documentNamespace": "https://ncz-os.invalid/spdx/" + name,
        "creationInfo": {"creators": ["Tool: fixture"],
                         "created": "2026-11-28T00:00:00Z"},
        "packages": packages,
    }

# The first layer carries shared-pkg at 1.0-1; the second carries the same
# package at 2.0-1.  The merged set must carry ONE shared-pkg, at 2.0-1.
first = doc("layer-1", [
    pkg("layer-only-a", "1.0-1"),
    pkg("shared-pkg", "1.0-1"),
])
second = doc("layer-2", [
    pkg("layer-only-b", "2.0-1"),
    pkg("shared-pkg", "2.0-1"),
])
for fname, obj in (("part-1.spdx.json", first), ("part-2.spdx.json", second)):
    with open(os.path.join(out, fname), "w", encoding="utf-8") as fh:
        json.dump(obj, fh, indent=1, sort_keys=True)
        fh.write("\n")
PY

if bash "$SCRIPT" merge \
       --part "$M/part-1.spdx.json" --part "$M/part-2.spdx.json" \
       --label ncz-os-desktop-layers-amd64 --out "$M/merged.spdx.json" \
       >"$M/merge.out" 2>&1; then
    if python3 - "$M/merged.spdx.json" <<'PY'
import json, sys
doc = json.load(open(sys.argv[1]))
pkgs = [(p["name"], p.get("versionInfo")) for p in doc["packages"]]
names = [n for n, _v in pkgs]
if names.count("shared-pkg") != 1:
    sys.exit(f"shared-pkg appears {names.count('shared-pkg')} time(s): {pkgs}")
version = dict(pkgs)["shared-pkg"]
if version != "2.0-1":
    sys.exit(f"shared-pkg is at {version!r}, expected the later layer's 2.0-1")
# A package only one layer carries is kept.
for want in ("layer-only-a", "layer-only-b"):
    if want not in names:
        sys.exit(f"{want} is missing from the merged set: {pkgs}")
sys.exit(0)
PY
    then
        ok "the merged layer set lets a later layer replace an earlier one"
    else
        bad "the merged layer set lets a later layer replace an earlier one" \
            "$(cat "$M/merge.out")"
    fi
else
    bad "the merged layer set lets a later layer replace an earlier one" \
        "$(cat "$M/merge.out")"
fi

# --------------------------------------------------------------------------
# 4. the composed installed set carries the LAYER's metadata, not the base's
# --------------------------------------------------------------------------
# A layer that replaces a package the base also carries installs the LAYER's
# version of it, so the composed document must carry the layer's metadata
# for that package.  Composing from the base's metadata would report a
# version that is not the one on the installed system.
#
# The base and the layer give the same package a different version and a
# different license, so the composed document can only be right if the
# layer's record wins.
C="$WORK/compose"
mkdir -p "$C"
python3 - "$C" <<'PY'
import json, os, sys
out = sys.argv[1]

def pkg(name, version, license_):
    return {
        "name": name,
        "SPDXID": "SPDXRef-Package-deb-" + name,
        "versionInfo": version,
        "downloadLocation": "NOASSERTION",
        "filesAnalyzed": False,
        "sourceInfo": "acquired package info from DPKG DB: /var/lib/dpkg/status",
        "licenseConcluded": license_,
        "licenseDeclared": license_,
        "copyrightText": "NOASSERTION",
        "externalRefs": [{
            "referenceCategory": "PACKAGE-MANAGER",
            "referenceType": "purl",
            "referenceLocator":
                f"pkg:deb/ncz/{name}@{version}?arch=amd64&distro=ncz-26.10",
        }],
    }

def doc(name, packages):
    return {
        "spdxVersion": "SPDX-2.3",
        "dataLicense": "CC0-1.0",
        "SPDXID": "SPDXRef-DOCUMENT",
        "name": name,
        "documentNamespace": "https://ncz-os.invalid/spdx/" + name,
        "creationInfo": {"creators": ["Tool: fixture"],
                         "created": "2026-11-28T00:00:00Z"},
        "packages": packages,
    }

base = doc("base", [
    pkg("base-files", "1.0-1", "LicenseRef-base"),
    # The base and the layer carry the SAME package at the SAME version --
    # a layer that repackages a base package -- but with different
    # metadata.  The identity is the same, so the base's record matches
    # too, and only the precedence order decides whose metadata wins.
    pkg("shared-pkg", "1.0-1", "LicenseRef-base-only"),
])
layer = doc("layer", [
    pkg("shared-pkg", "1.0-1", "LicenseRef-layer-only"),
])
for fname, obj in (("base.spdx.json", base), ("layer.spdx.json", layer)):
    with open(os.path.join(out, fname), "w", encoding="utf-8") as fh:
        json.dump(obj, fh, indent=1, sort_keys=True)
        fh.write("\n")
PY

if bash "$SCRIPT" compose \
       --base "$C/base.spdx.json" --layer "$C/layer.spdx.json" \
       --label installed-amd64 --out "$C/installed.spdx.json" \
       >"$C/compose.out" 2>&1; then
    if python3 - "$C/installed.spdx.json" <<'PY'
import json, sys
doc = json.load(open(sys.argv[1]))
pkgs = {p["name"]: p for p in doc["packages"]}
shared = pkgs.get("shared-pkg")
if shared is None:
    sys.exit("shared-pkg is missing from the composed document")
# The LAYER's metadata must be the one recorded.
if shared.get("licenseDeclared") != "LicenseRef-layer-only":
    sys.exit(f"license is {shared.get('licenseDeclared')!r}, expected the layer's")
# A package only the base has keeps the base's metadata.
if pkgs["base-files"].get("licenseDeclared") != "LicenseRef-base":
    sys.exit("base-files lost the base's metadata")
sys.exit(0)
PY
    then
        ok "the composed installed set carries the layer's metadata for a replaced package"
    else
        bad "the composed installed set carries the layer's metadata for a replaced package" \
            "$(cat "$C/compose.out")"
    fi
else
    bad "the composed installed set carries the layer's metadata for a replaced package" \
        "$(cat "$C/compose.out")"
fi

# --------------------------------------------------------------------------
# 4. the generator scans the right directory level for a wrapped archive
# --------------------------------------------------------------------------
# A layer archive may wrap its content in a single top-level directory.  The
# generator has to scan the same packages either way: the set of packages
# must not depend on how the archive happened to be laid out.
W="$WORK/wrapped"
mkdir -p "$W/stage/wrapped/layer1" "$W/stage/flat" "$W/stage/base" "$W/tools"
for p in base-files base-utils libc6; do
    : > "$W/stage/wrapped/layer1/$p.marker"
    : > "$W/stage/flat/$p.marker"
    : > "$W/stage/base/$p.marker"
done
# A WRAPPED archive: everything under one top-level directory.
tar -czf "$W/layers-wrapped.tar.gz" -C "$W/stage/wrapped" layer1
# A FLAT archive: the same members at the top level.
tar -czf "$W/layers-flat.tar.gz" -C "$W/stage/flat" .
# A MULTI-ENTRY archive: several top-level members, the way the assets
# bundle carries the base image next to the rescue, firmware, kernel and
# branding directories.  There is no single wrapper to descend into, so
# the extraction directory itself is the scan root.
mkdir -p "$W/stage/multi/rescue" "$W/stage/multi/firmware"
: > "$W/stage/multi/base.squashfs.marker"
: > "$W/stage/multi/rescue/rescue-pkg.marker"
: > "$W/stage/multi/firmware/firmware-pkg.marker"
tar -czf "$W/layers-multi.tar.gz" -C "$W/stage/multi" base.squashfs.marker \
    rescue firmware
if [ "$HAVE_MKSQUASHFS" = 1 ]; then
    mksquashfs "$W/stage/base" "$W/base.squashfs" -noappend -no-progress \
        >/dev/null 2>&1 || { echo "FATAL: cannot build the fixture squashfs" >&2; exit 2; }
else
    tar -czf "$W/base.squashfs" -C "$W/stage/base" .
fi

# The stub syft reports the packages it finds by the MARKER FILES it sees.
# It records each marker's path RELATIVE to the directory it was pointed
# at, so the document shows which directory level was scanned: an archive
# that wraps its content in a top-level directory must not push that
# directory name into every path in the document.
cat > "$W/tools/syft" <<EOF
#!/usr/bin/env python3
"""Stub syft: report a package for every marker file under the tree."""
import json, os, sys

out = None
target = None
for arg in sys.argv[1:]:
    if arg.startswith("spdx-json="):
        out = arg.split("=", 1)[1]
    elif arg.startswith("dir:"):
        target = arg[4:]
if not out or not target:
    sys.exit("stub syft: bad arguments")
packages = []
for root, _dirs, files in os.walk(target):
    for name in files:
        if not name.endswith(".marker"):
            continue
        pkg = name[: -len(".marker")]
        rel = os.path.relpath(os.path.join(root, name), target)
        packages.append({
            "name": pkg,
            "SPDXID": "SPDXRef-Package-deb-" + pkg,
            "versionInfo": "1.0-1",
            "downloadLocation": "NOASSERTION",
            "filesAnalyzed": False,
            "sourceInfo": "acquired package info from DPKG DB: /var/lib/dpkg/status",
            "licenseConcluded": "NOASSERTION",
            "licenseDeclared": "NOASSERTION",
            "copyrightText": "NOASSERTION",
            "comment": rel,
            "externalRefs": [{
                "referenceCategory": "PACKAGE-MANAGER",
                "referenceType": "purl",
                "referenceLocator":
                    f"pkg:deb/ncz/{pkg}@1.0-1?arch=amd64&distro=ncz-26.10",
            }],
        })
doc = {
    "spdxVersion": "SPDX-2.3",
    "dataLicense": "CC0-1.0",
    "SPDXID": "SPDXRef-DOCUMENT",
    "name": target,
    "documentNamespace": "https://ncz-os.invalid/spdx/" + target,
    "creationInfo": {"creators": ["Tool: stub-syft"],
                     "created": "2026-11-28T00:00:00Z"},
    "packages": packages,
}
with open(out, "w", encoding="utf-8") as fh:
    json.dump(doc, fh, indent=1, sort_keys=True)
    fh.write("\n")
EOF
chmod +x "$W/tools/syft"

scan_layer_packages() {
    # scan_layer_packages <archive> <out-dir>
    # The archive is used as the desktop LAYER: the base is a squashfs, so
    # the archive is unpacked by the tar path and its layout is what the
    # scan level depends on.  Each package is reported as "name path", so
    # the path shows which directory level was scanned.
    NCZ_SYFT="$W/tools/syft" NCZ_UNSQUASHFS="$UNSQUASHFS" \
    NCZ_SBOM_WORK_DIR="$W/work-$2" \
    bash "$SCRIPT" generate --arch amd64 --base "$W/base.squashfs" \
        --desktop-layer "$1" --out-dir "$W/$2" --no-store \
        >"$W/$2.out" 2>&1 || return 1
    python3 - "$W/$2/desktop-layers.spdx.json" <<'PY'
import json, sys
doc = json.load(open(sys.argv[1]))
print(",".join(sorted(
    f"{p['name']} {p.get('comment', '')}" for p in doc.get("packages") or [])))
PY
}

wrapped_pkgs="$(scan_layer_packages "$W/layers-wrapped.tar.gz" wrapped || echo "ERROR")"
flat_pkgs="$(scan_layer_packages "$W/layers-flat.tar.gz" flat || echo "ERROR")"
# Both archives carry the same members, so they must yield the same
# packages AT THE SAME PATHS: the wrapping directory is an artefact of how
# the archive was packed, not part of the layer.
want="base-files base-files.marker,base-utils base-utils.marker,libc6 libc6.marker"
if [ "$wrapped_pkgs" = "$want" ] && [ "$flat_pkgs" = "$want" ]; then
    ok "a wrapped archive and a flat archive yield the same package set"
else
    bad "a wrapped archive and a flat archive yield the same package set" \
        "wrapped=$wrapped_pkgs flat=$flat_pkgs $(cat "$W/wrapped.out" 2>/dev/null)"
fi

# An archive with SEVERAL top-level members has no single wrapper, so the
# extraction directory is the scan root and every member is found.
multi_pkgs="$(scan_layer_packages "$W/layers-multi.tar.gz" multi || echo "ERROR")"
if [ "$multi_pkgs" = "base.squashfs base.squashfs.marker,firmware-pkg firmware/firmware-pkg.marker,rescue-pkg rescue/rescue-pkg.marker" ]; then
    ok "an archive with several top-level members yields every member"
else
    bad "an archive with several top-level members yields every member" \
        "multi=$multi_pkgs $(cat "$W/multi.out" 2>/dev/null)"
fi

# An archive whose members sit under a chain of single directories must not
# be descended without end: the descent is bounded, so the scan root stops
# at a level where the members are still found.  The chain here is three
# deep (a/b/c), so the scan root is "c" and the marker sits at its top.
mkdir -p "$W/stage/deep/a/b/c"
: > "$W/stage/deep/a/b/c/deep.marker"
tar -czf "$W/layers-deep.tar.gz" -C "$W/stage/deep" a
deep_pkgs="$(scan_layer_packages "$W/layers-deep.tar.gz" deep || echo "ERROR")"
if [ "$deep_pkgs" = "deep deep.marker" ]; then
    ok "a chain of single directories is descended a bounded number of times"
else
    bad "a chain of single directories is descended a bounded number of times" \
        "deep=$deep_pkgs $(cat "$W/deep.out" 2>/dev/null)"
fi

# A chain DEEPER than the bound is NOT descended to its end: the descent
# stops at the bound, so the scan root keeps the members of the level it
# stopped at.  An unbounded descent would walk past the bound and find the
# marker at the bottom, which is a different scan root and a different
# package set.
mkdir -p "$W/stage/deeper"
_deep="$W/stage/deeper"
for _i in 1 2 3 4 5 6 7 8 9; do _deep="$_deep/d$_i"; done
mkdir -p "$_deep"
: > "$_deep/deep.marker"
tar -czf "$W/layers-deeper.tar.gz" -C "$W/stage/deeper" d1
deeper_pkgs="$(scan_layer_packages "$W/layers-deeper.tar.gz" deeper || echo "ERROR")"
if [ "$deeper_pkgs" = "deep d9/deep.marker" ]; then
    ok "a chain deeper than the bound is not descended to its end"
else
    bad "a chain deeper than the bound is not descended to its end" \
        "deeper=$deeper_pkgs $(cat "$W/deeper.out" 2>/dev/null)"
fi

# --------------------------------------------------------------------------
# 5. a flag without a value is a usage error, not a crash
# --------------------------------------------------------------------------
FLAGS_BEFORE="$FAIL"
for flag in --arch --base --out-dir --profiles --store --date \
            --desktop-layer --server-asset --server-pool --base-spdx \
            --desktop-layers-spdx --server-layers-spdx \
            --desktop-installed-spdx --server-installed-spdx \
            --desktop-packages; do
    if bash "$SCRIPT" generate "$flag" >"$WORK/flag.out" 2>&1; then
        bad "the flag $flag without a value is refused" "$(cat "$WORK/flag.out")"
        break
    fi
    if ! grep -q "needs a value" "$WORK/flag.out"; then
        bad "the flag $flag without a value is refused" "$(cat "$WORK/flag.out")"
        break
    fi
done
if [ "$FAIL" -eq "$FLAGS_BEFORE" ]; then
    ok "a flag without a value is refused"
fi

# The python-level parsers are checked the same way.  Every flag the
# embedded helper takes is checked, so a flag that lost its bounds check in
# one parser cannot hide behind another parser's check.
#
# compose reaches the embedded helper's own parser directly; validate
# reaches it through the shell's flag names, which are different.
for flag in --base --layer --label --out; do
    if bash "$SCRIPT" compose "$flag" >"$WORK/flag2.out" 2>&1; then
        bad "the helper flag $flag without a value is refused" \
            "$(cat "$WORK/flag2.out")"
        break
    fi
    if ! grep -q "needs a value" "$WORK/flag2.out"; then
        bad "the helper flag $flag without a value is refused" \
            "$(cat "$WORK/flag2.out")"
        break
    fi
done
if [ "$FAIL" -eq "$FLAGS_BEFORE" ]; then
    ok "a flag without a value is refused by the helper"
fi

# The validator's own flags are checked through the shell.
for flag in --base-spdx --desktop-layers-spdx --server-layers-spdx \
            --desktop-installed-spdx --server-installed-spdx \
            --desktop-packages --out-dir; do
    if bash "$SCRIPT" validate --arch amd64 "$flag" >"$WORK/flag3.out" 2>&1; then
        bad "the validator flag $flag without a value is refused" \
            "$(cat "$WORK/flag3.out")"
        break
    fi
    if ! grep -q "needs a value" "$WORK/flag3.out"; then
        bad "the validator flag $flag without a value is refused" \
            "$(cat "$WORK/flag3.out")"
        break
    fi
done
if [ "$FAIL" -eq "$FLAGS_BEFORE" ]; then
    ok "a flag without a value is refused by the validator"
fi

printf '%s passed, %s failed\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
