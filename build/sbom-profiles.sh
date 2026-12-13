#!/usr/bin/env bash
# build/sbom-profiles.sh -- SPDX SBOMs for the converged medium's profiles.
#
# WHAT THIS DOES.  The converged medium carries ONE shared base filesystem
# image plus a profile layer set per profile (docs/converged-image.md):
#
#   desktop = base.squashfs + desktop.squashfs + desktop-hotfix.squashfs
#   server  = base.squashfs + ncz-assets-<arch>.tar.gz + ncz-pool-<arch>.tar.gz
#
# Given those build outputs this script measures them with syft and writes,
# for one architecture:
#
#   base.spdx.json                       the shared base              (syft)
#   desktop-layers.spdx.json             the desktop layer set        (merged)
#   server-layers.spdx.json              the server layer set         (merged)
#   installed-desktop-<arch>.spdx.json   the desktop installed set    (base + desktop layers)
#   installed-server-<arch>.spdx.json    the server installed set     (base + server layers)
#
# and then validates two rules:
#
#   1. the Server installed set contains no desktop package and no
#      desktop-layer package: a package the desktop profile adds on top of
#      the shared base must never show up in the server set, and neither may a
#      desktop-only package from the committed desktop package list.
#   2. both installed sets can be reconstructed from the base SBOM and the
#      matching layer SBOM: the package sets (name, version, arch) must be
#      equal.
#
# SPDX ONLY.  Every document produced or consumed here is SPDX 2.3 JSON.  No
# other SBOM format is produced, and no other format is accepted as input.
#
# REPO CONVENTIONS.  build/sbom-gate.sh is the sibling scan gate over the
# same layers; it is not on this branch, so this script is standalone, but it
# follows that gate's shape: the same environment overrides (NCZ_SYFT,
# NCZ_SBOM_STORE), the same syft invocation form (syft dir:<tree> -o
# spdx-json=<out>), the same unpack-then-scan shape, the same store layout
# (see STORE below) and the same <name>.result gate file.  Tool checks are
# fail-closed: a missing syft is a FAIL, never a skip.
#
# STORE.  When the store is reachable the installed-set document of each
# profile is written to
#
#   <store>/<profile>-<arch>/<YYYYMMDD>.spdx.json
#   <store>/<profile>-<arch>/latest.spdx.json
#
# with mode 0600, which is the layout the build store studio-ops sbom-store
# already uses.  The default store root is that store and is used ONLY while
# /mnt/argonas is a mount point; NCZ_SBOM_STORE overrides it (an explicitly
# empty NCZ_SBOM_STORE means "do not store").  The base and layer documents
# stay in the output directory: they are the inputs the installed set is
# reconstructed from.
#
# USAGE.
#   build/sbom-profiles.sh generate --arch amd64 --base base.squashfs \
#       --desktop-layer desktop.squashfs --desktop-layer desktop-hotfix.squashfs \
#       --server-asset ncz-assets-amd64.tar.gz --server-pool ncz-pool-amd64.tar.gz \
#       --out-dir <dir>
#   build/sbom-profiles.sh validate --arch amd64 \
#       --base-spdx <f> --desktop-layers-spdx <f> --server-layers-spdx <f> \
#       --desktop-installed-spdx <f> --server-installed-spdx <f>
#
# EXIT.  0 = PASS, 1 = FAIL (tool check, missing input or a broken rule),
# 2 = usage error.
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/.." && pwd)"
DEFAULT_STORE="/mnt/argonas/datapool/projects/studio-ops/sbom-store"
STORE_MOUNT="/mnt/argonas"

fail() { echo "sbom-profiles: FAIL: $*" >&2; exit 1; }
usage() {
    cat >&2 <<'EOF'
usage: build/sbom-profiles.sh generate|validate|compose|merge [options]

merge:
  --part PATH               a layer SPDX document (repeatable)      [required]
  --repository-part PATH    an available apt repository's SPDX document
  --label NAME              the label recorded in the document      [required]
  --out PATH                where the merged document is written     [required]

compose:
  --base PATH              the shared base SPDX document           [required]
  --layer PATH             a layer SPDX document (repeatable)      [required]
  --label NAME             the label recorded in the document      [required]
  --out PATH               where the composed document is written  [required]

generate:
  --arch ARCH              target architecture (amd64|arm64)   [required]
  --base PATH              shared base.squashfs                [required]
  --desktop-layer PATH     a desktop profile layer (repeatable)
  --server-asset PATH      a server asset archive (repeatable)
  --server-pool PATH       a server package pool archive (repeatable)
  --out-dir DIR            where the SPDX documents are written [required]
  --profiles LIST          desktop,server (default: every profile with layers)
  --store DIR              sbom-store root (default: the build store store)
  --no-store               do not write to the store
  --date YYYYMMDD          the store's dated folder (default: today, UTC)

validate:
  --arch ARCH              target architecture                  [required]
  --base-spdx PATH         the shared base SPDX document        [required]
  --desktop-layers-spdx PATH  the desktop layer set document
  --server-layers-spdx PATH   the server layer set document
  --desktop-installed-spdx PATH  the desktop installed set
  --server-installed-spdx PATH   the server installed set
  --profiles LIST          desktop,server (default: every profile given)
  --desktop-packages PATH  the desktop package list
                           (default: manifests/desktop-<arch>.pkgs)
  --out-dir DIR            write the receipt and the result file here
EOF
    exit 2
}

SUB="${1:-}"
case "$SUB" in
    generate|validate|compose|merge) shift ;;
    -h|--help|help|"") usage ;;
    *) usage ;;
esac

# --------------------------------------------------------------------------
# argument parsing
# --------------------------------------------------------------------------
ARCH=""
BASE=""
OUT_DIR=""
PROFILES=""
STORE="${NCZ_SBOM_STORE-}"
STORE_SET=0
[ -n "${NCZ_SBOM_STORE+x}" ] && STORE_SET=1
STORE_DATE=""
NO_STORE=0
BASE_SPDX=""
DESKTOP_LAYERS_SPDX=""
SERVER_LAYERS_SPDX=""
DESKTOP_INSTALLED_SPDX=""
SERVER_INSTALLED_SPDX=""
DESKTOP_PACKAGES=""
DESKTOP_LAYERS=()
SERVER_ASSETS=()
SERVER_POOLS=()

