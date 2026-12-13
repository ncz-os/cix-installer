#!/bin/bash
# Started by systemd on USB whole-disk add events. $1 = kernel device name (e.g. sdb).
# Repairs ONLY NCZ install media. See post-install/39-usb-gpt-autofix.sh.
DEV="/dev/$1"
[ -b "$DEV" ] || exit 0
command -v sgdisk >/dev/null 2>&1 || exit 0

VERIFY="$(timeout 30s sgdisk -v "$DEV" 2>&1)"
rc=$?
[ "$rc" -ne 124 ] || { logger -t ncz-usb-gpt-autofix "$DEV verification timed out; skipping repair"; exit 0; }
printf '%s' "$VERIFY" | grep -Eqi "secondary header.*(self-pointer|end of the disk)|backup.*(mismatch|relocat)|not.*at.*end" || exit 0

# IDENTITY GATE: our own partition names, set by build/iso/write-usb-image.py.
# Without this, this helper rewrites the GPT of ANY USB disk that happens to
# show the same benign geometry quirk.
TABLE="$(timeout 30s sgdisk -p "$DEV" 2>/dev/null)"
rc=$?
[ "$rc" -ne 124 ] || { logger -t ncz-usb-gpt-autofix "$DEV identity check timed out; skipping repair"; exit 0; }
case "$TABLE" in
    *NCZDATA*) ;;
    *) exit 0 ;;
esac
case "$TABLE" in
    *NCZESP*) ;;
    *) logger -t ncz-usb-gpt-autofix "$DEV has NCZDATA but no NCZESP -- not our media layout, leaving it alone"; exit 0 ;;
esac

# GEOMETRY GATE: only the backup-header relocation, nothing else. sgdisk -v
# prints one "Problem:" line per fault; if it found more than the one we
# recognise, this disk needs a human, not an automatic rewrite.
PROBLEMS="$(printf '%s\n' "$VERIFY" | grep -ci '^Problem')"
if [ "$PROBLEMS" -gt 1 ]; then
    logger -t ncz-usb-gpt-autofix "$DEV reports $PROBLEMS GPT problems, not just the backup-header offset -- refusing to auto-repair: $(printf '%s' "$VERIFY" | tr '\n' ' ')"
    exit 0
fi

logger -t ncz-usb-gpt-autofix "relocating backup GPT on NCZ install media $DEV"
if REPAIR="$(sgdisk -e "$DEV" 2>&1)"; then
    partprobe "$DEV" >/dev/null 2>&1
    AFTER="$(timeout 30s sgdisk -v "$DEV" 2>&1)"
    rc=$?
    [ "$rc" -ne 124 ] || { logger -t ncz-usb-gpt-autofix "$DEV post-repair verification timed out; stopping"; exit 0; }
    if printf '%s' "$AFTER" | grep -Eqi "secondary header.*(self-pointer|end of the disk)"; then
        logger -t ncz-usb-gpt-autofix "$DEV STILL reports the backup-header offset after sgdisk -e: $(printf '%s' "$AFTER" | tr '\n' ' ')"
    else
        logger -t ncz-usb-gpt-autofix "$DEV repaired"
    fi
else
    logger -t ncz-usb-gpt-autofix "$DEV repair FAILED: $(printf '%s' "$REPAIR" | tr '\n' ' ')"
fi
exit 0
