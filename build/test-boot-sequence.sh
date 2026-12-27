#!/bin/bash
# test-boot-sequence.sh -- regression tests for the 2026-10-06 detection / boot-sequence fixes
#. Each section runs the REAL script (or the real generated heredoc) against stubs:
#
#  A. preseed/net-pick.sh: the "Waiting for a wired network link" loop ends at 5 s when a PCI/USB link is up
#     (was 25 s with a cable-less onboard NIC: GU502LV), at 10 s with no wired adapter at all and says so with a
#     diagnostics hint (was 45 s: O6N in DT PCIe mode saw only lo), and at 20 s with adapters but no carrier
#     (was 45 s; netcfg still waits its own 60 s afterwards). Unchanged: PCI link wins at once, a weak iBridge
#     candidate still gets the PCI settle.
#  B. preseed/clock-sync.sh + preseed.cfg: clock-setup's foreground rdate is off, the helper runs detached from
#     early_command, a silent NTP server is killed after the bound, no route exits at once, and the old
#     year<2020 HTTP-Date refinement still happens when SNTP gives nothing.
#  C. packaged detect-primary-display: the display detector writes the Sky1 card pin
#     (udev master-of-seat rule + Xorg kmsdev) only on aarch64; on x86_64 it only waits for a connected output.
#     The install-time run is arm64-only.
#  D. post-install/33-network.sh: NetworkManager-wait-online is bounded (NM_ONLINE_TIMEOUT 5..20 s) and the
#     greetd drop-in does not order the greeter after network-online.
#  E. preseed/diag-console.sh: alive() is defined before serial_tick first runs.
#
#   bash build/test-boot-sequence.sh            (re-runs itself under busybox sh when busybox is installed)
#   NCZ_BS_ROOT=<tree> bash build/test-boot-sequence.sh   (run against another checkout, e.g. the base commit)
set -uo pipefail
HERE="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
ROOT="${NCZ_BS_ROOT:-$(cd "$HERE/.." && pwd)}"
PRE="$ROOT/preseed"
SHX="${NCZ_TEST_SH:-sh}"
W="$(mktemp -d "${TMPDIR:-/tmp}/boot-sequence.XXXXXX")"
trap 'rm -rf "$W"' EXIT
PASS=0; FAILS=0
ok()    { echo "ok   $1"; PASS=$((PASS+1)); }
bad()   { echo "FAIL $1"; FAILS=$((FAILS+1)); }
check() { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1: got '$2' want '$3'"; fi; }
echo "-- root: $ROOT  shell: $SHX"

# ---------------------------------------------------------------- A. net-pick ---------------------------------------
echo "== A. net-pick.sh wait bounds"
# mksys DIR SPEC... ; SPEC = name:kind:carrier, kind = pci|usb|ibridge|wifi
mksys() {
    local d=$1; shift; rm -rf "$d"; mkdir -p "$d/net/lo" "$d/pci"
    local spec name kind car n=0
    for spec in "$@"; do
        name=${spec%%:*}; kind=${spec#*:}; car=${kind#*:}; kind=${kind%%:*}; n=$((n+1))
        mkdir -p "$d/net/$name"; echo "$car" > "$d/net/$name/carrier"
        case "$kind" in
            pci) mkdir -p "$d/pci/0000:3c:0$n.0" "$d/devices/pci0000:00/0000:3c:0$n.0"
                 echo 0x020000 > "$d/pci/0000:3c:0$n.0/class"
                 ln -s "$d/devices/pci0000:00/0000:3c:0$n.0" "$d/net/$name/device" ;;
            usb) mkdir -p "$d/devices/pci0000:00/0000:00:14.0/usb1/1-$n/1-$n:1.0"
                 ln -s "$d/devices/pci0000:00/0000:00:14.0/usb1/1-$n/1-$n:1.0" "$d/net/$name/device" ;;
            ibridge) echo "ac:de:48:00:11:22" > "$d/net/$name/address" ;;
            wifi) mkdir -p "$d/net/$name/wireless" ;;
        esac
    done
}
# netpick TAG SYSDIR -> runs the real scan with every wait at its DEFAULT (only the tick is 0)
netpick() { local tag=$1 sys=$2
    NCZ_CONFMODULE=/dev/null NCZ_SYS_NET="$sys/net" NCZ_SYS_PCI="$sys/pci" NCZ_NET_STATE="$W/picked.$tag" \
        NCZ_NET_TICK=0 NCZ_NET_TTY="$W/tty.$tag" NCZ_IP=true timeout 60 $SHX "$PRE/net-pick.sh" scan > "$W/log.$tag" 2>&1
}
after() { sed -n 's/.* after \([0-9][0-9]*\)s.*/\1/p' "$W/log.$1" | tail -1; }

