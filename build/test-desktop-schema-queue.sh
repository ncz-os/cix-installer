#!/bin/bash
# test-desktop-schema-queue.sh -- the singularity-desktop patch queue must add
# the settings-page-usage and animated-icons keys to the PINNED superproject's
# production schema, with the upstream types and defaults.
#
# Why (2026-11-25, second repin): the pinned superproject 10fe7c5f5387 ships
# neither key in data/dev.sinty.desktop.gschema.xml, so the settings quick-jump
# tiles and the Animated Icons switch are hidden on the deployed image (the
# shell guards both with has_key) and verify-singularity-payload.sh check 6
# fails closed. The keys are carried as the root-repo queue
# assets/singularity/patches/singularity-desktop/ (0001 from upstream 08b2412,
# 0002 from upstream d9c1f60), applied by the same generic patch step in
# build-singularity.sh as every other queue and covered by
# singularity-pins.sh check-patches.
#
# This test applies the queue, in order, to a recorded fixture of the pinned
# superproject file (build/fixtures/singularity-desktop-<pin>/data/...), then
# parses the result as XML and asserts both keys exist with the upstream
# types/defaults. Offline and deterministic; check-patches separately applies
# the queue to the live pinned commit (fail closed when it does not apply).
#
# Re-record the fixture after a superproject pin bump:
#   bash build/singularity-pins.sh clone . <tmp>/sd
#   mkdir -p build/fixtures/singularity-desktop-<new-pin>/data
#   cp <tmp>/sd/data/dev.sinty.desktop.gschema.xml \
#      build/fixtures/singularity-desktop-<new-pin>/data/
# and update PIN_BLOB below (git hash-object of the recorded file).
set -uo pipefail
HERE="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
REPO="$(cd "$HERE/.." && pwd)"
QUEUE="$REPO/assets/singularity/patches/singularity-desktop"
# git blob sha of the pinned file, so a drifted fixture cannot pass silently.
PIN_BLOB="2739e8894d92cf57f6a3dca6dd23862213e74f8a"

pass=0; fail=0
ok()  { printf '  PASS  %s\n' "$1"; pass=$((pass + 1)); }
nok() { printf '  FAIL  %s\n' "$1"; fail=$((fail + 1)); }

PIN="$(bash "$REPO/build/singularity-pins.sh" sha .)" || { echo "FAIL: cannot read the superproject pin"; exit 1; }
FIXTURE="$REPO/build/fixtures/singularity-desktop-$PIN/data/dev.sinty.desktop.gschema.xml"
if [ ! -f "$FIXTURE" ]; then
    echo "FAIL: no recorded fixture of data/dev.sinty.desktop.gschema.xml at pin $PIN" >&2
    echo "      (expected $FIXTURE; re-record it -- see this test's header)" >&2
    exit 1
fi
[ "$(git hash-object "$FIXTURE")" = "$PIN_BLOB" ] \
    && ok "fixture is the pinned superproject file (blob $PIN_BLOB)" \
    || nok "fixture blob drifted from the recorded pinned file"

T="$(mktemp -d "${TMPDIR:-/tmp}/desktop-schema-queue.XXXXXX")"
trap 'rm -rf "$T"' EXIT
mkdir -p "$T/data"
cp "$FIXTURE" "$T/data/dev.sinty.desktop.gschema.xml"

# The fixture must PREDATE both keys: otherwise the queue is not what adds
# them and this test would pass on an already-keyed file.
if python3 - "$FIXTURE" <<'PY'
import sys, xml.etree.ElementTree as ET
root = ET.parse(sys.argv[1]).getroot()
names = {k.get("name") for k in root.iter("key")}
sys.exit(0 if not ({"settings-page-usage", "animated-icons"} & names) else 1)
PY
then ok "the pinned file carries neither key before the queue"
else nok "the pinned file already carries one of the keys (fixture wrong or pin moved)"
fi

echo "== apply the queue in order =="
for p in "$QUEUE"/*.patch; do
    [ -e "$p" ] || { nok "queue is empty: $QUEUE"; continue; }
    if (cd "$T" && git apply "$p" 2>"$T/err"); then
        ok "$(basename "$p") applies to the pinned file"
    else
        nok "$(basename "$p") does NOT apply to the pinned file"
        sed -n '1,3s/^/        /p' "$T/err"
    fi
done

# The build's idempotent replay skips an already-applied patch via
# --reverse --check; the queue must support that too.
for p in "$QUEUE"/*.patch; do
    [ -e "$p" ] || continue
    (cd "$T" && git apply --reverse --check "$p" 2>/dev/null) \
        && ok "$(basename "$p") is reverse-checkable after apply (idempotent replay)" \
        || nok "$(basename "$p") fails --reverse --check after apply"
done

echo "== the patched schema carries both keys with the upstream types/defaults =="
if python3 - "$T/data/dev.sinty.desktop.gschema.xml" <<'PY'
import sys, xml.etree.ElementTree as ET
root = ET.parse(sys.argv[1]).getroot()
keys = {k.get("name"): k for k in root.iter("key")}
want = {"settings-page-usage": ("a{si}", "{}"), "animated-icons": ("b", "true")}
bad = 0
for name, (typ, default) in want.items():
    k = keys.get(name)
    if k is None:
        print(f"  FAIL  {name}: no <key> element in the patched schema"); bad = 1; continue
    if k.get("type") != typ:
        print(f"  FAIL  {name}: type {k.get('type')!r}, upstream defines {typ!r}"); bad = 1
    d = k.find("default")
    if d is None or (d.text or "").strip() != default:
        print(f"  FAIL  {name}: default {None if d is None else d.text!r}, upstream defines {default!r}"); bad = 1
    if bad == 0:
        print(f"  PASS  {name}: type {typ}, default {default}")
sys.exit(bad)
PY
then
    pass=$((pass + 2))
else
    fail=$((fail + 1))
fi

echo "test-desktop-schema-queue: $pass passed, $fail failed"
[ "$fail" = 0 ]