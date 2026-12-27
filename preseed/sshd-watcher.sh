#!/bin/sh
# sshd-watcher.sh — late-arming SSH-config patch for d-i network-console.
#
# Spawned in background by preseed/early_command. The d-i environment
# does NOT have sshd up at preseed-load time — network-console installs
# the openssh-server udeb later. So we poll for sshd_config + a running
# sshd process up to 600 seconds, then patch PermitRootLogin yes +
# PubkeyAuthentication yes and HUP sshd to reload its config.
#
# Without this, root@<host> login via project pubkey doesn't work during
# install (only installer@<host> with the password) — operator can't
# remote-diagnose a failing install.
#
# 2026-05-07 (review r78 audit): kept as separate file (not heredoc'd
# into preseed early_command) because d-i's preseed parser may
# truncate multi-line values at the first non-continuation line, and
# heredoc body lines don't end in backslash. Easier to ship + maintain
# as a standalone script.
#
# Runs entirely under busybox 1.35 in d-i initrd. Uses only:
#   sh, sed, grep, pidof, ps, kill, sleep, date, echo, exec, [
# All present as busybox applets.

set +e


# Installer remote-access toggle (ncz_remote_access, see preseed/diag-console.sh):
# when it is off, never patch or reload sshd — the diag module owns stopping the
# listeners, and this watcher must not hand root login back to a stray sshd.
# The parser below is copied VERBATIM from preseed/diag-console.sh (and
# preseed/late.sh) so the watcher, the live installer and the installed system
# all resolve the toggle identically; build/test-installer-remote-toggle.sh
# fails if the copies drift. Re-evaluated on every poll tick, so an answer given
# later in the installer flow takes effect without a restart.
ncz_remote_access_state() {
    # Canonical ncz_remote_access parser. This function is copied VERBATIM into
    # preseed/diag-console.sh, preseed/sshd-watcher.sh and preseed/late.sh;
    # build/test-installer-remote-toggle.sh fails if the copies drift.
    # Precedence (same shape as the per-service keys in late.sh): the LAST valid
    # ncz_remote_access= token on the kernel cmdline, then the recorded answer
    # (component-selector.sh: dialog or preseed), then a d-i preseed value,
    # then on. Invalid values are ignored at every level. NCZ_CMDLINE /
    # NCZ_RA_STATE_FILE / NCZ_RA_TMP_FILE are test seams only.
    _nra_val=""
    for _nra_arg in $(cat "${NCZ_CMDLINE:-/proc/cmdline}" 2>/dev/null); do
        case "$_nra_arg" in
            ncz_remote_access=0|ncz_remote_access=off|ncz_remote_access=no|ncz_remote_access=false|ncz_remote_access=disable|ncz_remote_access=disabled) _nra_val=off ;;
            ncz_remote_access=1|ncz_remote_access=on|ncz_remote_access=yes|ncz_remote_access=true|ncz_remote_access=enable|ncz_remote_access=enabled) _nra_val=on ;;
        esac
    done
    if [ -z "$_nra_val" ]; then
        for _nra_rec in "${NCZ_RA_STATE_FILE:-/var/lib/ncz-components/INSTALLER_REMOTE_ACCESS}" "${NCZ_RA_TMP_FILE:-/tmp/ncz-installer-remote-access}"; do
            [ -r "$_nra_rec" ] || continue
            _nra_val=$(tr -d ' \t\r\n' < "$_nra_rec" 2>/dev/null)
            case "$_nra_val" in on|off) break ;; *) _nra_val="" ;; esac
        done
    fi
    if [ -z "$_nra_val" ] && command -v debconf-get >/dev/null 2>&1; then
        _nra_val=$(debconf-get ncz_remote_access 2>/dev/null | tr -d ' \t\r' || true)
        case "$_nra_val" in on|off) ;; *) _nra_val="" ;; esac
    fi
    printf '%s' "${_nra_val:-on}"
}
if [ "${1:-}" = --allowed ]; then
    [ "$(ncz_remote_access_state)" = on ]
    exit $?
fi
exec >> /var/log/early_command.log 2>&1
echo "[watcher] start $(date -u +%FT%TZ) pid=$$"
ncz_ra_off() {
    [ "$(ncz_remote_access_state)" = off ]
}

