#!/bin/bash
# ncz-hw-check.sh -- read-only hardware acceptance check for a freshly
# installed NCZ-OS machine: Apple T2 Mac, amd64 PC, Radxa Orion O6N, CIX mini.
#
# Usage: bash ncz-hw-check.sh [--sudo] [--report FILE]
#   --sudo         read the boot menu on the EFI partition with sudo. The menu is
#                  readable by root only; without this the boot entry checks end
#                  as CHECK-BY-HAND. sudo runs nothing but cat, stat and journalctl
#                  (under timeout).
#   --report FILE  report path (default: ~/ncz-hw-check-<host>-<time>.txt)
#
# Prints PASS, FAIL, CHECK-BY-HAND or N/A for each check, grouped by release
# criterion, and saves the same text to the report file. That file is the only
# thing it writes. It opens no graphics context, plays no sound, never reads
# debugfs and changes no setting.
#
# Exit status: 0 no FAIL (items to check by hand may remain), 1 at least one
# FAIL, 2 usage error or report file not writable.
#
# Expected versions are the release pins below. Override by environment:
# NCZ_EXPECT_DEFAULT, NCZ_EXPECT_STABLE (kernel releases without the -t2-ncz or
# -sky1-ncz suffix) and NCZ_EXPECT_BUILD (exact BUILD_VERSION of the image).
# Test seam: NCZ_HWC_ROOT prefixes every file path that is read.
set -u
export LC_ALL=C PATH="$PATH:/usr/sbin:/sbin"

usage() { sed -n '2,25p' "${BASH_SOURCE[0]:-/dev/null}" 2>/dev/null | sed 's/^# \{0,1\}//'; }

USE_SUDO=0 REPORT=""
while [ $# -gt 0 ]; do
    case "$1" in
        --sudo) USE_SUDO=1 ;;
        --report) [ $# -ge 2 ] || { echo "--report needs a file name" >&2; exit 2; }; REPORT=$2; shift ;;
        -h|--help) usage; exit 0 ;;
        *) echo "unknown option: $1 (try --help)" >&2; exit 2 ;;
    esac
    shift
done

R="${NCZ_HWC_ROOT:-}"
HOST=$(uname -n)
[ -n "$REPORT" ] || REPORT="${HOME:-/tmp}/ncz-hw-check-$HOST-$(date +%Y%m%d-%H%M%S).txt"
if ! : > "$REPORT"; then echo "cannot write the report file $REPORT (use --report FILE)" >&2; exit 2; fi

