#!/bin/bash
# T2 modules t2gmux and t2smc are built by DKMS.
# They need headers for the exact installed kernel release.
# Without those headers, the module build is skipped.
# The T2 machine then boots without its GPUs.
# The image build installs headers for every shipped kernel.
set -euo pipefail

images_file=${1:-}
available_file=${2:-}
if [ -z "$images_file" ]; then
    echo "usage: $0 IMAGE-PACKAGES [AVAILABLE-PACKAGES]" >&2
    exit 2
fi

if [ -n "$available_file" ]; then
    available=$(cat "$available_file") || { echo "T2 headers: cannot read package list $available_file" >&2; exit 1; }
else
    available=$(apt-cache pkgnames linux-headers- 2>/dev/null) || { echo "T2 headers: cannot read configured package indexes" >&2; exit 1; }
fi

while IFS= read -r image; do
    case "$image" in linux-image-*-t2-ncz) ;; *) continue ;; esac
    kver=${image#linux-image-}
    headers="linux-headers-$kver"
    if ! printf '%s\n' "$available" | grep -Fxq "$headers"; then
        echo "T2 headers: ERROR: $headers for shipped kernel $kver is unavailable from configured sources or local package indexes" >&2
        exit 1
    fi
    if dpkg-query -W -f='${Status}' "$headers" 2>/dev/null | grep -qx 'install ok installed'; then
        echo "T2 headers: already installed for $kver"
        continue
    fi
    echo "T2 headers: installing $headers for shipped kernel $kver (downloads disabled)"
    if ! DEBIAN_FRONTEND=noninteractive apt-get install --no-download -y --no-install-recommends "$headers"; then
        echo "T2 headers: ERROR: failed to install $headers for shipped kernel $kver from local package sources" >&2
        exit 1
    fi
done < "$images_file"
