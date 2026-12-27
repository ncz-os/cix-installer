#!/bin/bash
# shellcheck disable=SC2015
# test-time-sync-floor.sh -- post-install/05-time-sync.sh corrects a clock that is
# wrong by hours, not only one that is wrong by decades.
#
# The defect (2026-12-23): the hook accepted any clock whose year was 2020 or
# later. A clock a few hours slow passed, apt then refused repository metadata
# signed after that time, and the install ended. Contract checked here against
# the real hook, with a fake clock and fake time sources:
#   * network time (SNTP, then an HTTP Date header) is always consulted and the
#     clock is stepped when it is off by more than the slack;
#   * without network time the clock is never left earlier than the image build
#     stamp or the newest repository Release Date on the machine or the medium;
#   * a network answer earlier than that floor is not believed;
#   * a correct clock is left alone, an offline install without a floor is
#     left alone, and the hook always exits 0;
#   * the hook does not touch apt's verification settings.
#
# Run: bash build/test-time-sync-floor.sh      Exit 0 = pass, 1 = fail.
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
HOOK="${NCZ_HOOK_UNDER_TEST:-$ROOT/post-install/05-time-sync.sh}"
T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
REAL_DATE="$(command -v date)"
REAL_PYTHON="$(command -v python3 || true)"
pass=0; fail=0
ok()  { pass=$((pass + 1)); echo "ok   $1"; }
bad() { fail=$((fail + 1)); echo "FAIL $1"; [ -z "${2:-}" ] || sed 's/^/       /' "$2"; }

# Reference instants (UTC).
BUILD=$("$REAL_DATE" -u -d '2026-12-23T12:00:00Z' +%s)     # image build stamp
META_T=$("$REAL_DATE" -u -d '2026-12-23T15:30:00Z' +%s)    # newest Release Date on the machine
TRUE=$("$REAL_DATE" -u -d '2026-12-23T18:00:00Z' +%s)      # the real time
rfc() { LC_ALL=C "$REAL_DATE" -u -d "@$1" '+%a, %d %b %Y %H:%M:%S GMT'; }

# mkbox BOX CLOCK_EPOCH: a sandbox whose clock reads CLOCK_EPOCH
mkbox() {
    local b="$1"
    rm -rf "$b"; mkdir -p "$b/bin" "$b/meta" "$b/etc" "$b/lists" "$b/media/dists/forky"
    echo "$2" > "$b/now"
    cat > "$b/bin/date" <<SH
#!/bin/bash
case " \$* " in
    *" -s "*) for a in "\$@"; do case "\$a" in @*) echo "\${a#@}" > "$b/now"; echo "\${a#@}" >> "$b/set.calls" ;; esac; done ;;
    *" -d "*) exec "$REAL_DATE" "\$@" ;;
    *" +%s "*) cat "$b/now" ;;
    *) exec "$REAL_DATE" "\$@" ;;
esac
SH
    cat > "$b/bin/curl" <<SH
#!/bin/bash
echo "\$*" >> "$b/curl.calls"
[ -e "$b/http.date" ] || exit 7
printf 'HTTP/1.1 200 OK\r\nDate: %s\r\nServer: test\r\n\r\n' "\$(cat "$b/http.date")"
SH
    cat > "$b/bin/python3" <<SH
#!/bin/bash
echo "\$*" >> "$b/sntp.calls"
[ ! -e "$b/sntp.real" ] || exec "$REAL_PYTHON" "\$@"      # the hook's own SNTP client
[ -e "$b/sntp.epoch" ] || exit 1
cat "$b/sntp.epoch"
SH
    cat > "$b/bin/ip" <<SH
