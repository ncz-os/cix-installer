#!/bin/bash
# Install the same boot setup package on both architectures.
# NCZ-MIXED-HOOK: ncz-boot-install supplies the architecture-specific EFI loader.
set -euo pipefail
_pm="$(dirname "$0")/lib/progress-msg.sh"; [ -r "$_pm" ] || _pm=/usr/local/lib/cix-installer/post-install/lib/progress-msg.sh
# shellcheck source=/dev/null
[ -r "$_pm" ] && . "$_pm"
command -v ncz_msg >/dev/null 2>&1 && ncz_msg "Bootloader: writing rEFInd boot entries and syncing the ESP (about a minute; log: /var/log/cix-install/70-bootloader.log)"
# The kernel metapackages move this system to later kernels of both lines, and
# ncz-t2-sleep keeps the T2 sleep policy current (hook 64 already wrote it).
# They come from the medium and go first: ncz-boot-install recommends them and
# would otherwise take them, and newer kernels, from the network. The system
# boots without them, so a failure here must not stop the boot setup.
_kernel_pkgs=(ncz-kernel-stable ncz-kernel-next)
[ "$(dpkg --print-architecture)" != amd64 ] || _kernel_pkgs+=(ncz-t2-sleep)
if ! DEBIAN_FRONTEND=noninteractive apt-get \
    -o Dir::Etc::sourcelist=sources.list.d/cixmini-cdrom.list \
    -o Dir::Etc::sourceparts=- \
    install -y --no-install-recommends --no-remove "${_kernel_pkgs[@]}"; then
    echo "[70] ERROR: ${_kernel_pkgs[*]} not installed from the medium; this system will not follow new kernels" >&2
fi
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
