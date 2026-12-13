#!/bin/bash
# test-sky1-boot-entries.sh -- the Sky1 (arm64) systemd-boot menu under the
# two-kernel-line contract (assets/kernel/KERNEL-LINES).
#
# build/70-bootloader.sh generates its loader entries between the
# "BEGIN/END sky1 loader entries" markers. This test extracts that region
# VERBATIM and runs it against a sandbox ESP (no root, no apt/bootctl/
# efibootmgr, nothing outside the sandbox):
#   * desktop flavour (and absent/garbage /etc/ncz/flavour): default = the
#     next line, extra entry cixmini-stable labelled "Stable";
#   * server flavour: default = the stable line, extra entry cixmini-edge
#     labelled "Edge" (a menu label only, never an apt channel);
#   * rescue entry pinned to RECOVERY_LINE, recovery-partition entry gated
#     on RESCUE_READY + the NCZRESCUE partition;
#   * refresh independence: an existing rescue/recovery entry and every
#     kernel it references survive a re-run BYTE-FOR-BYTE;
#   * fresh install onto a reused ESP: with no preserved entry an orphaned
#     stale recovery kernel/initrd is wiped and re-staged from /boot, and a
#     stale ESP copy cannot mask a missing /boot default kernel (server);
#   * the component record is read from INSTALLER_META first (legacy fallbacks
#     still honoured), so a custom meta dir cannot be ignored;
#   * a multi-line PARTUUID is rejected whole — it never reaches the recovery
#     entry's options line;
#   * negative cases: missing default kernel is fatal; a missing extra or
#     recovery kernel skips only its own entry; a broken contract is refused;
#   * source hygiene: no hardcoded KVER, no cixmini-next / KVER_NEXT left;
#   * control: a deliberately broken generator (rescue pinned to the default
#     kernel instead of RECOVERY_LINE) is DETECTED by the same assertions.
#
# Usage: bash build/test-sky1-boot-entries.sh
# Scratch lives under the checkout's gitignored .test-tmp/ (never /tmp).
set -uo pipefail
ROOT="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/.." && pwd)"
GEN="${NCZ_BOOT_GEN:-$ROOT/build/70-bootloader.sh}"
PASS=0; FAIL=0
ok()  { PASS=$((PASS + 1)); printf 'ok   %s\n' "$1"; }
bad() { FAIL=$((FAIL + 1)); printf 'FAIL %s\n' "$1" >&2; }

mkdir -p "$ROOT/.test-tmp"
W="$(mktemp -d "$ROOT/.test-tmp/sky1-boot.XXXXXX")"
trap 'rm -rf "$W"' EXIT

# shellcheck source=lib/kernel-lines.sh
. "$ROOT/build/lib/kernel-lines.sh"
KV_STABLE="$(ncz_kl_kver stable arm64)"
KV_NEXT="$(ncz_kl_kver next arm64)"
[ -n "$KV_STABLE" ] && [ -n "$KV_NEXT" ] && [ "$KV_STABLE" != "$KV_NEXT" ] \
    || { bad "contract does not name two distinct Sky1 kernels"; exit 1; }
# Last token of the generator's base cmdline — read from the script so the
# recovery "not truncated" assertion tracks the real cmdline, not a copy.
BASE_TAIL=$(sed -n 's/^MARTJOHNSON_CMDLINE="\(.*\)"$/\1/p' "$GEN" | awk '{print $NF}')
[ -n "$BASE_TAIL" ] || { bad "cannot read the generator's base cmdline"; exit 1; }