#!/bin/bash
[ -e "$b/noroute" ] || echo "default via 192.0.2.1 dev eth0"
SH
    for c in hwclock timedatectl systemctl; do
        printf '#!/bin/bash\necho "%s $*" >> "%s/sys.calls"\n' "$c" "$b" > "$b/bin/$c"
    done
    chmod +x "$b/bin/"*
}
build_stamp() { "$REAL_DATE" -u -d "@$2" +%Y-%m-%dT%H:%M:%SZ > "$1/meta/BUILD_DATE"; }
release() { # release FILE EPOCH : a Release file dated EPOCH
    printf 'Origin: Test\nSuite: forky\nDate: %s\nArchitectures: amd64\n' \
        "$(LC_ALL=C "$REAL_DATE" -u -d "@$2" '+%a, %d %b %Y %H:%M:%S UTC')" > "$1"
}
run_hook() {
    local b="$1"; shift
    env -i PATH="$b/bin:$PATH" \
        NCZ_INSTALLER_META="$b/meta" NCZ_BUILD_STAMP_ETC="$b/etc" \
        NCZ_APT_LISTS="$b/lists" NCZ_MEDIA_ROOT="$b/media" "$@" \
        bash "$HOOK" > "$b/out" 2>&1
    echo $? > "$b/rc"
}
clock() { cat "$1/now"; }
rc0() { [ "$(cat "$1/rc")" = 0 ]; }

# 1. The reported defect: a plausible-looking clock three hours slow.
B="$T/slow-http"; mkbox "$B" $((TRUE - 3 * 3600)); build_stamp "$B" "$BUILD"
rfc "$TRUE" > "$B/http.date"
run_hook "$B"
[ "$(clock "$B")" = "$TRUE" ] && rc0 "$B" && ok "slow clock: stepped to the HTTP Date header although the year looks right" \
    || bad "slow clock: a clock three hours slow was left at $(clock "$B") (want $TRUE)" "$B/out"
grep -q '^hwclock -w' "$B/sys.calls" 2>/dev/null && ok "slow clock: the corrected time is written to the RTC" \
    || bad "slow clock: hwclock -w not called after the step"

# 2. SNTP is tried first and wins when it answers.
B="$T/slow-sntp"; mkbox "$B" $((TRUE - 3 * 3600)); build_stamp "$B" "$BUILD"
echo "$TRUE" > "$B/sntp.epoch"; rfc $((TRUE + 900)) > "$B/http.date"
run_hook "$B"
[ "$(clock "$B")" = "$TRUE" ] && [ ! -e "$B/curl.calls" ] && ok "SNTP: the answer is used and HTTP is not needed" \
    || bad "SNTP: clock $(clock "$B") (want $TRUE) or HTTP was still queried" "$B/out"

# 3. A fast clock is corrected too.
B="$T/fast"; mkbox "$B" $((TRUE + 5 * 3600)); build_stamp "$B" "$BUILD"
rfc "$TRUE" > "$B/http.date"
run_hook "$B"
[ "$(clock "$B")" = "$TRUE" ] && ok "fast clock: stepped back to network time" \
    || bad "fast clock: left at $(clock "$B") (want $TRUE)" "$B/out"

# 4. No network: the clock is never left earlier than the image build stamp.
B="$T/floor-build"; mkbox "$B" $((BUILD - 6 * 3600)); build_stamp "$B" "$BUILD"; : > "$B/noroute"
run_hook "$B"
[ "$(clock "$B")" = "$BUILD" ] && rc0 "$B" && ok "no network: clock raised to the image build stamp" \
    || bad "no network: clock $(clock "$B") is earlier than the build stamp $BUILD" "$B/out"
[ ! -e "$B/curl.calls" ] && [ ! -e "$B/sntp.calls" ] && ok "no network: no default route, no time source is queried" \
    || bad "no network: a time source was queried without a default route"

# 5. ... nor earlier than the newest repository metadata it can see (apt lists).
B="$T/floor-lists"; mkbox "$B" $((BUILD + 600)); build_stamp "$B" "$BUILD"
release "$B/lists/deb.example.org_dists_forky_InRelease" "$META_T"
release "$B/lists/deb.example.org_dists_older_Release" $((META_T - 86400))
run_hook "$B"       # route present, every source unreachable
[ "$(clock "$B")" = "$META_T" ] && ok "no time source: clock raised to the newest Release Date in the apt lists" \
    || bad "no time source: clock $(clock "$B") is earlier than repository metadata $META_T" "$B/out"