mksys "$W/s1" eno2:pci:0 enx00e05c6701d5:usb:1
netpick a1 "$W/s1"
check "GU502LV shape: USB link up, cable-less onboard NIC -> picks the USB NIC" "$(cat "$W/picked.a1")" "enx00e05c6701d5"
s=$(after a1); [ -n "$s" ] && [ "$s" -le 10 ] && ok "GU502LV shape: settles in ${s}s (<= 10 s; was 25 s)" || bad "GU502LV shape settled after '${s}'s, want <= 10 (log: $(tail -1 "$W/log.a1"))"

mksys "$W/s2" eno2:pci:1 enx00e05c6701d5:usb:1
netpick a2 "$W/s2"
check "PCI link up wins at once" "$(cat "$W/picked.a2"):$(after a2)" "eno2:1"

mksys "$W/s3"
netpick a3 "$W/s3"
s=$(after a3); [ -n "$s" ] && [ "$s" -le 10 ] && ok "no wired adapter (O6N: only lo): stops after ${s}s (<= 10; was 45)" || bad "no adapter: stopped after '${s}'s, want <= 10"
grep -q 'No wired network adapter was detected' "$W/tty.a3" && ok "no wired adapter: the screen says so" || bad "no wired adapter: no 'No wired network adapter' message"
grep -q 'Alt+F4' "$W/tty.a3" && grep -q 'serial console' "$W/tty.a3" && ok "no wired adapter: message carries the Alt+F4 / serial diagnostics hint" || bad "no wired adapter: diagnostics hint missing"
check "no wired adapter: nothing is pinned (netcfg stays auto)" "$(cat "$W/picked.a3")" ""

mksys "$W/s4" wlan0:wifi:1
netpick a4 "$W/s4"
s=$(after a4); [ -n "$s" ] && [ "$s" -le 10 ] && ok "wireless only counts as no wired adapter (${s}s)" || bad "wireless only: stopped after '${s}'s"

mksys "$W/s5" eno2:pci:0 enp49s0:pci:0
netpick a5 "$W/s5"
s=$(after a5); [ -n "$s" ] && [ "$s" -ge 13 ] && [ "$s" -le 20 ] && ok "adapters, no carrier: gives up after ${s}s (13..20; was 45; slowest measured autoneg 13 s)" || bad "no carrier: gave up after '${s}'s, want 13..20"
check "adapters, no carrier: nothing pinned" "$(cat "$W/picked.a5")" ""

mksys "$W/s6" eno2:pci:0 enxacde48001122:ibridge:1
netpick a6 "$W/s6"
s=$(after a6); [ -n "$s" ] && [ "$s" -ge 20 ] && ok "only a weak iBridge link: still waits for the PCI NIC (${s}s, unchanged)" || bad "iBridge-only settled early after '${s}'s"

mksys "$W/s7" enxacde48001122:ibridge:1 enx00e04c684081:usb:1
netpick a7 "$W/s7"
check "T2 shape: the real USB adapter beats the always-up iBridge" "$(cat "$W/picked.a7")" "enx00e04c684081"
s=$(after a7); [ -n "$s" ] && [ "$s" -le 5 ] && ok "T2 shape: settles in ${s}s (<= 5)" || bad "T2 shape settled after '${s}'s"

# ---------------------------------------------------------------- B. clock ------------------------------------------
echo "== B. clock-sync.sh + clock-setup"
CFG="$PRE/preseed.cfg"
grep -qE '^d-i clock-setup/ntp boolean false$' "$CFG" && ok "preseed: clock-setup/ntp=false (no foreground rdate)" || bad "preseed: clock-setup/ntp is not false"
EARLY=$(awk '/^d-i preseed\/early_command string/{f=1} f{print} f && !/\\$/{exit}' "$CFG" | tr -d '\n\\')
case "$EARLY" in *'sh /tmp/clock-sync.sh </dev/null'*'& fi'*) ok "early_command starts clock-sync.sh detached (&)" ;; *) bad "early_command does not start clock-sync.sh in the background" ;; esac
case "$EARLY" in *'wget -S -O /dev/null'*) bad "early_command still carries the inline wget Date subshell" ;; *) ok "inline wget Date subshell moved out of early_command" ;; esac
grep -qE '^[[:space:]]*"clock-sync\.sh",' "$ROOT/build/iso/patch-initrd-t2-kernel.py" && ok "clock-sync.sh is baked into the initrd" || bad "clock-sync.sh missing from BAKED_HELPERS"

