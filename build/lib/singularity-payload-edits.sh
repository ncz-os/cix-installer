# shellcheck shell=bash
# The NCZ changes to files that the ncz-singularity-desktop package owns. They
# are made when the package is built: hook post-install/20-desktop.sh used to
# be the only writer, so an apt upgrade put the unchanged files back. The hook
# keeps the same edits, and skips them when the markers are already present.
# Sourced by build/build-singularity-deb.sh; build/test-singularity-payload-edits.sh
# keeps the text identical to the hook's.

NCZ_CORNERCSS='/* === NCZ-corner-hint-suppress (reversible: delete this block) ============= */
window.corner-hint,
.corner-hint,
.corner-hint-tl, .corner-hint-tr,
.corner-hint-glow, .corner-hint-badge {
  opacity: 0;
  background: transparent;
  background-image: none;
  box-shadow: none;
}
'

# ncz_payload_edits STAGE -- STAGE holds the unpacked opt/singularity tree.
ncz_payload_edits() {
    local stage="$1" session tv css
    session="$stage/opt/singularity/bin/singularity-desktop-session"
    if [ -f "$session" ] && ! grep -q 'ncz-wallpaper-session-ready' "$session"; then
        grep -q 'systemctl --user restart --no-block xdg-desktop-portal' "$session" || {
            echo "ERROR: no place for the wallpaper handoff in $session" >&2; return 1; }
        awk '
            { print }
            /systemctl --user restart --no-block xdg-desktop-portal/ {
                print "if [ -x /usr/local/bin/ncz-wallpaper-session-ready ]; then"
                print "    /usr/local/bin/ncz-wallpaper-session-ready"
                print "fi"
            }
        ' "$session" > "$session.ncz" || return 1
        cat "$session.ncz" > "$session" && rm -f "$session.ncz" || return 1
    fi
    for tv in gtk-3.0 gtk-4.0; do
        css="$stage/opt/singularity/share/themes/Singularity/$tv/gtk.css"
        if [ -f "$css" ] && ! grep -q 'NCZ-corner-hint-suppress' "$css"; then
            printf '%s\n' "$NCZ_CORNERCSS" >> "$css" || return 1
        fi
    done
}