N_PASS=0 N_FAIL=0 N_HAND=0
FAILS="" HANDS=""
out()  { printf '%s\n' "$*" | tee -a "$REPORT"; }
pass() { N_PASS=$((N_PASS + 1)); out "  PASS           $*"; }
fail() { N_FAIL=$((N_FAIL + 1)); FAILS="$FAILS
  - $*"; out "  FAIL           $*"; }
hand() { N_HAND=$((N_HAND + 1)); HANDS="$HANDS
  - $*"; out "  CHECK-BY-HAND  $*"; }
na()   { out "  N/A            $*"; }
info() { out "                 $*"; }
head_() { out ""; out "== $*"; }

rd() { { tr -d '\0' < "$R$1" | head -n 1; } 2>/dev/null; }          # first line of a file
have() { command -v "$1" >/dev/null 2>&1; }
t() { local s=$1; shift; timeout -k 2 "$s" "$@" 2>/dev/null; }       # bounded command
ver() { dpkg-query -W -f='${db:Status-Status} ${Version}\n' "$1" 2>/dev/null | sed -n 's/^installed //p' | head -n 1; }
root_cat() {   # file readable by root only
    if [ -r "$R$1" ]; then cat "$R$1" 2>/dev/null
    elif [ "$USE_SUDO" = 1 ]; then sudo cat "$R$1" 2>/dev/null
    else return 1; fi
}

SUDO_NOTE=""
if [ "$USE_SUDO" = 1 ] && [ "$(id -u)" != 0 ] && ! sudo -n cat /dev/null 2>/dev/null && ! sudo -v; then
    USE_SUDO=0 SUDO_NOTE=" (sudo was refused)"
fi

# ---- identity ---------------------------------------------------------------
KREL=$(uname -r)
MACH=$(uname -m)
VENDOR=$(rd /sys/class/dmi/id/sys_vendor)
PRODUCT=$(rd /sys/class/dmi/id/product_name)
BOARD=$(rd /sys/class/dmi/id/board_name)
[ -n "$PRODUCT$BOARD" ] || PRODUCT=$(rd /proc/device-tree/model)

ls_pci() {   # address class vendor device driver; sysfs only, no config space reads
    local d drv
    for d in "$R"/sys/bus/pci/devices/*; do
        [ -r "$d/class" ] || continue
        drv=-; [ -e "$d/driver" ] && drv=$(basename "$(readlink -f "$d/driver")")
        echo "$(basename "$d") $(cat "$d/class") $(cat "$d/vendor") $(cat "$d/device") $drv"
    done 2>/dev/null
}
PCI=$(ls_pci)

ARCH=other SUFFIX="" KIND="unknown machine"
case "$MACH" in
    x86_64) ARCH=amd64 SUFFIX=-t2-ncz KIND="amd64 PC"
        if grep -q ' 0x106b 0x1801 ' <<< "$PCI"; then KIND="Apple T2 Mac"
        elif [ "$VENDOR" = "Apple Inc." ]; then KIND="Apple Mac without a detected T2 bridge"; fi ;;
    aarch64) ARCH=arm64 SUFFIX=-sky1-ncz KIND="CIX Sky1 board" ;;
esac
T2=0; [ "$KIND" = "Apple T2 Mac" ] && T2=1
LAPTOP=0
case "$(rd /sys/class/dmi/id/chassis_type)" in 8|9|10|14|31|32) LAPTOP=1 ;; esac
[ "$T2" = 1 ] && case "$PRODUCT" in MacBook*) LAPTOP=1 ;; esac

K_DEF="${NCZ_EXPECT_DEFAULT:-7.4.0}$SUFFIX"
K_OLD="${NCZ_EXPECT_STABLE:-7.3.11}$SUFFIX"
VARIANT=$(rd /usr/local/lib/cix-installer/BUILD_VARIANT)
# Desktop starts the newer line by default, server the stable one.
K_BOOT=$K_DEF K_EXTRA=$K_OLD
case "$VARIANT" in server|headless) K_BOOT=$K_OLD K_EXTRA=$K_DEF ;; esac

out "NCZ-OS hardware acceptance check, $(date '+%Y-%m-%d %H:%M:%S %Z')"
out "host $HOST, $VENDOR $PRODUCT ($BOARD), detected as: $KIND"
out "kernel $KREL, up $(cut -d. -f1 "$R/proc/uptime" 2>/dev/null) s, user $(id -un)"
[ "$ARCH" != other ] || fail "unsupported architecture $MACH"

# ---- release versions -------------------------------------------------------
head_ "Image and package versions"
BUILD=$(rd /etc/cix-installer/BUILD_VERSION)
if [ -z "$BUILD" ]; then fail "no /etc/cix-installer/BUILD_VERSION: not an NCZ-OS install?"
elif [ -n "${NCZ_EXPECT_BUILD:-}" ]; then
    if [ "$BUILD" = "$NCZ_EXPECT_BUILD" ]; then pass "image build $BUILD"
    else fail "image build $BUILD, expected $NCZ_EXPECT_BUILD"; fi
else hand "image build is $BUILD: compare it with the image you flashed"; fi
info "variant $VARIANT, components $(rd /etc/cix-installer/COMPONENTS)"

pkg_min() {   # package minimum-version
    local v; v=$(ver "$1")
    if [ -z "$v" ]; then fail "package $1 is not installed (expected $2 or newer)"
    elif dpkg --compare-versions "$v" ge "$2"; then pass "$1 $v"
    else fail "$1 $v is older than the release pin $2"; fi
}
if [ -n "${NCZ_EXPECT_DEFAULT:-}${NCZ_EXPECT_STABLE:-}" ]; then
    for k in "$K_DEF" "$K_OLD"; do
        v=$(ver "linux-image-$k")
        if [ -n "$v" ]; then pass "linux-image-$k $v"; else fail "package linux-image-$k is not installed"; fi
    done
elif [ "$ARCH" = amd64 ]; then
    pkg_min "linux-image-$K_DEF" 7.4.0-t2-ncz+r5
    pkg_min "linux-image-$K_OLD" 7.3.11-3
elif [ "$ARCH" = arm64 ]; then
    pkg_min "linux-image-$K_DEF" 7.4.0-sky1-ncz+r4
    pkg_min "linux-image-$K_OLD" 7.3.11-sky1-ncz+r327
fi
pkg_min ncz-screensavers 0.8.39
case "$VARIANT" in server|headless) ;; *)
    pkg_min ncz-screensavers-plugin 0.3.30
    if [ "$ARCH" = arm64 ]; then pkg_min ncz-singularity-desktop 20261201073707+bk0+git10fe7c5f
    else pkg_min ncz-singularity-desktop 20261201075509+bk0+git10fe7c5f; fi ;;
esac
for p in ncz-boot-refresh ncz-boot-install ncz-fixes ncz-apt-policy ncz-t2-fancontrol; do
    v=$(ver "$p"); [ -n "$v" ] && info "$p $v"
done
AUDIT=$(dpkg --audit 2>/dev/null)
if [ -z "$AUDIT" ]; then pass "no half-installed packages"; else fail "dpkg --audit reports broken packages"; info "$(head -n 5 <<< "$AUDIT")"; fi

# ---- criterion 3: network ---------------------------------------------------
head_ "Criterion 3: network"
ROUTE=$(ip -4 route show default 2>/dev/null | head -n 1)
[ -n "$ROUTE" ] || ROUTE=$(ip -6 route show default 2>/dev/null | head -n 1)
NETDEV=$(sed -n 's/.* dev \([^ ]*\).*/\1/p' <<< "$ROUTE")
if [ -n "$NETDEV" ]; then
    pass "default route through $NETDEV ($(ip -br addr show dev "$NETDEV" 2>/dev/null | awk '{print $3}'))"
else fail "no default route"; fi
if [ -n "$(t 10 getent ahosts deb.debian.org)" ]; then pass "name lookup works"; else fail "cannot resolve deb.debian.org"; fi
if have curl; then
    if t 20 curl -fsI -o /dev/null --max-time 15 https://deb.debian.org/; then pass "HTTPS to deb.debian.org works"
    else fail "HTTPS to deb.debian.org failed"; fi
else hand "curl is missing: open a web page to prove internet access"; fi
WIFI="" WIRED=""
for d in "$R"/sys/class/net/*; do
    [ -e "$d/device" ] || continue
    n=$(basename "$d"); s=$(cat "$d/operstate" 2>/dev/null)
    drv=$(basename "$(readlink -f "$d/device/driver")")
    if [ -e "$d/phy80211" ] || [ -d "$d/wireless" ]; then WIFI="$WIFI $n:$s"; else WIRED="$WIRED $n:$s"; fi
    info "$n $s, driver $drv"
done
if [ -n "$WIFI" ]; then
    case "$WIFI" in
        *:up*) pass "Wi-Fi is connected ($WIFI )" ;;
        *) hand "Wi-Fi adapter present but not connected ($WIFI ): join a network once" ;;
    esac
elif grep -q ' 0x0280' <<< "$PCI" || [ "$LAPTOP" = 1 ]; then fail "no Wi-Fi interface"
else hand "no Wi-Fi interface: correct only if this machine has no Wi-Fi card"; fi
case "$WIRED" in
    *:up*) : ;;
    ?*) hand "wired port has no link ($WIRED ): plug in a cable once" ;;
    *) [ "$ARCH" = arm64 ] && fail "no wired network interface" ;;
esac

# ---- criterion 3: display ---------------------------------------------------
head_ "Criterion 3: display"
LIT=0 CONN=0 SOFT=""
for c in "$R"/sys/class/drm/card*-*; do
    [ "$(cat "$c/status" 2>/dev/null)" = connected ] || continue
    CONN=$((CONN + 1)); e=$(cat "$c/enabled" 2>/dev/null)
    card=$(basename "$c"); card=${card%%-*}
    drv=$(basename "$(readlink -f "$R/sys/class/drm/$card/device/driver")")
    info "$(basename "$c"): connected, ${e:-unknown}, $(head -n 1 "$c/modes" 2>/dev/null), driver $drv"
    [ "$e" = enabled ] && LIT=$((LIT + 1))
    case "$drv" in *simpledrm*|*simple-framebuffer*|efi-framebuffer) SOFT="$SOFT $(basename "$c")" ;; esac
done
if [ "$CONN" = 0 ]; then fail "no connected display is reported"
elif [ "$LIT" = 0 ]; then hand "a display is connected but switched off (idle blanking?): wake it and run this again"
elif [ -n "$SOFT" ]; then fail "display runs on the firmware framebuffer, not a GPU driver:$SOFT"
else pass "$LIT display(s) lit by a real display driver"; fi
if [ "$ARCH" = arm64 ]; then
    if [ -e "$R/dev/mali0" ]; then pass "Mali GPU device is present"; else fail "Mali GPU device /dev/mali0 is missing"; fi
fi
case "$(systemctl show -p LoadState,ActiveState,Result --value ncz-gpu-health.service 2>/dev/null | tr '\n' ' ')" in
    *not-found*|"") hand "GPU health service is not installed: confirm that the desktop is not software-rendered" ;;
    *failed*) fail "GPU health check failed: see /var/log/ncz-gpu-health.log" ;;
    *success*) pass "boot-time GPU health check passed (no software rendering)" ;;
    *) hand "GPU health check has no result yet: systemctl status ncz-gpu-health" ;;
esac
case "$VARIANT" in server|headless) ;; *)
    if [ "$(systemctl is-active display-manager.service 2>/dev/null)" = active ] || [ "$(systemctl is-active greetd.service 2>/dev/null)" = active ]; then
        pass "login manager is running"
    else fail "no login manager is running"; fi ;;
esac
hand "look at the screen: sharp picture, right size, correct colors, no flicker"

# ---- criterion 3: sound -----------------------------------------------------
head_ "Criterion 3: sound"
PCMS=$(grep playback "$R/proc/asound/pcm" 2>/dev/null)
LOCAL_PCM=$(grep -viE 'hdmi|displayport|[ /]dp[ ,/]' <<< "$PCMS" | grep .)
while read -r line; do [ -n "$line" ] && info "$line"; done <<< "$PCMS"
if [ -z "$PCMS" ]; then fail "no sound playback device"
elif [ -n "$LOCAL_PCM" ]; then pass "speaker, headphone or line output device is present"
elif [ "$LAPTOP" = 1 ]; then fail "only HDMI/DisplayPort sound devices: the built-in speakers are missing"
else hand "only HDMI/DisplayPort sound devices: correct only if the board has no analog output"; fi
# Only the person at the desktop may open the sound devices; over ssh the sound
# server has no output even on a good machine.
SND_OK=0
for c in "$R"/dev/snd/controlC*; do [ -r "$c" ] && SND_OK=1; done
if [ "$(id -u)" != 0 ] && [ "$SND_OK" = 1 ] && have wpctl && [ -S "${XDG_RUNTIME_DIR:-/run/user/$(id -u)}/pipewire-0" ]; then
    SINK=$(XDG_RUNTIME_DIR="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}" t 8 wpctl inspect @DEFAULT_AUDIO_SINK@ | sed -n 's/.*node.description = "\(.*\)".*/\1/p' | head -n 1)
    case "$SINK" in
        ""|*Dummy*) fail "the sound server has no real output device" ;;
        *) pass "sound server output: $SINK" ;;
    esac
else hand "sound server not checked: run this in a terminal on the desktop, not over ssh or as root"; fi
hand "play a sound on the speakers and on headphones or HDMI, and record from the microphone if there is one"

# ---- criterion 3: keyboard and trackpad -------------------------------------
head_ "Criterion 3: keyboard and trackpad"
# A keyboard has key repeat and LEDs (EV bits 0x120000). A touchpad is a pointer
# (PROP bit 0, not a direct touch screen, bit 1) with absolute axes.
INPUTS=$(awk 'BEGIN{RS=""; FS="\n"} {
    name=ev=prop=abs=""; mouse=0
    for (i=1;i<=NF;i++) {
        if ($i ~ /^N: Name=/) {name=$i; sub(/^N: Name="/,"",name); sub(/"$/,"",name)}
        if ($i ~ /^H: Handlers=/ && $i ~ /mouse[0-9]/) mouse=1
        if ($i ~ /^B: EV=/) {ev=$i; sub(/.*=/,"",ev)}
        if ($i ~ /^B: PROP=/) {prop=$i; sub(/.*=/,"",prop)}
        if ($i ~ /^B: ABS=/) abs=1
    }
    if (length(ev)>=6 && substr(ev,length(ev)-5,2)=="12") print "keyboard|" name
    else if (mouse && abs && prop ~ /[159d]$/) print "touchpad|" name
    else if (mouse) print "mouse|" name
}' "$R/proc/bus/input/devices" 2>/dev/null)
while IFS='|' read -r k n; do [ -n "$k" ] && info "$k: $n"; done <<< "$INPUTS"
if grep -q '^keyboard|' <<< "$INPUTS"; then
    if [ "$T2" = 1 ] && [ "$LAPTOP" = 1 ] && ! grep -q '^keyboard|.*Apple' <<< "$INPUTS"; then fail "the built-in Apple keyboard is missing"
    else pass "keyboard is present"; fi
elif [ "$LAPTOP" = 1 ]; then fail "no keyboard"
else hand "no keyboard is connected: plug one in and run this again"; fi
if grep -q '^touchpad|' <<< "$INPUTS"; then pass "trackpad is present"
elif [ "$T2" = 1 ] && grep -q '^mouse|Apple.*Trackpad' <<< "$INPUTS"; then
    fail "the trackpad works only as a plain mouse: no scrolling or gestures (multitouch driver not bound)"
elif [ "$LAPTOP" = 1 ]; then fail "no trackpad"
elif grep -q '^mouse|' <<< "$INPUTS"; then pass "mouse is present"
else hand "no mouse is connected: plug one in and run this again"; fi
hand "type a few words, use brightness and volume keys, move, click and scroll"

# ---- criteria 3 and 5: fans and temperatures --------------------------------
head_ "Criteria 3 and 5: fans and temperatures"
FANS=0 SPIN=0 HOT=0 HOTNAME="" TEMPS=0
see_temp() {   # millidegrees label
    case "$1" in ''|*[!0-9]*) return ;; esac
    [ "$1" -ge 1000 ] && [ "$1" -le 130000 ] || return
    TEMPS=$((TEMPS + 1))
    [ "$1" -gt "$HOT" ] && { HOT=$1; HOTNAME=$2; }
    return 0
}
for h in "$R"/sys/class/hwmon/hwmon*; do
    [ -e "$h/name" ] || continue
    n=$(cat "$h/name" 2>/dev/null); line="" max=0
    # leave a GPU that is powered down alone
    if [ "$(cat "$h/device/power/runtime_status" 2>/dev/null)" = suspended ]; then info "$n: asleep, not read"; continue; fi
    for f in "$h"/fan*_input; do
        [ -e "$f" ] || continue
        v=$(cat "$f" 2>/dev/null) || continue
        case "$v" in ''|*[!0-9]*) continue ;; esac
        FANS=$((FANS + 1)); [ "$v" -gt 0 ] && SPIN=$((SPIN + 1)); line="$line $v rpm"
    done
    for f in "$h"/temp*_input; do
        [ -e "$f" ] || continue
        v=$(cat "$f" 2>/dev/null) || continue
        see_temp "$v" "$n"
        case "$v" in ''|*[!0-9]*) ;; *) [ "$v" -le 130000 ] && [ "$v" -gt "$max" ] && max=$v ;; esac
    done
    [ "$max" -gt 0 ] && line="$line, hottest $((max / 1000)) C"
    [ -n "$line" ] && info "$n:${line#,}"
