#!/bin/bash
# Check installer options, finalization and the KVM gate.
set -uo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="${NCZ_TEST_ROOT:-$(cd "$HERE/.." && pwd)}"
W="$(mktemp -d "${TMPDIR:-/tmp}/install-options.XXXXXX")" && [ -d "$W" ] || { echo "cannot create a scratch dir"; exit 2; }
trap 'rm -rf "$W"' EXIT
PASS=0; FAIL=0
ok()  { echo "  PASS  $1"; PASS=$((PASS + 1)); }
nok() { echo "  FAIL  $1"; FAIL=$((FAIL + 1)); [ -n "${2:-}" ] && printf '%s\n' "$2" | sed 's/^/        /'; }
between() { awk -v b="$2" -v e="$3" 'index($0, b) {f=1; next} index($0, e) {f=0} f' "$1"; }
line_of() { grep -nF -- "$2" "$1" | head -1 | cut -d: -f1; }

LATE="$ROOT/preseed/late.sh"
RUNALL="$ROOT/post-install/run-all.sh"
GATE="$ROOT/build/kvm-install-gate-gpt.sh"
MATRIX="$ROOT/build/kvm-install-gate-matrix.sh"

echo "=== 3. late.sh bootability is per architecture ==="
between "$LATE" 'NCZ-BOOTABLE-BEGIN' 'NCZ-BOOTABLE-END' > "$W/boot.sh"
if [ -s "$W/boot.sh" ]; then
    sed "s#/target#$W/t#g" "$W/boot.sh" > "$W/boot-sb.sh"
    bootable() {   # bootable <arch> <files...> -> yes|no
        rm -rf "$W/t"; mkdir -p "$W/t/boot/efi/EFI/BOOT"; local a="$1"; shift
        for f in "$@"; do case "$f" in *:empty) : > "$W/t/boot/efi/EFI/BOOT/${f%:empty}" ;; *) echo x > "$W/t/boot/efi/EFI/BOOT/$f" ;; esac; done
        NCZ_DEB_ARCH="$a" sh -c ". '$W/boot-sb.sh'; ncz_bootable" && echo yes || echo no
    }
    [ "$(bootable amd64 BOOTX64.EFI refind.conf)" = yes ] && ok "amd64: BOOTX64.EFI + refind.conf is bootable" || nok "amd64 BOOTX64"
    [ "$(bootable amd64 BOOTAA64.EFI refind.conf)" = no ] && ok "amd64: the arm64 binary does not count" || nok "amd64 accepted BOOTAA64"
    [ "$(bootable amd64 refind.conf)" = no ] && ok "amd64: refind.conf alone is not bootable" || nok "amd64 refind.conf alone"
    [ "$(bootable amd64 BOOTX64.EFI)" = no ] && ok "amd64: binary without refind.conf is not bootable" || nok "amd64 no conf"
    [ "$(bootable amd64 BOOTX64.EFI:empty refind.conf)" = no ] && ok "amd64: empty binary is not bootable" || nok "amd64 empty binary"
    [ "$(bootable arm64 BOOTAA64.EFI refind.conf)" = yes ] && ok "arm64: BOOTAA64.EFI + refind.conf is bootable" || nok "arm64 BOOTAA64"
    [ "$(bootable arm64 BOOTX64.EFI refind.conf)" = no ] && ok "arm64: the amd64 binary does not count" || nok "arm64 accepted BOOTX64"
    [ "$(NCZ_DEB_ARCH=amd64 sh -c ". '$W/boot.sh'; ncz_boot_binary")" = /target/boot/efi/EFI/BOOT/BOOTX64.EFI ] && ok "amd64 message names BOOTX64.EFI" || nok "amd64 message path"
    [ "$(NCZ_DEB_ARCH=arm64 sh -c ". '$W/boot.sh'; ncz_boot_binary")" = /target/boot/efi/EFI/BOOT/BOOTAA64.EFI ] && ok "arm64 message names BOOTAA64.EFI" || nok "arm64 message path"
    grep  'no rEFInd at \$(ncz_boot_binary)' "$LATE" >/dev/null && ! grep  'no rEFInd at /target/boot/efi/EFI/BOOT/BOOTAA64.EFI' "$LATE" >/dev/null \
        && ok "the NOT-bootable message uses the arch's path" || nok "the NOT-bootable message still hardcodes a path"
    al=$(grep -n '^NCZ_DEB_ARCH=' "$LATE" | head -1 | cut -d: -f1); ul=$(grep -n 'ncz_bootable &&\|ncz_bootable;' "$LATE" | head -1 | cut -d: -f1)
    [ -n "$al" ] && [ -n "$ul" ] && [ "$al" -lt "$ul" ] && ok "NCZ_DEB_ARCH is set (line $al) before the first bootability use (line $ul)" || nok "NCZ_DEB_ARCH set after use ($al vs $ul)"