# Every flag that takes a value must be followed by one.  A flag at the end
# of the command line is a usage error, not a silently empty value.
need_value() {
    [ "$2" -gt 0 ] || { echo "sbom-profiles: $1 needs a value" >&2; usage; }
}

# The generate/validate parser does not apply to compose, which has its own
# flag set (and no --arch).
while [ "$SUB" != compose ] && [ "$SUB" != merge ] && [ $# -gt 0 ]; do
    case "$1" in
        --arch) need_value "$1" "$(($# - 1))"; ARCH="$2"; shift 2 ;;
        --base) need_value "$1" "$(($# - 1))"; BASE="$2"; shift 2 ;;
        --out-dir) need_value "$1" "$(($# - 1))"; OUT_DIR="$2"; shift 2 ;;
        --profiles) need_value "$1" "$(($# - 1))"; PROFILES="$2"; shift 2 ;;
        --store) need_value "$1" "$(($# - 1))"; STORE="$2"; STORE_SET=1; shift 2 ;;
        --no-store) NO_STORE=1; shift ;;
        --date) need_value "$1" "$(($# - 1))"; STORE_DATE="$2"; shift 2 ;;
        --desktop-layer) need_value "$1" "$(($# - 1))"; DESKTOP_LAYERS+=("$2"); shift 2 ;;
        --server-asset) need_value "$1" "$(($# - 1))"; SERVER_ASSETS+=("$2"); shift 2 ;;
        --server-pool) need_value "$1" "$(($# - 1))"; SERVER_POOLS+=("$2"); shift 2 ;;
        --base-spdx) need_value "$1" "$(($# - 1))"; BASE_SPDX="$2"; shift 2 ;;
        --desktop-layers-spdx) need_value "$1" "$(($# - 1))"; DESKTOP_LAYERS_SPDX="$2"; shift 2 ;;
        --server-layers-spdx) need_value "$1" "$(($# - 1))"; SERVER_LAYERS_SPDX="$2"; shift 2 ;;
        --desktop-installed-spdx) need_value "$1" "$(($# - 1))"; DESKTOP_INSTALLED_SPDX="$2"; shift 2 ;;
        --server-installed-spdx) need_value "$1" "$(($# - 1))"; SERVER_INSTALLED_SPDX="$2"; shift 2 ;;
        --desktop-packages) need_value "$1" "$(($# - 1))"; DESKTOP_PACKAGES="$2"; shift 2 ;;
        *) echo "sbom-profiles: unknown argument: $1" >&2; usage ;;
    esac
done

if [ "$SUB" != compose ] && [ "$SUB" != merge ]; then
    case "$ARCH" in
        amd64|arm64) ;;
        "") echo "sbom-profiles: --arch is required" >&2; usage ;;
        *) fail "unknown architecture: $ARCH (expected amd64 or arm64)" ;;
    esac
fi

# --------------------------------------------------------------------------
# shared helpers
# --------------------------------------------------------------------------
# The desktop package list is arch scoped when it exists, the same way
# build/preflight-sbom-check.sh picks its arch specific SBOM manifests.
default_desktop_packages() {
    local a="$1" f
    f="$ROOT/manifests/desktop-$a.pkgs"
    [ -f "$f" ] && { printf '%s' "$f"; return 0; }
    f="$ROOT/manifests/desktop.pkgs"
    [ -f "$f" ] && { printf '%s' "$f"; return 0; }
    return 1
}

