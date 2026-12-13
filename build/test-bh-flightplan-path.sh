#!/bin/bash
# The saver tooling comes from the ncz-screensavers deb, not from this image.
# Hook 58 must not overlay the package's engine, shader or schema, must not
# enable the probe rotation timer (it pins one camera into the saver options),
# and must not stage assets/screensaver in the image.
set -u
ROOT=$(cd "$(dirname "$0")/.." && pwd)
HOOK="$ROOT/post-install/58-screensaver-shader.sh"
FAIL=0
ok()  { echo "ok   $*"; }
bad() { echo "FAIL $*"; FAIL=1; }
[ -f "$HOOK" ] || { bad "hook 58 missing"; exit 1; }
if grep -Eq '^[[:space:]]*(install|cp)[[:space:]].*(blackhole_gles3|blackhole\.frag|gschema\.xml)' "$HOOK"; then
    bad "hook 58 overlays the package's engine, shader or schema"
else
    ok "hook 58 installs no engine, shader or schema"
fi
if grep -Eq '^[[:space:]]*ln .*ncz-bh-flightplan\.timer' "$HOOK"; then
    bad "hook 58 enables ncz-bh-flightplan.timer by default (pins the camera, static views)"
else
    ok "hook 58 leaves ncz-bh-flightplan.timer disabled"
fi
if [ -e "$ROOT/assets/screensaver" ]; then
    bad "assets/screensaver is staged in the image again (the deb is the only source)"
else
    ok "no assets/screensaver staged"
fi
if [ "$FAIL" = 0 ]; then echo "test-bh-flightplan-path: PASS"; else echo "test-bh-flightplan-path: FAIL" >&2; exit 1; fi