else
    nok "late.sh: NCZ-BOOTABLE markers missing"
fi

echo "=== 4. run-all.sh option skips ==="
mg=$(sed -n "s/^_SKIP_MGMT_RE='\(.*\)'$/\1/p" "$RUNALL")
rs=$(sed -n "s/^_SKIP_RESCUE_RE='\(.*\)'$/\1/p" "$RUNALL")
[ -n "$mg" ] && [ -n "$rs" ] && ok "skip patterns read from run-all.sh" || nok "could not read _SKIP_MGMT_RE/_SKIP_RESCUE_RE from run-all.sh"
printf '%s\n' 37-failsafe-access.sh | grep >/dev/null -E "$mg" \
    && ok "mgmt-container off skips 37-failsafe-access.sh" || nok "missing failsafe access skip"
printf '%s\n' 72-rescue-partition.sh | grep >/dev/null -E "$rs" && ok "rescue-partition off skips 72-rescue-partition.sh" || nok "rescue skip"
printf '%s\n' 36-telemetry.sh 70-bootloader.sh | grep >/dev/null -E "$mg|$rs" && nok "an option skip drops 36-telemetry or 70-bootloader" || ok "telnet :23 (36) and the bootloader (70) are never option-skipped"

ml=$(grep -n '^cat /proc/sys/kernel/random/boot_id > "\$NCZ_INSTALL_MARK"' "$RUNALL" | head -1 | cut -d: -f1)
p0=$(grep -n '^# Phase 0: diagnostic affordance hooks' "$RUNALL" | head -1 | cut -d: -f1)
[ -n "$ml" ] && [ -n "$p0" ] && [ "$ml" -lt "$p0" ] && ok "run-all.sh writes the install marker before the first hook" || nok "install marker not written before the hooks ($ml vs $p0)"
awk '/^finalize_bootloader\(\) \{/ {f=1} f && /rm -f .*INSTALL_IN_PROGRESS/ {r=NR} f && /bash "\$HOOK_DIR\/70-bootloader.sh"/ {b=NR; exit} END {exit !(r && b && r < b)}' "$RUNALL" \
    && ok "finalize_bootloader removes the marker before 70-bootloader.sh" || nok "marker not removed before 70-bootloader.sh"

