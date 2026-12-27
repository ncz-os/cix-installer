#!/bin/bash
set -eu
cd "$(dirname "$0")/.."
python3 - <<'PY'
import runpy
from unittest.mock import Mock
v=runpy.run_path('build/iso/patch-initrd-t2-kernel.py')['verify_installer_files']
file=Mock()
file.read_bytes.return_value=b"new"
name="usr/lib/partman/ncz/ncz-partman-check.sh"
v.__globals__.update(_decompress_single_gzip=lambda x:x,_parse_newc_entries=lambda x:x)
for data in (b"old", b"new"):
    try:
        v([dict(name=name,mode=0o100755,payload=data)],{name:file})
    except RuntimeError:
        assert data==b"old"
    else:
        assert data==b"new"
def member(path):
    return dict(name=path, mode=0o100755, payload=b"new")
v([member("./"+name)], {name:file})
for alias in ("./"+name, "././"+name, "/"+name, name.replace("/", "//", 1),
              "ncz/../"+name):
    try:
        v([member(name), member(alias)], {name:file})
    except RuntimeError:
        continue
    raise AssertionError(f"accepted duplicate: {alias}")
PY
if grep -q 'DEBOOTSTRAP_UDEB=.*find' build/build-installer-image.sh; then exit 1; fi
