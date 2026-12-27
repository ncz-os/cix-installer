"""Match every installer module to the reviewed Sky1 package."""
import lzma
import runpy
import sys
from pathlib import Path


def verify(root, entries):
    version = (root / "KVER").read_text().strip()
    found = set()
    for entry in entries:
        name = entry["name"].removeprefix("./").removeprefix("usr/")
        if ".ko" not in Path(name).suffixes:
            continue
        if (not name.startswith(f"lib/modules/{version}/") or ".." in Path(name).parts
                or name != Path(name).as_posix() or name in found):
            raise ValueError(name)
        path = root / "usr" / name
        raw = path.read_bytes() if path.is_file() else lzma.open(str(path) + ".xz").read()
        if entry["payload"] != raw:
            raise ValueError(f"module differs from package: {name}")
        found.add(name)
    if not found:
        raise ValueError("no installer modules")


if __name__ == "__main__":
    root = Path(sys.argv[1])
    patcher = runpy.run_path(str(Path(__file__).parent / "iso/patch-initrd-t2-kernel.py"))
    stream = patcher["_decompress_single_gzip"](root / "initrd.gz")
    verify(root, patcher["_parse_newc_entries"](stream))
