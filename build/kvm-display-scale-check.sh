#!/bin/bash
# kvm-display-scale-check.sh -- drive the REAL ncz-display-scale helper against
# a fixture of `wlr-randr --json` output and check the session half of the
# Sky1 display-scale fix end to end, without a compositor or a GPU.
#
# Why: the unit tests import the helper as a Python module. This script runs it
# the way 20-desktop.sh's ncz-singularity launcher does -- as an executable,
# with a fake wlr-randr/gsettings on PATH -- so a rename, a shebang break, a
# missing +x or a moved entry point fails here and not on the O6N.
#
# KVM-usable: no X/Wayland session, no root, no Metal/Mali device. Run it
# inside the KVM guest (or on any Linux host) as:
#   build/kvm-display-scale-check.sh
# With a real compositor attached, the same helper can be run by hand:
#   ncz-display-scale policy --mode 3840x2160 --phys 597x336
#
# Exit 0 and one "kvm-display-scale-check: N passed" line on success.
set -u

HERE="$(cd "$(dirname "$0")" && pwd)"
REPO="$(cd "$HERE/.." && pwd)"
HELPER="$REPO/assets/display/ncz-display-scale"
PASS=0
FAIL=0

ok() { PASS=$((PASS + 1)); printf 'ok   %s\n' "$1"; }
bad() { FAIL=$((FAIL + 1)); printf 'FAIL %s\n' "$1"; }
check() { # check <description> <expected> <actual>
    if [ "$2" = "$3" ]; then ok "$1"; else bad "$1 (want '$2', got '$3')"; fi
}

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

# -- fake compositor tools -----------------------------------------------------
# faKe wlr-randr prints the fixture given in $FIXTURE for --json and records the
# setter calls; gsettings records its arguments. Nothing leaves this directory.
mkdir -p "$WORK/bin"
cat > "$WORK/bin/wlr-randr" <<'EOF'
#!/bin/sh
case " $* " in
    *" --json "*)
        cat "$FIXTURE"
        ;;
    *)
        echo "wlr $*" >> "$CALLS"
        [ "${WLRSET_RC:-0}" -eq 0 ] || exit "$WLRSET_RC"
        ;;
esac
EOF
cat > "$WORK/bin/gsettings" <<'EOF'
#!/bin/sh
echo "gs $*" >> "$CALLS"
EOF
chmod +x "$WORK/bin/wlr-randr" "$WORK/bin/gsettings"
export PATH="$WORK/bin:$PATH"
export CALLS="$WORK/calls"
export FIXTURE="$WORK/randr.json"
export XDG_STATE_HOME="$WORK/state" XDG_CONFIG_HOME="$WORK/config" HOME="$WORK/home"

# -- 1. the pure function, called as the session does ------------------------
# Four calibration panels from the task: 4K 27in, 4K 15in laptop, 1080p 24in,
# and a missing EDID. The third field is the cursor px the same scale implies.
check "4K 27in scale" "1.5" "$("$HELPER" policy --mode 3840x2160 --phys 597x336 | cut -d' ' -f1)"
check "4K 15in scale" "2" "$("$HELPER" policy --mode 3840x2160 --phys 344x194 | cut -d' ' -f1)"
check "1080p 24in scale" "1" "$("$HELPER" policy --mode 1920x1080 --phys 527x296 | cut -d' ' -f1)"
check "missing EDID scale" "1" "$("$HELPER" policy --mode 3840x2160 --phys 0x0 2>/dev/null | cut -d' ' -f1)"

MISSING_ERR="$("$HELPER" policy --mode 3840x2160 --phys 0x0 2>&1 >/dev/null)"
case "$MISSING_ERR" in
    *"no physical size"*) ok "missing EDID logs why" ;;
    *) bad "missing EDID logs why (got: $MISSING_ERR)" ;;
esac