done
for z in "$R"/sys/class/thermal/thermal_zone*; do
    [ -r "$z/temp" ] && see_temp "$(cat "$z/temp" 2>/dev/null)" "$(cat "$z/type" 2>/dev/null)"
done
if [ "$FANS" = 0 ]; then
    if [ "$T2" = 1 ]; then fail "no fan sensors (the t2smc driver should provide them)"
    else hand "no fan sensor on this machine: listen for the fan or look at it"; fi
elif [ "$SPIN" = 0 ]; then hand "all $FANS fan(s) read 0 rpm: normal only when cool, check again under load"
else pass "$SPIN of $FANS fan(s) turning"; fi
if [ "$T2" = 1 ]; then
    if [ "$(systemctl is-active t2-fancontrol.service 2>/dev/null)" = active ]; then pass "T2 fan control service is running"
    else fail "T2 fan control service is not running"; fi
fi
if [ "$TEMPS" = 0 ]; then fail "no temperature sensors"
elif [ "$HOT" -ge 100000 ]; then fail "too hot: $((HOT / 1000)) C on $HOTNAME"
elif [ "$HOT" -ge 85000 ]; then hand "hot: $((HOT / 1000)) C on $HOTNAME; fine under load, not when idle"
else pass "$TEMPS temperature sensors, hottest is $((HOT / 1000)) C on $HOTNAME"; fi
hand "run the Black Hole and voxel screensavers for a while: smooth, and the machine stays cool enough"

