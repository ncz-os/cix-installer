#!/bin/bash
set -eu
cd "$(dirname "$0")/.."
RUN_DIR=$(mktemp -d)
trap 'rm -rf "$RUN_DIR"' EXIT
eval "$(sed -n '/^ncz_require_payload_published()/,/^}/p' build/build-image.sh)"
NCZ_VARIANT=desktop
ncz_require_payload_published
NCZ_DESKTOP_PAYLOAD=online ncz_require_payload_published 2>/dev/null && exit 1
NCZ_MEDIA_DIR=$RUN_DIR
echo desktop >"$RUN_DIR/MEDIUM_VARIANT"
choose() (
    NCZ_COMP_VARIANT=desktop _NCZ_PROFILE=desktop _OVR_FILTERED=$1 _SAVED= CHOSEN=$2
    eval "$(sed -n '/^# On converged media the profile owns/,/^# Normalised operator record/p' preseed/component-selector.sh)"
    echo "$CHOSEN"
)
[ "$(choose '' mgmt-container,rescue-partition)" = desktop,mgmt-container,rescue-partition ]
[ "$(choose none none)" = none ]