# run_python <subcommand> [args...] -- the embedded SPDX helper.
run_python() {
    python3 -I - "$@" <<'PYEOF'
import datetime
import hashlib
import json
import os
import re
import sys
import urllib.parse

SCHEMA = "ncz-sbom-profiles/v1"
NAMESPACE = "https://ncz-os.invalid/spdx"
REPOSITORY_SOURCE = "Available from the offline apt repository. "


def die(msg):
    print(f"sbom-profiles: FAIL: {msg}", file=sys.stderr)
    sys.exit(1)


def value_of(argv, i, flag):
    """The value that follows a flag, or a controlled failure.

    A flag without a value is a usage error, not an IndexError: every
    parser in this file reads its arguments the same way, so the check
    lives here.
    """
    if i + 1 >= len(argv):
        die(f"{flag} needs a value")
    return argv[i + 1]


def created_now():
    epoch = os.environ.get("SOURCE_DATE_EPOCH", "")
    if epoch.isdigit():
        dt = datetime.datetime.fromtimestamp(int(epoch), datetime.timezone.utc)
    else:
        dt = datetime.datetime.now(datetime.timezone.utc)
    return dt.strftime("%Y-%m-%dT%H:%M:%SZ")


def load_doc(path):
    try:
        with open(path, encoding="utf-8") as fh:
            doc = json.load(fh)
    except (OSError, ValueError) as exc:
        die(f"cannot read the SPDX document {path}: {exc}")
    if not isinstance(doc, dict):
        die(f"{path} is not an SPDX JSON document")
    if doc.get("spdxVersion") != "SPDX-2.3":
        die(f"{path} is not an SPDX 2.3 document "
            f"(spdxVersion={doc.get('spdxVersion')!r}); SPDX is the only "
            f"format this tool reads or writes")
    return doc


def sha256_of(path):
    h = hashlib.sha256()
    try:
        with open(path, "rb") as fh:
            for block in iter(lambda: fh.read(1 << 20), b""):
                h.update(block)
    except OSError as exc:
        die(f"cannot read {path}: {exc}")
    return h.hexdigest()


def purl_of(pkg):
    for ref in pkg.get("externalRefs") or []:
        if ref.get("referenceType") == "purl":
            return ref.get("referenceLocator") or ""
    return ""


def is_installed_package(pkg):
    """True for a package the package manager installed (a dpkg package).

    syft reports two kinds of packages in a root tree: the ones the
    distribution's package manager installed (read out of the dpkg database)
    and the ones it merely recognised in the file tree (a kernel module, a
    binary).  Only the first kind is part of an INSTALLED SET, and only the
    first kind carries a version and an architecture.
    """
    source = pkg.get("sourceInfo") or ""
    if source.startswith(REPOSITORY_SOURCE):
        return False
    if "DPKG DB" in source or "/var/lib/dpkg/status" in source:
        return True
    if re.search(r"\.u?deb(?:$|[\s,:;])", source):
        return False
    return purl_of(pkg).startswith("pkg:deb/")


def version_of(pkg):
    return pkg.get("versionInfo") or ""


def arch_of(pkg):
    loc = purl_of(pkg)
    if not loc:
        return ""
    query = loc.partition("?")[2]
    for item in query.split("&"):
        key, _, value = item.partition("=")
        if key == "arch":
            return urllib.parse.unquote(value)
    return ""


def installed_map(doc):
    """name -> (version, arch) over the package-manager packages of a doc."""
    out = {}
    for pkg in doc.get("packages") or []:
        if not isinstance(pkg, dict):
            continue
        name = pkg.get("name") or ""
        if not name or not is_installed_package(pkg):
            continue
        out[name] = (version_of(pkg), arch_of(pkg))
    return out


def installed_identities(doc):
    """The set of (name, version, arch) over a doc's installed packages.

    An identity, not just a name: the same package name at two versions is
    two different installed packages, and a rule that compares names alone
    cannot tell them apart.
    """
    out = set()
    for pkg in doc.get("packages") or []:
        if not isinstance(pkg, dict):
            continue
        name = pkg.get("name") or ""
        if not name or not is_installed_package(pkg):
            continue
        out.add((name, version_of(pkg), arch_of(pkg)))
    return out


def package_identity(pkg):
    return (pkg.get("name") or "", version_of(pkg), arch_of(pkg))


def spdxid_for(ident):
    digest = hashlib.sha256("\0".join(ident).encode("utf-8")).hexdigest()[:32]
    return "SPDXRef-ncz-" + digest


def compose(base_doc, layer_docs):
    """The installed set: the base's packages plus precisely the layers'.

    A layer replaces the base's entry for a package name (that is what
    installing a layer does); a package the base does not have is added.
    """
    merged = dict(installed_map(base_doc))
    for layer_doc in layer_docs:
        for name, value in installed_map(layer_doc).items():
            merged[name] = value
    return merged


def package_record(pkg, ident):
    record = dict(pkg)
    record["SPDXID"] = spdxid_for(ident)
    record.pop("hasFiles", None)
    record.pop("annotations", None)
    return record


def write_doc(path, label, parts, packages, comment):
    """Write one SPDX 2.3 document.

    parts     -- [(role, path, sha256)] the documents this one is built from
    packages  -- the package records (already deduplicated)
    """
    digest = hashlib.sha256()
    for role, part_path, part_sha in parts:
        digest.update(f"{role}\0{part_path}\0{part_sha}\0".encode("utf-8"))
    namespace = f"{NAMESPACE}/{label}/{digest.hexdigest()}"
    relationships = []
    seen = set()
    for pkg in packages:
        spdxid = pkg["SPDXID"]
        if spdxid in seen:
            continue
        seen.add(spdxid)
        relationships.append({
            "spdxElementId": "SPDXRef-DOCUMENT",
            "relationshipType": "DESCRIBES",
            "relatedSpdxElement": spdxid,
        })
    doc = {
        "spdxVersion": "SPDX-2.3",
        "dataLicense": "CC0-1.0",
        "SPDXID": "SPDXRef-DOCUMENT",
        "name": label,
        "documentNamespace": namespace,
        "creationInfo": {
            "creators": ["Organization: NCZ-OS", "Tool: build/sbom-profiles.sh"],
            "created": created_now(),
            "comment": comment,
        },
        "comment": comment,
        "packages": packages,
        "relationships": relationships,
    }
    tmp = path + ".tmp"
    with open(tmp, "w", encoding="utf-8") as fh:
        json.dump(doc, fh, indent=1, sort_keys=True)
        fh.write("\n")
    os.replace(tmp, path)


def cmd_merge(argv):
    """Merge documents into one layer-set document.

    The parts are the layers of ONE profile, in the order the profile
    installs them.  A layer replaces the entry of the layer before it for
    a package NAME, which is what installing a layer does: the same rule
    compose() applies between the base and the layers.

    REPLACEMENT IS BY NAME, NOT BY IDENTITY.  Two layers that carry the
    same package at different versions are the same package, installed
    twice; the installed set holds one of them, the later one.  Keying on
    the identity (name, version, architecture) would keep BOTH, and the
    layer set would then disagree with the installed set the same layers
    compose to -- the reconstructibility check would fail on the build's
    own output.

    The first part wins for a package NAME only when no later part
    carries that name.
    """
    out = ""
    label = ""
    parts = []
    i = 0
    while i < len(argv):
        arg = argv[i]
        if arg == "--out":
            out = value_of(argv, i, "--out"); i += 2
        elif arg == "--label":
            label = value_of(argv, i, "--label"); i += 2
        elif arg == "--part":
            parts.append((value_of(argv, i, arg), False)); i += 2
        elif arg == "--repository-part":
            parts.append((value_of(argv, i, arg), True)); i += 2
        else:
            die(f"merge: unknown argument {arg}")
    if not out or not label or not parts:
        die("merge: --out, --label and at least one --part are required")

    merged = {}
    order = []
    provenance = []
    for path, repository in parts:
        doc = load_doc(path)
        provenance.append((os.path.basename(path), path, sha256_of(path)))
        for pkg in doc.get("packages") or []:
            if not isinstance(pkg, dict):
                continue
            name = pkg.get("name") or ""
            if not name:
                continue
            if repository:
                # The installer binds this repository to /cdrom. Presence
                # here cannot replace an installed version from another layer.
                # The raw SPDX used for advisory review is unmodified.
                pkg = dict(pkg)
                pkg["sourceInfo"] = REPOSITORY_SOURCE + (pkg.get("sourceInfo") or "")
            if name in merged and is_installed_package(merged[name]) and not is_installed_package(pkg):
                continue
            ident = package_identity(pkg)
            if name in merged:
                # A later layer replaces the earlier one: the record and
                # its place in the order both follow the later layer.
                merged[name] = package_record(pkg, ident)
                continue
            merged[name] = package_record(pkg, ident)
            order.append(name)
    packages = [merged[name] for name in order]
    comment = "layer set composed of: " + ", ".join(
        f"{name} (sha256 {sha})" for name, _, sha in provenance)
    write_doc(out, label, provenance, packages, comment)
    print(f"sbom-profiles: wrote {out} ({len(packages)} packages)")
    return 0


def cmd_compose(argv):
    """Compose the installed set: the base plus precisely the selected layers."""
    out = ""
    label = ""
    base = ""
    layers = []
    i = 0
    while i < len(argv):
        arg = argv[i]
        if arg == "--out":
            out = value_of(argv, i, "--out"); i += 2
        elif arg == "--label":
            label = value_of(argv, i, "--label"); i += 2
        elif arg == "--base":
            base = value_of(argv, i, "--base"); i += 2
        elif arg == "--layer":
            layers.append(value_of(argv, i, "--layer")); i += 2
        else:
            die(f"compose: unknown argument {arg}")
    if not out or not label or not base or not layers:
        die("compose: --out, --label, --base and at least one --layer are required")

    base_doc = load_doc(base)
    layer_docs = [load_doc(path) for path in layers]
    provenance = [("base", base, sha256_of(base))]
    for path in layers:
        provenance.append(("layer", path, sha256_of(path)))

    merged = compose(base_doc, layer_docs)

    # Rebuild the package records from the source documents so the installed
    # document carries the real package metadata, not just the identity.
    #
    # PRECEDENCE.  compose() lets a LAYER replace the base's entry for a
    # package name, so the metadata must follow the same order: the last
    # layer that provides a package wins, and the base is the lowest
    # precedence.  The sources are therefore walked BACKWARDS and the first
    # match wins, which is the same precedence in the opposite direction.
    # Walking forwards would keep the base's metadata for a package a layer
    # replaced, which is not what lands on the installed system.
    sources = list(reversed(layer_docs)) + [base_doc]
    packages = []
    for name in sorted(merged):
        wanted = merged[name]
        found = None
        for doc in sources:
            for candidate in doc.get("packages") or []:
                if not isinstance(candidate, dict):
                    continue
                if not is_installed_package(candidate):
                    continue
                if (candidate.get("name") or "") != name:
                    continue
                if (version_of(candidate), arch_of(candidate)) != wanted:
                    continue
                found = candidate
                break
            if found is not None:
                break
        if found is None:
            continue
        ident = (name, wanted[0], wanted[1])
        packages.append(package_record(found, ident))

    comment = ("installed set = base (sha256 {0}) plus precisely the selected "
               "layers ({1})".format(
                   provenance[0][2],
                   ", ".join(f"sha256 {sha}" for _, _, sha in provenance[1:])))
    write_doc(out, label, provenance, packages, comment)
    print(f"sbom-profiles: wrote {out} ({len(packages)} installed packages)")
    return 0


def read_package_list(path):
    names = []
    try:
        with open(path, encoding="utf-8", errors="replace") as fh:
            for line in fh:
                line = line.strip()
                if not line or line.startswith("#"):
                    continue
                names.append(line.split()[0].split("\t")[0])
    except OSError as exc:
        die(f"cannot read the desktop package list {path}: {exc}")
    return set(names)


def package_list_identities(names, arch):
    """The package list names PACKAGES, not versions.

    A committed list names a package without a version, so it cannot say
    which (name, version, arch) triple it means.  The rule that uses it
    therefore compares on the NAME: a package the list names is a desktop
    package whatever version it is installed at.  The layer-set rule is the
    one that compares the full identity.
    """
    return {(name, "", arch) for name in names}


def cmd_validate(argv):
    arch = ""
    base = ""
    desktop_layers = ""
    server_layers = ""
    desktop_installed = ""
    server_installed = ""
    desktop_packages = ""
    receipt = ""
    profiles = []
    i = 0
    while i < len(argv):
        arg = argv[i]
        if arg == "--arch":
            arch = value_of(argv, i, "--arch"); i += 2
        elif arg == "--base":
            base = value_of(argv, i, "--base"); i += 2
        elif arg == "--desktop-layers":
            desktop_layers = value_of(argv, i, "--desktop-layers"); i += 2
        elif arg == "--server-layers":
            server_layers = value_of(argv, i, "--server-layers"); i += 2
        elif arg == "--desktop-installed":
            desktop_installed = value_of(argv, i, "--desktop-installed"); i += 2
        elif arg == "--server-installed":
            server_installed = value_of(argv, i, "--server-installed"); i += 2
        elif arg == "--desktop-packages":
            desktop_packages = value_of(argv, i, "--desktop-packages"); i += 2
        elif arg == "--profiles":
            profiles = [p for p in value_of(argv, i, "--profiles").split(",")
                        if p]
            i += 2
        elif arg == "--receipt":
            receipt = value_of(argv, i, "--receipt"); i += 2
        else:
            die(f"validate: unknown argument {arg}")
    if not base:
        die("validate: --base is required")
    if not os.path.isfile(base):
        die(f"validate: --base is not a file: {base}")
    if not desktop_packages:
        die("validate: --desktop-packages is required")
    if not os.path.isfile(desktop_packages):
        die(f"validate: the desktop package list is not a file: {desktop_packages}")

    # The profiles to check.  A profile that was not given is not checked:
    # a build that carries one profile only must still be able to validate
    # what it has.
    if not profiles:
        if desktop_layers and desktop_installed:
            profiles.append("desktop")
        if server_layers and server_installed:
            profiles.append("server")
    for profile in profiles:
        if profile not in ("desktop", "server"):
            die(f"validate: unknown profile {profile!r}")
    if "desktop" in profiles:
        if not desktop_layers or not desktop_installed:
            die("validate: the desktop profile needs --desktop-layers and "
                "--desktop-installed")
        for name, value in (("--desktop-layers", desktop_layers),
                            ("--desktop-installed", desktop_installed)):
            if not os.path.isfile(value):
                die(f"validate: {name} is not a file: {value}")
    if "server" in profiles:
        if not server_layers or not server_installed:
            die("validate: the server profile needs --server-layers and "
                "--server-installed")
        for name, value in (("--server-layers", server_layers),
                            ("--server-installed", server_installed)):
            if not os.path.isfile(value):
                die(f"validate: {name} is not a file: {value}")
    if not profiles:
        die("validate: no profile to check (give --desktop-layers/--desktop-installed "
            "and/or --server-layers/--server-installed)")

    base_doc = load_doc(base)
    base_map = installed_map(base_doc)

    checks = []
    ok = True

    def record(check_id, passed, detail):
        nonlocal ok
        checks.append({"id": check_id, "result": "PASS" if passed else "FAIL",
                       "detail": detail})
        if not passed:
            ok = False
        return passed

    documents = {
        "base": {"path": base, "sha256": sha256_of(base),
                 "installed_packages": len(base_map)},
    }
    layer_maps = {}
    installed_maps = {}
    base_ids = installed_identities(base_doc)
    desktop_layers_ids = set()
    server_layers_ids = set()
    desktop_installed_doc = None
    server_installed_doc = None

    for profile, layer_path, installed_path in (
            ("desktop", desktop_layers, desktop_installed),
            ("server", server_layers, server_installed)):
        if profile not in profiles:
            continue
        layer_doc = load_doc(layer_path)
        installed_doc = load_doc(installed_path)
        layer_maps[profile] = installed_map(layer_doc)
        installed_maps[profile] = installed_map(installed_doc)
        if profile == "desktop":
            desktop_layers_ids = installed_identities(layer_doc)
            desktop_installed_doc = installed_doc
        else:
            server_layers_ids = installed_identities(layer_doc)
            server_installed_doc = installed_doc
        documents[f"{profile}_layers"] = {
            "path": layer_path, "sha256": sha256_of(layer_path),
            "installed_packages": len(layer_maps[profile])}
        documents[f"{profile}_installed"] = {
            "path": installed_path, "sha256": sha256_of(installed_path),
            "installed_packages": len(installed_maps[profile])}

    # --- rule 1: the server installed set carries no desktop package -----
    if "server" in profiles:
        seed = read_package_list(desktop_packages)
        server_installed_map = installed_maps["server"]
        server_installed_ids = installed_identities(server_installed_doc)
        server_installed_names = set(server_installed_map)

        # A package is DESKTOP-ONLY when the desktop profile carries it and
        # neither the shared base nor the server's own layer set provides it.
        # A package the shared base already carries is not desktop-only (it
        # is part of both profiles), and neither is one the server profile
        # installs from its own pool.
        server_provided_ids = base_ids | server_layers_ids
        server_provided_names = set(base_map) | {
            name for name, _v, _a in server_layers_ids}

        # THE LAYER RULE.
        #
        # A desktop package reaches the server installed set in one of two
        # ways, and both are leaks:
        #
        #   BY IDENTITY -- the server carries the desktop layer's own
        #   (name, version, architecture) for a package the base also
        #   provides at another version.  The base provides that package
        #   NAME, so the name alone would call it "provided"; the desktop
        #   layer's version of it is the desktop one, and the server must
        #   not carry that.
        #
        #   BY NAME -- the server carries a package the desktop layer
        #   provides and neither the base nor the server layer set does,
        #   at whatever version it happens to carry it at.  A different
        #   version is still the desktop package.
        #
        # The two sets are computed independently and unioned.  Comparing
        # identities alone misses the second case; comparing names alone
        # misses the first.
        #
        # The name comparison is done on the SETS OF NAMES and the leaked
        # identities are then taken from the server's own map, so no
        # identity is reconstructed from a name that the map does not
        # carry: every reported entry is an identity the server installed.
        desktop_layer_only_ids = desktop_layers_ids - server_provided_ids
        desktop_only_names = (
            {name for name, _v, _a in desktop_layers_ids}
            - server_provided_names)
        leaked_by_identity = desktop_layer_only_ids & server_installed_ids
        leaked_by_name = desktop_only_names & server_installed_names
        leaked_layer = sorted(leaked_by_identity | {
            (name, server_installed_map[name][0], server_installed_map[name][1])
            for name in leaked_by_name})
        record(
            "server-no-desktop-layer-packages", not leaked_layer,
            "the desktop layer adds {} package(s) the server profile does not "
            "provide itself; the server installed set must carry none of "
            "them{}".format(
                len(desktop_layer_only_ids),
                "" if not leaked_layer else "; it carries "
                + ", ".join(f"{n} {v}" for n, v, _a in leaked_layer)))

        # THE PACKAGE-LIST RULE compares on the NAME, because a committed
        # package list names a package without a version: it says WHAT is a
        # desktop package, not which version of it is installed.  A package
        # the list names is a desktop package whatever version the server
        # installed set carries it at.
        desktop_seed_only = seed - server_provided_names
        leaked_seed = sorted(desktop_seed_only & server_installed_names)
        record(
            "server-no-desktop-packages", not leaked_seed,
            "{} package(s) named in {} are desktop-only (neither the shared "
            "base nor the server layer set provides them); the server "
            "installed set must carry none of them{}".format(
                len(desktop_seed_only), os.path.basename(desktop_packages),
                "" if not leaked_seed else "; it carries "
                + ", ".join(leaked_seed)))

    # --- rule 2: both installed sets are reconstructible ------------------
    for profile in profiles:
        layer_map = layer_maps[profile]
        installed = installed_maps[profile]
        expected = dict(base_map)
        for name, value in layer_map.items():
            expected[name] = value
        missing = sorted(
            name for name, value in expected.items()
            if name not in installed or installed[name] != value)
        extra = sorted(
            name for name, value in installed.items()
            if name not in expected or expected[name] != value)
        record(
            f"{profile}-installed-set-reconstructible", not missing and not extra,
            "the {} installed set is the base ({}) plus precisely the selected "
            "layer set ({}); {} package(s) differ".format(
                profile, os.path.basename(base),
                os.path.basename(documents[f"{profile}_layers"]["path"]),
                len(missing) + len(extra))
            + ("" if not missing else "; missing or different: "
               + ", ".join(missing[:10]))
            + ("" if not extra else "; unexpected or different: "
               + ", ".join(extra[:10])))

    result = "PASS" if ok else "FAIL"
    document = {
        "schema_version": 1,
        "schema": SCHEMA,
        "arch": arch,
        "profiles": profiles,
        "result": result,
        "checks": checks,
        "documents": documents,
        "desktop_package_list": desktop_packages,
    }
    if receipt:
        with open(receipt, "w", encoding="utf-8") as fh:
            json.dump(document, fh, indent=2, sort_keys=True)
            fh.write("\n")
    for check in checks:
        print(f"sbom-profiles: {check['result']}: {check['id']}: {check['detail']}")
    print(f"sbom-profiles: {result}")
    return 0 if ok else 1


COMMANDS = {
    "merge": cmd_merge,
    "compose": cmd_compose,
    "validate": cmd_validate,
}

if not sys.argv[1:]:
    die("no subcommand")
sub = sys.argv[1]
if sub not in COMMANDS:
    die(f"unknown subcommand {sub}")
sys.exit(COMMANDS[sub](sys.argv[2:]))
PYEOF
}

