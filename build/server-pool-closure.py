#!/usr/bin/env python3
"""Resolve a conservative offline Server package closure from a mirror."""

import argparse
import gzip
import hashlib
import json
import re
import shutil
from pathlib import Path


def paragraphs(path):
    opener = gzip.open if path.suffix == ".gz" else open
    with opener(path, "rt", encoding="utf-8") as text:
        for block in re.split(r"\n\s*\n", text.read().strip()):
            fields = {}
            key = None
            for line in block.splitlines():
                if line.startswith((" ", "\t")):
                    if key is None:
                        raise ValueError(f"malformed continuation in {path}")
                    fields[key] += "\n" + line
                elif ":" in line:
                    key, value = line.split(":", 1)
                    fields[key] = value.strip()
                else:
                    raise ValueError(f"malformed control line in {path}: {line}")
            if fields:
                yield fields


def version_compare(a, b):
    def split(v):
        epoch, sep, rest = v.partition(":")
        if not sep:
            epoch, rest = "0", epoch
        upstream, sep, revision = rest.rpartition("-")
        return int(epoch), upstream if sep else rest, revision if sep else "0"

    def part(x, y):
        def order(c):
            if c == "~":
                return -1
            if not c:
                return 0
            if c.isascii() and c.isalpha():
                return ord(c)
            return ord(c) + 256

        i = j = 0
        while i < len(x) or j < len(y):
            while (i < len(x) and not x[i].isdigit()) or (
                j < len(y) and not y[j].isdigit()
            ):
                cx = x[i] if i < len(x) and not x[i].isdigit() else ""
                cy = y[j] if j < len(y) and not y[j].isdigit() else ""
                if order(cx) != order(cy):
                    return 1 if order(cx) > order(cy) else -1
                i += bool(cx)
                j += bool(cy)
            ix, jy = i, j
            while i < len(x) and x[i].isdigit():
                i += 1
            while j < len(y) and y[j].isdigit():
                j += 1
            nx, ny = x[ix:i].lstrip("0"), y[jy:j].lstrip("0")
            if len(nx) != len(ny):
                return 1 if len(nx) > len(ny) else -1
            if nx != ny:
                return 1 if nx > ny else -1
        return 0

    aa, au, ar = split(a)
    ba, bu, br = split(b)
    return (aa > ba) - (aa < ba) or part(au, bu) or part(ar, br)


def satisfies(version, op, wanted):
    if not op:
        return True
    if not version:
        return False
    c = version_compare(version, wanted)
    return {"<<": c < 0, "<=": c <= 0, "=": c == 0, ">=": c >= 0, ">>": c > 0}[op]


REL = re.compile(
    r"^([a-z0-9][a-z0-9+.-]*)(?::([a-z0-9-]+))?\s*(?:\((<<|<=|=|>=|>>)\s*([^\s)]+)\))?\s*(?:\[([^]]+)\])?$"
)


def relation(value, arch):
    match = REL.fullmatch(value.strip())
    if not match:
        raise ValueError(f"unsupported dependency relation: {value}")
    name, qualifier, op, version, restrictions = match.groups()
    if qualifier and qualifier not in (arch, "any", "native"):
        raise ValueError(f"unsupported foreign architecture dependency: {value}")
    if restrictions:
        flags = restrictions.split()
        if any(x.startswith("!") and x[1:] == arch for x in flags) or (
            any(not x.startswith("!") for x in flags) and arch not in flags
        ):
            return None
    return name, op, version


def provides(record, arch):
    result = [(record["Package"], record.get("Version"))]
    for item in record.get("Provides", "").split(","):
        if item.strip():
            rel = relation(item, arch)
            if rel:
                name, op, ver = rel
                if op and op != "=":
                    raise ValueError(f"invalid Provides: {item}")
                result.append((name, ver))
    return result


def external_ncz_packages(registry, arch, external_list=None):
    """Return registry-approved external names, optionally restricted by a list."""
    approved = set()
    for line in registry.read_text(encoding="utf-8").splitlines():
        if not line.strip() or line.startswith("#"):
            continue
        columns = line.split("\t")
        if len(columns) < 4:
            raise ValueError(f"malformed component registry row: {line}")
        name, kind, _, package_arch = columns[:4]
        if kind == "ncz-apt" and package_arch in (arch, "all"):
            approved.add(name)
    if external_list is None:
        return approved
    requested = set()
    for line in external_list.read_text(encoding="utf-8").splitlines():
        name = line.split("#", 1)[0].strip()
        if not name:
            continue
        if not re.fullmatch(r"[a-z0-9][a-z0-9+.-]*", name):
            raise ValueError(f"invalid external package name: {name}")
        requested.add(name)
    unknown = requested - approved
    if unknown:
        raise ValueError(
            f"external packages not approved for {arch}: {', '.join(sorted(unknown))}"
        )
    return requested