echo "=== 5. KVM gate options ==="
between "$GATE" 'NCZ-GATE-COMPONENTS-BEGIN' 'NCZ-GATE-COMPONENTS-END' > "$W/gate-comp.sh"
if [ -s "$W/gate-comp.sh" ]; then
    gc() { ( NCZ_GATE_COMPONENTS="$1"; [ "$1" = UNSET ] && unset NCZ_GATE_COMPONENTS; . "$W/gate-comp.sh" 2>/dev/null; printf '%s|%s|%s%s%s' "$GATE_COMPONENTS_ARG" "$EXPECT_RECORD" "$WANT_DESKTOP" "$WANT_MGMT" "$WANT_RESCUE" ) || echo "rc=$?"; }
    # The selector runs the unattended ncz_components= path (no prompt, no cdebconf
    # needed): an empty sandbox confmodule (a missing one aborts dash before
    # the || true) and a stubbed logger so the sandbox never touches the host syslog.
    mkdir -p "$W/bin"
    : > "$W/confmodule"
    [ -x "$W/bin/logger" ] || { printf '#!/bin/sh\nexit 0\n' > "$W/bin/logger"; chmod +x "$W/bin/logger"; }
    selrec() {   # selrec <gate-components-answer> -> the record the selector writes
        st="$W/selst-$1"; rm -rf "$st"; mkdir -p "$st/state" "$st/target"
        printf 'BOOT_IMAGE=/install.amd/vmlinuz ncz_components=%s\n' "$1" > "$st/cmdline"
        PATH="$W/bin:$PATH" NCZ_CONFMODULE="$W/confmodule" NCZ_CMDLINE="$st/cmdline" NCZ_TMP="$st" NCZ_COMP_STATE="$st/state" \
            NCZ_TARGET="$st/target" NCZ_LOGGER="$W/bin/logger" NCZ_UNAME_M=x86_64 NCZ_PCI_DEVICES=/nonexistent NCZ_UI_SH=/nonexistent \
            sh "$ROOT/preseed/component-selector.sh" >"$st/selector.log" 2>&1 || echo "selector-rc=$?"
        cat "$st/state/COMPONENTS" 2>/dev/null
    }
    [ "$(gc UNSET)" = "desktop,mgmt-container,rescue-partition|desktop,browsers,wallpaper-rotator,mgmt-container,rescue-partition|111" ] && ok "default: every option" || nok "default: $(gc UNSET)"
    [ "$(gc desktop)" = "desktop|desktop,browsers,wallpaper-rotator|100" ] && ok "desktop only (rescue off + mgmt off)" || nok "desktop: $(gc desktop)"
    [ "$(gc desktop,mgmt-container)" = "desktop,mgmt-container|desktop,browsers,wallpaper-rotator,mgmt-container|110" ] && ok "rescue off + mgmt on" || nok "desktop,mgmt: $(gc desktop,mgmt-container)"
    [ "$(gc none)" = "none|none|000" ] && ok "none: every option off" || nok "none: $(gc none)"
    [ "$(gc 'rescue-partition, mgmt-container')" = "mgmt-container,rescue-partition|mgmt-container,rescue-partition|011" ] && ok "desktop off, in the selector's order" || nok "nodesktop: $(gc 'rescue-partition, mgmt-container')"
    [ "$(gc desktop,bogus)" = "rc=2" ] && ok "an unknown option is refused (exit 2)" || nok "unknown option: $(gc desktop,bogus)"
    # The record shape is the selector's: drive the REAL selector through its
    # unattended ncz_components= path with the same answers the gate checks
    # above and assert its written record equals the gate's EXPECT_RECORD.
    # (A literal grep here used to pin the selector's line layout; the
    # S1-3 reassembly moved CHOSEN into a function and this broke.)
    # Normalise both sides to a sorted, de-duplicated token set: the record's
    # token ORDER is not the contract here (the selector reassembles desktop's
    # companions in its own layout), only the SET is.
    norm() { printf '%s\n' "$1" | tr ',' '\n' | LC_ALL=C sort -u | tr '\n' ',' | sed 's/,$//'; }
    for ans in UNSET desktop desktop,mgmt-container none 'rescue-partition, mgmt-container'; do
        case "$ans" in UNSET) label="default (every option)" ;; *) label="$ans" ;; esac
        # gc takes the answer quoted (its NCZ_GATE_COMPONENTS="$1" keeps the
        # space form one word; the gate's own IFS=',' loop then splits it), so
        # the space answer below reaches it exactly as the matrix passes it.
        # Feed the selector the gate's ACTUAL cmdline value (field 1: bare
        # commas, desktop companions stripped). That is what reaches the
        # kernel and comes back as one token; the space form the matrix passes
        # to NCZ_GATE_COMPONENTS is normalised by the gate before the kernel
        # and would not survive the kernel's own word split.
        cmdline_ans="$(gc "$ans" | cut -d'|' -f1)"
        # The gate always puts an explicit value on the cmdline (UNSET -> its
        # full default list), so the selector never sees an empty value here.
        [ -n "$cmdline_ans" ] || nok "gate produced an empty ncz_components= value for $label"
        gotrec="$(norm "$(selrec "$cmdline_ans")")"; exprec="$(norm "$(gc "$ans" | cut -d'|' -f2)")"
        [ "$gotrec" = "$exprec" ] && ok "selector record matches the gate's EXPECT_RECORD for: $label" \
            || nok "selector record differs from the gate's EXPECT_RECORD for $label: selector [$gotrec] gate [$exprec]"
    done
else
    nok "KVM gate: NCZ-GATE-COMPONENTS markers missing"