if [ -f "$PRE/clock-sync.sh" ]; then
    mkdir -p "$W/cbin"
    printf '#!/bin/sh\n[ "$1" = route ] && cat "%s/route" 2>/dev/null\nexit 0\n' "$W" > "$W/cbin/ip"
    printf '#!/bin/sh\necho $$ > "%s/rdate.pid"\nsleep 30\n' "$W" > "$W/cbin/rdate-hang"
    printf '#!/bin/sh\necho "rdate: adjust local clock by 0.5 seconds"\nexit 0\n' > "$W/cbin/rdate-ok"
    printf '#!/bin/sh\necho "  Date: Tue, 06 Oct 2026 16:32:01 GMT" >&2\nexit 0\n' > "$W/cbin/wget"
    printf '#!/bin/sh\necho "$*" >> "%s/date-set"\nexit 0\n' "$W" > "$W/cbin/date-set"
    chmod +x "$W/cbin/"*
    clk() { local tag=$1; shift
        env NCZ_CLOCK_LOG="$W/clog.$tag" NCZ_CLOCK_TTY=/dev/null NCZ_CLOCK_TICK=0 NCZ_IP="$W/cbin/ip" \
            NCZ_WGET="$W/cbin/wget" NCZ_DATE="$W/cbin/date-set" NCZ_CLOCK_RETRY_GAP=0 "$@" timeout 60 $SHX "$PRE/clock-sync.sh"; }

    : > "$W/route"
    t0=$(date +%s); clk b1 NCZ_CLOCK_ROUTE_WAIT=3 NCZ_RDATE="$W/cbin/rdate-ok"; rc=$?; t1=$(date +%s)
    check "no route: exits 0" "$rc" 0
    [ $((t1 - t0)) -le 2 ] && ok "no route: returns at once ($((t1 - t0)) s)" || bad "no route took $((t1 - t0)) s"
    grep -q 'no default route' "$W/clog.b1" && ok "no route: logged as offline" || bad "no route: not logged"

    echo "default via 192.0.2.1 dev enp1s0" > "$W/route"
    rm -f "$W/date-set"
    t0=$(date +%s); clk b2 NCZ_CLOCK_BOUND=2 NCZ_RDATE="$W/cbin/rdate-hang"; rc=$?; t1=$(date +%s)
    check "silent NTP server: exits 0" "$rc" 0
    # 2 s bound + 1 s TERM grace = 3-4 s by the second clock, and no second try after a silent one;
    # a helper that ignored the bound would take the stub's 30 s.