def resolve(mirror, status, arch, seeds, external_names=()):
    indexes = sorted(mirror.glob(f"dists/*/main/binary-{arch}/Packages"))
    if not indexes:
        indexes = sorted(mirror.glob(f"dists/*/main/binary-{arch}/Packages.gz"))
    if not indexes:
        raise ValueError(f"no Packages index for {arch}")
    available = {}
    for index in indexes:
        for p in paragraphs(index):
            if p.get("Architecture") not in (arch, "all"):
                continue
            if not all(p.get(k) for k in ("Package", "Version", "Filename")):
                raise ValueError(f"incomplete package record in {index}")
            filename = Path(p["Filename"])
            if (
                filename.is_absolute()
                or ".." in filename.parts
                or not filename.parts
                or filename.parts[0] != "pool"
            ):
                raise ValueError(f"unsafe package filename: {filename}")
            source = (mirror / filename).resolve()
            if not source.is_relative_to(mirror.resolve()) or not source.is_file():
                raise ValueError(f"missing or unsafe package file: {filename}")
            for name, ver in provides(p, arch):
                available.setdefault(name, []).append((p, ver))
    installed = {}
    for p in paragraphs(status):
        if p.get("Status") != "install ok installed" or p.get("Architecture") not in (
            arch,
            "all",
        ):
            continue
        if not p.get("Package") or not p.get("Version"):
            raise ValueError("incomplete installed status record")
        for name, ver in provides(p, arch):
            installed.setdefault(name, []).append(ver)
    if not installed:
        raise ValueError(f"no installed {arch} packages in base status: {status}")
    selected = {}
    base_satisfied = set()
    external_satisfied = set()
    hook_seeds_absent = set()
    pending = [(seed, True, "seed") for seed in sorted(seeds)]
    while pending:
        expr, required, parent = pending.pop(0)
        alternatives = [r for x in expr.split("|") if (r := relation(x, arch))]
        if not alternatives:
            continue
        if (
            parent == "seed"
            and seeds[expr] == ["hook"]
            and not any(
                name in available or name in external_names
                for name, _, _ in alternatives
            )
        ):
            hook_seeds_absent.add(expr)
            continue
        # late.sh explicitly reinstalls this package even when the base has it.
        reinstall = parent == "seed" and expr == "ncz-boot-install"
        if not reinstall and any(
            any(satisfies(v, op, wanted) for v in installed.get(name, []))
            for name, op, wanted in alternatives
        ):
            base_satisfied.add(expr)
            continue
        matches = []
        for name, op, wanted in alternatives:
            matches.extend(
                p for p, v in available.get(name, []) if satisfies(v, op, wanted)
            )
        if not matches:
            external = sorted(
                name
                for name, _, _ in alternatives
                if name in external_names and name not in available
            )
            if external:
                external_satisfied.add(external[0])
                continue
            if required:
                raise ValueError(f"unresolved {parent}: {expr}")
            continue
        # Include every satisfying alternative/version to avoid guessing apt policy.
        for p in sorted(
            matches, key=lambda x: (x["Package"], x["Version"], x["Filename"])
        ):
            key = (p["Package"], p["Version"], p["Architecture"], p["Filename"])
            if key in selected:
                continue
            selected[key] = p
            for field in ("Pre-Depends", "Depends", "Recommends"):
                for dep in p.get(field, "").split(","):
                    if dep.strip():
                        pending.append(
                            (dep.strip(), field != "Recommends", p["Package"])
                        )
    return (
        [selected[k] for k in sorted(selected)],
        sorted(base_satisfied),
        sorted(external_satisfied),
        sorted(hook_seeds_absent),
    )