fi
grep  'ncz_components=\$GATE_COMPONENTS_ARG' "$GATE" >/dev/null && ok "the gate passes the answer on the Install cmdline" || nok "gate cmdline still fixed"
grep  'VERIFY_EXPECT_COMPONENTS="\$EXPECT_RECORD"' "$GATE" >/dev/null && ok "the gate hands the expected record to the verifier" || nok "verifier not told the record"
grep  "grep -aE 'Failed to run preseeded command|install is NOT bootable' >/dev/null" "$GATE" >/dev/null && grep  'wait "\$QEMU_PID"' "$GATE" >/dev/null \
    && ok "a failed finish stops the install guest instead of waiting out the timeout" || nok "no early stop on a failed finish"
grep  -- '-i 3 ' "$GATE" >/dev/null && nok "the gate still assumes the root is partition 3" || ok "no fixed partition 3 in the gate"
SGDISK="$(command -v sgdisk || echo /sbin/sgdisk)"
if [ -x "$SGDISK" ]; then
    eval "$(awk '/^ncz_last_partnum\(\) \{/,/^}$/' "$GATE")"
    for n in 2 3; do
        img="$W/disk$n.img"; truncate -s 64M "$img"
        if [ "$n" = 3 ]; then "$SGDISK" -n 1:0:+8M -t 1:ef00 -n 2:0:+8M -n 3:0:0 "$img" >/dev/null 2>&1
        else "$SGDISK" -n 1:0:+8M -t 1:ef00 -n 2:0:0 "$img" >/dev/null 2>&1; fi
        [ "$(ncz_last_partnum "$img")" = "$n" ] && ok "root partition found as p$n on a $n-partition disk" || nok "ncz_last_partnum on $n partitions: $(ncz_last_partnum "$img")"
    done
else
    echo "  SKIP  sgdisk not installed: root-partition detection not exercised"
fi
if [ -s "$MATRIX" ]; then
    eval "$(between "$MATRIX" 'NCZ-GATE-SETS-BEGIN' 'NCZ-GATE-SETS-END')"
    [ "$(gate_set_components norescue)" = desktop ] && [ "$(gate_set_components minimal)" = none ] \
        && [ "$(gate_set_components norescue-mgmt)" = desktop,mgmt-container ] && [ "$(gate_set_components nodesktop)" = mgmt-container,rescue-partition ] \
        && [ "$(gate_set_components full)" = desktop,mgmt-container,rescue-partition ] && ok "matrix sets map to the expected answers" || nok "matrix set table"
    [ "$GATE_DEFAULT_SETS" = "norescue minimal stalefs" ] && ok "matrix default sets: rescue off + mgmt off, every option off, reinstall over old ext4" || nok "matrix default: $GATE_DEFAULT_SETS"
    [ "$(gate_set_disk stalefs)" = "btrfs 1" ] && [ "$(gate_set_disk minimal)" = "ext4 0" ] && ok "stalefs set: btrfs root over a seeded old disk" || nok "matrix disk table"
    grep  "NCZ_KVM_GATE_VARIANTS:-norescue minimal stalefs" "$ROOT/build/build-image.sh" >/dev/null && grep  'build/kvm-install-gate-matrix.sh' "$ROOT/build/build-image.sh" >/dev/null \
        && ok "build-image.sh runs the option sets after the full gate" || nok "build-image.sh does not run the option sets"
    grep  "NCZ_GATE_UI_CHECK=\"\$_ui\"" "$MATRIX" >/dev/null && ok "the UI check runs only in the full set" || nok "matrix UI check handling"
else
    nok "build/kvm-install-gate-matrix.sh missing"
fi

echo "=== 6. first-boot report records the boot target ==="
for k in default-target greetd getty-tty1; do
    grep -q "echo \"# $k=" "$ROOT/packaging/ncz-boot-fixes/root/usr/lib/ncz/ncz-firstboot-report" && ok "packaged firstboot report records $k" || nok "packaged firstboot report lacks $k"
done
grep -q 'FB_TARGET" = graphical.target' "$GATE" && grep -q 'FB_TARGET" = multi-user.target' "$GATE" \
    && ok "the gate checks the boot target against the desktop option" || nok "gate boot-target check missing"

