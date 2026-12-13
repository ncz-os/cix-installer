#!/bin/bash
# 58-screensaver-shader.sh -- retire the legacy screensaver overlay.
#
# The Black Hole saver (engine, shader, schema, presets, catalog, probe flight
# plans and the rotation units) is delivered ONLY by the ncz-screensavers deb,
# which hook 59 installs from the NCZ apt repo, so the saver updates through apt
# independently of the OS image. This hook used to overwrite the package's
# engine, shader and schema with copies staged in the image; those copies
# defeated package upgrades (the files no longer matched the package) and are
# gone. The hook name stays so the layer hook lists and the hook ordering do not
# change.
#
# What remains: remove what an older base layer or an earlier build left behind,
# so the package's own files are the only ones. Best effort, idempotent.
set +e

# Unowned copies from the old overlay (the package ships the script and plans
# under /usr/bin and /usr/share/ncz-screensavers now).
rm -f /usr/local/bin/ncz-bh-flightplan-rotate /usr/local/bin/ncz-bh-card
rm -f /usr/local/share/ncz/flight-plans.json
rmdir /usr/local/share/ncz 2>/dev/null

# Overlay backups the old hook made next to the package files.
rm -f /usr/lib/ncz-screensavers/blackhole_gles3.package \
      /usr/share/ncz-screensavers/shaders/blackhole.frag.package \
      /usr/share/glib-2.0/schemas/dev.ncz.screensaver.gschema.xml.package

# Per-user units the old hook seeded; the package ships the units system-wide
# (rotation timer present, not enabled).
for sk in /etc/skel /root /home/*; do
    [ -d "$sk" ] || continue
    U="$sk/.config/systemd/user"
    rm -f "$U/ncz-bh-flightplan.service" "$U/ncz-bh-flightplan.timer" \
          "$U/ncz-bh-card.service" "$U/default.target.wants/ncz-bh-card.service" \
          "$U/timers.target.wants/ncz-bh-flightplan.timer"
done

# The card typeface the old hook copied in, when no package owns it.
for f in /usr/share/fonts/truetype/vt323/VT323-Regular.ttf /usr/share/fonts/truetype/vt323/OFL.txt; do
    [ -f "$f" ] && ! dpkg -S "$f" >/dev/null 2>&1 && rm -f "$f"
done
rmdir /usr/share/fonts/truetype/vt323 2>/dev/null

echo "[58] legacy screensaver overlay retired; the ncz-screensavers package is the only source"
exit 0