# compose has its own argument set (no --arch), so it is dispatched here,
# after the embedded helper is defined.  The generate/validate parser above
# does not see compose's flags.
if [ "$SUB" = compose ]; then
    run_python compose "$@"
    exit $?
fi

if [ "$SUB" = merge ]; then
    run_python merge "$@"
    exit $?
fi

# --------------------------------------------------------------------------
# store
# --------------------------------------------------------------------------
store_root() {
    if [ "$NO_STORE" = 1 ]; then
        printf ''
        return 0
    fi
    if [ "$STORE_SET" = 1 ]; then
        printf '%s' "$STORE"
        return 0
    fi
    if mountpoint -q "$STORE_MOUNT" 2>/dev/null; then
        printf '%s' "$DEFAULT_STORE"
        return 0
    fi
    printf ''
}

write_store() {
    # write_store <profile> <document>
    local profile="$1" doc="$2" root dest day
    root="$(store_root)"
    if [ -z "$root" ]; then
        echo "sbom-profiles: the SBOM store is not mounted; the documents stay in $OUT_DIR"
        return 0
    fi
    day="${STORE_DATE:-$(date -u +%Y%m%d)}"
    dest="$root/$profile-$ARCH"
    mkdir -p "$dest" || fail "cannot create the store directory $dest"
    cp -f "$doc" "$dest/$day.spdx.json" || fail "cannot write $dest/$day.spdx.json"
    chmod 600 "$dest/$day.spdx.json" || fail "cannot set the mode of $dest/$day.spdx.json"
    cp -f "$doc" "$dest/latest.spdx.json" || fail "cannot write $dest/latest.spdx.json"
    chmod 600 "$dest/latest.spdx.json" || fail "cannot set the mode of $dest/latest.spdx.json"
    echo "sbom-profiles: stored $dest/$day.spdx.json and $dest/latest.spdx.json (mode 0600)"
}