sed "s#/target#$W/t#g" "$W/boot.sh" > "$W/boot-sb.sh"
if [ -s "$W/boot-sb.sh" ]; then
    rm -rf "$W/t"; mkdir -p "$W/t/boot/efi/EFI/BOOT"; echo x > "$W/t/boot/efi/EFI/BOOT/BOOTX64.EFI"
    printf 'menuentry "a" {\n    options "root=PARTUUID= rootwait rootfstype=btrfs rw"\n}\n' > "$W/t/boot/efi/EFI/BOOT/refind.conf"
    NCZ_DEB_ARCH=amd64 sh -c ". '$W/boot-sb.sh'; ncz_bootable" 2>/dev/null && nok "late.sh: an empty root=PARTUUID= entry counted as bootable" || ok "late.sh: a menu with an empty root=PARTUUID= is not bootable"
    printf 'menuentry "a" {\n    options "root=PARTUUID=eaee905d-57a4-43d0-b926-3607df73001d rootwait"\n}\n' > "$W/t/boot/efi/EFI/BOOT/refind.conf"
    NCZ_DEB_ARCH=amd64 sh -c ". '$W/boot-sb.sh'; ncz_bootable" 2>/dev/null && ok "late.sh: a menu with a real root PARTUUID is bootable" || nok "late.sh rejected a good menu"
    bootdir="$W/t/boot/efi/EFI/BOOT"
    printf 'include ncz/a/menu.conf\ninclude ncz/b/menu.conf\n' > "$bootdir/refind.conf"
    NCZ_DEB_ARCH=amd64 sh -c ". '$W/boot-sb.sh'; ncz_bootable" && nok "late.sh accepted a pointer with no slot" || ok "late.sh rejects a pointer with no slot"
    mkdir -p "$bootdir/ncz/a" "$bootdir/ncz/b"
    printf '# vacant\n' > "$bootdir/ncz/b/menu.conf"
    printf 'menuentry "a" {\n    options "root=PARTUUID=1234 rootwait"\n}\n' > "$bootdir/ncz/a/menu.conf"
    NCZ_DEB_ARCH=amd64 sh -c ". '$W/boot-sb.sh'; ncz_bootable" && ok "late.sh accepts slot A with a vacant B" || nok "late.sh rejected slot A with a vacant B"
    printf '# vacant\n' > "$bootdir/ncz/a/menu.conf"
    printf 'menuentry "b" {\n    options "root=PARTUUID=1234 rootwait"\n}\n' > "$bootdir/ncz/b/menu.conf"
    NCZ_DEB_ARCH=amd64 sh -c ". '$W/boot-sb.sh'; ncz_bootable" && ok "late.sh accepts a pointer with a valid B menu" || nok "late.sh rejected a valid B menu"
    printf 'menuentry "b" {\n    options "root=PARTUUID= rootwait"\n}\n' > "$bootdir/ncz/b/menu.conf"
    NCZ_DEB_ARCH=amd64 sh -c ". '$W/boot-sb.sh'; ncz_bootable" && nok "late.sh accepted an empty root in a slot" || ok "late.sh rejects an empty root in an included menu"
