#!/bin/bash
# 05-time-sync.sh — best-effort clock correction before ANY hook touches
# HTTPS (apt, curl, pip). Phase 0 (diag-affordance, non-blocking by design):
# runs before 10-our-kernel.sh, the first hook that needs a working apt.
#
# WHY THIS EXISTS
# ----------------
# Measured live 2026-08-27 on a KVM-gate install: the guest's clock was
# still near-epoch (dpkg.log briefly shows 1970-01-01 timestamps) when
# 10-our-kernel.sh ran, so EVERY HTTPS apt source failed TLS certificate
# verification -- including deb.debian.org itself, not just NCZ-specific
# mirrors. systemd-timesyncd is present and enabled, but its first sync
# had not landed yet: it needs the network up AND a round-trip, and
# nothing before this point waits for it.
#
# 2026-12-23: the old check accepted any clock whose year was 2020 or later.
# A clock that is only hours slow passed it, and apt then refused repository
# metadata signed after that time ("not valid yet"), which ended the install.
# A plausible year says nothing about the hour, so the clock is now always
# compared with a time source:
#
#   1. Network time: SNTP (UDP/123, needs python3), then the Date header of a
#      plain-HTTP request (needs no certificate, so it works however wrong the
#      clock is). The clock is stepped when it differs from network time by
#      more than NCZ_TIME_SYNC_SLACK seconds.
#   2. A floor that needs no network: the image build stamp (BUILD_DATE) and
#      the Date of every repository Release file already on the machine or on
#      the install medium. The true time cannot be earlier than any of them.
#      A network answer earlier than the floor is rejected, and with no usable
#      network time a clock below the floor is raised to it.
#
# Nothing here changes how apt verifies signatures or validity dates; only
# the clock is corrected.
#
# BEST-EFFORT, ALWAYS EXITS 0: an offline or air-gapped install must not
# be blocked or failed by this. If nothing here works, HTTPS-dependent
# hooks downstream still have their own existing non-fatal WARN handling.
#
# Test seams: NCZ_INSTALLER_META, NCZ_BUILD_STAMP_ETC, NCZ_APT_LISTS,
# NCZ_MEDIA_ROOT, NCZ_TIME_SYNC_SLACK, NCZ_TIME_SNTP_SERVERS,
# NCZ_TIME_SNTP_PORT, NCZ_TIME_HTTP_HOSTS; date, curl, python3, ip, hwclock, timedatectl and
# systemctl are taken from PATH.
set -uo pipefail

TAG="[05-time-sync]"
META="${NCZ_INSTALLER_META:-/usr/local/lib/cix-installer}"
STAMP_ETC="${NCZ_BUILD_STAMP_ETC:-/etc/cix-installer}"
APT_LISTS="${NCZ_APT_LISTS:-/var/lib/apt/lists}"
MEDIA="${NCZ_MEDIA_ROOT:-/cdrom}"
SLACK="${NCZ_TIME_SYNC_SLACK:-120}"
SNTP_SERVERS="${NCZ_TIME_SNTP_SERVERS-time.cloudflare.com time.google.com}"
HTTP_HOSTS="${NCZ_TIME_HTTP_HOSTS-http://deb.debian.org http://ftp.debian.org http://http.us.debian.org}"
case "$SLACK" in ""|*[!0-9]*) SLACK=120 ;; esac
SNTP_PORT="${NCZ_TIME_SNTP_PORT:-123}"
case "$SNTP_PORT" in ""|*[!0-9]*) SNTP_PORT=123 ;; esac

is_epoch() { case "${1:-}" in ""|*[!0-9]*) return 1 ;; esac; [ "${#1}" -le 12 ]; }
# to_epoch STRING: seconds since the epoch for a date string, empty when it does not parse
to_epoch() {
    local e
    [ -n "${1:-}" ] || return 0
    e=$(date -u -d "$1" +%s 2>/dev/null) || return 0
    is_epoch "$e" && printf '%s\n' "$e"
}
stamp() { date -u -d "@$1" +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || printf '@%s\n' "$1"; }

# --- floor: the newest time this machine can prove without a network --------
FLOOR=0
FLOOR_SRC=""
raise_floor() { # raise_floor EPOCH SOURCE
    is_epoch "${1:-}" || return 0
    if [ "$1" -gt "$FLOOR" ]; then FLOOR=$1; FLOOR_SRC=$2; fi
}
for _f in "$META/BUILD_DATE" "$STAMP_ETC/BUILD_DATE"; do
    [ -r "$_f" ] || continue
    raise_floor "$(to_epoch "$(head -n1 "$_f" 2>/dev/null | tr -d '\r')")" "image build stamp $_f"
done
# only the two names apt gives repository metadata; files in lists/partial are not read
for _f in "$APT_LISTS"/*_InRelease "$APT_LISTS"/*_Release "$MEDIA"/dists/*/InRelease "$MEDIA"/dists/*/Release \
          "$MEDIA"/ncz-payload/apt-repo/InRelease "$MEDIA"/ncz-payload/apt-repo/Release; do
    [ -f "$_f" ] && [ -r "$_f" ] || continue
    _d=$(sed -n 's/^Date:[[:space:]]*//p' "$_f" 2>/dev/null | head -n1 | tr -d '\r')
    raise_floor "$(to_epoch "$_d")" "repository metadata $_f"
done
unset _f _d

