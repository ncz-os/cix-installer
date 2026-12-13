"""The kernel asset copy never ships the upstream selftests tree.

The 2026-11-24 arm64 image failed the shipped-secret scan on
ncz-payload/assets/kernel/mainline/headers-dir/.../tools/testing/selftests/sgx/sign_key.pem,
an upstream test key that came in with the extracted kernel headers.

Run: python3 -m pytest build/iso/tests/test_asset_kernel_ignore_selftests.py -q
"""

from __future__ import annotations

import importlib.util
import shutil
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[3]
WRITER = REPO_ROOT / "build" / "iso" / "write-usb-image.py"


def _writer():
    spec = importlib.util.spec_from_file_location("write_usb_image", WRITER)
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


def _tree(root: Path) -> Path:
    base = root / "headers-dir" / "lib" / "modules" / "7.4.0-rc4-sky1-ncz" / "build"
    (base / "tools" / "testing" / "selftests" / "sgx").mkdir(parents=True)
    (base / "tools" / "testing" / "selftests" / "sgx" / "sign_key.pem").write_text("k\n")
    (base / "tools" / "testing" / "other").mkdir()
    (base / "tools" / "testing" / "other" / "keep.txt").write_text("x\n")
    (base / "tools" / "include").mkdir()
    (base / "tools" / "include" / "keep.h").write_text("x\n")
    (base / "selftests").mkdir()                # not under tools/testing: stays
    (base / "selftests" / "keep.txt").write_text("x\n")
    return root / "headers-dir"


def test_selftests_dir_is_pruned_only_under_tools_testing(tmp_path):
    w = _writer()
    src = _tree(tmp_path / "src")
    dst = tmp_path / "dst"
    shutil.copytree(src, dst, ignore=w._asset_kernel_ignore)
    b = dst / "lib" / "modules" / "7.4.0-rc4-sky1-ncz" / "build"
    assert not (b / "tools" / "testing" / "selftests").exists()
    assert not list(dst.rglob("sign_key.pem"))
    assert (b / "tools" / "testing" / "other" / "keep.txt").is_file()
    assert (b / "tools" / "include" / "keep.h").is_file()
    assert (b / "selftests" / "keep.txt").is_file()


def test_existing_prunes_still_apply(tmp_path):
    w = _writer()
    assert w._asset_kernel_ignore(str(tmp_path), ["debs", "x.bak", "keep"]) == ["debs", "x.bak"]
