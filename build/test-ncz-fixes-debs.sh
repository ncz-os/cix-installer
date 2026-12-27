#!/bin/bash
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
work=$(mktemp -d "$root/build/ncz-fixes-test.XXXXXX")
trap 'rm -rf -- "$work"' EXIT
export NCZ_FIXES_OUT="$work/debs" TMPDIR="$work" NCZ_PUBLISHED_INDEX="$work/Packages"
touch "$NCZ_PUBLISHED_INDEX"
bash "$root/build/build-ncz-fixes-debs.sh"
NCZ_USB_RECOVERY_OUT="$NCZ_FIXES_OUT" bash "$root/build/build-usb-recovery-deb.sh"
python3 "$root/build/testdata/ncz-fixes/adoption.py" "$root" "$work"

boot="$NCZ_FIXES_OUT/ncz-boot-fixes_$(cat "$root/packaging/ncz-boot-fixes/version")_all.deb"
transition="$NCZ_FIXES_OUT/ncz-usb-recovery_$(cat "$root/packaging/ncz-usb-recovery/version")_arm64.deb"
gpt=$(dpkg-deb --fsys-tarfile "$boot" | tar -xOf - ./usr/lib/ncz/ncz-usb-gpt-autofix.sh)
grep -Fq 'REPAIR="$(sgdisk -e ' <<< "$gpt"
grep -Fq 'timeout 30s sgdisk -v ' <<< "$gpt"
grep -Fq 'timeout 30s sgdisk -p ' <<< "$gpt"
echo 'PASS packaged GPT repair writes directly and bounds read-only probes'

mkdir -p "$work/rebuild"
touch "$work/rebuild/ncz-boot-fixes_0.9_all.deb"
NCZ_FIXES_OUT="$work/rebuild" bash "$root/build/build-ncz-fixes-debs.sh" ncz-boot-fixes
cmp "$boot" "$work/rebuild/${boot##*/}"
[ ! -e "$work/rebuild/ncz-boot-fixes_0.9_all.deb" ]
echo 'PASS fix package rebuild is byte-identical and removes prior versions'
{
    dpkg-deb -f "$boot"
    printf 'Filename: %s\nSHA256: %064d\n\n' "${boot##*/}" 1
} > "$NCZ_PUBLISHED_INDEX"
if NCZ_FIXES_OUT="$work/rebuild" bash "$root/build/build-ncz-fixes-debs.sh" ncz-boot-fixes > "$work/gate.log" 2>&1; then
    echo 'FAIL same-version rebuild skipped the version gate' >&2
    exit 1
fi
grep 'DIFFERENT bytes. Bump its version.' "$work/gate.log"
: > "$NCZ_PUBLISHED_INDEX"

old="$work/old"
mkdir -p "$old"
(cd "$root/build/testdata/ncz-fixes" && sha256sum -c SHA256SUMS > /dev/null)
tar -xzf "$root/build/testdata/ncz-fixes/legacy-payloads.tar.gz" -C "$old" --strip-components=1 usb-1.3
NCZ_USB_RECOVERY_OUT="$old" bash "$old/build/build-usb-recovery-deb.sh"
legacy="$old/ncz-usb-recovery_1.3_arm64.deb"
expected=$(awk '$1=="ncz-usb-recovery" && $2=="1.3" {print $4}' "$root/manifests/ncz-packages.tsv")
[ "$(sha256sum "$legacy" | cut -d' ' -f1)" = "$expected" ]

target="$work/target"
mkdir -p "$target/var/lib/dpkg"
touch "$target/var/lib/dpkg/status"
# A user namespace does the same job where fakeroot is not installed: these
# packages hold root-owned files only.
as_root=(fakeroot); command -v fakeroot >/dev/null 2>&1 || as_root=(unshare --user --map-root-user)
dpkg_at() {
    PATH="$PATH:/usr/sbin:/sbin" NEEDRESTART_SUSPEND=1 FAKEROOTDONTTRYCHOWN=1 "${as_root[@]}" dpkg --log="$work/dpkg.log" --root="$target" --force-not-root --force-script-chrootless "$@"
}
dpkg_at --add-architecture arm64
dpkg_at --unpack "$legacy"
sed -i 's/^Status: install ok unpacked$/Status: install ok installed/' "$target/var/lib/dpkg/status"
unit=ncz-usb2-rescan.service
mkdir -p "$target/etc/systemd/system/multi-user.target.wants" "$target/usr/lib/systemd/system"
ln -s ../"$unit" "$target/etc/systemd/system/multi-user.target.wants/$unit"
printf '[Unit]\nDescription=Enablement test target\nDefaultDependencies=no\n' \
    > "$target/usr/lib/systemd/system/multi-user.target"