# 2026-05-08 take19 (per review DNS deep dive in
# the 2026-05-08 DNS investigation): the actual fix is to drop
# scripts into d-i's documented hook directories so they run AT the
# right moment in the install flow:
#
#   /usr/lib/base-installer.d/  — fires before base-installer's
#       chrooted apt-get update inside /target. This is the FIRST
#       chroot apt operation, so /target/etc/resolv.conf must be
#       correct here.
#   /usr/lib/pre-pkgsel.d/      — fires immediately before pkgsel
#       package selection runs apt update + install in /target.
#       Belt-and-suspenders against any intervening clobber.
#
# Each hook authoritatively REWRITES /target/etc/resolv.conf as a
# regular file (replacing systemd-resolved's stub-resolv symlink so
# it can't redirect us elsewhere), with the 3-NS chain. Router
# pulled from default-route at hook-fire time.
#
# This replaces the long-running watcher-loop sync approach that
# raced with the 1800s timeout. The hooks fire ONCE, deterministically,
# at the right d-i waypoints. Watcher still maintains sshd_config patch
# + a separate continuous resolv.conf rewrite as belt-and-suspenders.
install_ncz_dns_hooks() {
    mkdir -p /usr/lib/base-installer.d /usr/lib/pre-pkgsel.d

    write_ncz_dns_hook() {
        hook_dir="$1"
        hook_tmp="$hook_dir/.05ncz-dns.$$"
        hook_final="$hook_dir/05ncz-dns"

        rm -f "$hook_tmp"
        cat > "$hook_tmp" <<'NCZDNSHOOK'
#!/bin/sh
# 05ncz-dns — d-i hook: write /target/etc/resolv.conf with public-fallback
# chain BEFORE base-installer or pkgsel runs apt-get inside the chroot.
# Replaces any pre-existing symlink (systemd-resolved stub) with a real file.
#
# r130.2 sanitization: the INSTALLED system's resolv.conf must NOT bake in a
# site-specific gateway IP or LAN search domain. Two public resolvers are
# plenty for the chroot's apt during base-installer/pkgsel, and the booted
# system hands DNS back to systemd-resolved anyway. (The installer's own
# /etc/resolv.conf may still use the LAN router for speed — that lives in the
# ephemeral installer ramdisk and is never part of the shipped image.)
set +e
LOG=/var/log/early_command.log

if [ -d /target/etc ]; then
    rc_tmp="/target/etc/.resolv.conf.ncz.$$"
    rm -f "$rc_tmp"
    cat > "$rc_tmp" <<EOF
# NCZ install-time DNS (public-only; no site gateway baked in) —
# replaced by systemd-resolved on first boot.
nameserver 8.8.8.8
nameserver 1.1.1.1
options timeout:2 attempts:3
EOF
    if grep -q '^options timeout:2 attempts:3$' "$rc_tmp" && mv -f "$rc_tmp" /target/etc/resolv.conf; then
        echo "[ncz-dns] wrote public-only /target/etc/resolv.conf at $(date -u +%FT%TZ)" >> "$LOG"
    else
        rm -f "$rc_tmp"
        echo "[ncz-dns] failed to publish /target/etc/resolv.conf at $(date -u +%FT%TZ)" >> "$LOG"
    fi
else
    echo "[ncz-dns] /target/etc missing at $(date -u +%FT%TZ)" >> "$LOG"
fi
exit 0
NCZDNSHOOK
        if grep -q '^exit 0$' "$hook_tmp" && chmod 0755 "$hook_tmp" && mv -f "$hook_tmp" "$hook_final"; then
            :
        else
            rm -f "$hook_tmp"
            echo "[watcher] failed to publish $hook_final"
        fi
    }

    write_ncz_dns_hook /usr/lib/base-installer.d
    write_ncz_dns_hook /usr/lib/pre-pkgsel.d
    echo "[watcher] installed ncz DNS hooks for base-installer.d + pre-pkgsel.d"
}
install_ncz_dns_hooks