# 6. ... including the Release file of the install medium.
B="$T/floor-media"; mkbox "$B" $((BUILD - 3600)); build_stamp "$B" "$BUILD"; : > "$B/noroute"
release "$B/media/dists/forky/Release" "$META_T"
run_hook "$B"
[ "$(clock "$B")" = "$META_T" ] && ok "no network: the install medium's Release Date counts as a floor" \
    || bad "no network: clock $(clock "$B") is earlier than the medium's Release Date $META_T" "$B/out"

# 7. A network answer earlier than the floor is not believed.
B="$T/stale-net"; mkbox "$B" $((BUILD - 7200)); build_stamp "$B" "$BUILD"
rfc $((BUILD - 30 * 86400)) > "$B/http.date"
run_hook "$B"
[ "$(clock "$B")" = "$BUILD" ] && grep -q 'earlier than the earliest possible time; ignored' "$B/out" \
    && ok "stale answer: a time source older than the build stamp is ignored and the floor applies" \
    || bad "stale answer: clock $(clock "$B") (want $BUILD)" "$B/out"

# 8. A correct clock is left alone.
B="$T/good"; mkbox "$B" $((TRUE + 20)); build_stamp "$B" "$BUILD"
rfc "$TRUE" > "$B/http.date"
run_hook "$B"
[ ! -e "$B/set.calls" ] && rc0 "$B" && ok "good clock: within the slack of network time, not touched" \
    || bad "good clock: the clock was stepped" "$B/out"

# 9. Offline with a clock later than every floor: untouched, exit 0.
B="$T/offline-ok"; mkbox "$B" "$TRUE"; build_stamp "$B" "$BUILD"; : > "$B/noroute"
release "$B/lists/x_InRelease" "$META_T"
run_hook "$B"
[ ! -e "$B/set.calls" ] && rc0 "$B" && ok "offline: a clock later than every floor is not touched" \
    || bad "offline: the clock was stepped" "$B/out"

# 10. Offline with nothing to compare against: untouched, exit 0.
B="$T/offline-bare"; mkbox "$B" 86400; : > "$B/noroute"
run_hook "$B"
[ ! -e "$B/set.calls" ] && rc0 "$B" && ok "offline, no stamp, no metadata: clock left as it is, exit 0" \
    || bad "offline bare: unexpected step or exit status $(cat "$B/rc")" "$B/out"

# 11. An unreadable stamp or a malformed Date never becomes a floor.
B="$T/garbage"; mkbox "$B" "$TRUE"; echo 'not a date' > "$B/meta/BUILD_DATE"; : > "$B/noroute"
printf 'Date: tomorrow-ish maybe\n' > "$B/lists/bad_Release"
run_hook "$B"
[ ! -e "$B/set.calls" ] && rc0 "$B" && ok "malformed stamp and Date are ignored" \
    || bad "malformed input moved the clock" "$B/out"

# A network answer decades past the build stamp (a wrapped or broken timestamp) is not believed.
B="$T/farfuture"; mkbox "$B" $((TRUE - 3 * 3600)); build_stamp "$B" "$BUILD"
echo $((TRUE + 68 * 365 * 86400)) > "$B/sntp.epoch"
run_hook "$B"
[ ! -e "$B/set.calls" ] && grep -q 'more than ten years after the image was built; ignored' "$B/out" \
    && ok "far future: an answer decades after the build stamp is ignored" \
    || bad "far future: clock moved to $(clock "$B")" "$B/out"

# 12. A stray file in the apt lists directory, or one still in lists/partial, is no floor.
B="$T/stray"; mkbox "$B" "$BUILD"; build_stamp "$B" "$BUILD"; : > "$B/noroute"; mkdir -p "$B/lists/partial"
release "$B/lists/partial/deb.example.org_dists_forky_InRelease" "$META_T"
release "$B/lists/notes.Release" "$META_T"
run_hook "$B"
[ ! -e "$B/set.calls" ] && ok "apt lists: only *_InRelease and *_Release count, lists/partial is not read" \
    || bad "apt lists: a stray or partial file moved the clock" "$B/out"