def server_seeds(root, arch):
    manifests = root / "manifests"
    names = [f"installer-base-{arch}.pkgs", f"firmware-{arch}.pkgs"]
    names = [
        n if (manifests / n).is_file() else n.replace(f"-{arch}", "") for n in names
    ]
    names.append("install-extra.pkgs")
    arch_extra = f"install-extra-{arch}.pkgs"
    if (manifests / arch_extra).is_file():
        names.append(arch_extra)
    seeds = {}
    for name in names:
        for line in (manifests / name).read_text().splitlines():
            value = line.split("#", 1)[0].strip()
            if value and value != "ncz-screensavers":
                seeds.setdefault(value, set()).add(name)
    hooks = {
        "libpam-systemd",
        "python3-dbus",
        "ncz-boot-install",
        "initramfs-tools",
        "kmod",
        "gnupg",
        "nftables",
        "wpasupplicant",
        "rsyslog",
        "systemd-zram-generator",
        "apparmor",
        "apparmor-profiles",
        "apparmor-utils",
        "glmark2-x11",
        "glmark2-es2-x11",
        "glmark2-wayland",
    }
    if arch == "arm64":
        hooks.update(("libwayland-server0", "cix-noe-umd"))
    if arch == "amd64":
        hooks.update(("apple-firmware-script", "apple-t2-audio-config"))
    for seed in hooks:
        seeds.setdefault(seed, set()).add("hook")
    return {seed: sorted(origins) for seed, origins in sorted(seeds.items())}


def seed_report(seeds):
    return [{"name": name, "origins": sorted(seeds[name])} for name in sorted(seeds)]


def write_repository(mirror, output, suite, arch, packages):
    index = output / "dists" / suite / "main" / f"binary-{arch}" / "Packages"
    index.parent.mkdir(parents=True, exist_ok=True)
    (output / "pool").mkdir(parents=True, exist_ok=True)
    for p in packages:
        src = mirror / p["Filename"]
        dst = output / p["Filename"]
        if p.get("Size") and int(p["Size"]) != src.stat().st_size:
            raise ValueError(f"package size mismatch: {src}")
        if p.get("SHA256"):
            digest = hashlib.sha256()
            with src.open("rb") as stream:
                for chunk in iter(lambda: stream.read(1024 * 1024), b""):
                    digest.update(chunk)
            if digest.hexdigest() != p["SHA256"]:
                raise ValueError(f"package SHA256 mismatch: {src}")
        dst.parent.mkdir(parents=True, exist_ok=True)
        shutil.copyfile(src, dst)
    payload = "".join(
        "\n".join(f"{k}: {v}" for k, v in p.items()) + "\n\n" for p in packages
    ).encode()
    index.write_bytes(payload)
    with (
        (index.parent / "Packages.gz").open("wb") as f,
        gzip.GzipFile(
            filename="", mode="wb", fileobj=f, mtime=0, compresslevel=9
        ) as gz,
    ):
        gz.write(payload)
    files = [index, index.parent / "Packages.gz"]
    release = output / "dists" / suite / "Release"
    lines = [
        "Origin: NCZ-OS",
        "Label: NCZ-OS offline media",
        f"Suite: {suite}",
        f"Codename: {suite}",
        f"Architectures: {arch}",
        "Components: main",
        "Date: Thu, 01 Jan 1970 00:00:00 +0000",
    ]
    for label, algo in [("MD5Sum", "md5"), ("SHA256", "sha256")]:
        lines.append(label + ":")
        for f in files:
            data = f.read_bytes()
            lines.append(
                f" {hashlib.new(algo, data).hexdigest()} {len(data):16d} {f.relative_to(release.parent)}"
            )
    release.write_text("\n".join(lines) + "\n")


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--mirror", type=Path, required=True)
    ap.add_argument("--status", type=Path, required=True)
    ap.add_argument("--arch", choices=("arm64", "amd64"), required=True)
    ap.add_argument("--suite", required=True)
    ap.add_argument("--output", type=Path, required=True)
    ap.add_argument("--report", type=Path, required=True)
    ap.add_argument(
        "--external-list",
        type=Path,
        help="restrict external NCZ packages to these names",
    )
    args = ap.parse_args()
    root = Path(__file__).resolve().parents[1]
    seeds = server_seeds(root, args.arch)
    external_names = external_ncz_packages(
        root / "manifests/components.tsv", args.arch, args.external_list
    )
    packages, base, external, absent = resolve(
        args.mirror, args.status, args.arch, seeds, external_names
    )
    write_repository(args.mirror, args.output, args.suite, args.arch, packages)
    args.report.write_text(
        json.dumps(
            {
                "arch": args.arch,
                "seeds": seed_report(seeds),
                "base_satisfied": base,
                "external_ncz_apt": external,
                "hook_seeds_absent": absent,
                "packages": [
                    {
                        k: p[k]
                        for k in ("Package", "Version", "Architecture", "Filename")
                    }
                    for p in packages
                ],
            },
            indent=2,
            sort_keys=True,
        )
        + "\n"
    )


if __name__ == "__main__":
    main()