fi
CHOOSER="$ROOT/preseed/disk-fs-chooser.sh"
between "$CHOOSER" 'NCZ-WIPE-SIGNATURES-BEGIN' 'NCZ-WIPE-SIGNATURES-END' > "$W/wipe.sh"
if [ -s "$W/wipe.sh" ]; then
    rm -rf "$W/wp"; mkdir -p "$W/wp/sys/sdz/sdz1" "$W/wp/sys/sdz/sdz3"
    echo 70000 > "$W/wp/sys/sdz/size"
    echo 2048 > "$W/wp/sys/sdz/sdz1/start"; echo 4096 > "$W/wp/sys/sdz/sdz1/size"
    echo 240:0 > "$W/wp/sys/sdz/dev"; echo 240:1 > "$W/wp/sys/sdz/sdz1/dev"; echo 240:3 > "$W/wp/sys/sdz/sdz3/dev"
    : > "$W/wp/mountinfo"; echo 'Filename Type Size Used Priority' > "$W/wp/swaps"
    echo 20480 > "$W/wp/sys/sdz/sdz3/start"; echo 40960 > "$W/wp/sys/sdz/sdz3/size"
    D="$W/wp/disk.img"; head -c $((70000 * 512)) /dev/zero | tr '\0' 'x' > "$D"
    sed "s#/sys/block/#$W/wp/sys/#g; s#/proc/self/mountinfo#$W/wp/mountinfo#g; s#/proc/swaps#$W/wp/swaps#g" "$W/wipe.sh" > "$W/wipe-sb.sh"
    ( base=sdz; log() { :; }; check_identity() { :; }; . "$W/wipe-sb.sh" )
    byte() { dd if="$D" bs=1 skip="$1" count=1 2>/dev/null | od -An -c | tr -d ' '; }
    [ "$(byte $((20480 * 512 + 1080)))" = '\0' ] && [ "$(byte $((20480 * 512 + 65536 + 64)))" = '\0' ] \
        && ok "old partition head zeroed (ext4 superblock at 1080, btrfs at 64 KiB)" || nok "old partition head not zeroed"
    [ "$(byte $(((20480 + 40960 - 1) * 512)))" = '\0' ] && ok "old partition tail zeroed" || nok "old partition tail not zeroed"
    [ "$(byte $((20480 * 512 + 8 * 1048576)))" = x ] && ok "data past the head is left alone" || nok "wipe went past 4 MiB"
    [ "$(byte $((2048 * 512 + 100)))" = '\0' ] && ok "small partition zeroed whole" || nok "small partition head"
    [ "$(stat -c %s "$D" 2>/dev/null || stat -f %z "$D")" = $((70000 * 512)) ] && ok "disk size unchanged (conv=notrunc)" || nok "disk truncated"
    before=$(cksum "$D")
    printf '20 1 240:1 / /busy rw - ext4 /dev/alias rw\n' > "$W/wp/mountinfo"
    ( base=sdz; log() { :; }; . "$W/wipe-sb.sh" ) && nok "mounted partition allowed writes" \
        || { [ "$(cksum "$D")" = "$before" ] && ok "mounted partition by device number: refuses before writes" || nok "mounted partition was written"; }
    # Prefix globs include the p separator used by NVMe/MMC and dm partitions.
    for _testbase in nvme0n1 mmcblk0 dm-0; do
        mkdir -p "$W/wp/sys/$_testbase/${_testbase}p1"
        echo 240:0 > "$W/wp/sys/$_testbase/dev"
        echo 240:1 > "$W/wp/sys/$_testbase/${_testbase}p1/dev"
        ( base=$_testbase; log() { :; }; . "$W/wipe-sb.sh" ) && nok "$_testbase mounted partition allowed writes" \
            || { [ "$(cksum "$D")" = "$before" ] && ok "$_testbase p1 partition: guard enumerates and refuses before writes" || nok "$_testbase partition was written"; }
    done
    : > "$W/wp/mountinfo"
    printf '/dev/sdz3 partition 1024 0 -2\n' >> "$W/wp/swaps"
    ( base=sdz; log() { :; }; . "$W/wipe-sb.sh" ) && nok "active swap allowed writes" \
        || { [ "$(cksum "$D")" = "$before" ] && ok "active swap: refuses before writes" || nok "active swap was written"; }
    echo 'Filename Type Size Used Priority' > "$W/wp/swaps"
    mkdir -p "$W/wp/sys/sdz/sdz3/holders/dm-test"
    ( base=sdz; log() { :; }; . "$W/wipe-sb.sh" ) && nok "active holder allowed writes" \
        || { [ "$(cksum "$D")" = "$before" ] && ok "active holder: refuses before writes" || nok "active holder was written"; }
    rmdir "$W/wp/sys/sdz/sdz3/holders/dm-test"
    wl=$(grep -n 'NCZ-WIPE-SIGNATURES-BEGIN' "$CHOOSER" | cut -d: -f1); zl=$(grep -n 'dd if=/dev/zero of="$D" bs=1M count=16' "$CHOOSER" | cut -d: -f1)
    [ -n "$wl" ] && [ -n "$zl" ] && [ "$wl" -lt "$zl" ] && ok "signatures cleared before the old table is zeroed" || nok "wipe runs after the table is gone"
else
    nok "disk-fs-chooser.sh: NCZ-WIPE-SIGNATURES markers missing"
fi
grep  'NCZ_GATE_STALE_DISK' "$GATE" >/dev/null && grep -q "is not the root partition's GPT GUID" "$GATE" && grep -q 'has an empty root=' "$GATE" \
    && ok "KVM gate: stale-disk seeding, empty root= and GPT-GUID checks on the installed menu" || nok "KVM gate PARTUUID checks missing"

