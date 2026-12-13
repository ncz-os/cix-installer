#!/bin/bash
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
export NCZ_FIXES_OUT=${NCZ_USB_RECOVERY_OUT:-$root/build/usb-recovery-deb}
exec bash "$root/build/build-ncz-fixes-debs.sh" ncz-usb-recovery
