#!/bin/bash
set -eu
cd "$(dirname "$0")/.."
grep -q '&& sh /tmp/sshd-watcher.sh --allowed' preseed/preseed.cfg
NCZ_CMDLINE=$(mktemp)
export NCZ_CMDLINE
trap 'rm -f "$NCZ_CMDLINE"' EXIT
export NCZ_RA_TMP_FILE=/dev/null NCZ_RA_STATE_FILE=/dev/null
sh preseed/sshd-watcher.sh --allowed
echo ncz_remote_access=off > "$NCZ_CMDLINE"
if sh preseed/sshd-watcher.sh --allowed; then exit 1; fi
if grep -E 'echo .*\$FS_PASS"' post-install/37-failsafe-access.sh; then exit 1; fi