# 13. The hook's own SNTP client against a local server (needs python3; UDP on 127.0.0.1).
# sntp_server BOX MODE: answers one query. good = a correct reply for $TRUE;
# origin = the same without echoing the client's timestamp; refuse = stratum 0.
sntp_server() {
    "$REAL_PYTHON" -I -c '
import socket, struct, sys
box, mode, true = sys.argv[1], sys.argv[2], int(sys.argv[3])
s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM); s.bind(("127.0.0.1", 0)); s.settimeout(20)
open(box + "/sntp.port", "w").write(str(s.getsockname()[1]))
try:
    data, peer = s.recvfrom(512)
except socket.timeout:
    sys.exit(0)
origin = data[40:48] if mode != "origin" else bytes(8)
stratum = 0 if mode == "refuse" else 2
if mode == "era1":
    true += 14 * 365 * 86400          # 2040: the 32-bit field has wrapped
reply = bytes([0x24, stratum, 0, 0]) + bytes(20) + origin + bytes(8) + struct.pack("!II", (true + 2208988800) % 2**32, 0)
s.sendto(reply, peer)
' "$1" "$2" "$TRUE" &
    SNTP_PID=$!
    for _ in $(seq 50); do [ -s "$1/sntp.port" ] && return 0; sleep 0.1; done
    return 1
}
if [ -n "$REAL_PYTHON" ]; then
    for mode in good era1 origin refuse; do
        B="$T/sntp-$mode"; mkbox "$B" $((TRUE - 3 * 3600)); : > "$B/sntp.real"
        [ "$mode" = era1 ] || build_stamp "$B" "$BUILD"      # era1: an old image installed in 2040
        if sntp_server "$B" "$mode"; then
            run_hook "$B" NCZ_TIME_SNTP_SERVERS=127.0.0.1 NCZ_TIME_SNTP_PORT="$(cat "$B/sntp.port")"
            kill "$SNTP_PID" 2>/dev/null; wait "$SNTP_PID" 2>/dev/null
            case "$mode" in
                good) [ "$(clock "$B")" = "$TRUE" ] && grep -q 'from SNTP 127.0.0.1' "$B/out" \
                          && ok "SNTP client: a valid server reply sets the clock to the server time (era 0, 2026)" \
                          || bad "SNTP client: valid reply gave clock $(clock "$B") (want $TRUE)" "$B/out" ;;
                era1) [ "$(clock "$B")" = $((TRUE + 14 * 365 * 86400)) ] \
                          && ok "SNTP client: a wrapped timestamp (era 1, 2040) decodes to 2040" \
                          || bad "SNTP client: era 1 reply gave clock $(clock "$B") (want $((TRUE + 14 * 365 * 86400)))" "$B/out" ;;
                origin) [ ! -e "$B/set.calls" ] && ok "SNTP client: a reply that does not echo the request timestamp is rejected" \
                          || bad "SNTP client: a reply with a foreign origin timestamp moved the clock" "$B/out" ;;
                refuse) [ ! -e "$B/set.calls" ] && ok "SNTP client: a stratum 0 refusal is not a time source" \
                          || bad "SNTP client: a stratum 0 reply moved the clock" "$B/out" ;;
            esac
        else
            bad "SNTP client: local test server did not start ($mode)"
        fi
    done
else
    echo "skip SNTP client cases: no python3 on this host"
fi

# 14. The hook corrects the clock only; it never relaxes apt's checks.
if grep -v '^[[:space:]]*#' "$HOOK" | grep -Eiq 'apt-get|apt\.conf|Check-Valid-Until|Check-Date|AllowUnauthenticated|allow-unauthenticated|AllowInsecure|trusted=yes|Max-FutureTime'; then
    bad "static: the hook touches apt or its verification settings"
else
    ok "static: the hook does not touch apt or its verification settings"
fi

echo "----"
echo "PASS=$pass FAIL=$fail"
[ "$fail" = 0 ]
