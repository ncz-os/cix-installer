#!/bin/bash
# Install the same boot setup package on both architectures.
# NCZ-MIXED-HOOK: ncz-boot-install supplies the architecture-specific EFI loader.
set -euo pipefail
_pm="$(dirname "$0")/lib/progress-msg.sh"; [ -r "$_pm" ] || _pm=/usr/local/lib/cix-installer/post-install/lib/progress-msg.sh
# shellcheck source=/dev/null
[ -r "$_pm" ] && . "$_pm"
command -v ncz_msg >/dev/null 2>&1 && ncz_msg "Bootloader: writing rEFInd boot entries and syncing the ESP (about a minute; log: /var/log/cix-install/70-bootloader.log)"
# ncz-boot-install depends on ncz-boot-refresh (= its own version). The NCZ repo
# (priority 990) can serve an older pair than the medium's, so a bare install
# picks the repo's ncz-boot-install and conflicts with the already-installed
# medium ncz-boot-refresh. Pin both to the installed ncz-boot-refresh version.
_bv="$(dpkg-query -W -f='${Version}' ncz-boot-refresh 2>/dev/null || true)"
if [ -n "$_bv" ]; then
    DEBIAN_FRONTEND=noninteractive apt-get install -y "ncz-boot-install=$_bv" "ncz-boot-refresh=$_bv"
else
    DEBIAN_FRONTEND=noninteractive apt-get install -y ncz-boot-install
fi
