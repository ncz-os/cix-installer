#!/bin/bash
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
export NCZ_FIXES_OUT=${NCZ_APT_POLICY_OUT:-$root/build/ncz-apt-policy-deb}
exec bash "$root/build/build-ncz-fixes-debs.sh" ncz-apt-policy
