#!/bin/bash
# The package-owned files NCZ changes must already be changed inside the deb, or
# an apt upgrade reverts them.
set -u
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
fails=0
ok() { echo "ok   - $*"; }
bad() { echo "FAIL - $*" >&2; fails=$((fails + 1)); }

grep -q '^ncz_payload_edits "$STAGE"$' "$ROOT/build/build-singularity-deb.sh" \
    && ok "the deb build applies the edits" || bad "the deb build does not apply the edits"
. "$ROOT/build/lib/singularity-payload-edits.sh" || exit 1

hook_css="$(sed -n "/^CORNERCSS='$/,/^'$/p" "$ROOT/post-install/20-desktop.sh" | sed '1d;$d')"
[ -n "$hook_css" ] && [ "$hook_css" = "$(printf '%s' "$NCZ_CORNERCSS")" ] \
    && ok "same CSS as hook 20" || bad "CSS differs from hook 20"

T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
mkdir -p "$T/opt/singularity/bin" "$T/opt/singularity/share/themes/Singularity/gtk-3.0" \
    "$T/opt/singularity/share/themes/Singularity/gtk-4.0"
printf '#!/bin/sh\nsystemctl --user restart --no-block xdg-desktop-portal\necho end\n' \
    > "$T/opt/singularity/bin/singularity-desktop-session"
chmod 0755 "$T/opt/singularity/bin/singularity-desktop-session"
echo '/* theme */' > "$T/opt/singularity/share/themes/Singularity/gtk-3.0/gtk.css"
echo '/* theme */' > "$T/opt/singularity/share/themes/Singularity/gtk-4.0/gtk.css"
ncz_payload_edits "$T" && ncz_payload_edits "$T" || bad "edits failed"
s="$T/opt/singularity/bin/singularity-desktop-session"
[ "$(grep -c '    /usr/local/bin/ncz-wallpaper-session-ready' "$s")" = 1 ] && [ -x "$s" ] \
    && sh -n "$s" && ok "session handoff once, still executable" || bad "session handoff"
[ "$(grep -c 'NCZ-corner-hint-suppress' "$T/opt/singularity/share/themes/Singularity/gtk-4.0/gtk.css")" = 1 ] \
    && [ "$(grep -c 'NCZ-corner-hint-suppress' "$T/opt/singularity/share/themes/Singularity/gtk-3.0/gtk.css")" = 1 ] \
    && ok "CSS appended once" || bad "CSS"
echo '#!/bin/sh' > "$s"
ncz_payload_edits "$T" 2>/dev/null && bad "a session without the hook point was accepted" \
    || ok "a session without the hook point is refused"
[ "$fails" = 0 ]