CASE=""; SBX=""; GEN_RC=0; FAIL_INSTALL=0
new_case() { # new_case <name> [generator]
    CASE="$W/$1"; SBX="$CASE/sbx"
    NCZ_T_META_DIR=""   # per-case INSTALLER_META override (run_gen); never leak
    local gen="${2:-$GEN}"
    mkdir -p "$SBX/boot/efi/loader/entries" "$SBX/boot" "$SBX/meta" \
             "$SBX/etc/ncz" "$SBX/etc/kernel" "$SBX/bin"
    printf 'IMAGE-%s\n' "$KV_STABLE" > "$SBX/boot/vmlinuz-$KV_STABLE"
    printf 'IMAGE-%s\n' "$KV_NEXT"   > "$SBX/boot/vmlinuz-$KV_NEXT"
    cat > "$SBX/bin/findmnt" <<'EOF'
#!/bin/bash
echo /dev/sda2
EOF
    cat > "$SBX/bin/blkid" <<'EOF'
#!/bin/bash
if [ "$1" = "-L" ]; then
    [ "$2" = NCZRESCUE ] || exit 1
    [ -n "${NCZ_T_RESCUE_DEV:-}" ] || exit 1
    printf '%s\n' "$NCZ_T_RESCUE_DEV"; exit 0
fi
if [ "$1" = "-s" ]; then
    dev="${*: -1}"
    if [ -n "${NCZ_T_RESCUE_DEV:-}" ] && [ "$dev" = "$NCZ_T_RESCUE_DEV" ]; then
        printf '%s\n' "${NCZ_T_RESCUE_UUID:-rescue-uuid-0000}"
    else
        printf '%s\n' "${NCZ_T_ROOT_UUID:-root-uuid-0000}"
    fi
    exit 0
fi
exit 1
EOF
    chmod +x "$SBX/bin/findmnt" "$SBX/bin/blkid"
    # Hermetic lsblk: the generator's PARTLABEL fallback must never see the
    # host's real block devices.
    cat > "$SBX/bin/lsblk" <<'EOF'
#!/bin/bash
exit 0
EOF
    chmod +x "$SBX/bin/lsblk"
    sed -n '/^# --- BEGIN sky1 loader entries/,/^# --- END sky1 loader entries/p' "$gen" > "$CASE/gen.raw"
    [ -s "$CASE/gen.raw" ] || { bad "cannot extract the entry generator from $gen"; exit 1; }
    sed -e "s#/boot/efi#$SBX/boot/efi#g" \
        -e "s#/boot/vmlinuz#$SBX/boot/vmlinuz#g" \
        -e "s#/usr/local/lib/cix-installer#$SBX/meta#g" \
        -e "s#/etc/cix-installer#$SBX/etc/cix-installer#g" \
        -e "s#/var/lib/cix-components#$SBX/var/lib/cix-components#g" \
        -e "s#/etc/kernel#$SBX/etc/kernel#g" \
        "$CASE/gen.raw" > "$SBX/gen.sh"
}
run_gen() { # run_gen [contract-file] -> GEN_RC, log in $CASE/gen.log
    if [ "$FAIL_INSTALL" = 1 ]; then
        cat > "$SBX/bin/install" <<'EOF'
#!/bin/bash
exit 1
EOF
        chmod +x "$SBX/bin/install"
    fi
    ( cd "$SBX" && PATH="$SBX/bin:$PATH" \
      INSTALLER_META="${NCZ_T_META_DIR:-$SBX/meta}" BUILD_VERSION="test-build" EFI_RT_WORKAROUND="" \
      NCZ_KERNEL_LINES_LIB="$ROOT/build/lib/kernel-lines.sh" \
      NCZ_KERNEL_LINES_FILE="${1:-$ROOT/assets/kernel/KERNEL-LINES}" \
      NCZ_FLAVOUR_FILE="$SBX/etc/ncz/flavour" \
      NCZ_T_RESCUE_DEV="${RESCUE_DEV:-}" NCZ_T_RESCUE_UUID="${RESCUE_UUID:-}" \
      bash -euo pipefail "$SBX/gen.sh" ) > "$CASE/gen.log" 2>&1
    GEN_RC=$?
}
ent()  { cat "$SBX/boot/efi/loader/entries/$1.conf" 2>/dev/null; }
has()  { ent "$1" | grep -q "$2"; }
check() { # check <name> <want> <got>
    if [ "$2" = "$3" ]; then ok "$1"; else bad "$1: want [$2] got [$3]"; fi
}
flavour() { printf '%s\n' "$1" > "$SBX/etc/ncz/flavour"; }

# --- 1. desktop: absent flavour file falls back to desktop -------------------------------
new_case desktop
run_gen
check "desktop: generator exits 0" 0 "$GEN_RC"
check "desktop: default entry boots the next line" "$KV_NEXT" "$(ent cixmini-default | sed -n 's/^version //p')"
has cixmini-default '\[default\]' && ok "desktop: default title carries [default]" || bad "desktop: no [default] marker"
check "desktop: extra entry is cixmini-stable on the stable line" "$KV_STABLE" "$(ent cixmini-stable | sed -n 's/^version //p')"
has cixmini-stable '\[Stable\]' && ok "desktop: extra entry labelled Stable" || bad "desktop: extra entry not labelled Stable"
[ ! -e "$SBX/boot/efi/loader/entries/cixmini-edge.conf" ] && ok "desktop: no edge entry" || bad "desktop: edge entry present"
check "desktop: loader default" "default cixmini-default" "$(sed -n 's/^default /default /p' "$SBX/boot/efi/loader/loader.conf")"
check "desktop: rescue pinned to the recovery line" "$KV_STABLE" "$(ent cixmini-rescue | sed -n 's/^version //p')"
has cixmini-rescue 'systemd.unit=rescue.target' && ok "desktop: rescue boots rescue.target" || bad "desktop: rescue missing rescue.target"
check "desktop: safe entry boots the secondary (stable) kernel, not the default" "$KV_STABLE" "$(ent cixmini-safe | sed -n 's/^version //p')"
has cixmini-safe '\[Stable, accelerators disabled\]' && ok "desktop: safe title labels the secondary line" || bad "desktop: safe title missing secondary label"
check "desktop: console entry boots the default kernel" "$KV_NEXT" "$(ent cixmini-console | sed -n 's/^version //p')"
[ ! -e "$SBX/boot/efi/loader/entries/cixmini-recovery.conf" ] && ok "desktop: no recovery entry without RESCUE_READY" || bad "desktop: recovery entry without RESCUE_READY"
[ -f "$SBX/boot/efi/vmlinuz-$KV_STABLE" ] && [ -f "$SBX/boot/efi/vmlinuz-$KV_NEXT" ] \
    && ok "desktop: both kernels staged on the ESP" || bad "desktop: kernels missing from the ESP"
