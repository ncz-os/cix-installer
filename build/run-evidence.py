"""Bind retained outputs and independent gate results to a single build."""
import hashlib
import json
import os
import subprocess
import sys
from pathlib import Path

GATES = ("provenance", "secret-scan", "sbom-gate", "kvm-gate")


def digest(path):
    with path.open("rb") as stream:
        return hashlib.file_digest(stream, "sha256").hexdigest()


def inputs(root, run, arch, variant, mode, url):
    def git(*args):
        return subprocess.check_output(["git", "-C", root, *args])
    # Git already ignores the standard checkout staging areas. The host
    # lock can be beside an in-tree run and staging can be redirected to
    # an unignored directory. Exclude only generated files there, never
    # tracked changes or arbitrary files alongside the outputs.
    lock = Path(os.environ.get("NCZ_BUILD_LOCK") or run.parent / ".ncz-build.lock").resolve()
    layers = Path(os.environ.get("NCZ_LAYERS_DIR") or root / "assets/squashfs").resolve()
    archives = {"base.squashfs", "desktop.squashfs", "desktop-hotfix.squashfs"}
    generated = archives | {"desktop.overlay-manifest", "desktop-hotfix.overlay-manifest",
                            "mirror.build-fingerprint", "base.build-fingerprint",
                            "desktop.build-fingerprint", "hotfix.build-fingerprint"}
    packages = ("linux-image-", "linux-headers-")
    if arch == "amd64":
        kernel = Path(os.environ.get("NCZ_AMD64_STAGE_ROOT") or root / "assets/kernel").resolve()
        pools = {kernel / "amd64-stable", kernel / "amd64-next"}
    else:
        packages += ("cixmini-boot_",)
        pools = {Path(os.environ.get("KERNEL_DEBS") or root / "build/kernel-debs").resolve()}

    dirty = hashlib.sha256(git("diff", "--binary", "HEAD", "--"))
    for name in git("ls-files", "--others", "--exclude-standard", "-z").split(b"\0"):
        if not name:
            continue
        path = root / name.decode()
        if path.is_relative_to(run) or path == lock:
            continue
        if path.is_relative_to(layers):
            rel = path.relative_to(layers)
            if len(rel.parts) == 1 and rel.name in generated:
                continue
            if (len(rel.parts) == 2 and rel.parent.name.startswith(".build-")
                    and rel.name in generated | {"owner"}):
                continue
            if rel.parent == Path(".previous") and rel.name.removesuffix(".owner") in archives:
                continue
        if path.parent in pools:
            if arch == "amd64" and path.name in {"KVER", "PKGVERSION"}:
                continue
            if path.name.startswith(packages) and path.name.endswith(f"_{arch}.deb"):
                continue
        if path.is_relative_to(root / "build/.ncz-tmp"):
            continue
        dirty.update(name + b"\0")
        dirty.update(str(path.readlink()).encode() if path.is_symlink() else digest(path).encode())
    return dict(commit=git("rev-parse", "HEAD").decode().strip(), dirty=dirty.hexdigest(),
                arch=arch, variant=variant, mode=mode, url=url, pin=digest(run / "run.pin"))


def outputs(run, image, identity):
    files = {}
    if identity["mode"] == "online":
        for path in sorted((run / "payload").iterdir()):
            if path.is_file():
                files[path.name] = digest(path)
        if not files:
            raise ValueError("missing online payload")
    return dict(inputs=identity, image_sha256=digest(image), payload=files)


def immutable(path, value):
    if path.exists():
        if json.loads(path.read_text()) != value:
            raise ValueError(f"incompatible build evidence in {path}, use a new run directory")
    else:
        with path.open("x") as stream:
            json.dump(value, stream, sort_keys=True)


def verify_receipt(receipt, image, arch, payload):
    doc = json.loads(receipt.read_text())
    manifest = doc["build"]
    identity = manifest["inputs"]
    if (identity["arch"] != arch or identity["variant"] != doc["variant"]
            or manifest["image_sha256"] != digest(image) or not doc["all_required_passed"]):
        raise ValueError("gate receipt does not match image")
    for name in ("provenance", "secret_scan", "sbom", "kvm", "one_kernel", "ui"):
        if doc["gates"][name] != "PASS":
            raise ValueError(f"missing {name} evidence")
    if identity["mode"] == "online":
        if not manifest["payload"]:
            raise ValueError("missing payload evidence")
        if payload.is_symlink() or {p.name for p in payload.iterdir()} != manifest["payload"].keys():
            raise ValueError("payload inventory mismatch")
    for name, expected in manifest["payload"].items():
        path = payload / name
        if Path(name).name != name or path.is_symlink() or not path.is_file() or digest(path) != expected:
            raise ValueError(f"payload mismatch for {name}")


def main(action, directory, *args):
    run = Path(directory).resolve()
    if action == "admit":
        verify_receipt(Path(args[0]), Path(args[1]), args[2], run / "payload")
        return
    identity = run / "inputs.json"
    if action == "init":
        immutable(identity, inputs(Path(args[0]).resolve(), run, *args[1:]))
        return
    image = Path((run / "image.path").read_text().strip())
    if args and args[0] and Path(args[0]).resolve() != image.resolve():
        raise ValueError("different image requested for resume")
    manifest = run / "artifacts.json"
    data = outputs(run, image, json.loads(identity.read_text()))
    if action == "seal":
        immutable(manifest, data)
    elif json.loads(manifest.read_text()) != data:
        raise ValueError("retained image or payload changed")
    if action in GATES:
        with (run / f"{action}.result").open("a") as stream:
            print("artifacts=" + digest(manifest), file=stream)


if __name__ == "__main__":
    main(*sys.argv[1:])