[ "$(systemctl --root="$target" is-enabled "$unit")" = enabled ]
# Register the base dependencies in the isolated database. No host install.
for package in systemd systemd-container zstd iproute2 kmod gdisk ethtool python3 kbd util-linux efibootmgr udev; do
    printf '\nPackage: %s\nVersion: 1\nArchitecture: %s\nStatus: install ok installed\nMaintainer: Fixture <fixture@example.org>\nDescription: test dependency\n' \
        "$package" "$(dpkg --print-architecture)" >> "$target/var/lib/dpkg/status"
done
printf '\nPackage: cixmini-boot\nVersion: 1.8+r303\nArchitecture: arm64\nStatus: install ok installed\nDepends: ncz-usb-recovery\nMaintainer: Fixture <fixture@example.org>\nDescription: boot dependency fixture\n' \
    >> "$target/var/lib/dpkg/status"
mkdir -p "$target/etc/apt/"{apt.conf.d,sources.list.d,preferences.d} "$target/etc/ncz"
touch "$target/etc/apt/sources.list" "$target/etc/ncz/enable-fixes"
sed "s/^Architecture: $(dpkg --print-architecture)$/Architecture: arm64/" \
    "$target/var/lib/dpkg/status" > "$work/arm64-status"
cat > "$work/apt.conf" <<CONF
Dir "$target";
Dir::Etc::main "/dev/null";
Dir::Cache::pkgcache "";
Dir::Cache::srcpkgcache "";
Dir::State::status "$work/arm64-status";
APT::Architecture "arm64";
APT::Architectures { "arm64"; };
CONF
APT_CONFIG="$work/apt.conf" apt-get -s --no-remove install "$boot" "$transition" | tee "$work/plan"
grep '^Inst ncz-usb-recovery' "$work/plan"
! grep -q '^Remv ' "$work/plan"
echo 'PASS apt -s resolves the USB transition with cixmini-boot installed'
rule="$target/etc/udev/rules.d/70-ncz-usb-interactive.rules"
printf 'local rule\n' > "$rule"
dpkg_at -i --auto-deconfigure "$boot" "$transition"
[ ! -e "$target/etc/systemd/system/$unit" ]
[ ! -L "$target/etc/systemd/system/multi-user.target.wants/$unit" ]
vendor="$target/usr/lib/systemd/system"
[ "$(realpath "$vendor/multi-user.target.wants/$unit")" = "$vendor/$unit" ]
grep -Fx 'local rule' "$rule"
[ ! -L "$rule" ]
[ "$(readlink "$target/etc/kernel/cmdline.d/10-splash.conf")" = \
    /usr/share/ncz-boot-fixes/defaults/kernel/cmdline.d/10-splash.conf ]
echo 'PASS activated USB upgrade preserved the edited udev rule and linked packaged defaults'
echo 'PASS dpkg -i upgraded the recorded USB recovery 1.3 deb and resolved the vendor wants link'

# Remove only package-created links; preserve local files and unrelated links.
linked="$target/etc/kernel/cmdline.d/10-splash.conf"
other="$target/etc/kernel/cmdline.d/local.conf"
ln -s /usr/share/other/default "$other"
note="$target/var/lib/ncz/ncz-boot-fixes-drift"
mkdir -p "${note%/*}"
printf 'local drift\n' > "$note"
dpkg_at --remove --force-depends ncz-boot-fixes
[ ! -L "$linked" ]
[ -L "$other" ] && [ "$(readlink "$other")" = /usr/share/other/default ]
[ "$(cat "$rule")" = 'local rule' ]
[ -f "$target/etc/ncz/enable-fixes" ] && [ -f "$note" ]
echo 'PASS dpkg remove deletes packaged links and preserves local files and state'
dpkg_at --purge --force-depends ncz-boot-fixes
[ ! -e "$target/etc/ncz/enable-fixes" ] && [ ! -e "$note" ]
[ -L "$other" ] && [ "$(cat "$rule")" = 'local rule' ]
echo 'PASS dpkg purge deletes activation state and preserves local files'