grep -q 'flavour defaults to desktop' "$CASE/gen.log" && ok "desktop: absent flavour file logged" || bad "desktop: no fallback log"

# --- 2. server: flavour file selects the stable default + Edge extra ---------------------
new_case server
flavour server
run_gen
check "server: generator exits 0" 0 "$GEN_RC"
check "server: default entry boots the stable line" "$KV_STABLE" "$(ent cixmini-default | sed -n 's/^version //p')"
check "server: extra entry is cixmini-edge on the next line" "$KV_NEXT" "$(ent cixmini-edge | sed -n 's/^version //p')"
has cixmini-edge '\[Edge\]' && ok "server: extra entry labelled Edge" || bad "server: extra entry not labelled Edge"
[ ! -e "$SBX/boot/efi/loader/entries/cixmini-stable.conf" ] && ok "server: no stable entry" || bad "server: stable entry present"
check "server: rescue still pinned to the recovery line" "$KV_STABLE" "$(ent cixmini-rescue | sed -n 's/^version //p')"
check "server: safe entry boots the secondary (edge) kernel, not the default" "$KV_NEXT" "$(ent cixmini-safe | sed -n 's/^version //p')"
check "server: loader default" "default cixmini-default" "$(sed -n 's/^default /default /p' "$SBX/boot/efi/loader/loader.conf")"

# --- 3. garbage flavour file falls back to desktop ----------------------------------------
new_case garbage
flavour banana
run_gen
check "garbage flavour: generator exits 0" 0 "$GEN_RC"
check "garbage flavour: desktop default" "$KV_NEXT" "$(ent cixmini-default | sed -n 's/^version //p')"
grep -q 'falling back to desktop' "$CASE/gen.log" && ok "garbage flavour: fallback logged" || bad "garbage flavour: no fallback log"

# --- 4. refresh independence: rescue/recovery carried forward byte-for-byte ---------------
new_case refresh
flavour server
# An old recovery pin from a previous image line: a DIFFERENT KVER than either
# shipped line, plus its own initrd. Both the kernel and the initrd referenced
# by the preserved entry must survive the wipe byte-for-byte.
OLD_REC_KV="7.0.0-sky1-ncz"
RESCUE_ORIG="$CASE/rescue.orig"; RECOVERY_ORIG="$CASE/recovery.orig"
cat > "$RESCUE_ORIG" <<EOF
title   operator-customised rescue — do not rewrite
sort-key 4-rescue
version $KV_STABLE
linux   /vmlinuz-$KV_STABLE
options root=PARTUUID=old-root ro systemd.unit=rescue.target
EOF
cat > "$RECOVERY_ORIG" <<EOF
title   operator-customised recovery partition — do not rewrite
sort-key 5-recovery
version $OLD_REC_KV
linux   /vmlinuz-$OLD_REC_KV
initrd  /initrd.img-$OLD_REC_KV
options root=PARTUUID=old-recovery ro
EOF
cp "$RESCUE_ORIG" "$SBX/boot/efi/loader/entries/cixmini-rescue.conf"
cp "$RECOVERY_ORIG" "$SBX/boot/efi/loader/entries/cixmini-recovery.conf"
printf 'PINNED-RECOVERY-BYTES\n' > "$SBX/boot/efi/vmlinuz-$KV_STABLE"
printf 'PINNED-OLD-RECOVERY-KERNEL\n' > "$SBX/boot/efi/vmlinuz-$OLD_REC_KV"
printf 'PINNED-OLD-RECOVERY-INITRD\n' > "$SBX/boot/efi/initrd.img-$OLD_REC_KV"
# A stale initrd for a kernel nobody references must be wiped.
printf 'STALE-INITRD\n' > "$SBX/boot/efi/initrd.img-$KV_NEXT"
run_gen
check "refresh: generator exits 0" 0 "$GEN_RC"
cmp -s "$RESCUE_ORIG" "$SBX/boot/efi/loader/entries/cixmini-rescue.conf" \
    && ok "refresh: rescue entry preserved byte-for-byte" || bad "refresh: rescue entry was rewritten"