# -- 2. the session path applies compositor + GSettings together -------------
# The exact O6N shape: 4K 27in DP-2, arm64, sitting at scale 1.
cat > "$FIXTURE" <<'EOF'
[{"name":"DP-2","make":"Dell Inc.","model":"DELL U2723QE","serial":"ABC123",
  "physical_size":{"width":597,"height":336},"enabled":true,"scale":1.0,
  "modes":[{"width":3840,"height":2160,"refresh":59.997,"preferred":true,"current":true},
           {"width":1920,"height":1080,"refresh":60.0,"preferred":false,"current":false}]}]
EOF
: > "$CALLS"
"$HELPER" session --settle 0 >/dev/null 2>&1
SESSION_RC=$?
check "session exits 0" "0" "$SESSION_RC"
grep -qx 'wlr --output DP-2 --scale 1.5' "$CALLS" \
    && ok "session sets DP-2 to 1.5" || bad "session sets DP-2 to 1.5"
grep -qx 'gs set dev.sinty.desktop output-scale 1.5' "$CALLS" \
    && ok "output-scale follows" || bad "output-scale follows"
grep -qx 'gs set org.gnome.desktop.interface cursor-size 24' "$CALLS" \
    && ok "cursor size follows" || bad "cursor size follows"
if [ -f "$HOME/.config/xsettingsd/xsettingsd.conf" ]; then
    # xsettingsd reads plain "Name value" lines; Xft/DPI is in 1024ths of a
    # dpi, so 144 dpi (scale 1.5) is exactly `Xft/DPI 147456`, nothing else.
    grep -qx 'Xft/DPI 147456' "$HOME/.config/xsettingsd/xsettingsd.conf" \
        && ok "xsettingsd dpi is absolute in home" || bad "xsettingsd dpi is absolute in home"
else
    bad "xsettingsd.conf written under HOME"
fi
if [ -e "$REPO/home" ]; then
    bad "wrote a relative home/ in the repo"
else
    ok "no relative home/ written"
fi

# A hostile USER must not move the home directory out of the prefix.
USER='../../../etc' "$HELPER" apply --scale 1.5 --apply --root "$WORK/prefix" >/dev/null 2>&1
HOSTILE_HOME="$(find "$WORK/prefix" -name xsettingsd.conf 2>/dev/null | wc -l)"
check "a hostile USER stays inside the prefix" "1" "$HOSTILE_HOME"
[ -e "$REPO/home" ] && bad "hostile USER wrote a relative home/" || ok "hostile USER wrote no relative home/"

# A schema dir inherited from the caller is not deleted when none of the
# hardcoded layouts exist on this host.
INH="$(GSETTINGS_SCHEMA_DIR=/vendor/schemas "$HELPER" apply --scale 1.5 2>/dev/null >/dev/null; echo "$?")"
check "apply with an inherited schema dir still succeeds" "0" "$INH"

# -- 3. every session start re-applies (the bug was a one-time record) -------
: > "$CALLS"
"$HELPER" session --settle 0 >/dev/null 2>&1
# the compositor already reports 1.5 now? It does not (the fake still says 1),
# so a second run must again want the scale: that IS the point -- no gate.
grep -q -- '--scale 1.5' "$CALLS" \
    && ok "session start re-applies" || bad "session start re-applies"

# -- 4. a failing wlr-randr still leaves the session consistent -------------
# The compositor refused the scale on DP-2, so the panel keeps its old scale --
# but the cursor and font must match the scale the session is DRIVING toward,
# not the stale one, or the pointer is sized for a density nothing renders at.
# The failure is recorded so the next session start retries it.
: > "$CALLS"
WLRSET_RC=1 "$HELPER" session --settle 0 >/dev/null 2>&1
grep -qx 'gs set dev.sinty.desktop output-scale 1.5' "$CALLS" \
    && ok "failed apply still sets the cursor scale" \
    || bad "failed apply still sets the cursor scale"
grep -qx 'gs set org.gnome.desktop.interface cursor-size 24' "$CALLS" \
    && ok "failed apply still sets the cursor size" \
    || bad "failed apply still sets the cursor size"
grep -rqs '"action": "failed"' "$XDG_STATE_HOME/ncz/display-scale/" \
    && ok "failed apply is recorded for the next session" \
    || bad "failed apply is recorded for the next session"

