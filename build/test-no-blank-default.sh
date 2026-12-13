#!/bin/bash
# test-no-blank-default.sh -- NCZ does not turn the screen off on idle by
# default; blanking is a user option.
#
# post-install/20-desktop.sh appends this build's defaults into the
# [dev.sinty.desktop] group of 99-ncz-defaults.gschema.override. The pinned
# desktop schema defaults the panel off after 600s on AC (300s on battery), so
# an NCZ install blanked after ten minutes with the user never asked. The
# override must set screen-blank-ac=0 and screen-blank-battery=0 (0 = never in
# the pinned schema, range 0..86400) and must leave idle-dim-screen and the
# screensaver/lock timers alone.
#
# The gate is the same shape as the other 20-desktop gschema gates
# (build/test-idle-lock-order.sh, build/test-lock-saver-plan.sh): take the
# override block the hook writes, compile it --strict against the RECORDED
# pinned schema (build/fixtures/singularity-desktop-<pin>/), and read the
# effective defaults back with gsettings. No key may be rejected and both blank
# timers must resolve to 0.
#
# Run: bash build/test-no-blank-default.sh      Exit 0 = pass, 1 = fail.
set -u
HERE="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
ROOT="$(cd "$HERE/.." && pwd)"
HOOK="$ROOT/post-install/20-desktop.sh"
# Read the effective defaults from this test's own scratch schema dir, never
# from a schema dir the caller happened to export.
unset GSETTINGS_SCHEMA_DIR
# Never let a host's GLib debug output pollute the gsettings read-back below.
export G_MESSAGES_DEBUG=

pass=0; fail=0
ok()  { pass=$((pass + 1)); echo "ok   $1"; }
bad() { fail=$((fail + 1)); echo "FAIL $1"; }

# GLIB_BIN_DIR may name the directory holding glib-compile-schemas and
# gsettings (a host that keeps them off PATH, e.g. under a multiarch libdir).
# The pinned schema must match these tools, but the test only needs them
# present and executable; the --strict compile below is the real version gate.
GLIB_BIN_DIR="${GLIB_BIN_DIR:-}"
if [ -n "$GLIB_BIN_DIR" ]; then
    GCS="$GLIB_BIN_DIR/glib-compile-schemas"
    GSET="$GLIB_BIN_DIR/gsettings"
else
    GCS="$(command -v glib-compile-schemas || true)"
    GSET="$(command -v gsettings || true)"
fi
if [ ! -x "$GCS" ] || [ ! -x "$GSET" ]; then
    echo "SKIP: glib-compile-schemas/gsettings not installed"
    exit 0
fi

PIN="$(bash "$ROOT/build/singularity-pins.sh" sha . 2>/dev/null)" || {
    echo "FAIL: cannot read the pinned desktop commit" >&2; exit 1; }
# An empty or non-hex result is a failure, not a valid fixture path; catch it
# before FIXTURE is built, not after the fixture check has already failed.
case "$PIN" in
    *[!0-9a-fA-F]*|"")
        echo "FAIL: pinned desktop commit '$PIN' is not a valid sha" >&2; exit 1 ;;
esac
FIXTURE="$ROOT/build/fixtures/singularity-desktop-$PIN/data/dev.sinty.desktop.gschema.xml"
if [ ! -f "$FIXTURE" ]; then
    echo "FAIL: no recorded pinned schema at $FIXTURE" >&2
    exit 1
fi

T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT

# 1. The override block exactly as 20-desktop.sh appends it: the heredoc that
#    writes the non-Cygnus defaults (header included so the block already opens
#    [dev.sinty.desktop] if ever extracted on its own).
awk '/^    cat >> "\$SCHEMADIR\/99-ncz-defaults\.gschema\.override" <<.GSCHEMA.$/ {
        inb = 1; print "[dev.sinty.desktop]"; next }
     inb && /^GSCHEMA$/ { inb = 0; next }
     inb { print }' "$HOOK" > "$T/block"
if [ -s "$T/block" ]; then
    ok "found the 99-ncz-defaults override block in 20-desktop.sh"
else
    bad "could not extract the 99-ncz-defaults override block from 20-desktop.sh"
fi

# 2. The Cygnus-generated block is prepended at install time; stand in for it
#    with the shipped generated file so the two compile together as they ship.
CYGNUS="$ROOT/assets/branding/singularity-theme/99-ncz-cygnus.gschema.override"
[ -f "$CYGNUS" ] && cat "$CYGNUS" > "$T/override" || : > "$T/override"
printf '\n' >> "$T/override"
cat "$T/block" >> "$T/override"

# 3. Both blank timers are set to 0 (never) in the [dev.sinty.desktop] group.
for key in screen-blank-ac screen-blank-battery; do
    line="$(awk -v k="$key" '
        /^\[/ { sect = $0 }
        sect == "[dev.sinty.desktop]" && index($0, k "=") == 1 { print; exit }
    ' "$T/override")"
    if [ "$line" = "$key=0" ]; then
        ok "$key=0 in [dev.sinty.desktop]"
    else
        bad "$key is not 0 in [dev.sinty.desktop] (found '${line:-absent}')"
    fi
done

# 4. The keys that were NOT asked for stay unset in the override, so the pinned
#    schema defaults (suspend, dim, and the 300s lockscreen saver) stand.
for key in idle-dim-screen suspend-idle-ac suspend-idle-battery; do
    if awk -v k="$key" '
        /^\[/ { sect = $0 }
        sect == "[dev.sinty.desktop]" && index($0, k "=") == 1 { f = 1 }
        END { exit !f }' "$T/override"; then
        bad "$key is written by the NCZ override (it must keep the schema default)"
    else
        ok "$key left at the schema default"
    fi
done

# 5. Compile the combination against the recorded pinned schema: no key in the
#    override may be rejected (an unknown key fails --strict for the whole dir).
mkdir -p "$T/schemas"
cp "$FIXTURE" "$T/schemas/dev.sinty.desktop.gschema.xml"
cp "$T/override" "$T/schemas/99-ncz-defaults.gschema.override"
if "$GCS" --strict --dry-run "$T/schemas" >"$T/compile.log" 2>&1; then
    ok "override compiles --strict against the pinned schema (no key rejected)"
else
    bad "override does not compile against the pinned schema" "$(cat "$T/compile.log")"
fi
"$GCS" "$T/schemas" >/dev/null 2>&1 || bad "schema dir does not compile"

# 6. The effective values, as the desktop reads them on a fresh session.
for key in screen-blank-ac screen-blank-battery; do
    got="$(GSETTINGS_SCHEMA_DIR="$T/schemas" GSETTINGS_BACKEND=memory \
        "$GSET" get dev.sinty.desktop "$key" 2>/dev/null)"
    if [ "$got" = "0" ]; then
        ok "effective dev.sinty.desktop $key = 0 (never)"
    else
        bad "effective $key is '${got:-unreadable}', expected 0"
    fi
done
# Dim is derived from the blank time by the shell (0 blank => no dim), so its
# schema default is left as shipped.
got="$(GSETTINGS_SCHEMA_DIR="$T/schemas" GSETTINGS_BACKEND=memory \
    "$GSET" get dev.sinty.desktop idle-dim-screen 2>/dev/null)"
if [ "$got" = "true" ]; then
    ok "idle-dim-screen keeps the schema default (true)"
else
    bad "idle-dim-screen is '${got:-unreadable}', expected the schema default true"
fi

echo "no-blank-default tests: $pass passed, $fail failed"
[ "$fail" = 0 ]
