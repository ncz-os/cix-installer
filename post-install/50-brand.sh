#!/bin/bash
# NCZ-MIXED-HOOK: branding generic; issue SOC label detects Sky1 via uname/cpuinfo (line ~117) (docs/platform-inventory.tsv; runs on every platform, listed in both hooks.list files)
# 50-brand.sh — NCZ-OS release identity (product, version and codename
# from release.conf, e.g. 26.10 "Cygnus").
#
# The RELEASE codename applies to BOTH variants, not just desktop. The
# variant qualifier is just "Desktop" or "Server" (2026-07-27: retired the
# old per-variant codename scheme — those competed with the release name
# instead of qualifying it, and confused which name was "the" product name).
#
# Note: NO `set -e` because pipefail + `find /missing/path | head -1` causes early exit.
# Each step is best-effort; any failure logs and continues.
set +e

RELEASE_FILE=/usr/local/lib/cix-installer/RELEASE
[ -s "$RELEASE_FILE" ] || RELEASE_FILE=/etc/cix-installer/RELEASE
# Test seam (build/test-release-identity.sh): read this release file and
# print the os-release identity strings instead of writing anything.
[ -n "${NCZ_BRAND_PRINT_IDENTITY:-}" ] && RELEASE_FILE="$NCZ_BRAND_PRINT_IDENTITY"
if [ ! -s "$RELEASE_FILE" ]; then
    echo "[50] ERROR: release identity missing; refusing to generate inconsistent branding" >&2
    exit 1
fi
# shellcheck disable=SC1090
. "$RELEASE_FILE"
NCZ_RELEASE_LABEL="$NCZ_PRODUCT_NAME $NCZ_RELEASE_VERSION $NCZ_RELEASE_CODENAME"
# The base system in one phrase. NCZ_BASE_LABEL already names the
# distribution, suite and codename ("Debian Testing (Forky)"); only build
# it from the parts when a release file has no label.
NCZ_BASE_DESCRIPTION="${NCZ_BASE_LABEL:-$NCZ_BASE_NAME $NCZ_BASE_VERSION}"
[ -n "${NCZ_BRAND_PRINT_IDENTITY:-}" ] || [ "$RELEASE_FILE" = /etc/cix-installer/RELEASE ] || \
    install -D -m 0644 "$RELEASE_FILE" /etc/cix-installer/RELEASE
# MAGNETAR SERVER: which medium this install came from (MEDIUM_VARIANT=server, written by
# preseed/late.sh; post-install/lib/ncz-brand.sh decides). Used below for the server identity.
MEDIUM_VARIANT=desktop
_ncz_brand_lib="$(dirname "$0")/lib/ncz-brand.sh"
[ -r "$_ncz_brand_lib" ] || _ncz_brand_lib=/usr/local/lib/cix-installer/post-install/lib/ncz-brand.sh
if [ -r "$_ncz_brand_lib" ] && . "$_ncz_brand_lib"; then
    if [ -n "${NCZ_BRAND_PRINT_IDENTITY:-}" ]; then
        # Test seam: the medium comes from NCZ_BRAND_MEDIUM (default desktop),
        # never from the host running the test.
        MEDIUM_VARIANT="${NCZ_BRAND_MEDIUM:-desktop}"
    else
        MEDIUM_VARIANT=$(ncz_brand_medium_variant /usr/local/lib/cix-installer)
    fi
elif [ -r /usr/local/lib/cix-installer/MEDIUM_VARIANT ]; then
    echo "[50] WARN: no post-install/lib/ncz-brand.sh; a Magnetar Server install keeps the release label" >&2
fi
[ "$MEDIUM_VARIANT" = server ] || echo "[50] $NCZ_RELEASE_LABEL brand identity"

BUILD_ID_VALUE=""
if [ -f /usr/local/lib/cix-installer/BUILD_VERSION ]; then
    BUILD_ID_VALUE=$(tr -cd 'A-Za-z0-9._-' < /usr/local/lib/cix-installer/BUILD_VERSION)
fi
if [ -z "$BUILD_ID_VALUE" ] && [ -f /etc/cix-installer/BUILD_VERSION ]; then
    BUILD_ID_VALUE=$(tr -cd 'A-Za-z0-9._-' < /etc/cix-installer/BUILD_VERSION)
fi
[ -z "$BUILD_ID_VALUE" ] && BUILD_ID_VALUE=unknown

BUILD_DATE_VALUE=""
for _bd in /usr/local/lib/cix-installer/BUILD_DATE /etc/cix-installer/BUILD_DATE; do
    [ -z "$BUILD_DATE_VALUE" ] && [ -f "$_bd" ] && BUILD_DATE_VALUE=$(head -1 "$_bd" 2>/dev/null)
done
[ -z "$BUILD_DATE_VALUE" ] && BUILD_DATE_VALUE="unknown"

VARIANT_FILE=/usr/local/lib/cix-installer/BUILD_VARIANT
VARIANT="desktop"
if [ -n "${NCZ_BRAND_PRINT_IDENTITY:-}" ]; then
    VARIANT="${NCZ_BRAND_VARIANT:-desktop}"
elif [ -f "$VARIANT_FILE" ]; then
    VARIANT=$(tr -d ' \t\r\n' < "$VARIANT_FILE")
fi

# The release codename (release.conf NCZ_RELEASE_CODENAME) is the same for both
# variants — the variant is a qualifier, not a competing name. VERSION_CODENAME
# is the lowercased codename for both so anything
# that keys off it (update channels, the motd banner below) doesn't need to
# know about variants at all.
SKU_NAME="$NCZ_RELEASE_CODENAME"
SKU_LOWER=$(printf '%s' "$NCZ_RELEASE_CODENAME" | tr '[:upper:]' '[:lower:]')
VARIANT_LABEL="Desktop"
if [ "$VARIANT" = "server" ]; then
    VARIANT_LABEL="Server"
