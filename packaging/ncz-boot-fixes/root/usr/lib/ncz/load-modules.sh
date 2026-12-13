#!/bin/sh
set +e
# Only generic helpers belong here; GPU/NPU/VPU drivers are selected and
# loaded by their kernel cmdline/systemd paths for the running kernel.
for module in cfg80211 uhid btusb x_tables ip_tables iptable_nat nf_defrag_ipv4 nf_defrag_ipv6 libcrc32c nf_conntrack nf_nat xt_MASQUERADE; do
    modprobe "$module" 2>/dev/null || true
done
modprobe ice 2>/dev/null || true
ln -sf /dev/dma_heap/reserved /dev/dma_heap/linux,cma 2>/dev/null || true
if [ ! -s /etc/machine-id ]; then
    dbus-uuidgen > /var/lib/dbus/machine-id 2>/dev/null || true
    ln -sf /var/lib/dbus/machine-id /etc/machine-id 2>/dev/null || true
fi
# Select the VPU nodes by DRIVER NAME, never by enumeration order.
# The old code took the LAST /dev/video* after a version sort. On Sky1 the
# nodes are video0=mvxdec (decoder) and video1=mvxenc (encoder), so "last"
# pointed /dev/video-cixdec0 at the ENCODER. Measured on a Sky1 test board 2026-08-16:
# h264_v4l2m2m encode failed with "VIDIOC_STREAMON failed on capture context"
# / ENODEV, and mpeg4_v4l2m2m decode returned frame=0. Numbering is not
# guaranteed, so match on /sys/class/video4linux/*/name instead.
for _v in /sys/class/video4linux/video*; do
    [ -r "$_v/name" ] || continue
    _n=$(cat "$_v/name" 2>/dev/null)
    _d=/dev/$(basename "$_v")
    [ -e "$_d" ] || continue
    case "$_n" in
        mvxdec*) ln -sf "$_d" /dev/video-cixdec0 ;;
        mvxenc*) ln -sf "$_d" /dev/video-cixenc0 ;;
    esac
done
# Fall back to the single-node case only when nothing was named.
if [ ! -e /dev/video-cixdec0 ]; then
    set -- $(ls /dev/video* 2>/dev/null | sort -V)
    [ $# -eq 1 ] && ln -sf "$1" /dev/video-cixdec0
fi
exit 0
