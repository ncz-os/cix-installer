#!/bin/bash
# The T2 sleep package gives an upgraded Mac the settings of the installer hook,
# changes no other hardware, keeps local changes and can be undone.
set -euo pipefail
repo="$(cd "$(dirname "$0")/.." && pwd)"
work="$(mktemp -d "${TMPDIR:-$repo}/ncz-t2-sleep-test.XXXXXXXX")"
trap 'rm -rf "$work"' EXIT
fail() { echo "FAIL $*" >&2; exit 1; }
export NCZ_PUBLISHED_INDEX="$work/published"; : > "$NCZ_PUBLISHED_INDEX"
NCZ_T2_SLEEP_OUT="$work/out" "$repo/build/build-ncz-t2-sleep-deb.sh" > /dev/null
NCZ_T2_SLEEP_OUT="$work/out" "$repo/build/build-ncz-t2-sleep-deb.sh" > /dev/null || fail 'the build is not reproducible'
dpkg-deb -x "$work"/out/*.deb "$work/pkg"; dpkg-deb -e "$work"/out/*.deb "$work/ctl"
export NCZ_T2_SLEEP_SHARE="$work/pkg/usr/share/ncz-t2-sleep"
tool="$work/pkg/usr/sbin/ncz-t2-sleep"

machine() {  # directory vendor product bridge-device
    mkdir -p "$1/dmi" "$1/pci/0000:04:00.1"
    printf '%s\n' "$2" > "$1/dmi/sys_vendor"; printf '%s\n' "$3" > "$1/dmi/product_name"
    echo 0x106b > "$1/pci/0000:04:00.1/vendor"; echo "$4" > "$1/pci/0000:04:00.1/device"
}
machine "$work/t2" 'Apple Inc.' 'MacBookPro16,1' 0x1801
machine "$work/pc" 'ASUSTeK COMPUTER INC.' 'ROG Zephyrus M15 GU502LV' 0x1801
machine "$work/oldmac" 'Apple Inc.' 'MacBookPro14,3' 0x1801
machine "$work/nobridge" 'Apple Inc.' 'iMac19,1' 0x0001
run() { local m=$1; shift; NCZ_DMI_ROOT="$work/$m/dmi" NCZ_PCI_DEVICES_ROOT="$work/$m/pci" NCZ_T2_SLEEP_ROOT="$root" "$tool" "$@"; }
fresh() { root="$work/root.$1"; mkdir -p "$root/etc/systemd/system"; }
snap() { (cd "$root/etc" && find . \( -type f -o -type l \) -printf '%p %l\n' | sort; find . -type f -exec sha256sum {} + | sort -k2); }
sleep10=etc/systemd/sleep.conf.d/10-ncz-t2-no-sleep.conf
sleep20=etc/systemd/sleep.conf.d/20-ncz-t2-deep-only.conf
login10=etc/systemd/logind.conf.d/10-ncz-t2-no-sleep.conf

for m in pc oldmac nobridge; do
    fresh "$m"; run "$m" apply; [ -z "$(snap)" ] || fail "$m was changed"
    ! run "$m" block 2>/dev/null || fail "$m accepted block"
    [ -z "$(snap)" ] || fail "$m was changed by block"
done
echo 'PASS only an Apple T2 Mac is changed'

fresh hook
NCZ_T2_POWER_CAP_ROOT="$root" NCZ_T2_POWER_CAP_ASSUME_T2=1 NCZ_TARGET_ARCH=amd64 bash "$repo/post-install/64-t2-power-cap.sh" > "$work/hook.log" 2>&1 || true
hook=$root
fresh t2; run t2 apply
for f in "$sleep10" "$login10"; do cmp "$hook/$f" "$root/$f" || fail "$f differs from the installer hook"; done
if grep -q "${sleep20##*/}" "$repo/post-install/64-t2-power-cap.sh"; then
    cmp "$hook/$sleep20" "$root/$sleep20" || fail "$sleep20 differs from the installer hook"
fi
for line in '[Sleep]' SuspendState=mem MemorySleepMode=deep; do grep -Fqx "$line" "$root/$sleep20" || fail "$sleep20 lacks $line"; done
diff <(cd "$hook/etc/systemd/system" && find . -name '*.target' -printf '%p %l\n' | sort) \
     <(cd "$root/etc/systemd/system" && find . -name '*.target' -printf '%p %l\n' | sort) || fail 'masks differ from the installer hook'
[ "$(find "$root/etc/systemd/system" -lname /dev/null | wc -l)" = 5 ] || fail 'expected five masks'
echo 'PASS an upgraded T2 Mac gets the installer settings'
before="$(snap)"; run t2 apply; [ "$before" = "$(snap)" ] || fail 'a second apply changed something'
grep -q blocked <<< "$(run t2 status)" || fail 'status does not say blocked'

run t2 allow > /dev/null
[ -e "$root/etc/ncz/t2-allow-sleep" ] && [ ! -e "$root/$sleep10" ] && [ ! -e "$root/$login10" ] && [ -e "$root/$sleep20" ] || fail 'allow left the wrong files'
[ -z "$(find "$root/etc/systemd/system" -lname /dev/null)" ] || fail 'allow left a mask'
before="$(snap)"; run t2 apply; [ "$before" = "$(snap)" ] || fail 'an upgrade undid allow'
run t2 block > /dev/null; grep -q blocked <<< "$(run t2 status)" || fail 'block after allow'
echo 'PASS allow and block switch both ways and survive an upgrade'
run t2 remove; [ -z "$(snap)" ] && [ ! -e "$root/var/lib/ncz-t2-sleep" ] || fail 'remove left something'
echo 'PASS removal restores the previous state'

fresh local
mkdir -p "$root/etc/systemd/sleep.conf.d"; printf '[Sleep]\nAllowSuspend=yes\n' > "$root/$sleep10"
ln -s /dev/null "$root/etc/systemd/system/hibernate.target"
printf '[Unit]\n' > "$root/etc/systemd/system/suspend.target"
before="$(snap)"; run t2 apply > /dev/null; grep -q AllowSuspend=yes "$root/$sleep10" || fail 'a local file was replaced'
[ ! -L "$root/etc/systemd/system/suspend.target" ] || fail 'a local unit was replaced'
run t2 remove; [ "$before" = "$(snap)" ] || fail 'removal changed local settings'
fresh undone; run t2 apply; rm "$root/etc/systemd/system/suspend.target" "$root/$login10"
before="$(snap)"; run t2 apply; [ "$before" = "$(snap)" ] || fail 'an upgrade restored a setting the administrator removed'
echo 'PASS local changes are kept'

fresh marker; mkdir -p "$root/etc/ncz"; : > "$root/etc/ncz/t2-allow-sleep"; run t2 apply
[ -e "$root/$sleep20" ] && [ ! -e "$root/$sleep10" ] && [ -z "$(find "$root/etc/systemd/system" -lname /dev/null)" ] || fail 'the marker was not honored'
root=$hook; run t2 apply; run t2 remove
[ ! -e "$root/$sleep10" ] && [ -z "$(find "$root/etc/systemd/system" -lname /dev/null)" ] || fail 'removal on an installer-configured Mac left sleep off'
echo 'PASS the opt-out marker and installer-configured Macs are handled'
grep -q '/run/systemd/system' "$work/ctl/postinst" || fail 'postinst would act in an image build'
if command -v systemd-analyze > /dev/null; then
    fresh sd; run t2 apply
    mkdir -p "$root/usr/lib/systemd"
    systemd-analyze --root="$root" cat-config systemd/sleep.conf | grep -Fqx AllowSuspend=no || fail 'systemd does not read the setting'
fi