# Netinstall-bootstrap carries a small regular-deb pool on the medium but keeps
# .disk/base_installable absent so base-installer still debootstraps from the
# HTTP mirror. This pre-pkgsel hook activates only when that non-empty regular
# Packages index exists, then makes file:///cdrom the pinned first source for
# pkgsel/include.
install_ncz_bootstrap_pool_hook() {
    hook_dir=/usr/lib/pre-pkgsel.d
    hook_tmp="$hook_dir/.20ncz-bootstrap-pool.$$"
    hook_final="$hook_dir/20ncz-bootstrap-pool"

    mkdir -p "$hook_dir"
    rm -f "$hook_tmp"
    cat > "$hook_tmp" <<'NCZBOOTSTRAPPOOL'
#!/bin/sh
# 20ncz-bootstrap-pool - prefer the medium's pkgsel bootstrap pool when present.
set +e
LOG=/var/log/early_command.log
# Follow the release profile for the on-media suite; the medium ships
# dists/<NCZ_BASE_CODENAME>, so a hard-coded suite makes every apt-get update
# against file:///cdrom fail with "File not found - /cdrom/dists/<suite>/...".
NCZ_BASE_CODENAME=""
for _rel in /cdrom/ncz-payload/RELEASE /hd-media/ncz-payload/RELEASE \
            /media/cdrom/ncz-payload/RELEASE /run/live/medium/ncz-payload/RELEASE; do
    [ -r "$_rel" ] && . "$_rel" && break
done
# 2026-09-24: this had TWO amd64-migration leftovers in one line. The suite
# fallback was "resolute" -- an Ubuntu codename this project stopped targeting
# and which exists nowhere in the archive any more, so an unset
# NCZ_BASE_CODENAME silently produced a path that can never match. And
# binary-arm64 was hardcoded, so on amd64 the index was looked for under the
# wrong architecture and never found. Both now follow the real target.
NCZ_DEB_ARCH=$(uname -m 2>/dev/null)
case "$NCZ_DEB_ARCH" in
    aarch64) NCZ_DEB_ARCH=arm64 ;;
    x86_64)  NCZ_DEB_ARCH=amd64 ;;
esac
INDEX=/cdrom/dists/${NCZ_BASE_CODENAME:-forky}/main/binary-${NCZ_DEB_ARCH}/Packages

if [ -e /cdrom/.disk/base_installable ]; then
    echo "[ncz-bootstrap-pool] base-installable media already uses cdrom; skipping" >> "$LOG"
    exit 0
fi
if [ ! -s "$INDEX" ]; then
    echo "[ncz-bootstrap-pool] no non-empty cdrom Packages index; skipping" >> "$LOG"
    exit 0
fi
if [ ! -d /target/etc/apt ]; then
    echo "[ncz-bootstrap-pool] /target/etc/apt missing; skipping" >> "$LOG"
    exit 0
fi

mkdir -p /target/cdrom /target/etc/apt/sources.list.d /target/etc/apt/preferences.d
if ! grep -qs ' /target/cdrom ' /proc/mounts; then
    if mount --bind /cdrom /target/cdrom >> "$LOG" 2>&1; then
        echo "[ncz-bootstrap-pool] mounted /cdrom at /target/cdrom" >> "$LOG"
    else
        echo "[ncz-bootstrap-pool] failed to bind-mount /cdrom into /target" >> "$LOG"
        exit 0
    fi
fi

cat > /target/etc/apt/sources.list.d/cixmini-cdrom.list <<EOF
deb [trusted=yes] file:///cdrom ${NCZ_BASE_CODENAME:-forky} main
EOF
cat > /target/etc/apt/preferences.d/00cixmini-bootstrap-pool.pref <<'EOF'
Package: *
Pin: release o=NCZ
Pin-Priority: 1001
EOF

CHROOT_BIN=""
for c in /usr/sbin/chroot /usr/bin/chroot /bin/chroot; do
    if [ -x "$c" ]; then
        CHROOT_BIN="$c"
        break
    fi
done

if [ -x /target/usr/bin/apt-get ] && [ -n "$CHROOT_BIN" ]; then
    "$CHROOT_BIN" /target /usr/bin/apt-get \
        -o Dir::Etc::sourcelist="sources.list.d/cixmini-cdrom.list" \
        -o Dir::Etc::sourceparts="-" \
        -o APT::Get::List-Cleanup="0" \
        update >> "$LOG" 2>&1 \
        || echo "[ncz-bootstrap-pool] local apt-get update failed; pkgsel may use network fallback" >> "$LOG"
fi

echo "[ncz-bootstrap-pool] file:///cdrom source and NCZ pin installed" >> "$LOG"
exit 0
NCZBOOTSTRAPPOOL

    if grep -q '^exit 0$' "$hook_tmp" && chmod 0755 "$hook_tmp" && mv -f "$hook_tmp" "$hook_final"; then
        echo "[watcher] installed ncz bootstrap-pool hook for pre-pkgsel.d"
    else
        rm -f "$hook_tmp"
        echo "[watcher] failed to publish $hook_final"
    fi
}
install_ncz_bootstrap_pool_hook