cmp -s "$RECOVERY_ORIG" "$SBX/boot/efi/loader/entries/cixmini-recovery.conf" \
    && ok "refresh: recovery entry preserved byte-for-byte" || bad "refresh: recovery entry was rewritten"
check "refresh: recovery kernel never overwritten" "PINNED-RECOVERY-BYTES" "$(cat "$SBX/boot/efi/vmlinuz-$KV_STABLE")"
check "refresh: kernel referenced by a preserved entry survives the wipe" \
    "PINNED-OLD-RECOVERY-KERNEL" "$(cat "$SBX/boot/efi/vmlinuz-$OLD_REC_KV")"
check "refresh: initrd referenced by a preserved entry survives the wipe" \
    "PINNED-OLD-RECOVERY-INITRD" "$(cat "$SBX/boot/efi/initrd.img-$OLD_REC_KV")"
[ ! -e "$SBX/boot/efi/initrd.img-$KV_NEXT" ] && ok "refresh: unreferenced stale initrd wiped" \
    || bad "refresh: stale initrd left on ESP"
check "refresh: default entry regenerated" "1" "$(ent cixmini-default | grep -c 'test-build')"
check "refresh: extra edge entry regenerated" "$KV_NEXT" "$(ent cixmini-edge | sed -n 's/^version //p')"

# --- 4b. preservation handles ABSOLUTE paths, tabs and CRLF in the .conf ---------------------
# Directly exercises the basename-on-both-sides matching: the preserved entry
# uses /boot/efi/... absolute paths, tab separators and CRLF line endings, and
# the referenced kernel + initrd must still survive the wipe byte-for-byte.
new_case refresh-paths
flavour server
OLD2="6.9.0-sky1-ncz"
printf 'title\told recovery\r\nsort-key 5-recovery\r\nversion %s\r\nlinux\t/boot/efi/vmlinuz-%s\r\ninitrd\t/boot/efi/initrd.img-%s\r\noptions root=PARTUUID=x ro\r\n' \
    "$OLD2" "$OLD2" "$OLD2" > "$SBX/boot/efi/loader/entries/cixmini-recovery.conf"
printf 'ABS-KERNEL\n' > "$SBX/boot/efi/vmlinuz-$OLD2"
printf 'ABS-INITRD\n' > "$SBX/boot/efi/initrd.img-$OLD2"
run_gen
check "paths: generator exits 0" 0 "$GEN_RC"
check "paths: absolute-path kernel preserved (basename match)" "ABS-KERNEL" "$(cat "$SBX/boot/efi/vmlinuz-$OLD2")"
check "paths: absolute-path initrd preserved (basename match)" "ABS-INITRD" "$(cat "$SBX/boot/efi/initrd.img-$OLD2")"

# --- 4c. a zero-byte ESP kernel stub is healed from /boot, not kept --------------------------
# The stub is the RECOVERY kernel and a preserved rescue entry pins it, so the
# wipe deliberately keeps it (it is seeded in KEPT_FILES). Only the staging -s
# gate can heal it: a non-empty pin is kept byte-for-byte, but a zero-byte stub
# must be re-staged from /boot.
new_case heal-stub
cat > "$SBX/boot/efi/loader/entries/cixmini-rescue.conf" <<EOF
title   rescue (Sky1) — kernel $KV_STABLE rescue.target — old
sort-key 4-rescue
version $KV_STABLE
linux   /vmlinuz-$KV_STABLE
options root=PARTUUID=old-root ro systemd.unit=rescue.target
EOF
: > "$SBX/boot/efi/vmlinuz-$KV_STABLE"   # zero-byte recovery-kernel stub, kept by the wipe
run_gen
check "heal: generator exits 0" 0 "$GEN_RC"
[ -s "$SBX/boot/efi/vmlinuz-$KV_STABLE" ] && ok "heal: zero-byte recovery kernel re-staged (non-empty)" || bad "heal: zero-byte stub kept"
check "heal: re-staged kernel matches the /boot source" "$(cat "$SBX/boot/vmlinuz-$KV_STABLE")" "$(cat "$SBX/boot/efi/vmlinuz-$KV_STABLE")"

# --- 4d. negative: a failed ESP copy is fatal and never advertises the kernel ----------------
new_case failed-install
FAIL_INSTALL=1
run_gen
FAIL_INSTALL=0
[ "$GEN_RC" -ne 0 ] && ok "failed ESP install: generator fails (rc=$GEN_RC)" || bad "failed ESP install: generator passed"
[ ! -e "$SBX/boot/efi/vmlinuz-$KV_STABLE" ] && ok "failed ESP install: no kernel recorded on ESP" || bad "failed ESP install: partial destination remains"
[ ! -e "$SBX/boot/efi/loader/entries/cixmini-default.conf" ] \
    && ok "failed ESP install: no default entry advertised" || bad "failed ESP install: default entry written"

