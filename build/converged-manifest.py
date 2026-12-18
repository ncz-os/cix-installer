#!/usr/bin/env python3
"""Create and validate the converged medium index and profile manifests."""
from __future__ import annotations

import argparse
import hashlib
import ipaddress
import json
import re
import sys
from pathlib import Path, PurePosixPath
from urllib.parse import urlsplit

FORMAT_ID = "ncz-converged-medium/v1"
PROFILES = ("desktop", "server")
DESKTOP_NAMES = {"desktop.squashfs", "desktop.overlay-manifest",
                 "desktop-hotfix.squashfs", "desktop-hotfix.overlay-manifest"}


def published_prefix(value: str) -> str:
    """Check a release prefix without contacting the publication host."""
    if not value or re.search(r"[\s\x00-\x1f\x7f\\?#]", value):
        raise ValueError("a public HTTPS payload prefix without a query or fragment is required")
    parts = urlsplit(value)
    host = (parts.hostname or "").lower().rstrip(".")
    if parts.scheme != "https" or not host or parts.username is not None:
        raise ValueError("a public HTTPS payload prefix without credentials is required")
    if parts.port == 0:  # Accessing .port also checks its syntax and range.
        raise ValueError("invalid HTTPS port")
    try:
        address = ipaddress.ip_address(host)
    except ValueError:
        labels = host.split(".")
        if (len(labels) < 2 or labels[-1] in {"local", "localhost", "localdomain", "lan", "internal"}
                or host.endswith(".home.arpa")
                or not re.match(r"[a-z]", labels[-1])
                or not all(re.fullmatch(r"[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?", label)
                           for label in labels)):
            raise ValueError("the HTTPS payload prefix needs a public hostname")
    else:
        if not address.is_global or address.is_multicast or "%" in host:
            raise ValueError("the HTTPS payload prefix cannot use a LAN or local address")
    return value.rstrip("/")


def pin(path: Path, relative: str, url: str | None = None) -> dict:
    if not path.is_file():
        raise ValueError(f"missing layer file: {path}")
    digest = hashlib.sha256()
    size = 0
    with path.open("rb") as stream:
        for block in iter(lambda: stream.read(1 << 20), b""):
            digest.update(block)
            size += len(block)
    result = {"path": relative, "sha256": digest.hexdigest(), "size": size}
    if url:
        result["url"] = url
    return result


def validate(index: dict, profiles: dict[str, dict]) -> None:
    if index.get("format_id") != FORMAT_ID:
        raise ValueError("unsupported format_id")
    base = index.get("base")
    if not valid_pin(base):
        raise ValueError("medium index base pin must include path, sha256, and size")
    if set(profiles) != set(PROFILES):
        raise ValueError("profile manifests must include desktop and server")
    for name in PROFILES:
        manifest = profiles[name]
        if manifest.get("format_id") != FORMAT_ID or manifest.get("profile") != name:
            raise ValueError(f"invalid {name} profile manifest identity")
        if manifest.get("base") != base:
            raise ValueError("base pin must be identical across profiles")
        layers = manifest.get("layers")
        if not isinstance(layers, list) or not layers:
            raise ValueError(f"{name} layers must be a non-empty ordered list")
        for layer in layers:
            if not valid_pin(layer):
                raise ValueError(f"{name} layer pin must include path, sha256, and size")
            rel = PurePosixPath(layer["path"])
            if rel.is_absolute() or ".." in rel.parts:
                raise ValueError(f"layer path must be relative: {layer['path']}")
            if name == "server" and any(part in DESKTOP_NAMES for part in rel.parts):
                raise ValueError("server manifest cannot list desktop layers")


def valid_pin(value: object) -> bool:
    return (isinstance(value, dict) and isinstance(value.get("path"), str)
            and bool(value["path"]) and re.fullmatch(r"[0-9a-f]{64}", str(value.get("sha256", ""))) is not None
            and isinstance(value.get("size"), int) and value["size"] >= 0
            and ("url" not in value or isinstance(value["url"], str)))