# ---- criterion 4: kernels and boot entries ----------------------------------
head_ "Criterion 4: kernels and boot entries"
if [ "$KREL" = "$K_BOOT" ]; then pass "running the default kernel $K_BOOT"
elif [ "$KREL" = "$K_EXTRA" ]; then hand "running $K_EXTRA: reboot without touching the boot menu, $K_BOOT must start"
else fail "running $KREL, expected $K_BOOT"; fi
for k in "$K_DEF" "$K_OLD"; do
    miss=""
    [ -s "$R/boot/vmlinuz-$k" ] || miss="$miss kernel"
    [ -s "$R/boot/initrd.img-$k" ] || miss="$miss initramfs"
    [ -s "$R/lib/modules/$k/modules.dep" ] || miss="$miss modules"
    if [ -z "$miss" ]; then pass "$k: kernel, initramfs and modules are installed"
    else fail "$k is incomplete, missing:$miss"; fi
done

ESP=/boot/efi
MENU=$(root_cat "$ESP/EFI/BOOT/refind.conf")
if [ -z "$MENU" ]; then
    if [ "$USE_SUDO" = 1 ]; then fail "cannot read $ESP/EFI/BOOT/refind.conf even with sudo"
    else hand "boot menu is readable by root only: run again with --sudo to check the default, $K_EXTRA and rescue entries$SUDO_NOTE"; fi