now=$(date -u +%s 2>/dev/null)
is_epoch "$now" || now=0
echo "$TAG clock is $(stamp "$now")"
if [ "$FLOOR" -gt 0 ]; then
    echo "$TAG earliest possible time is $(stamp "$FLOOR") ($FLOOR_SRC)"
else
    echo "$TAG no build stamp or repository metadata found; no lower bound for the clock"
fi

# --- network time ------------------------------------------------------------
NET=""
NET_SRC=""
# accept_net EPOCH SOURCE: keep a network answer unless it is below the floor, or so far
# past it (MAX_AHEAD, ten years) that it is a decoding error or a broken server rather
# than the date of an install from this image.
MAX_AHEAD=315576000
accept_net() {
    is_epoch "${1:-}" && [ "$1" -gt 0 ] || return 1
    if [ "$1" -lt "$FLOOR" ]; then
        echo "$TAG WARN: $2 answered $(stamp "$1"), earlier than the earliest possible time; ignored"
        return 1
    fi
    if [ "$FLOOR" -gt 0 ] && [ "$1" -gt $((FLOOR + MAX_AHEAD)) ]; then
        echo "$TAG WARN: $2 answered $(stamp "$1"), more than ten years after the image was built; ignored"
        return 1
    fi
    NET=$1; NET_SRC=$2
}
sntp_query() { # sntp_query HOST -> epoch on stdout
    timeout 6 python3 -I -c '
import os, socket, struct, sys
info = socket.getaddrinfo(sys.argv[1], int(sys.argv[2]), type=socket.SOCK_DGRAM)[0]
sock = socket.socket(info[0], socket.SOCK_DGRAM)
sock.settimeout(3)
# connected: only the queried address can answer
sock.connect(info[4])
# a random transmit timestamp; the server must return it as the origin timestamp
cookie = os.urandom(8)
sock.send(b"\x23" + 39 * b"\x00" + cookie)
data = sock.recv(512)
if len(data) < 48 or data[24:32] != cookie:
    sys.exit(1)
leap, mode, stratum = data[0] >> 6, data[0] & 7, data[1]
seconds = struct.unpack("!I", data[40:44])[0]
# an unsynchronized server (leap 3), a refusal (stratum 0) or a non-server reply is no time source
if mode != 4 or leap == 3 or not 1 <= stratum <= 15 or seconds == 0:
    sys.exit(1)
# The field is 32 bits and wraps in February 2036 (NTP era 1). The local clock cannot
# choose the era, it is the thing being checked, so a fixed pivot does: a value with
# the top bit set is 1968..2036 (era 0) and is used as it is: December 2026 is
# 4007000000 = 0xEED5xxxx, minus 2208988800 gives 1798000000. One without the top bit
# is 2036..2104 (era 1) and gets 2**32 added first.
if seconds < 0x80000000:
    seconds += 1 << 32
print(seconds - 2208988800)
' "$1" "$SNTP_PORT" 2>/dev/null
}

have_route=1
if command -v ip >/dev/null 2>&1; then
    # captured, not piped into grep -q: under pipefail an early grep exit would read as "no route"
    routes="$(ip -4 route show default 2>/dev/null; ip -6 route show default 2>/dev/null)"
    [ -n "$routes" ] || have_route=0
fi

if [ "$have_route" = 0 ]; then
    echo "$TAG no default route; network time not tried (offline install, or network not up yet)"
else
    if command -v python3 >/dev/null 2>&1; then
        for host in $SNTP_SERVERS; do
            accept_net "$(sntp_query "$host")" "SNTP $host" && break
        done
    fi
    if [ -z "$NET" ]; then
        # A plain-HTTP HEAD request needs no certificate at all, so it works
        # regardless of how wrong the clock is.
        for host in $HTTP_HOSTS; do
            date_hdr=$(timeout 8 curl -fsSI "$host" 2>/dev/null | grep -i '^date:' | head -1 | cut -d' ' -f2- | tr -d '\r')
            accept_net "$(to_epoch "$date_hdr")" "the Date header of $host" && break
        done
    fi
fi

# --- decide ------------------------------------------------------------------
target=""
if [ -n "$NET" ]; then
    diff=$((NET - now)); [ "$diff" -lt 0 ] && diff=$((-diff))
    if [ "$diff" -le "$SLACK" ]; then
        echo "$TAG clock agrees with $NET_SRC (${diff}s apart); no correction"
        exit 0
    fi
    target=$NET
    why="$NET_SRC (clock was ${diff}s off)"
elif [ "$now" -lt "$FLOOR" ]; then
    target=$FLOOR
    why="$FLOOR_SRC; no network time source answered, so the clock may still be slow"
    echo "$TAG WARN: no network time source answered and the clock is earlier than the earliest possible time"
else
    echo "$TAG WARN: no network time source answered — clock left as-is (offline install, or network not up yet); downstream HTTPS hooks will WARN and degrade gracefully"
    exit 0
fi

if date -u -s "@$target" >/dev/null 2>&1; then
    echo "$TAG clock set to $(stamp "$target") from $why"
else
    echo "$TAG WARN: could not set the clock to $(stamp "$target") — clock left as-is"
    exit 0
fi

# Write the corrected time to the RTC if one exists, so it survives a reboot
# mid-install, and nudge timesyncd to take over for the long term now that it
# has a sane starting point.
hwclock -w >/dev/null 2>&1 || true
if command -v timedatectl >/dev/null 2>&1; then
    timedatectl set-ntp true >/dev/null 2>&1 || true
fi
systemctl restart systemd-timesyncd >/dev/null 2>&1 || true

echo "$TAG done"
exit 0