# late.sh writes the marker only from a Magnetar medium (the fetch manifest).
# The marker block reads _ncz_online_desktop, which late.sh derives earlier
# (the medium's MEDIUM_VARIANT + the fetch manifest); under `set -u` an
# extracted fragment must carry that derivation too, so re-run late.sh's own
# lines verbatim. Late.sh behaviour is untouched: this only feeds the fixture.
awk '/^_ncz_medium_variant=""$/ {f=1} /^NCZ_ONLINE=\/target\/ncz-online\/ncz-payload$/ {exit} f' "$LATE" \
    | sed "s#/target/usr/local/lib/cix-installer#$W/lt#g" > "$W/late-mv.sh"
awk '/^_ncz_srv_medium=0$/ {f=1} /^if \[ -f .*\/BUILD_VERSION \]; then/ {f=0} f' "$LATE" \
    | sed "s#/target/usr/local/lib/cix-installer#$W/lt#g" >> "$W/late-mv.sh"
lt() { rm -rf "$W/lt" "$W/src"; mkdir -p "$W/src"; [ "$1" = server ] && : > "$W/src/ncz-fetch-payload.manifest"
    ( set -u; SRC="$W/src"; . "$W/late-mv.sh" >/dev/null ); cat "$W/lt/MEDIUM_VARIANT" 2>/dev/null || echo none; }
[ "$(lt server)" = server ] && ok "late.sh: a Magnetar medium records MEDIUM_VARIANT=server" || nok "late.sh server medium: $(lt server)"
[ "$(lt desktop)" = none ] && ok "late.sh: a desktop medium writes no MEDIUM_VARIANT" || nok "late.sh desktop medium: $(lt desktop)"
echo "=== 10. KVM gate reads the default entry from default_selection ==="
awk '/^ncz_default_entry_root\(\) \{$/{f=1} f{print} f && /^\}$/{exit}' "$GATE" > "$W/defroot.sh"
if [ -s "$W/defroot.sh" ]; then
    . "$W/defroot.sh"
    conf() {  # conf <default_selection> <title=root>...
        { printf 'timeout 5\ndefault_selection "%s"\n' "$1"; shift
          for e in "$@"; do printf 'menuentry "NCZ-OS 26.10 Cygnus  -  %s" {\n    loader  /vmlinuz-k\n    options "root=PARTUUID=%s rootwait rw"\n}\n' "${e%%=*}" "${e#*=}"; done
        } > "$W/defroot.conf"; ncz_default_entry_root "$W/defroot.conf"; }
    [ "$(conf '7.3 (Default)' '7.3 (Default)=AAA' '7.3 Console=BBB' '7.3 Rescue / No Accelerators (Console)=CCC' 'Rescue Partition (Console)=DDD')" = aaa ] \
        && ok "amd64 desktop menu: the (Default) entry" || nok "amd64 desktop default entry"
    [ "$(conf '7.3 Console' '7.3 (Default)=AAA' '7.3 Console=BBB' '7.3 Rescue / No Accelerators (Console)=CCC')" = bbb ] \
        && ok "amd64 desktop off: the Console entry, not the Rescue (Console) one" || nok "amd64 console default entry"
    [ "$(conf '7.3 Mali (Default)' '7.3 Mali (Default)=AAA' '7.3 Panthor (Experimental)=EEE' '7.3 Console (All Accelerators, Mali)=BBB')" = aaa ] \
        && ok "arm64 desktop menu: the Mali (Default) entry" || nok "arm64 desktop default entry"
    [ "$(conf '7.3 Console (All Accelerators, Mali)' '7.3 Console (All Accelerators, Mali)=BBB' '7.3 Rescue Partition (Console)=DDD')" = bbb ] \
        && ok "arm64 Magnetar server menu (no (Default) entry): the Console entry" || nok "arm64 server default entry: '$(conf '7.3 Console (All Accelerators, Mali)' '7.3 Console (All Accelerators, Mali)=BBB' '7.3 Rescue Partition (Console)=DDD')'"
    [ "$(conf '7.3 Console' '7.3 Console=BBB' 'Rescue Partition (Console)=DDD')" = bbb ] \
        && ok "amd64 Magnetar server menu: the Console entry" || nok "amd64 server default entry"
else
    nok "KVM gate: ncz_default_entry_root not found"
fi

echo
echo "test-install-options: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
