#!/bin/bash
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
work=$(mktemp -d "$root/build/ncz-apt-policy-test.XXXXXX")
trap 'rm -rf -- "$work"' EXIT
mkdir -p "$work/old/build/lib" "$work/old/post-install/lib" "$work/target/var/lib/dpkg"
export NCZ_APT_POLICY_OUT="$work/debs" TMPDIR="$work" NCZ_PUBLISHED_INDEX="$work/Packages"
touch "$NCZ_PUBLISHED_INDEX" "$work/target/var/lib/dpkg/status"
fixture="$root/build/testdata/ncz-apt-policy-old"
# These three files rebuild the published 1.0.5 package byte for byte. Never edit
# them, not even a comment: the ledger hash below depends on every byte.
(cd "$fixture" && sha256sum -c SHA256SUMS)
cp "$fixture/build-ncz-apt-policy-deb.sh" "$work/old/build/"
cp "$fixture/apt-separation.sh" "$work/old/post-install/lib/"
cp "$fixture/deb-version-gate.sh" "$work/old/build/lib/"
bash "$work/old/build/build-ncz-apt-policy-deb.sh"
old="$work/debs/ncz-apt-policy_1.0.5_all.deb"
[ "$(sha256sum "$old" | cut -d' ' -f1)" = "$(awk '$1=="ncz-apt-policy" && $2=="1.0.5" {print $4}' "$root/manifests/ncz-packages.tsv")" ]
mv "$old" "$work/"
old="$work/${old##*/}"
bash "$root/build/build-ncz-apt-policy-deb.sh"
version=$(cat "$root/packaging/ncz-apt-policy/version")
deb="$work/debs/ncz-apt-policy_${version}_all.deb"

# Use blank APT configuration and a local status file. Default Recommends apply.
for package in apt bash; do
    printf 'Package: %s\nVersion: 1\nArchitecture: %s\nStatus: install ok installed\nMaintainer: Fixture <fixture@example.org>\nDescription: test dependency\n\n' \
        "$package" "$(dpkg --print-architecture)" >> "$work/target/var/lib/dpkg/status"
done
mkdir -p "$work/target/etc/apt/"{apt.conf.d,sources.list.d,preferences.d}
touch "$work/target/etc/apt/sources.list"
cat > "$work/apt.conf" <<CONF
Dir "$work/target";
Dir::Etc::main "/dev/null";
Dir::Etc::sourcelist "sources.list";
Dir::Cache::pkgcache "";
Dir::Cache::srcpkgcache "";
CONF
APT_CONFIG="$work/apt.conf" apt-get -s install "$deb" > "$work/plan"
[ "$(awk '/^Inst / {print $2}' "$work/plan")" = ncz-apt-policy ]
! grep -q '^Remv ' "$work/plan"
printf 'PASS default apt -s installs only ncz-apt-policy\n'

# A user namespace does the same job where fakeroot is not installed: these
# packages hold root-owned files only.
as_root=(fakeroot); command -v fakeroot >/dev/null 2>&1 || as_root=(unshare --user --map-root-user)
dpkg_at() {
    PATH="$PATH:/usr/sbin:/sbin" NEEDRESTART_SUSPEND=1 FAKEROOTDONTTRYCHOWN=1 "${as_root[@]}" dpkg --log="$work/dpkg.log" --root="$work/target" --force-not-root --force-script-chrootless "$@"
}
# The historical postinst uses absolute paths. Unpack it with dpkg, then seed
# its generated policy and mark the package configured for the upgrade.
dpkg_at --unpack "$old"
sed -i 's/^Status: install ok unpacked$/Status: install ok installed/' "$work/target/var/lib/dpkg/status"
. "$work/old/post-install/lib/apt-separation.sh"
ncz_apt_write_separation_pin "$work/target"
APT_CONFIG="$work/apt.conf" apt-get -s --no-remove install "$deb" > "$work/plan"
[ "$(awk '/^Inst / {print $2, $3}' "$work/plan")" = 'ncz-apt-policy [1.0.5]' ]
! grep -q '^Remv ' "$work/plan"
echo 'PASS default apt -s upgrades PR4 policy without selecting fixes'
echo 'deb [signed-by=/x] https://packages.buildkite.com/ncz-os/ncz/any/ any main' > "$work/target/etc/apt/sources.list.d/ncz-os-apt-buildkite.list"
dpkg_at -i "$deb"
grep -qx 'deb \[signed-by=/x\] https://cdn.ncz-os.com/apt/ any main' "$work/target/etc/apt/sources.list.d/ncz-os-apt-buildkite.list"
echo 'PASS upgrade adds the CDN mirror with the same signed-by'
# The old library set its host list; let the new one set its own.
unset NCZ_APT_NCZ_HOSTS
. "$root/post-install/lib/apt-separation.sh"
dpkg-query --admindir="$work/target/var/lib/dpkg" -W -f='${Version}\n' ncz-apt-policy | grep -Fx "$version"
dpkg-query --admindir="$work/target/var/lib/dpkg" -S /usr/sbin/ncz-apt-source | grep -Fx 'ncz-apt-policy: /usr/sbin/ncz-apt-source'
[ -x "$work/target/usr/sbin/ncz-apt-source" ]
cmp "$work/target/etc/apt/preferences.d/10-ncz-origin-separation.pref" <(ncz_apt_separation_pin_text)
printf 'PASS PR4 policy 1.0.5 upgrade retains the pin and packaged source selector\n'