[ $((t1 - t0)) -le 5 ] && ok "silent NTP server: stopped by the bound ($((t1 - t0)) s for a 2 s bound)" || bad "silent NTP server took $((t1 - t0)) s (want <= 5)"
    grep -q 'no answer within 2s' "$W/clog.b2" && ok "silent NTP server: logged" || bad "silent NTP server: not logged"
    check "silent NTP server: not tried again" "$(grep -c 'no answer within' "$W/clog.b2")" 1
    check "silent NTP server: set from the mirror Date header" "$(cat "$W/date-set" 2>/dev/null)" "-u -s 2026-10-06 16:32:01"
    p=$(cat "$W/rdate.pid" 2>/dev/null); if [ -n "$p" ] && kill -0 "$p" 2>/dev/null; then bad "silent NTP server: rdate $p still running"; kill -9 "$p" 2>/dev/null; else ok "silent NTP server: rdate was killed"; fi

    rm -f "$W/date-set"
    clk b3 NCZ_RDATE="$W/cbin/rdate-ok"
    grep -q 'set the clock' "$W/clog.b3" && ok "answering NTP server: clock set" || bad "answering NTP server: not logged as set"
    [ ! -e "$W/date-set" ] && ok "answering NTP server: HTTP Date not used" || bad "answering NTP server: clock was stepped again from HTTP Date"
    printf '#!/bin/sh\necho "rdate: Unable to get a reasonable time estimate" >&2\nexit 1\n' > "$W/cbin/rdate-fail"; chmod +x "$W/cbin/rdate-fail"
    rm -f "$W/date-set"
    clk b3f NCZ_CLOCK_TOTAL=3 NCZ_CLOCK_RETRY_GAP=1 NCZ_RDATE="$W/cbin/rdate-fail"
    grep -q 'failed (rc=1)' "$W/clog.b3f" && ok "refusing NTP server: logged as failed, not as a timeout" || bad "refusing NTP server: not logged as failed (rc=1)"
    # Each try costs the 1 s gap plus up to 1 s of waiting for rdate to exit, so a 3 s total allows 2 or 3 tries.
    nf=$(grep -c 'failed (rc=1)' "$W/clog.b3f")
    [ "$nf" -ge 2 ] && [ "$nf" -le 3 ] && ok "refusing NTP server: tried again, then stopped at the time bound ($nf tries in 3 s)" || bad "refusing NTP server: $nf tries (want 2 or 3)"
    grep -q 'did not set the clock' "$W/clog.b3f" && ok "refusing NTP server: giving up is logged" || bad "refusing NTP server: giving up not logged"
    check "refusing NTP server + plausible clock: set from the mirror Date header" "$(cat "$W/date-set" 2>/dev/null)" "-u -s 2026-10-06 16:32:01"

    # The network is not usable for the first moments after the default route appears: the first two
    # tries fail, the third answers. The clock must come from SNTP and the retries must stop there.
    printf '#!/bin/sh\nc=$(cat "%s/rdate.n" 2>/dev/null || echo 0); c=$((c + 1)); echo "$c" > "%s/rdate.n"\n[ "$c" -ge 3 ] && exit 0\necho "rdate: Unable to send NTP packet to server: Network is unreachable" >&2\nexit 1\n' "$W" "$W" > "$W/cbin/rdate-late"; chmod +x "$W/cbin/rdate-late"
    rm -f "$W/date-set" "$W/rdate.n"
    clk b3l NCZ_RDATE="$W/cbin/rdate-late"
    check "NTP unreachable at first: answered on the third try" "$(cat "$W/rdate.n" 2>/dev/null)" 3
    grep -q 'set the clock' "$W/clog.b3l" && ok "NTP unreachable at first: clock set by SNTP" || bad "NTP unreachable at first: clock not set"
    [ ! -e "$W/date-set" ] && ok "NTP unreachable at first: HTTP Date not used" || bad "NTP unreachable at first: HTTP Date used although SNTP answered"

    rm -f "$W/date-set"
    clk b4 NCZ_CLOCK_RDATE_WAIT=2 NCZ_RDATE="$W/cbin/no-such-rdate"
    check "no rdate: set from the mirror Date header" "$(cat "$W/date-set" 2>/dev/null)" "-u -s 2026-10-06 16:32:01"
    printf '#!/bin/sh\nexit 4\n' > "$W/cbin/wget-fail"; chmod +x "$W/cbin/wget-fail"
    rm -f "$W/date-set"
    clk b5 NCZ_CLOCK_RDATE_WAIT=2 NCZ_RDATE="$W/cbin/no-such-rdate" NCZ_WGET="$W/cbin/wget-fail"; rc=$?
    check "no rdate + unreachable mirror: exits 0" "$rc" 0
    [ ! -e "$W/date-set" ] && ok "no rdate + unreachable mirror: clock left as seeded" || bad "clock was stepped with no time source"
else
    bad "preseed/clock-sync.sh does not exist"
fi

# ---------------------------------------------------------------- C. display pin ------------------------------------
echo "== C. packaged display detector Sky1 pin is aarch64-only"
HOOK="$ROOT/packaging/ncz-boot-fixes/root/usr/lib/ncz/detect-primary-display"
cp "$HOOK" "$W/det.sh"
[ -s "$W/det.sh" ] && ok "packaged detect-primary-display is present" || bad "packaged detect-primary-display is missing"
detrun() { local arch=$1 r="$W/root.$1"
    rm -rf "$r"; mkdir -p "$r/sys/class/drm/card1-eDP-1" "$r/etc/X11" "$r/etc/udev/rules.d" "$r/var/log" "$r/bin"
    echo connected > "$r/sys/class/drm/card1-eDP-1/status"
    printf '#!/bin/sh\necho %s\n' "$arch" > "$r/bin/uname"; printf '#!/bin/sh\nexit 0\n' > "$r/bin/udevadm"; chmod +x "$r/bin/"*
    sed -e "s#/sys/class/drm#$r/sys/class/drm#g" -e "s#/etc/X11#$r/etc/X11#g" -e "s#/etc/udev#$r/etc/udev#g" \
        -e "s#/var/log#$r/var/log#g" -e "s#/run/udev#$r/run/udev#g" "$W/det.sh" > "$r/det.sh"
    PATH="$r/bin:$PATH" timeout 60 sh "$r/det.sh"
}
detrun x86_64
[ ! -e "$W/root.x86_64/run/udev/rules.d/73-cixmini-primary-display.rules" ] && ok "x86_64: no master-of-seat udev pin written" || bad "x86_64: Sky1 udev master-of-seat pin written (MacBookPro16,1/GU502LV leak)"
[ ! -e "$W/root.x86_64/etc/X11/xorg.conf.d/10-cixmini-primary-display.conf" ] && ok "x86_64: no Xorg kmsdev pin written" || bad "x86_64: Sky1 Xorg kmsdev pin written"
grep -q 'connected: card1 (eDP-1)' "$W/root.x86_64/var/log/ncz-display-detect.log" 2>/dev/null && ok "x86_64: still waits for and logs the connected output" || bad "x86_64: connected output not detected/logged"
detrun aarch64
grep -q 'KERNEL=="card0", TAG-="master-of-seat"' "$W/root.aarch64/run/udev/rules.d/73-cixmini-primary-display.rules" 2>/dev/null && ok "aarch64: Sky1 pin unchanged (other cards lose master-of-seat)" || bad "aarch64: Sky1 udev pin missing"
grep -q 'kmsdev" "/dev/dri/card1"' "$W/root.aarch64/etc/X11/xorg.conf.d/10-cixmini-primary-display.conf" 2>/dev/null && ok "aarch64: Xorg kmsdev pin unchanged" || bad "aarch64: Xorg pin missing"
# The package no longer runs detection at install time; systemd runs it on arm64.
UNIT="$ROOT/packaging/ncz-boot-fixes/root/usr/lib/systemd/system/cix-detect-display.service"
grep -qx 'ConditionArchitecture=arm64' "$UNIT" && grep -qx 'ExecStart=/usr/lib/ncz/detect-primary-display' "$UNIT" \
    && ok "display detector unit is arm64-only" || bad "display detector unit is not arm64-gated"