# Debian pkgsel ships /usr/lib/pre-pkgsel.d/90popcon, which unconditionally
# runs `apt-install --no-recommends popularity-contest` before pkgsel/include is
# considered. In the baked-rootfs flow pkgsel is supposed to be a no-op, and on
# forky DIAG runs popcon's postinst fails under d-i with fd 3 closed. Rewrite
# that hook immediately before pkgsel reaches it.
install_ncz_disable_popcon_hook() {
    hook_dir=/usr/lib/pre-pkgsel.d
    hook_tmp="$hook_dir/.00ncz-disable-popcon.$$"
    hook_final="$hook_dir/00ncz-disable-popcon"

    mkdir -p "$hook_dir"
    rm -f "$hook_tmp"
    cat > "$hook_tmp" <<'NCZNOPOPCON'
#!/bin/sh
set +e
LOG=/var/log/early_command.log
cat > /usr/lib/pre-pkgsel.d/90popcon <<'EOF'
#!/bin/sh
exit 0
EOF
chmod 0755 /usr/lib/pre-pkgsel.d/90popcon 2>/dev/null || true
echo "[ncz-disable-popcon] disabled pkgsel 90popcon hook" >> "$LOG"
exit 0
NCZNOPOPCON

    if grep -q '^exit 0$' "$hook_tmp" && chmod 0755 "$hook_tmp" && mv -f "$hook_tmp" "$hook_final"; then
        echo "[watcher] installed ncz disable-popcon hook for pre-pkgsel.d"
    else
        rm -f "$hook_tmp"
        echo "[watcher] failed to publish $hook_final"
    fi
}
install_ncz_disable_popcon_hook

# 2026-05-08 take15: install a custom /etc/udhcpc/default.script that
# unconditionally writes /etc/resolv.conf with our 3-nameserver chain
# (8.8.8.8 + 1.1.1.1 + DHCP-provided). udhcpc in d-i runs
# this script on every DHCP bound|renew|deconfig event. By replacing
# the script BEFORE DHCP runs (early_command fires before netcfg),
# our resolv.conf survives every renewal natively — no backgrounded
# subshell that could die when parent exits, no race with the DHCP
# clobberer.
#
# Take11/take12 used a backgrounded `( while true ) &` watcher.
# Operator-confirmed evidence on the MS-R1 test board (resolv.conf had only the LAN
# router IP after several minutes) suggests the subshell didn't
# survive parent exit on busybox 1.35 ash. The udhcpc script approach
# avoids the daemonization problem entirely.
mkdir -p /etc/udhcpc
cat > /etc/udhcpc/default.script <<'UDHCPCDEFAULT'
#!/bin/sh
# NCZ d-i custom udhcpc script — installs resolv.conf with
# fallback nameservers (8.8.8.8 + 1.1.1.1) ALWAYS present, regardless
# of what DHCP serves. The LAN router DNS may or may not be reliable;
# the public anycast resolvers always are.
#
# Called by udhcpc with $1 in {deconfig, leasefail, nak, bound, renew}
# and DHCP options exposed as env vars (interface, ip, subnet, router,
# dns, domain, ...).

case "$1" in
    bound|renew)
        # Configure the IP + default route from DHCP
        ip addr flush dev "$interface" 2>/dev/null
        ip addr add "$ip/$(echo "$subnet" | awk -F. '{c=0; for(i=1;i<=4;i++){n=$i; while(n){c+=n%2; n=int(n/2)}}; print c}')" dev "$interface" 2>/dev/null \
            || ifconfig "$interface" "$ip" netmask "$subnet" 2>/dev/null
        if [ -n "$router" ]; then
            for r in $router; do
                ip route add default via "$r" 2>/dev/null \
                    || route add default gw "$r" 2>/dev/null
                break
            done
        fi
        # Build resolv.conf with fallback chain
        {
            [ -n "$domain" ] && echo "search $domain"
            for ns in $dns; do
                echo "nameserver $ns"
            done
            echo "nameserver 8.8.8.8"
            echo "nameserver 1.1.1.1"
            echo "options timeout:2 attempts:3"
        } > /etc/resolv.conf
        ;;
    deconfig)
        ip addr flush dev "$interface" 2>/dev/null
        ;;
