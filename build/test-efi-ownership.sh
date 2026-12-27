#!/bin/bash
set -eu
! grep -q 'command("efibootmgr", "-b"' packaging/ncz-boot-refresh/refresh || exit 1
python3 -B build/test-esp-refresh.py EspRefreshTests.test_efi_repair_preserves_present_and_protected_entries