def generate(root: Path, output: Path, base_path: str, desktop: list[str],
             server: list[str], urls: dict[str, str] | None = None, *,
             server_root: Path | None = None) -> None:
    urls = urls or {}
    base = pin(root / base_path, base_path, urls.get(base_path))
    profiles = {}
    for name, paths, source in (("desktop", desktop, root),
                                ("server", server, server_root or root)):
        profiles[name] = {"format_id": FORMAT_ID, "profile": name,
                          "base": base,
                          "layers": [pin(source / p, p, urls.get(p)) for p in paths]}
    index = {"format_id": FORMAT_ID, "base": base,
             "profiles": {name: f"{name}.manifest.json" for name in PROFILES}}
    validate(index, profiles)
    output.mkdir(parents=True, exist_ok=True)
    (output / "medium.manifest.json").write_text(json.dumps(index, indent=2, sort_keys=True) + "\n")
    for name, manifest in profiles.items():
        (output / f"{name}.manifest.json").write_text(json.dumps(manifest, indent=2, sort_keys=True) + "\n")


def profile_tsv(doc: dict) -> str:
    """Render the pin list consumed by the d-i shell fetcher."""
    rows = []
    for entry in [doc["base"], *doc["layers"]]:
        fields = [entry["path"], entry["sha256"], str(entry["size"])]
        if "url" in entry:
            fields.append(entry["url"])
        rows.append("\t".join(fields) + "\n")
    return "".join(rows)


def medium_documents(read_file, recorded: dict) -> dict:
    """Read the medium via the gate's partition reader and verify installer pins."""
    if read_file("MEDIUM_VARIANT").strip() != b"converged":
        raise ValueError("missing converged medium marker")
    docs = {key: json.loads(read_file(f"{key}.manifest.json")) for key in ("medium", *PROFILES)}
    if docs != recorded:
        raise ValueError("on-medium manifests differ from the writer receipt")
    validate(docs["medium"], {key: docs[key] for key in PROFILES})
    for key in PROFILES:
        if read_file(f"profile-{key}.tsv") != profile_tsv(docs[key]).encode():
            raise ValueError(f"installer {key} TSV differs from the profile manifest")
    return docs


def verify_online(documents: dict, payload_dir: Path, arch: str,
                  base_url: str | None = None) -> list[str]:
    """Verify the complete online install set. Return its verified filenames."""
    if arch not in ("amd64", "arm64"):
        raise ValueError(f"unsupported converged architecture: {arch}")
    if not isinstance(documents, dict) or set(documents) != {"medium", *PROFILES}:
        raise ValueError("missing converged medium or profile manifests")
    index = documents["medium"]
    profiles = {name: documents[name] for name in PROFILES}
    if not all(isinstance(doc, dict) for doc in documents.values()):
        raise ValueError("manifest must be an object")
    validate(index, profiles)
    if index.get("profiles") != {name: f"{name}.manifest.json" for name in PROFILES}:
        raise ValueError("unexpected profile manifest filenames")
    base = index["base"]
    if base["path"] != "base.squashfs":
        raise ValueError("missing shared base.squashfs")
    prefix = published_prefix(base_url if base_url is not None
                              else base.get("url", "").rsplit("/", 1)[0])
    desktop = ["desktop.squashfs", "desktop.overlay-manifest"]
    hotfix = ["desktop-hotfix.squashfs", "desktop-hotfix.overlay-manifest"]
    if any((payload_dir / name).exists() for name in hotfix):
        desktop += hotfix
    server = [f"ncz-assets-{arch}.tar.gz", f"ncz-pool-{arch}.tar.gz"]
    pins = [base]
    for profile, expected in (("desktop", desktop), ("server", server)):
        layers = profiles[profile]["layers"]
        if [layer["path"] for layer in layers] != expected:
            raise ValueError(f"{profile} layer pins must match the ordered payload set {expected}")
        pins.extend(layers)
    # The gate's HTTP server serves this entire directory. Only the pinned
    # files and their deterministic sha256sum sidecars belong here.
    names = {entry["path"] for entry in pins}
    allowed = names | {f"{name}.sha256" for name in names}
    # The Server pool builder leaves its closure report beside the archive; it
    # is an audit companion, not a pinned layer.
    allowed.add(f"ncz-pool-{arch}.tar.gz.closure.json")
    for path in payload_dir.iterdir():
        if path.name not in allowed or path.is_symlink() or not path.is_file():
            raise ValueError(f"unexpected entry in the online payload directory: {path.name}")
    for entry in pins:
        name = entry["path"]
        expected = pin(payload_dir / name, name, f"{prefix}/{name}")
        if entry != expected or expected["size"] == 0 or type(entry["size"]) is not int:
            raise ValueError(f"{name}: URL, size or sha256 does not match the staged payload")
        sidecar = payload_dir / f"{name}.sha256"
        checksum = f"{entry['sha256']}  {name}\n".encode()
        if sidecar.exists() and (sidecar.stat().st_size != len(checksum) or sidecar.read_bytes() != checksum):
            raise ValueError(f"{name}: checksum sidecar differs from the pin")
    return [entry["path"] for entry in pins]