# ---------------------------------------------------------------- D. wait-online ------------------------------------
echo "== D. NetworkManager-wait-online bound"
NET="$ROOT/post-install/33-network.sh"
awk "/10-ncz-bounded.conf <<'NMWAIT'/{f=1;next} /^NMWAIT\$/{f=0} f" "$NET" > "$W/nmwait.conf"
grep -qx '\[Service\]' "$W/nmwait.conf" && ok "wait-online drop-in has [Service]" || bad "wait-online drop-in missing or has no [Service]"
t=$(sed -n 's/^Environment=NM_ONLINE_TIMEOUT=\([0-9][0-9]*\)$/\1/p' "$W/nmwait.conf")
[ -n "$t" ] && [ "$t" -ge 5 ] && [ "$t" -le 20 ] && ok "NM_ONLINE_TIMEOUT=$t (5..20; stock 60)" || bad "NM_ONLINE_TIMEOUT='$t' not in 5..20"
grep -q 'install -d -m0755 /etc/systemd/system/NetworkManager-wait-online.service.d' "$NET" && ok "drop-in directory is created" || bad "drop-in directory not created"
GREET="$ROOT/post-install/55-greeter.sh"
awk "/10-ncz-drm.conf <<'GREETDDRM'/{f=1;next} /^GREETDDRM\$/{f=0} f" "$GREET" | grep >/dev/null 'network-online' \
    && bad "greetd drop-in orders the greeter after network-online" || ok "greetd drop-in is not ordered after network-online"
# r201: the drop-in written on BOTH arches must not pull cix-detect-display (disabled on amd64);
# the arm64-only ordering is covered by build/test-greeter-display-detect.sh.
awk "/10-ncz-drm.conf <<'GREETDDRM'/{f=1;next} /^GREETDDRM\$/{f=0} f" "$GREET" | grep >/dev/null 'cix-detect-display' \
    && bad "arch-neutral greetd drop-in pulls cix-detect-display.service (amd64 leak)" || ok "arch-neutral greetd drop-in does not name cix-detect-display"

# ---------------------------------------------------------------- E. diag-console -----------------------------------
echo "== E. diag-console.sh alive() before first use"
DC="$PRE/diag-console.sh"
d=$(grep -n '^alive()' "$DC" | head -1 | cut -d: -f1); u=$(grep -n '^serial_tick$' "$DC" | head -1 | cut -d: -f1)
[ -n "$d" ] && [ -n "$u" ] && [ "$d" -lt "$u" ] && ok "alive() (line $d) is defined before the first serial_tick (line $u)" || bad "alive() defined at line '$d', first serial_tick at line '$u'"

echo "boot-sequence tests ($SHX): $PASS passed, $FAILS failed"
rc=0; [ "$FAILS" = 0 ] || rc=1
# Same convention as test-installer-flow.sh: one run under sh, then again under busybox ash (the installer's shell).
if [ -z "${NCZ_TEST_SH:-}" ] && command -v busybox >/dev/null 2>&1 && busybox sh -c 'exit 0' 2>/dev/null; then
    NCZ_TEST_SH="busybox sh" bash "$0" || rc=1
fi
exit $rc
