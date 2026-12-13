#!/bin/bash
# test-desktop-online-release.sh -- the release desktop medium wrapper must be
# the ONLINE mode (NCZ_DESKTOP_PAYLOAD=online): a published https base, never a
# LAN URL, never publishes from the build, and never touches the default
# medium path.
set -uo pipefail
ROOT="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/.." && pwd)"
S="$ROOT/build/build-desktop-online.sh"
FAIL=0
ok()  { echo "ok   $*"; }
bad() { echo "FAIL $*"; FAIL=1; }
[ -x "$S" ] && ok "wrapper present" || bad "wrapper missing"
"$S" --arch amd64 --base-url http://host/x >/dev/null 2>&1 && bad "http base accepted" || ok "http base refused"
"$S" --arch amd64 --base-url https://192.168.1.10/x >/dev/null 2>&1 && bad "LAN base accepted" || ok "LAN base refused"
"$S" --arch arm64 --base-url https://pub.example.invalid/p --plan >/dev/null 2>&1 && ok "public https plan accepted" || bad "public https plan refused"
"$S" --arch arm64 --base-url https://pub.example.invalid/p --plan 2>&1 | grep -q 'does NOT publish' && ok "plan states nothing is published" || bad "plan does not state the no-publish rule"
grep -q 'NCZ_DESKTOP_PAYLOAD=online' "$S" && ok "wrapper uses the online desktop payload mode" || bad "wrapper does not set online mode"
grep -q -- '--no-publish' "$S" && ok "wrapper never publishes" || bad "wrapper could publish"
grep -q 'NCZ_DESKTOP_PAYLOAD_BASE_URL' "$S" && ok "wrapper pins the published base" || bad "wrapper does not pin the base"
# The default desktop medium must stay untouched: the writer default is medium
# and the wrapper is the only place that opts into online.
grep -q '"NCZ_DESKTOP_PAYLOAD", "medium"' "$ROOT/build/iso/write-usb-image.py" \
    && ok "writer default is the self-contained medium" \
    || bad "writer default is not medium"
# The optional desktop-hotfix layer: pinned and published when the build
# produces it, and left alone (medium mode) when absent.
grep -q 'desktop-hotfix.squashfs' "$ROOT/build/iso/write-usb-image.py" \
    && ok "writer handles the desktop-hotfix layer" \
    || bad "writer ignores the desktop-hotfix layer"
grep -q 'desktop-hotfix.squashfs' "$ROOT/build/build-image.sh" \
    && ok "build-image.sh forwards/pins the hotfix layer" \
    || bad "build-image.sh does not cover the hotfix layer"
grep -q 'desktop-hotfix.squashfs' "$ROOT/build/forky-provenance.py" \
    && ok "provenance gate covers the hotfix layer" \
    || bad "provenance gate does not cover the hotfix layer"
if [ "$FAIL" = 0 ]; then echo "test-desktop-online-release: PASS"; else echo "test-desktop-online-release: FAIL" >&2; exit 1; fi