def verify_cli(argv: list[str]) -> int:
    ap = argparse.ArgumentParser(description="Verify the online converged writer receipt against the staged bytes")
    ap.add_argument("--receipt", required=True, type=Path)
    ap.add_argument("--payload-dir", required=True, type=Path)
    ap.add_argument("--arch", required=True)
    ap.add_argument("--base-url")
    ap.add_argument("--base-sha256", help="digest of the shared layer selected by the build")
    ap.add_argument("--image-sha256", help="measured digest of the finished image")
    args = ap.parse_args(argv)
    try:
        receipt = json.loads(args.receipt.read_text())
        if not isinstance(receipt, dict) or receipt.get("variant") != "converged" or receipt.get("arch") != args.arch:
            raise ValueError("wrong receipt variant or architecture")
        if args.image_sha256 is not None and args.image_sha256 != receipt.get("out_sha256"):
            raise ValueError("writer receipt belongs to different image bytes")
        payload = receipt.get("ncz_payload")
        if not isinstance(payload, dict) or payload.get("desktop_payload") != "online":
            raise ValueError("receipt must record online payload")
        docs = payload.get("converged_manifests")
        names = verify_online(docs, args.payload_dir, args.arch, args.base_url)
        if args.base_sha256 is not None and docs["medium"]["base"]["sha256"] != args.base_sha256:
            raise ValueError("base.squashfs differs from the build's selected shared layer")
    except (ValueError, OSError) as exc:
        print(f"converged-manifest: {exc}", file=sys.stderr)
        return 2
    print("\n".join(names))
    return 0


def main() -> int:
    if sys.argv[1:2] == ["verify-online"]:
        return verify_cli(sys.argv[2:])
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--root", type=Path, required=True)
    ap.add_argument("--output", type=Path, required=True)
    ap.add_argument("--base", required=True)
    ap.add_argument("--desktop-layer", action="append", default=[])
    ap.add_argument("--server-layer", action="append", default=[])
    ap.add_argument("--url", action="append", default=[], metavar="PATH=URL")
    args = ap.parse_args()
    try:
        urls = dict(item.split("=", 1) for item in args.url)
        generate(args.root, args.output, args.base, args.desktop_layer,
                 args.server_layer, urls)
        return 0
    except (ValueError, OSError) as exc:
        print(f"converged-manifest: {exc}", file=sys.stderr)
        return 2


if __name__ == "__main__":
    if sys.argv[1:2] == ["check-prefix"]:
        try:
            if len(sys.argv) != 3:
                raise ValueError("usage: converged-manifest.py check-prefix HTTPS_PREFIX")
            print(published_prefix(sys.argv[2]))
        except ValueError as exc:
            print(f"converged-manifest: {exc}", file=sys.stderr)
            sys.exit(2)
        sys.exit(0)
    raise SystemExit(main())