# -- 5. a saved config keeps the per-output scales but stays consistent ------
# Two outputs, user saved 2x on DP-2 and 1x on HDMI-A-1: the desktop scale the
# cursor and font follow must be the lowest (1), matching what the no-saved
# path would do, and the unnamed/kept output must not be touched.
cat > "$FIXTURE" <<'EOF'
[{"name":"DP-2","make":"Dell Inc.","model":"DELL U2723QE","serial":"ABC123",
  "physical_size":{"width":597,"height":336},"enabled":true,"scale":1.5,
  "modes":[{"width":3840,"height":2160,"refresh":59.997,"preferred":true,"current":true}]},
 {"name":"HDMI-A-1","make":"LG","model":"LG 24","serial":"D1",
  "physical_size":{"width":527,"height":296},"enabled":true,"scale":1.0,
  "modes":[{"width":1920,"height":1080,"refresh":60.0,"preferred":true,"current":true}]}]
EOF
mkdir -p "$XDG_CONFIG_HOME/singularity"
cat > "$XDG_CONFIG_HOME/singularity/displays.json" <<'EOF'
{"monitors":[{"name":"DP-2","scale":2.0,"enabled":true},
             {"name":"HDMI-A-1","scale":1.0,"enabled":true}]}
EOF
: > "$CALLS"
"$HELPER" session --settle 0 >/dev/null 2>&1
grep -qx 'wlr --output DP-2 --scale 2' "$CALLS" \
    && ok "saved: named output takes its saved scale" \
    || bad "saved: named output takes its saved scale"
grep -q 'wlr --output HDMI-A-1' "$CALLS" \
    && bad "saved: already-correct output is left alone" \
    || ok "saved: already-correct output is left alone"
grep -qx 'gs set dev.sinty.desktop output-scale 1' "$CALLS" \
    && ok "saved: desktop scale is the lowest, not the greeter's highest" \
    || bad "saved: desktop scale is the lowest, not the greeter's highest"
grep -qx 'gs set org.gnome.desktop.interface cursor-size 24' "$CALLS" \
    && ok "saved: cursor matches the desktop scale" \
    || bad "saved: cursor matches the desktop scale"

# An output the saved config never names receives its own policy scale (here
# 1x, the same as what the compositor already has), never the saved value.
cat > "$XDG_CONFIG_HOME/singularity/displays.json" <<'EOF'
{"monitors":[{"name":"DP-2","scale":2.0,"enabled":true}]}
EOF
: > "$CALLS"
"$HELPER" session --settle 0 >/dev/null 2>&1
grep -q 'wlr --output HDMI-A-1' "$CALLS" \
    && bad "saved: unnamed output takes its policy scale, not the saved value" \
    || ok "saved: unnamed output takes its policy scale, not the saved value"
rm -f "$XDG_CONFIG_HOME/singularity/displays.json"

# -- 6. the greeter pointer size comes from the same helper -----------------
check "greeter cursor on 4K 27in (logical px: the compositor multiplies by the scale)" "24" "$("$HELPER" cursor 2>/dev/null | tail -n1)"

# An output the driver reports without a name is still counted, not dropped:
# the helper must not crash with a KeyError, and the 1080p-class panel gives
# the 1x baseline (24 px).
cat > "$FIXTURE" <<'EOF'
[{"make":"LG","model":"LG 24","serial":"D1",
  "physical_size":{"width":527,"height":296},"enabled":true,"scale":1.0,
  "modes":[{"width":1920,"height":1080,"refresh":60.0,"preferred":true,"current":true}]}]
EOF
check "cursor on an unnamed output" "24" "$("$HELPER" cursor 2>/dev/null | tail -n1)"

# -- 7. no compositor: 1x baseline, never a hard failure --------------------
# Call the interpreter directly: PATH=/nonexistent would also break the
# helper's own "#!/usr/bin/env python3" shebang, which is not what is tested.
check "cursor without wlr-randr" "24" \
    "$(env PATH=/nonexistent /usr/bin/python3 "$HELPER" cursor 2>/dev/null | tail -n1)"

echo "kvm-display-scale-check: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