# --- 4d. the recovery kernel's initrd is preserved while a preserved entry pins it -----------
# The seed is conditional on a preserved rescue/recovery entry: with one present
# (even without an initrd line of its own) the recovery initrd survives the wipe.
new_case rec-initrd-seed
cat > "$SBX/boot/efi/loader/entries/cixmini-rescue.conf" <<EOF
title   rescue (Sky1) — kernel $KV_STABLE rescue.target — old
sort-key 4-rescue
version $KV_STABLE
linux   /vmlinuz-$KV_STABLE
options root=PARTUUID=old-root ro systemd.unit=rescue.target
EOF
printf 'REC-INITRD-SEED\n' > "$SBX/boot/efi/initrd.img-$KV_STABLE"
run_gen
check "seed: recovery initrd preserved while an entry is preserved" "REC-INITRD-SEED" "$(cat "$SBX/boot/efi/initrd.img-$KV_STABLE")"

# --- 4e. fresh install onto a reused ESP: orphaned recovery state is re-staged ---------------
# No preserved rescue/recovery entry: nothing pins the recovery kernel, so a
# stale non-empty ESP copy must NOT survive — it is wiped and re-staged from
# /boot. (The old unconditional KEPT_FILES seed kept it byte-for-byte, so a
# fresh install booted the previous image's kernel.)
new_case fresh-reused-esp
printf 'STALE-RECOVERY-KERNEL\n' > "$SBX/boot/efi/vmlinuz-$KV_STABLE"
printf 'STALE-RECOVERY-INITRD\n' > "$SBX/boot/efi/initrd.img-$KV_STABLE"
run_gen
check "fresh ESP: generator exits 0" 0 "$GEN_RC"
check "fresh ESP: stale recovery kernel re-staged from /boot" \
    "$(cat "$SBX/boot/vmlinuz-$KV_STABLE")" "$(cat "$SBX/boot/efi/vmlinuz-$KV_STABLE")"
if [ ! -e "$SBX/boot/efi/initrd.img-$KV_STABLE" ]; then
    ok "fresh ESP: orphaned recovery initrd wiped (nothing pins it)"
else
    bad "fresh ESP: orphaned recovery initrd kept"
fi

# --- 4f. server: a stale ESP copy must not mask a missing /boot default kernel ---------------
# On server DEFAULT_KVER == RECOVERY_KVER. With no preserved entry the stale
# ESP copy is wiped, so the missing /boot default hits the fatal guard instead
# of being silently "kept byte-for-byte" from the ESP.
new_case server-stale-mask
flavour server
rm -f "$SBX/boot/vmlinuz-$KV_STABLE"
printf 'STALE-SERVER-DEFAULT\n' > "$SBX/boot/efi/vmlinuz-$KV_STABLE"
run_gen
if [ "$GEN_RC" -ne 0 ]; then
    ok "stale mask: generator refuses (rc=$GEN_RC)"
else
    bad "stale mask: generator passed"
fi
if grep -q 'unbootable' "$CASE/gen.log"; then
    ok "stale mask: says unbootable"
else
    bad "stale mask: no diagnostic"
fi
if [ ! -e "$SBX/boot/efi/loader/entries/cixmini-default.conf" ]; then
    ok "stale mask: no default entry advertised"
else
    bad "stale mask: default entry written"
fi

# --- 5. recovery partition entry: RESCUE_READY + NCZRESCUE --------------------------------
new_case recovery
touch "$SBX/meta/RESCUE_READY"
RESCUE_DEV=/dev/sda9 RESCUE_UUID=aaaa1111-2222-3333-4444-555566667777 run_gen
check "recovery: generator exits 0" 0 "$GEN_RC"
check "recovery: entry pinned to the recovery line" "$KV_STABLE" "$(ent cixmini-recovery | sed -n 's/^version //p')"
has cixmini-recovery 'root=PARTUUID=aaaa1111-2222-3333-4444-555566667777' \
    && ok "recovery: boots the NCZRESCUE partition" || bad "recovery: wrong root partition"
check "recovery: entry has exactly one options line (bootable)" 1 "$(ent cixmini-recovery | grep -c '^options ')"
has cixmini-recovery 'rescue.target' && bad "recovery: must boot the normal cmdline, not rescue.target" \
    || ok "recovery: no rescue.target"