else
    while read -r inc; do
        MENU="$MENU
$(root_cat "$ESP/EFI/BOOT/$inc")"
    done < <(sed -n 's/^include \(ncz\/[^ ]*\/menu\.conf\) *$/\1/p' <<< "$MENU")
    # title|kernel release|loader|initrd for every enabled entry
    ENTRIES=$(awk '
        /^menuentry "/ {t=$0; sub(/^menuentry "/,"",t); sub(/".*/,"",t); l=i=""; on=1; d=0; next}
        t=="" {next}
        $1=="submenuentry" {d=1; next}
        d && $1=="}" {d=0; next}
        d {next}
        $1=="disabled" {on=0}
        $1=="loader" {l=$2}
        $1=="initrd" {i=$2}
        $1=="}" {
            k=l; sub(/^\/ncz\//,"",k); sub(/-[0-9a-f]+-[0-9a-f]+\/vmlinuz$/,"",k); sub(/^.*\/vmlinuz-/,"",k)
            if (on) print t "|" k "|" l "|" i
            t=""
        }' <<< "$MENU")
    while IFS='|' read -r a b _; do [ -n "$a" ] && info "entry: $a -> $b"; done <<< "$ENTRIES"
    esp_ok() {   # file exists and is not empty on the EFI partition
        [ -n "$1" ] || return 1
        if [ "$USE_SUDO" = 1 ] && [ ! -r "$R$ESP" ]; then [ "$(sudo stat -c %s "$R$ESP$1" 2>/dev/null || echo 0)" -gt 0 ]
        else [ -s "$R$ESP$1" ]; fi
    }
    judge() {   # label wanted-kernel entry-line
        local title k l i
        IFS='|' read -r title k l i <<< "$3"
        if [ -z "$title" ]; then fail "$1 is missing from the boot menu"
        elif [ "$k" != "$2" ]; then fail "$1 '$title' starts $k, expected $2"
        elif ! esp_ok "$l" || ! esp_ok "$i"; then fail "$1 '$title' points at a missing kernel or initramfs file"
        else pass "$1: '$title' starts $k and its files exist"; fi
    }
    DEFSEL=$(sed -n 's/^default_selection *"\([^"]*\)".*/\1/p' <<< "$MENU" | sort -u)
    if [ -z "$DEFSEL" ]; then fail "the boot menu names no default entry"
    elif [ "$(wc -l <<< "$DEFSEL")" -gt 1 ]; then hand "the boot menu names more than one default: $(tr '\n' ';' <<< "$DEFSEL")"
    else judge "default entry" "$K_BOOT" "$(awk -F'|' -v s="$DEFSEL" 'index($1,s) {print; exit}' <<< "$ENTRIES")"; fi
    judge "$K_EXTRA entry" "$K_EXTRA" "$(awk -F'|' -v k="$K_EXTRA" '$2==k && tolower($1) !~ /rescue|previous/ {print; exit}' <<< "$ENTRIES")"
    judge "rescue entry" "$K_OLD" "$(awk -F'|' 'tolower($1) ~ /rescue/ && tolower($1) !~ /partition/ {print; exit}' <<< "$ENTRIES")"
    if [ -e "$R/usr/local/lib/cix-installer/RESCUE_READY" ]; then
        judge "rescue partition entry" "$K_OLD" "$(awk -F'|' 'tolower($1) ~ /rescue partition/ {print; exit}' <<< "$ENTRIES")"
    fi
fi
case ",$(rd /etc/cix-installer/COMPONENTS)," in
    *,rescue-partition,*)
        RU=$(sed -n 's/^PARTUUID=//p' "$R/usr/local/lib/cix-installer/RESCUE_READY" 2>/dev/null | head -n 1)
        if [ -z "$RU" ]; then hand "cannot read the rescue partition record RESCUE_READY"
        elif [ -e "$R/dev/disk/by-partuuid/$(tr '[:upper:]' '[:lower:]' <<< "$RU")" ]; then pass "rescue partition exists"
        else fail "rescue partition $RU was not found"; fi
        RK=$(sed -n 's/^KVER=//p' "$R/usr/local/lib/cix-installer/RESCUE_READY" 2>/dev/null | head -n 1)
        if [ "$RK" = "$K_OLD" ]; then pass "rescue partition carries $K_OLD"
        else fail "rescue partition carries '${RK:-unknown}', expected $K_OLD"; fi ;;
    *) na "rescue partition was not selected at install time" ;;
