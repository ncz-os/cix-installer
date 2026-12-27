#!/bin/sh
# clock-sync.sh -- installer clock correction, in the background, with a hard time bound.
#
# Started once, detached, by the first preseed/early_command run (baked at /ncz/clock-sync.sh, copied to
# /tmp/clock-sync.sh). It replaces two things:
#
#   1. d-i's clock-setup NTP step (preseed.cfg now sets clock-setup/ntp=false). clock-setup runs
#      `rdate -o 123 -nvv 0.debian.pool.ntp.org` IN THE FOREGROUND, between user-setup and disk-detect, and
#      rdate gives every address 15 s. MEASURED 2026-10-06 with the installer's own rdate-udeb binary (copied
#      from the O6N installer) in a network namespace whose default route silently drops packets:
#          one address           15.02 s   "Not enough valid responses received in time"
#          four addresses        60.07 s   (the pool name resolves to four)
#          no route at all        0.001 s  "Network is unreachable"
#      So on any network that filters UDP/123 the menu froze for a minute behind a progress bar. On the
#      measured installs it did not stall: T2 Mac A's syslog shows 13:59:41 -> 13:59:55, but that 14 s is the
#      clock being STEPPED by +14.05 s ("rdate: adjust local clock by 14.046549 seconds"); rdate itself returned
#      within the second (the GU502LV laptop +0.40 s, O6N +0.59 s, same second).
#   2. the inline "refine from the mirror Date header" subshell early_command used to carry. It runs
#      whenever SNTP did not set the clock, whatever the year: on a machine with no usable RTC
#      early_command has already seeded the clock from the build time, so the year looks right while the
#      clock is hours or weeks behind, and apt then refuses every archive index signed after the build.
#
# Order: wait (bounded) for a default route; wait (bounded) for rdate-udeb, which anna installs at
# load-cdrom; try SNTP, each try with a $BOUND s wall-clock limit; a try that FAILS (rdate exits non-zero,
# the network is not ready yet) is repeated every $RETRY_GAP s until one answers or $TOTAL s of trying
# have passed, while a try that gets NO ANSWER within the limit (UDP/123 filtered) is not repeated, so a
# filtered network costs one limit, not several; if SNTP never set the clock, use the HTTP Date header of
# the pinned mirror. One try is not enough: MEASURED 2026-12-23 on an install with no RTC, the default route was up
# 7 s after boot and rdate still got "Network is unreachable" for every address; the same command worked
# moments later. Every path exits 0 and nothing waits on it: the installer menu never blocks on time,
# offline installs simply keep the seeded clock. The installed system syncs with systemd-timesyncd on
# first boot and post-install/44-rtc-sync.sh writes the RTC then.
#
# Test seams: NCZ_CLOCK_LOG, NCZ_CLOCK_TTY, NCZ_CLOCK_TICK, NCZ_CLOCK_ROUTE_WAIT, NCZ_CLOCK_RDATE_WAIT,
# NCZ_CLOCK_BOUND, NCZ_CLOCK_TOTAL, NCZ_CLOCK_RETRY_GAP, NCZ_CLOCK_SERVER, NCZ_CLOCK_URL, NCZ_IP, NCZ_RDATE,
# NCZ_WGET, NCZ_DATE.
LOG="${NCZ_CLOCK_LOG:-/var/log/early_command.log}"
TTY="${NCZ_CLOCK_TTY:-/dev/tty3}"
TICK="${NCZ_CLOCK_TICK:-2}"
ROUTE_WAIT="${NCZ_CLOCK_ROUTE_WAIT:-60}"
RDATE_WAIT="${NCZ_CLOCK_RDATE_WAIT:-90}"
BOUND="${NCZ_CLOCK_BOUND:-20}"
TOTAL="${NCZ_CLOCK_TOTAL:-60}"
RETRY_GAP="${NCZ_CLOCK_RETRY_GAP:-5}"
SERVER="${NCZ_CLOCK_SERVER:-0.debian.pool.ntp.org}"
URL="${NCZ_CLOCK_URL:-http://deb.debian.org/debian/dists/forky/Release}"
IP="${NCZ_IP:-ip}"
RDATE="${NCZ_RDATE:-rdate}"
WGET="${NCZ_WGET:-wget}"
DATE_SET="${NCZ_DATE:-date}"