# Positive cmdline verification: the recovery entry must carry the FULL normal
# options line (root + rootwait + rw + the base Sky1 cmdline), not an empty or
# truncated one.
has cixmini-recovery 'rootwait' && ok "recovery: cmdline has rootwait" || bad "recovery: cmdline missing rootwait"
has cixmini-recovery ' rw ' && ok "recovery: cmdline mounts rw" || bad "recovery: cmdline missing rw"
has cixmini-recovery 'console=tty0' && ok "recovery: cmdline keeps the base console" || bad "recovery: cmdline missing base console"
has cixmini-recovery 'loglevel=4' && ok "recovery: cmdline keeps the base loglevel" || bad "recovery: cmdline missing base loglevel"
# Positive, precise verification: the options line must START with the exact
# recovery root prefix (root=PARTUUID + rootwait + rootfstype + rw) and must
# carry the full base cmdline through to its last token (not empty/truncated).
check "recovery: options begin with the recovery root prefix" \
    "options root=PARTUUID=aaaa1111-2222-3333-4444-555566667777 rootwait rootfstype=ext4 rw" \
    "$(ent cixmini-recovery | grep '^options ' | cut -d' ' -f1-5)"
has cixmini-recovery "$BASE_TAIL" \
    && ok "recovery: cmdline carries the base cmdline to its last token" \
    || bad "recovery: cmdline truncated before the base tail"
# Definitive, implementation-independent: the recovery partition boots NORMALLY
# (full standard cmdline, display kept) — unlike the rescue entry's rescue.target.
# Its options line must equal the DEFAULT entry's options line with ONLY the root
# PARTUUID swapped to the NCZRESCUE partition. SPLASH is empty in the sandbox, so
# the default options are exactly root-prefix + base cmdline; this proves the
# recovery entry inherits the whole cmdline (rootwait, rw, console, ...) and is
# neither empty nor truncated nor a rescue shell.
_def_opts=$(ent cixmini-default | sed -n 's/^options //p')
_rec_opts=$(ent cixmini-recovery | sed -n 's/^options //p')
check "recovery: full normal cmdline inherited, only root swapped to NCZRESCUE" \
    "${_def_opts/root-uuid-0000/aaaa1111-2222-3333-4444-555566667777}" "$_rec_opts"

# --- 5b. recovery discovery rejects a node that is not a block device ------------------------
# /dev/null exists on every host but is a CHARACTER device: the existence-gated
# -b guard must reject it, so no recovery entry is written for a non-block target.
new_case recovery-nonblock
touch "$SBX/meta/RESCUE_READY"
RESCUE_DEV=/dev/null RESCUE_UUID=aaaa1111-2222-3333-4444-555566667777 run_gen
check "nonblock: generator exits 0" 0 "$GEN_RC"
[ ! -e "$SBX/boot/efi/loader/entries/cixmini-recovery.conf" ] \
    && ok "nonblock: character device rejected, no recovery entry" || bad "nonblock: recovery entry written for a non-block device"

# --- 5c. discovery retries a partition that is transiently invisible -------------------------
# A flaky blkid whose first -L NCZRESCUE call fails (partition not registered
# yet) but whose second succeeds: the discovery retry loop must still find it.
new_case recovery-retry
touch "$SBX/meta/RESCUE_READY"
cat > "$SBX/bin/blkid" <<'EOF'
#!/bin/bash
if [ "$1" = "-L" ]; then
    [ "$2" = NCZRESCUE ] || exit 1
    n=$(cat .blkid.count 2>/dev/null || echo 0); n=$((n+1)); printf '%s\n' "$n" > .blkid.count
    [ "$n" -ge 2 ] || exit 1
    printf '%s\n' "$NCZ_T_RESCUE_DEV"; exit 0
fi
if [ "$1" = "-s" ]; then printf '%s\n' "${NCZ_T_RESCUE_UUID:-rescue-uuid-0000}"; exit 0; fi
exit 1
EOF
chmod +x "$SBX/bin/blkid"
RESCUE_DEV=/dev/sda9 RESCUE_UUID=aaaa1111-2222-3333-4444-555566667777 run_gen
check "retry: generator exits 0" 0 "$GEN_RC"
check "retry: recovery entry written after a transient discovery failure" "$KV_STABLE" "$(ent cixmini-recovery | sed -n 's/^version //p')"

# --- 5d. a multi-line PARTUUID is rejected whole, not line-by-line -----------------------------
# grep -Eq '^...$' matches ANY line, so a value carrying one valid UUID line
# plus junk passed validation and embed a newline in the options line
# (systemd-boot does not accept that). The whole value must be validated: both
# orders (valid line first / last) are treated as "not found".
new_case recovery-uuid-multiline
touch "$SBX/meta/RESCUE_READY"
RESCUE_DEV=/dev/sda9 RESCUE_UUID=$'aaaa1111-2222-3333-4444-555566667777\njunk-second-line' run_gen
check "multiline uuid (valid first): generator exits 0" 0 "$GEN_RC"
if [ ! -e "$SBX/boot/efi/loader/entries/cixmini-recovery.conf" ]; then
    ok "multiline uuid (valid first): no recovery entry written"