# --------------------------------------------------------------------------
# generate
# --------------------------------------------------------------------------
cmd_generate() {
    local syft unsquashfs work
    syft="${NCZ_SYFT:-$(command -v syft || true)}"
    [ -n "$syft" ] && [ -x "$syft" ] || fail "syft is missing (install syft or set NCZ_SYFT)"
    unsquashfs="${NCZ_UNSQUASHFS:-$(command -v unsquashfs || true)}"
    [ -n "$unsquashfs" ] && [ -x "$unsquashfs" ] \
        || fail "unsquashfs is missing (install squashfs-tools or set NCZ_UNSQUASHFS)"

    [ -n "$BASE" ] || fail "--base is required"
    [ -f "$BASE" ] || fail "the base layer is not a file: $BASE"
    [ -n "$OUT_DIR" ] || fail "--out-dir is required"
    mkdir -p "$OUT_DIR" || fail "cannot create $OUT_DIR"

    # Which profiles does this build carry?
    local want_desktop=0 want_server=0
    if [ -n "$PROFILES" ]; then
        case ",$PROFILES," in
            *,desktop,*) want_desktop=1 ;;
        esac
        case ",$PROFILES," in
            *,server,*) want_server=1 ;;
        esac
        [ "$want_desktop" = 1 ] || [ "$want_server" = 1 ] \
            || fail "unknown profile list: $PROFILES (expected desktop, server)"
    else
        [ "${#DESKTOP_LAYERS[@]}" -gt 0 ] && want_desktop=1
        [ $(( ${#SERVER_ASSETS[@]} + ${#SERVER_POOLS[@]} )) -gt 0 ] && want_server=1
    fi
    [ "$want_desktop" = 1 ] || [ "$want_server" = 1 ] \
        || fail "no profile layers were given (--desktop-layer / --server-asset / --server-pool)"
    if [ "$want_desktop" = 1 ] && [ "${#DESKTOP_LAYERS[@]}" -eq 0 ]; then
        fail "the desktop profile was selected but no --desktop-layer was given"
    fi
    if [ "$want_server" = 1 ] && [ $(( ${#SERVER_ASSETS[@]} + ${#SERVER_POOLS[@]} )) -eq 0 ]; then
        fail "the server profile was selected but no --server-asset/--server-pool was given"
    fi

    # Scratch: off tmpfs, never in the tracked tree, removed on exit.
    work="${NCZ_SBOM_WORK_DIR:-$OUT_DIR/sbom-work}"
    if [ -r "$ROOT/build/lib/ncz-work-dir-guard.sh" ]; then
        # shellcheck source=/dev/null
        . "$ROOT/build/lib/ncz-work-dir-guard.sh"
        ncz_work_dir_guard "$work" || fail "the scratch directory is not usable"
    else
        local fstype
        fstype="$(findmnt -no FSTYPE -T "$work" 2>/dev/null || true)"
        case "$fstype" in
            ""|ramfs|tmpfs|overlay|aufs|fuse-overlayfs) \
                fail "the scratch directory is on ${fstype:-an unknown filesystem}" ;;
        esac
    fi
    mkdir -p "$work" || fail "cannot create the scratch directory $work"
    # The scratch directory is removed on exit.  The trap names the path
    # through a global, not a local: a function-scoped local is gone by the
    # time the trap runs and `set -u` would then abort the shell.
    NCZ_SBOM_WORK_CLEANUP="$work"
    trap 'if [ -n "${NCZ_SBOM_WORK_CLEANUP:-}" ]; then chmod -R u+rwX "$NCZ_SBOM_WORK_CLEANUP" 2>/dev/null || true; rm -rf "$NCZ_SBOM_WORK_CLEANUP" 2>/dev/null || true; fi' EXIT

    # The scan root of an unpacked layer.
    #
    # An archive may or may not wrap its content in a single top-level
    # directory: the pool archive stores its members under "repo/", a
    # plain squashfs layer unpacks to a root filesystem, and the assets
    # archive carries SEVERAL top-level members (the base image plus the
    # rescue, firmware, kernel and branding directories).
    #
    # The rule is therefore narrow: descend ONLY when the extraction
    # directory holds exactly one entry AND that entry is a directory.
    # With several top-level members there is no single wrapper to
    # descend into, and the extraction directory itself is the root.
    #
    # The descent is bounded, so a chain of single-directory wrappers
    # cannot walk the scan root down to an empty directory.
    scan_root_of() {
        # NOTE: the assignments are NOT chained ("local tree=$1 root=$tree").
        # Under "set -u" the right-hand sides are expanded before the
        # assignments happen, so a chained local reads an unset variable.
        local tree="$1"
        local root="$tree"
        local count=0 entry last="" depth=0
        while [ "$depth" -lt 8 ]; do
            count=0
            last=""
            for entry in "$root"/* "$root"/.[!.]* "$root"/..?*; do
                [ -e "$entry" ] || continue
                count=$((count + 1))
                last="$entry"
            done
            # Exactly one entry, and it is a directory: descend into it.
            if [ "$count" -eq 1 ] && [ -d "$last" ]; then
                root="$last"
                depth=$((depth + 1))
                continue
            fi
            break
        done
        printf '%s' "$root"
    }

    scan_layer() {
        # scan_layer <file> <out-document> <tree-name>
        local file="$1" out="$2" name="$3"
        local tree="$work/trees/$name" root
        [ -f "$file" ] || fail "the layer is not a file: $file"
        mkdir -p "$tree" || fail "cannot create $tree"
        case "$file" in
            *.squashfs)
                # Match the unprivileged filesystem scan in sbom-gate.sh.
                # Device nodes and xattrs do not contain package records.
                "$unsquashfs" -no-xattrs -f -d "$tree" -excludes "$file" dev >/dev/null 2>&1 \
                    || fail "cannot unpack the squashfs layer $file"
                ;;
            *.tar.gz|*.tgz|*.tar)
                tar -xf "$file" -C "$tree" || fail "cannot unpack the archive $file"
                ;;
            *)
                if "$unsquashfs" -f -d "$tree" "$file" >/dev/null 2>&1; then
                    :
                elif tar -xf "$file" -C "$tree" 2>/dev/null; then
                    :
                else
                    fail "cannot unpack the layer $file (neither squashfs nor tar)"
                fi
                ;;
        esac
        root="$(scan_root_of "$tree")"
        [ -d "$root" ] || fail "the unpacked layer $file has no directory to scan"
        # Same exclusion as build/sbom-gate.sh: Debian ships pnpm lockfiles under /usr/share/nodejs that
        # are not installed code; scanning them reports dev-tool advisories for packages that are not present.
        "$syft" "dir:$root" --exclude './usr/share/nodejs/**/pnpm-lock.yaml' -o "spdx-json=$out" >/dev/null 2>"$work/syft.err" \
            || { cat "$work/syft.err" >&2; fail "syft failed on $file"; }
        [ -s "$out" ] || fail "syft produced no document for $file"
        echo "sbom-profiles: measured $file -> $(basename "$out")"
    }

    local base_doc="$OUT_DIR/base.spdx.json"
    scan_layer "$BASE" "$base_doc" base

    local desktop_layers_doc="$OUT_DIR/desktop-layers.spdx.json"
    local server_layers_doc="$OUT_DIR/server-layers.spdx.json"
    local -a desktop_parts=()
    local -a server_parts=()
    local -a repository_parts=()
    local i=0
    local f part
    for f in ${DESKTOP_LAYERS[@]+"${DESKTOP_LAYERS[@]}"}; do
        i=$((i + 1))
        part="$OUT_DIR/desktop-layer-$i.spdx.json"
        scan_layer "$f" "$part" "desktop-$i"
        desktop_parts+=("$part")
    done
    i=0
    for f in ${SERVER_ASSETS[@]+"${SERVER_ASSETS[@]}"}; do
        i=$((i + 1))
        part="$OUT_DIR/server-asset-$i.spdx.json"
        scan_layer "$f" "$part" "server-asset-$i"
        server_parts+=("$part")
    done
    for f in ${SERVER_POOLS[@]+"${SERVER_POOLS[@]}"}; do
        i=$((i + 1))
        part="$OUT_DIR/server-pool-$i.spdx.json"
        scan_layer "$f" "$part" "server-pool-$i"
        repository_parts+=("$part")
    done

    if [ "$want_desktop" = 1 ]; then
        local -a margs=(--out "$desktop_layers_doc" --label "ncz-os-desktop-layers-$ARCH")
        for p in ${desktop_parts[@]+"${desktop_parts[@]}"}; do margs+=(--part "$p"); done
        run_python merge "${margs[@]}"
    fi
    if [ "$want_server" = 1 ]; then
        local -a sargs=(--out "$server_layers_doc" --label "ncz-os-server-layers-$ARCH")
        for p in ${server_parts[@]+"${server_parts[@]}"}; do sargs+=(--part "$p"); done
        for p in ${repository_parts[@]+"${repository_parts[@]}"}; do sargs+=(--repository-part "$p"); done
        run_python merge "${sargs[@]}"
    fi

    local desktop_installed="$OUT_DIR/installed-desktop-$ARCH.spdx.json"
    local server_installed="$OUT_DIR/installed-server-$ARCH.spdx.json"
    if [ "$want_desktop" = 1 ]; then
        run_python compose --out "$desktop_installed" \
            --label "ncz-os-installed-desktop-$ARCH" \
            --base "$base_doc" --layer "$desktop_layers_doc"
    fi
    if [ "$want_server" = 1 ]; then
        run_python compose --out "$server_installed" \
            --label "ncz-os-installed-server-$ARCH" \
            --base "$base_doc" --layer "$server_layers_doc"
    fi

    # --- validation -------------------------------------------------------
    local desktop_packages vprofiles=""
    desktop_packages="$(default_desktop_packages "$ARCH")" \
        || fail "no desktop package list (manifests/desktop-$ARCH.pkgs or manifests/desktop.pkgs)"
    [ "$want_desktop" = 1 ] && vprofiles="desktop"
    if [ "$want_server" = 1 ]; then
        vprofiles="${vprofiles:+$vprofiles,}server"
    fi
    local -a vargs=(--arch "$ARCH" --base "$base_doc"
                    --desktop-packages "$desktop_packages"
                    --profiles "$vprofiles")
    [ "$want_desktop" = 1 ] && vargs+=(--desktop-layers "$desktop_layers_doc"
                                         --desktop-installed "$desktop_installed")
    [ "$want_server" = 1 ] && vargs+=(--server-layers "$server_layers_doc"
                                       --server-installed "$server_installed")
    local receipt="$OUT_DIR/sbom-profiles.receipt.json"
    run_python validate "${vargs[@]}" --receipt "$receipt" \
        || fail "the profile SBOM validation failed (see the receipt $receipt)"

    # --- store ------------------------------------------------------------
    if [ "$want_desktop" = 1 ]; then
        write_store desktop "$desktop_installed"
    fi
    if [ "$want_server" = 1 ]; then
        write_store server "$server_installed"
    fi

    {
        printf 'gate=sbom-profiles\nresult=PASS\narch=%s\n' "$ARCH"
        printf 'base=%s\n' "$base_doc"
        [ "$want_desktop" = 1 ] && printf 'installed_desktop=%s\n' "$desktop_installed"
        [ "$want_server" = 1 ] && printf 'installed_server=%s\n' "$server_installed"
        printf 'receipt=%s\n' "$receipt"
        printf 'at=%s\n' "$(date -u +%s)"
    } > "$OUT_DIR/sbom-profiles.result"
    echo "sbom-profiles: PASS (receipt: $receipt)"
    return 0
}

# --------------------------------------------------------------------------
# validate
# --------------------------------------------------------------------------
cmd_validate_only() {
    local desktop_packages vprofiles=""
    desktop_packages="${DESKTOP_PACKAGES:-$(default_desktop_packages "$ARCH" || true)}"
    [ -n "$desktop_packages" ] && [ -f "$desktop_packages" ] \
        || fail "no desktop package list (pass --desktop-packages, or add manifests/desktop-$ARCH.pkgs)"
    local -a vargs=(--arch "$ARCH"
                     --base "$BASE_SPDX"
                     --desktop-packages "$desktop_packages")
    if [ -n "$DESKTOP_LAYERS_SPDX" ] && [ -n "$DESKTOP_INSTALLED_SPDX" ]; then
        vargs+=(--desktop-layers "$DESKTOP_LAYERS_SPDX"
                --desktop-installed "$DESKTOP_INSTALLED_SPDX")
        vprofiles="desktop"
    fi
    if [ -n "$SERVER_LAYERS_SPDX" ] && [ -n "$SERVER_INSTALLED_SPDX" ]; then
        vargs+=(--server-layers "$SERVER_LAYERS_SPDX"
                --server-installed "$SERVER_INSTALLED_SPDX")
        vprofiles="${vprofiles:+$vprofiles,}server"
    fi
    [ -n "$vprofiles" ] || fail "nothing to validate (give --base-spdx and a profile's documents)"
    vargs+=(--profiles "$vprofiles")
    local receipt=""
    if [ -n "$OUT_DIR" ]; then
        mkdir -p "$OUT_DIR"
        receipt="$OUT_DIR/sbom-profiles.receipt.json"
        vargs+=(--receipt "$receipt")
    fi
    run_python validate "${vargs[@]}" || return 1
    if [ -n "$OUT_DIR" ]; then
        {
            printf 'gate=sbom-profiles\nresult=PASS\narch=%s\n' "$ARCH"
            printf 'profiles=%s\n' "$vprofiles"
            printf 'receipt=%s\n' "$receipt"
            printf 'at=%s\n' "$(date -u +%s)"
        } > "$OUT_DIR/sbom-profiles.result"
    fi
    return 0
}

case "$SUB" in
    generate) cmd_generate ;;
    validate) cmd_validate_only ;;
esac