esac

# Earlier boots recorded in the journal prove that the other entries start.
# The rescue entry differs from the console entry by its GPU driver blacklist.
JC=(timeout 30 journalctl)
if [ "$USE_SUDO" = 1 ]; then JC=(sudo timeout 30 journalctl); fi
BOOTS=$("${JC[@]}" -q --no-pager -o cat -t kernel -g '^(Kernel c|C)ommand line: ' 2>/dev/null)
VERS=$("${JC[@]}" -q --no-pager -o cat -t kernel -g '^Linux version ' 2>/dev/null)
if [ "$KREL" = "$K_EXTRA" ]; then pass "$K_EXTRA boots: it is running now"
elif grep -qF "Linux version $K_EXTRA " <<< "$VERS"; then pass "the journal shows a boot of $K_EXTRA"
else hand "boot the $K_EXTRA entry once (no such boot in the journal this user can read)"; fi
if grep -F 'systemd.unit=multi-user.target' <<< "$BOOTS" | grep -qE 'module_blacklist=[^ ]*(nvidia_drm|mali_kbase)'; then
    pass "the journal shows a boot of the rescue entry"
else hand "boot the rescue entry once (no such boot in the journal this user can read)"; fi
hand "boot the rescue partition entry once if it was installed (it keeps its own journal)"