else
    bad "multiline uuid (valid first): recovery entry embeds a newline in options"
fi
if grep -q 'no NCZRESCUE partition found' "$CASE/gen.log"; then
    ok "multiline uuid (valid first): treated as not found"
else
    bad "multiline uuid (valid first): no skip diagnostic"
fi
new_case recovery-uuid-multiline-rev
touch "$SBX/meta/RESCUE_READY"
RESCUE_DEV=/dev/sda9 RESCUE_UUID=$'junk-first-line\naaaa1111-2222-3333-4444-555566667777' run_gen
check "multiline uuid (valid last): generator exits 0" 0 "$GEN_RC"
if [ ! -e "$SBX/boot/efi/loader/entries/cixmini-recovery.conf" ]; then
    ok "multiline uuid (valid last): no recovery entry written"
else
    bad "multiline uuid (valid last): recovery entry embeds a newline in options"
fi

# --- 6. negative: missing default kernel is fatal ------------------------------------------
new_case no-default
rm -f "$SBX/boot/vmlinuz-$KV_NEXT"
run_gen
[ "$GEN_RC" -ne 0 ] && ok "no default kernel: generator refuses (rc=$GEN_RC)" || bad "no default kernel: generator passed"
grep -q 'unbootable' "$CASE/gen.log" && ok "no default kernel: says unbootable" || bad "no default kernel: no diagnostic"
[ ! -e "$SBX/boot/efi/loader/entries/cixmini-default.conf" ] && ok "no default kernel: no default entry written" || bad "no default kernel: default entry written"

# --- 7. negative: missing extra kernel skips only its entry --------------------------------
new_case no-extra
flavour server
rm -f "$SBX/boot/vmlinuz-$KV_NEXT"
run_gen
check "no extra kernel: generator exits 0" 0 "$GEN_RC"
[ ! -e "$SBX/boot/efi/loader/entries/cixmini-edge.conf" ] && ok "no extra kernel: edge entry skipped" || bad "no extra kernel: edge entry written"
[ ! -e "$SBX/boot/efi/loader/entries/cixmini-safe.conf" ] && ok "no extra kernel: safe fallback skipped (never points at a missing kernel)" || bad "no extra kernel: safe entry written for a missing kernel"
check "no extra kernel: default still written" "$KV_STABLE" "$(ent cixmini-default | sed -n 's/^version //p')"

# --- 8. negative: a broken contract is refused ----------------------------------------------
new_case broken-contract
BROKEN_KL="$CASE/KERNEL-LINES.broken"
sed 's/^EXTRA_LINE_desktop=stable$/EXTRA_LINE_desktop=next/' "$ROOT/assets/kernel/KERNEL-LINES" > "$BROKEN_KL"
run_gen "$BROKEN_KL"
[ "$GEN_RC" -ne 0 ] && ok "broken contract: generator refuses (rc=$GEN_RC)" || bad "broken contract: generator passed"
grep -q 'failed validation' "$CASE/gen.log" && ok "broken contract: validation diagnostic" || bad "broken contract: no diagnostic"

# --- 9. negative: missing recovery kernel skips rescue, system still boots ------------------
new_case no-recovery
rm -f "$SBX/boot/vmlinuz-$KV_STABLE"
run_gen
check "no recovery kernel: generator exits 0" 0 "$GEN_RC"
[ ! -e "$SBX/boot/efi/loader/entries/cixmini-rescue.conf" ] && ok "no recovery kernel: rescue entry skipped" || bad "no recovery kernel: rescue entry written"
check "no recovery kernel: default still written" "$KV_NEXT" "$(ent cixmini-default | sed -n 's/^version //p')"

# --- 10. component toggle: desktop OFF retargets the default at console ---------------------
new_case console
printf 'base,mgmt-container\n' > "$SBX/meta/COMPONENTS"
run_gen
check "desktop OFF: loader default is console" "default cixmini-console" "$(sed -n 's/^default /default /p' "$SBX/boot/efi/loader/loader.conf")"
check "desktop OFF: default entry still present" "$KV_NEXT" "$(ent cixmini-default | sed -n 's/^version //p')"

# --- 10b. the component record is read from INSTALLER_META first ------------------------------
# A custom INSTALLER_META must win over the default location AND the legacy
# fallbacks: desktop OFF in the custom meta dir, desktop ON everywhere else.
# (The old hardcoded lookup ignored INSTALLER_META and read the default copy.)
new_case components-meta
mkdir -p "$SBX/meta-alt" "$SBX/etc/cix-installer"
printf 'base,mgmt-container\n' > "$SBX/meta-alt/COMPONENTS"
printf 'desktop\n' > "$SBX/meta/COMPONENTS"
printf 'desktop\n' > "$SBX/etc/cix-installer/COMPONENTS"
NCZ_T_META_DIR="$SBX/meta-alt" run_gen
check "meta: generator exits 0" 0 "$GEN_RC"
check "meta: loader default follows INSTALLER_META/COMPONENTS" "default cixmini-console" "$(sed -n 's/^default /default /p' "$SBX/boot/efi/loader/loader.conf")"