fi
# e.g. "NCZ-OS 26.10 Cygnus Desktop, based on Debian Testing (Forky)"
OS_PRETTY_NAME="${NCZ_RELEASE_LABEL} ${VARIANT_LABEL}, based on ${NCZ_BASE_DESCRIPTION}"
OS_VERSION="${NCZ_RELEASE_VERSION} (${SKU_NAME} ${VARIANT_LABEL}, based on ${NCZ_BASE_DESCRIPTION})"
# The console banner first lines (/etc/issue, /etc/issue.net).
# Never a raw token on a login screen (2026-10-26, cyclops: agetty printed
# NCZ_ISSUE_*_PLACEHOLDER before the refresh ran). The first-boot text is
# readable as it stands; ncz-issue-refresh (below) replaces exactly these
# phrases with the real values.
NCZ_ISSUE_SOC_WAIT="(detecting hardware)"
NCZ_ISSUE_IP_WAIT="-"
ISSUE_LINE="${NCZ_RELEASE_LABEL} ${VARIANT_LABEL}  ·  ${NCZ_ISSUE_SOC_WAIT}  (Kernel: \r)"
ISSUE_NET_LINE="${NCZ_RELEASE_LABEL} ${VARIANT_LABEL}  ${NCZ_ISSUE_SOC_WAIT}"

# MAGNETAR SERVER: an install from a Magnetar Server MEDIUM (MEDIUM_VARIANT=server,
# written by preseed/late.sh) is named by its edition everywhere a person reads
# it -- "NCZ-OS 26.10 Magnetar Server" -- and os-release gains VARIANT/VARIANT_ID.
# The edition name comes from post-install/lib/ncz-brand.sh (the one place that
# spells it). The machine identity keys (VERSION_ID, VERSION_CODENAME,
# NCZ_RELEASE_CODENAME, LOGO) stay the release's, as on desktop. A desktop
# medium (including its console-only installs, BUILD_VARIANT=server) is not
# touched by this block: every string above stays as it was.
OS_VARIANT_LINES=""
if [ "$MEDIUM_VARIANT" = server ]; then
    SERVER_LABEL=$(ncz_brand_label server "" "$NCZ_PRODUCT_NAME" "$NCZ_RELEASE_VERSION")
    OS_PRETTY_NAME="${SERVER_LABEL}, based on ${NCZ_BASE_DESCRIPTION}"
    OS_VERSION="${NCZ_RELEASE_VERSION} (${NCZ_SERVER_EDITION}, based on ${NCZ_BASE_DESCRIPTION})"
    # Console text is ASCII (no middle dot) on the server.
    ISSUE_LINE="${SERVER_LABEL} - ${NCZ_ISSUE_SOC_WAIT} - kernel \r"
    ISSUE_NET_LINE="${SERVER_LABEL} ${NCZ_ISSUE_SOC_WAIT}"
    OS_VARIANT_LINES="VARIANT=\"${NCZ_SERVER_EDITION}\"
VARIANT_ID=magnetar-server
"
    echo "[50] Magnetar Server medium: ${SERVER_LABEL}"
fi
# os-release LOGO: the greeter (and boot-splash) look up
# /usr/share/{pixmaps,icons/hicolor/256x256/apps}/$LOGO.png, and 55-greeter.sh
# installs the approved mark at exactly that path (with a legacy ncz.png
# alias). 26.10 is the Cygnus release, so this resolves to
# ncz-os-cygnus.png. (A release whose codename has no shipped logo would
# break this contract — ship the asset before changing the codename.)
if [ -n "${NCZ_BRAND_PRINT_IDENTITY:-}" ]; then
    printf 'PRETTY_NAME=%s\nVERSION=%s\nDISTRIB_DESCRIPTION=%s\n' \
        "$OS_PRETTY_NAME" "$OS_VERSION" "$OS_PRETTY_NAME"
    [ "$MEDIUM_VARIANT" = server ] && printf '%sISSUE=%s\n' "$OS_VARIANT_LINES" "$ISSUE_LINE"
    exit 0
fi

cat > /etc/os-release <<EOF_OS
PRETTY_NAME="${OS_PRETTY_NAME}"
NAME="${NCZ_PRODUCT_NAME}"
VERSION_ID="${NCZ_RELEASE_VERSION}"
BUILD_ID="${BUILD_ID_VALUE}"
VERSION="${OS_VERSION}"
VERSION_CODENAME=${SKU_LOWER}
NCZ_VARIANT=${VARIANT}
NCZ_RELEASE_VERSION="${NCZ_RELEASE_VERSION}"
NCZ_RELEASE_CODENAME="${NCZ_RELEASE_CODENAME}"
NCZ_BASE_VERSION="${NCZ_BASE_VERSION}"
${OS_VARIANT_LINES}ID=ncz
ID_LIKE=debian
HOME_URL="https://gitlab.com/ncz-os"
SUPPORT_URL="https://gitlab.com/ncz-os/cix-installer/-/issues"
BUG_REPORT_URL="https://gitlab.com/ncz-os/cix-installer/-/issues"
LOGO=ncz-os-${SKU_LOWER}
EOF_OS

ln -sf /etc/os-release /usr/lib/os-release 2>/dev/null || true

cat > /etc/lsb-release <<EOF_LSB
DISTRIB_ID=NCZ
DISTRIB_RELEASE=${NCZ_RELEASE_VERSION}
DISTRIB_CODENAME=${SKU_LOWER}
DISTRIB_DESCRIPTION="${OS_PRETTY_NAME}"
EOF_LSB

echo "[50] release identity applied"