# ---- drivers for both kernels -----------------------------------------------
head_ "Drivers built for both kernels"
mod_file() { find "$R/lib/modules/$1/" -name "$2.ko*" -type f 2>/dev/null | head -n 1; }
both() {   # module description
    local k f miss=""
    for k in "$K_DEF" "$K_OLD"; do
        f=$(mod_file "$k" "$1")
        if [ -z "$f" ]; then miss="$miss $k"
        elif [ -z "$R" ] && have modinfo; then
            case "$(modinfo -F vermagic "$f" 2>/dev/null)" in "$k "*) ;; *) miss="$miss $k(wrong-kernel)" ;; esac
        fi
    done
    if [ -z "$miss" ]; then pass "$2 ($1) is built for both kernels"; else fail "$2 ($1) is missing for:$miss"; fi
}
if awk '$2 ~ /^0x03/ && $3=="0x10de" {f=1} END {exit !f}' <<< "$PCI"; then
    CUDA=$(rd /var/lib/ncz/cuda-toolkit.status)
    if [ -d "$R/var/lib/dkms/nvidia" ]; then
        for m in nvidia nvidia-modeset nvidia-drm nvidia-uvm; do both "$m" "NVIDIA driver"; done
        NV=$(awk '$2 ~ /^0x03/ && $3=="0x10de" {print $5; exit}' <<< "$PCI")
        if [ "$NV" = nvidia ]; then pass "the NVIDIA driver runs the card"
        else fail "the NVIDIA card is run by '$NV', not by nvidia"; fi
        if SMI=$(t 25 nvidia-smi --query-gpu=name,driver_version,temperature.gpu,fan.speed --format=csv,noheader) && [ -n "$SMI" ]; then
            pass "nvidia-smi: $SMI"
        else fail "nvidia-smi gives no answer"; fi
    else
        case "$CUDA" in
            pending:*) hand "NVIDIA driver is not installed yet ($CUDA): wait for ncz-cuda-setup to finish, reboot, run this again" ;;
            skipped:component-not-selected|skipped:operator-disabled) hand "NVIDIA driver was not selected at install time ($CUDA)" ;;
            *) fail "NVIDIA card present but no driver (status '${CUDA:-none}')" ;;
        esac
    fi