esac
exit 0
UDHCPCDEFAULT
chmod +x /etc/udhcpc/default.script
echo "[watcher] installed custom /etc/udhcpc/default.script for resolv.conf fallback chain"

# Belt-and-suspenders: write /etc/resolv.conf NOW with fallback nameservers
# in case any d-i step uses DNS BEFORE DHCP populates it. udhcpc will
# overwrite this with the full chain (LAN router + 8.8.8.8 + 1.1.1.1)
# on first bound event.
{
    echo "search ncz.lan"
    echo "nameserver 8.8.8.8"
    echo "nameserver 1.1.1.1"
    echo "options timeout:2 attempts:3"
} > /etc/resolv.conf
echo "[watcher] pre-DHCP /etc/resolv.conf seeded with public fallbacks"

# 2026-05-08 take18 (per MS-R1 test-board take17 install failure at 95% / pkgsel
# "Temporary failure resolving 'ports.ubuntu.com'"):
#
# Take15-take17 evolution:
#   take15 — installed custom /etc/udhcpc/default.script (3-NS chain)
#   take16 — confirmed via di-diag that approach got OVERWRITTEN by
#            netcfg's own resolv.conf writer post-DHCP. Took15-16's
#            /etc/resolv.conf ended up with single LAN-router NS only.
#   take17 — added /target/etc/resolv.conf sync from /etc/resolv.conf,
#            but since /etc/resolv.conf was ALREADY single-NS by then,
#            /target/etc/resolv.conf inherited single-NS too. Pkgsel
#            failed when LAN router DNS glitched — no public fallback.
#
# Take18: stop using udhcpc default.script as the writer. The watcher
# itself authoritatively REWRITES BOTH resolv.conf files on every poll
# tick with the full 3-nameserver chain (LAN router + 8.8.8.8 +
# 1.1.1.1). LAN router pulled dynamically from default-route; if it
# changes (e.g. DHCP renewal moves us), we re-pin on next tick.
#
# /target/etc/resolv.conf may be a symlink → ../run/systemd/resolve/
# stub-resolv.conf. cat > follows the symlink, so writing to the
# canonical path Just Works. We pre-create the target dir if missing.
RESOLV_LAST_WROTE=""

ensure_resolv_conf() {
    rc_path="$1"
    # r130.2 sanitization: $2 = include_router. "1" (default) = installer
    # ramdisk /etc/resolv.conf — keep the LAN router first for fast install-time
    # DNS (ephemeral, never shipped). "0" = the INSTALLED system's
    # /target/etc/resolv.conf — public resolvers ONLY, no site gateway IP and
    # no LAN search domain baked into the image.
    include_router="${2:-1}"
    [ -d "$(dirname "$rc_path")" ] || return 0
    # If rc_path is a symlink to a missing target dir, mkdir -p the
    # target dir so cat > $rc_path can follow + write.
    if [ -L "$rc_path" ]; then
        rc_target="$(readlink -f "$rc_path" 2>/dev/null)"
        [ -n "$rc_target" ] && mkdir -p "$(dirname "$rc_target")" 2>/dev/null
    fi

    # Pull current LAN gateway from default route. If there is no default
    # route yet there is no gateway to name, so emit none: the public
    # resolvers below still work. This used to fall back to a hardcoded
    # the lab gateway address, which is only correct on one LAN and is unreachable
    # everywhere else -- including inside qemu's 10.0.2.0/24. Because that
    # address was written FIRST, with options timeout:2 attempts:3, every
    # lookup burned ~6s on a dead resolver before reaching 8.8.8.8.
    # Measured on the arm64 build host 2026-09-26: choose-mirror ran at 23:30:51 against
    # exactly that resolv.conf, every fetch failed, and it reported "mirror
    # does not have any suite symlinks" / "mirror does not support the
    # specified release (forky)". The corrected file landed at 23:30:53, two
    # seconds too late, and the install stopped on the mirror dialog.
    ROUTER="$(ip route show default 2>/dev/null | awk '/default/ {print $3; exit}')"

    rc_tmp="/tmp/.watcher-resolv.tmp.$$"
    {
        if [ "$include_router" = "1" ] && [ -n "$ROUTER" ]; then
            echo "search ncz.lan"
            echo "nameserver $ROUTER"
        fi
        echo "nameserver 8.8.8.8"
        echo "nameserver 1.1.1.1"
        echo "options timeout:2 attempts:3"
    } > "$rc_tmp"

    if [ ! -f "$rc_path" ] || ! cmp -s "$rc_tmp" "$rc_path" 2>/dev/null; then
        # cat > follows symlink; cp would dereference and write to symlink target
        # (same behavior). Either way, we don't want to clobber a symlink with
        # a regular file, since systemd-resolved expects the symlink shape.
        cat "$rc_tmp" > "$rc_path" 2>/dev/null \
            && RESOLV_LAST_WROTE="$(date -u +%H:%M:%S)" \
            && echo "[watcher] (re)wrote $rc_path (router=$([ "$include_router" = 1 ] && echo "$ROUTER" || echo none)) at $RESOLV_LAST_WROTE"
    fi
    rm -f "$rc_tmp"
}

