#!/bin/bash
# t2-trackpad-rebind.sh -- built-in trackpad of Apple T2 Macs: make sure the
# multitouch driver (hid-magicmouse) has it. Sourced by
# post-install/55-t2-firmware.sh once T2 hardware is confirmed.
#
# Keyboard and trackpad share one USB VID/PID. A kernel whose hid-apple does
# not skip the trackpad interface binds it as a relative mouse (no scrolling,
# no gestures). Seen on MacBookPro16,1 with 7.3.10-t2-ncz: all five
# 05AC:0340 interfaces on hid-apple, hid-magicmouse loaded with no device.
# The udev rule below runs the helper for exactly that case; a kernel that
# binds the interface to hid-magicmouse itself never matches the rule.
#
# Installs:
#   /usr/local/sbin/ncz-t2-trackpad-rebind      (lib/ncz-t2-trackpad-rebind)
#   /etc/udev/rules.d/74-ncz-t2-trackpad.rules
#
# Test seam: NCZ_T2_TRACKPAD_ROOT prefixes both paths and skips the live
# udev reload. Tested by build/test-t2-trackpad-rebind.sh.

NCZ_T2_TRACKPAD_LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

ncz_t2_trackpad_rebind_install() {
    local root="${NCZ_T2_TRACKPAD_ROOT:-}"
    local src="$NCZ_T2_TRACKPAD_LIB_DIR/ncz-t2-trackpad-rebind"
    local helper="$root/usr/local/sbin/ncz-t2-trackpad-rebind"
    local rules="$root/etc/udev/rules.d/74-ncz-t2-trackpad.rules"
    local tmp

    if [ ! -r "$src" ]; then
        echo "  [55] WARN: lib/ncz-t2-trackpad-rebind not staged -- trackpad rule skipped"
        return 1
    fi
    install -d -m0755 "$root/usr/local/sbin" "$root/etc/udev/rules.d" || return 1
    # Helper first: the rule must never name a program that is not there.
    tmp="$helper.tmp.$$"
    cp -f "$src" "$tmp" && chmod 0755 "$tmp" && mv -f "$tmp" "$helper" || {
        rm -f "$tmp"; echo "  [55] WARN: could not install $helper"; return 1; }

    tmp="$rules.tmp.$$"
    cat > "$tmp" <<'UDEVEOF'
# Apple T2 Macs: the built-in trackpad is the boot-mouse interface of the
# keyboard/trackpad USB device. When hid-apple has bound that interface, hand
# it to hid-magicmouse (multitouch: scrolling and gestures). A kernel that
# binds it to hid-magicmouse itself never matches (DRIVER is not "apple").
# "bind" is the kernel's event after a probe; "add" covers the coldplug
# replay. Product ids: USB_DEVICE_ID_APPLE_WELLSPRINGT2_* (hid-ids.h).
# Syntax notes (udev(7)): match values are shell globs, "|" separates
# alternatives and "[A-F]" is a character class; DRIVER matches the driver of
# the event device; HID_ID is the kernel's uevent form, bus:vendor:product
# with 4+8+8 hex digits (0003:000005AC:00000340), not the 4-digit device name.
ACTION=="add|bind", SUBSYSTEM=="hid", DRIVER=="apple", ENV{HID_ID}=="0003:000005AC:00000278|0003:000005AC:0000027[A-F]|0003:000005AC:00000280|0003:000005AC:00000340", ATTRS{bInterfaceSubClass}=="01", ATTRS{bInterfaceProtocol}=="02", RUN+="/usr/local/sbin/ncz-t2-trackpad-rebind %k"
UDEVEOF
    chmod 0644 "$tmp" && mv -f "$tmp" "$rules" || {
        rm -f "$tmp"; echo "  [55] WARN: could not install $rules"; return 1; }

    if [ -z "$root" ] && command -v udevadm >/dev/null 2>&1; then
        udevadm control --reload-rules >/dev/null 2>&1 || true
    fi
    echo "  [55] T2 trackpad: udev rule + helper installed (hid-apple -> hid-magicmouse for the trackpad interface)"
    return 0
}