log() { echo "[ncz-clock] $*" >> "$LOG" 2>/dev/null || true; }

i=0
while [ "$i" -lt "$ROUTE_WAIT" ] ; do
    "$IP" route 2>/dev/null | grep -q "^default" && break
    i=$((i + 1)) ; sleep "$TICK"
done
if ! "$IP" route 2>/dev/null | grep -q "^default" ; then
    log "no default route after $((ROUTE_WAIT * TICK))s; clock left at $(date -u +%FT%TZ) (offline install)"
    exit 0
fi

j=0
while [ "$j" -lt "$RDATE_WAIT" ] && ! command -v "$RDATE" >/dev/null 2>&1 ; do
    j=$((j + 1)) ; sleep "$TICK"
done
# rdate just appeared: give anna one more tick to finish unpacking it before it is executed.
[ "$j" -gt 0 ] && sleep "$TICK"

synced=0
if command -v "$RDATE" >/dev/null 2>&1 ; then
    # $spent counts the seconds this loop itself waited. It cannot be read off the clock: the clock is
    # the thing being corrected.
    spent=0 ; try=0
    while : ; do
        try=$((try + 1))
        "$RDATE" -o 123 -n -s "$SERVER" >> "$LOG" 2>&1 </dev/null &
        pid=$!
        n=0
        while kill -0 "$pid" 2>/dev/null && [ "$n" -lt "$BOUND" ] ; do n=$((n + 1)) ; sleep 1 ; done
        if kill -0 "$pid" 2>/dev/null ; then
            kill "$pid" 2>/dev/null ; sleep 1 ; kill -9 "$pid" 2>/dev/null
        fi
        # The exit status decides, not which branch above ran: rdate may exit 0 in the instant between the
        # liveness check and the kill, and then the clock WAS set (a reaped-later zombie keeps status 0).
        # If rdate is killed after it stepped the clock but before it exited, only the log line below is
        # wrong ("no answer"); the next try, or the HTTP Date header, sets the same time again.
        wait "$pid" 2>/dev/null ; rc=$?
        spent=$((spent + n))
        if [ "$rc" = 0 ] ; then
            synced=1
            log "SNTP $SERVER set the clock: $(date -u +%FT%TZ) (try $try)"
            echo "[ncz-clock] synced $(date -u +%FT%TZ)" > "$TTY" 2>/dev/null || true
            break
        elif [ "$rc" -gt 128 ] ; then
            log "SNTP $SERVER gave no answer within ${BOUND}s (UDP/123 filtered?); stopped it (try $try)"
            break
        else
            log "SNTP $SERVER failed (rc=$rc); clock left at $(date -u +%FT%TZ) (try $try)"
        fi
        spent=$((spent + RETRY_GAP))
        [ "$spent" -lt "$TOTAL" ] || break
        sleep "$RETRY_GAP"
    done
    [ "$synced" = 1 ] || log "SNTP $SERVER did not set the clock in $try tries; trying the mirror Date header"
else
    log "rdate not available after $((RDATE_WAIT * TICK))s; skipping SNTP"
fi

if [ "$synced" = 0 ] ; then
    _hdr=$("$WGET" -S -O /dev/null -T 5 "$URL" 2>&1 | sed -n "s/^[[:space:]]*[Dd][Aa][Tt][Ee]:[[:space:]]*//p" | head -1)
    _conv=$(echo "$_hdr" | awk '{ split("Jan Feb Mar Apr May Jun Jul Aug Sep Oct Nov Dec", a, " ") ; for (i = 1; i <= 12; i++) m[a[i]] = sprintf("%02d", i) ; if ($3 in m) printf "%s-%s-%s %s", $4, m[$3], $2, $5 }')
    if [ -n "$_conv" ] && "$DATE_SET" -u -s "$_conv" >/dev/null 2>&1 ; then
        log "refined from mirror Date header: $(date -u +%FT%TZ)"
        echo "[ncz-clock] refined $(date -u +%FT%TZ)" > "$TTY" 2>/dev/null || true
    fi
fi
exit 0
