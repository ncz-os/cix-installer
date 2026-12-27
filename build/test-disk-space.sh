#!/bin/bash
set -eu
cd "$(dirname "$0")/.."
NCZ_TMP=$(mktemp -d)
trap 'rm -rf "$NCZ_TMP"' EXIT
NCZ_MEDIA_DIR=$NCZ_TMP
source <(sed -n '/^minimum_bytes() {/,/^}/p' preseed/disk-fs-chooser.sh)
CONVERGED=1 CHOSEN_FS=ext4 WANT_RESCUE_PART=1
echo desktop > "$NCZ_TMP/ncz-profile"
echo 8000000000 > "$NCZ_TMP/expanded-desktop"
printf 'base\tpin\t3000000000\thttps://example.invalid\n' > "$NCZ_TMP/profile-desktop.tsv"
min=$(minimum_bytes)
test "$min" -gt 17000000000
CHOSEN_FS=btrfs
test "$(minimum_bytes)" -gt "$min"
WANT_RESCUE_PART=0
test "$(minimum_bytes)" -lt "$min"
echo server > "$NCZ_TMP/ncz-profile"
if minimum_bytes 2>/dev/null; then exit 1; fi

python3 -B - <<'PY'
from pathlib import Path
import runpy
from unittest.mock import patch

expanded = runpy.run_path('build/iso/write-usb-image.py')['expanded_bytes']
layer = Path('test.squashfs')
suffix = '2026-12-21 19:00 squashfs-root/file with spaces'
with patch('subprocess.check_output') as listing:
    listing.return_value = f'-rw-r--r-- 0/0  5033 {suffix}\n'
    assert expanded(layer) == 8192
    listing.return_value += f"drwxr-xr-x 0/0 24 {suffix}\nlrwxrwxrwx 0/0 6 {suffix} -> target\n"
    assert expanded(layer) == 16384
    for fields in ('0 0 5033', '0/0 2 5033', '0/0 unknown', '0/0'):
        listing.return_value = f'-rw-r--r-- {fields} {suffix}\n'
        try:
            expanded(layer)
        except ValueError as exc:
            assert 'unsquashfs' in str(exc) and str(layer) in str(exc)
        else:
            raise AssertionError(f'accepted unexpected listing: {fields}')
PY