# --- 10c. legacy fallback still honoured when INSTALLER_META has no record --------------------
new_case components-fallback
mkdir -p "$SBX/etc/cix-installer"
printf 'base\n' > "$SBX/etc/cix-installer/COMPONENTS"
run_gen
check "fallback: generator exits 0" 0 "$GEN_RC"
check "fallback: etc/cix-installer record still honoured" "default cixmini-console" "$(sed -n 's/^default /default /p' "$SBX/boot/efi/loader/loader.conf")"

# --- 11. stale ESP state is wiped (but not the pinned recovery state) -----------------------
new_case wipe
printf 'stale\n' > "$SBX/boot/efi/loader/entries/cixmini-old.conf"
printf 'stale-kernel\n' > "$SBX/boot/efi/vmlinuz-9.9.9-sky1-ncz"
# A stale kernel whose version EXTENDS the kept recovery kernel's version must
# still be wiped: preservation is exact whole-name matching, never substring.
printf 'stale-suffix\n' > "$SBX/boot/efi/vmlinuz-${KV_STABLE}-rc1"
printf 'stale-initrd-suffix\n' > "$SBX/boot/efi/initrd.img-${KV_STABLE}-rc1"
run_gen
[ ! -e "$SBX/boot/efi/loader/entries/cixmini-old.conf" ] && ok "wipe: stale entry removed" || bad "wipe: stale entry survived"
[ ! -e "$SBX/boot/efi/vmlinuz-9.9.9-sky1-ncz" ] && ok "wipe: stale kernel removed" || bad "wipe: stale kernel survived"
[ ! -e "$SBX/boot/efi/vmlinuz-${KV_STABLE}-rc1" ] && ok "wipe: kernel extending a kept version is still wiped (exact match)" || bad "wipe: substring match kept a stale kernel"
[ ! -e "$SBX/boot/efi/initrd.img-${KV_STABLE}-rc1" ] && ok "wipe: initrd extending a kept version is still wiped (exact match)" || bad "wipe: substring match kept a stale initrd"
[ -f "$SBX/boot/efi/vmlinuz-$KV_STABLE" ] && ok "wipe: the kept recovery kernel itself survives" || bad "wipe: kept recovery kernel was deleted"

# --- 12. entry format + source hygiene -------------------------------------------------------
new_case format
run_gen
fmt_bad=0
for f in "$SBX"/boot/efi/loader/entries/*.conf; do
    grep -q '\\$' "$f" && { bad "format: line continuation in $f"; fmt_bad=1; }
    for key in title sort-key version linux options; do
        n=$(grep -c "^$key " "$f")
        [ "$n" = 1 ] || { bad "format: $f has $n '$key' lines (want 1)"; fmt_bad=1; }
    done
done
[ "$fmt_bad" = 0 ] && ok "format: every entry is standalone key/value lines"
grep -qE '7\.[0-9]+\.[0-9]+[A-Za-z0-9.]*-sky1-ncz' "$GEN" && bad "hygiene: hardcoded Sky1 KVER in the generator" || ok "hygiene: no hardcoded Sky1 KVER"
grep -qF 'cixmini-next' "$GEN" && bad "hygiene: cixmini-next still in the generator" || ok "hygiene: no cixmini-next entry id"
grep -qF 'KVER_NEXT' "$GEN" && bad "hygiene: KVER_NEXT sidecar assumption still in the generator" || ok "hygiene: no KVER_NEXT sidecar assumption"

# --- control: a broken generator (rescue on the default kernel) must be DETECTED -------------
BROKEN_GEN="$W/broken-gen.sh"
sed 's/^RECOVERY_KVER=\$(ncz_kl_recovery_kver arm64) || exit 1$/RECOVERY_KVER="$DEFAULT_KVER"/' "$GEN" > "$BROKEN_GEN"
if cmp -s "$BROKEN_GEN" "$GEN"; then
    bad "control: could not construct the broken generator"
else
    new_case control "$BROKEN_GEN"
    run_gen
    got="$(ent cixmini-rescue | sed -n 's/^version //p')"
    if [ "$got" = "$KV_NEXT" ]; then
        ok "control: broken rescue pin (default kernel) detected by the rescue assertion"
    else
        bad "control: broken generator still pins rescue to $got (test cannot see the defect)"
    fi
fi

echo "# test-sky1-boot-entries: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