sync_target_resolv() {
    # installer ramdisk: keep LAN router for speed (ephemeral, not shipped)
    ensure_resolv_conf /etc/resolv.conf 1
    # installed system: public resolvers only (no site gateway / search domain)
    [ -d /target/etc ] && ensure_resolv_conf /target/etc/resolv.conf 0
}

SSHD_PATCHED=0
i=0
# Take19 per review audit: drop the 1800s ceiling — the d-i hooks are now
# the deterministic fix, but keep the watcher running for the full install
# duration so belt-and-suspenders sync_target_resolv() never expires.
while :; do
    sync_target_resolv
    if [ "$SSHD_PATCHED" -eq 0 ] && ! ncz_ra_off && [ -f /etc/ssh/sshd_config ] && pidof sshd >/dev/null 2>&1; then
        echo "[watcher] sshd live + sshd_config present at i=$i"

        sed -i \
            -e 's|^[[:space:]]*#*[[:space:]]*PermitRootLogin.*|PermitRootLogin yes|' \
            -e 's|^[[:space:]]*#*[[:space:]]*PubkeyAuthentication.*|PubkeyAuthentication yes|' \
            -e 's|^[[:space:]]*#*[[:space:]]*PasswordAuthentication.*|PasswordAuthentication yes|' \
            /etc/ssh/sshd_config

        grep -q '^PermitRootLogin yes' /etc/ssh/sshd_config \
            || echo 'PermitRootLogin yes' >> /etc/ssh/sshd_config
        grep -q '^PubkeyAuthentication yes' /etc/ssh/sshd_config \
            || echo 'PubkeyAuthentication yes' >> /etc/ssh/sshd_config
        grep -q '^PasswordAuthentication yes' /etc/ssh/sshd_config \
            || echo 'PasswordAuthentication yes' >> /etc/ssh/sshd_config

        # Primary mechanism: kill -HUP makes sshd re-read config.
        # /etc/init.d/ssh fallbacks are guarded with 2>/dev/null; if
        # network-console didn't materialize the wrapper, they fail
        # silently (busybox d-i initrd lacks /etc/init.d/ssh by default,
        # but post-udeb-unpack the wrapper may exist).
        # shellcheck disable=SC2046
        kill -HUP $(pidof sshd) 2>/dev/null
        /etc/init.d/ssh restart 2>/dev/null
        /etc/init.d/ssh reload 2>/dev/null

        echo "[watcher] post-patch sshd_config:"
        grep -E '^(PermitRootLogin|PubkeyAuthentication|PasswordAuthentication)' /etc/ssh/sshd_config
        echo "[watcher] post-patch sshd procs:"
        # shellcheck disable=SC2009  # busybox d-i has no pgrep
        ps | grep -E '[s]shd' | head -5
        if grep -q '^PermitRootLogin yes' /etc/ssh/sshd_config \
           && grep -q '^PubkeyAuthentication yes' /etc/ssh/sshd_config \
           && grep -q '^PasswordAuthentication yes' /etc/ssh/sshd_config \
           && pidof sshd >/dev/null 2>&1; then
            echo "[watcher] sshd patch VERIFIED $(date -u +%FT%TZ) — continuing /target resolv.conf sync"
            SSHD_PATCHED=1
        else
            echo "[watcher] ERROR: sshd patch/reload verification failed; will retry"
        fi
        # Do NOT exit — keep looping to maintain /target/etc/resolv.conf
        # against pkgsel/apt-setup chroot DNS clobber.
    fi
    sleep 1
    i=$((i + 1))
done