else na "NVIDIA driver: no NVIDIA card in this machine"; fi
if [ "$T2" = 1 ]; then both t2smc "T2 sensor and fan driver"; both t2gmux "T2 display switch driver"; fi
if [ "$ARCH" = arm64 ]; then
    both mali_kbase "Mali GPU driver"; both aipu "NPU driver"; both amvx "video decoder driver"
fi

# ---- services ---------------------------------------------------------------
head_ "Services"
STATE=$(systemctl is-system-running 2>/dev/null)
FAILED=$(systemctl --failed --no-legend --plain 2>/dev/null | awk '{print $1}')
if [ -n "$FAILED" ]; then fail "failed system units: $(tr '\n' ' ' <<< "$FAILED")"
elif [ "$STATE" = running ]; then pass "no failed system units"
else hand "system state is '${STATE:-unknown}': wait for startup to finish and run this again"; fi
if [ "$(id -u)" != 0 ]; then
    export XDG_RUNTIME_DIR="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}"
    if UF=$(systemctl --user --failed --no-legend --plain 2>/dev/null); then
        UF=$(awk '{print $1}' <<< "$UF")
        if [ -z "$UF" ]; then pass "no failed user units"; else fail "failed user units: $(tr '\n' ' ' <<< "$UF")"; fi
    else hand "no user service manager for this user: check systemctl --user --failed from the desktop"; fi
fi

# ---- not covered here -------------------------------------------------------
head_ "Release criteria this machine cannot prove"
out "  1 (scans, SBOM, payload online) and 2 (virtual machine installs): see the build receipts."
out "  6 (upgrade from Preview 5 removes no packages): test on a Preview 5 machine."
if [ "$T2" = 1 ]; then out "  Known on T2 Macs, not a failure: sleep is off and Thunderbolt power saving is off."; fi

out ""
out "== Result: $N_PASS PASS, $N_FAIL FAIL, $N_HAND CHECK-BY-HAND"
[ -z "$FAILS" ] || out "FAIL:$FAILS"
[ -z "$HANDS" ] || out "CHECK-BY-HAND:$HANDS"
out ""
out "Report saved: $REPORT"
[ "$N_FAIL" = 0 ]
