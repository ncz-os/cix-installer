#!/bin/bash
set -eu
cd "$(dirname "$0")/.."
r=$(mktemp -d)
trap 'rm -rf "$r"' EXIT
mkdir -p "$r/etc/apt/preferences.d"
. post-install/lib/apt-separation.sh
. post-install/lib/kernel-purity.sh
ncz_apt_separation_pin_text > "$r/etc/apt/preferences.d/$NCZ_APT_PIN_NAME"
ncz_kernel_purity_pin_text > "$r/etc/apt/preferences.d/00-ncz-kernel-purity.pref"
    mkdir -p "$r/usr/share/keyrings" "$r/etc/apt/sources.list.d"
    echo fixture > "$r/usr/share/keyrings/debian-archive-keyring.gpg"
    cat > "$r/etc/apt/sources.list.d/ncz-base.sources" <<'APTBASE'
Types: deb
URIs: https://deb.debian.org/debian
Suites: forky
Components: main contrib non-free non-free-firmware
Signed-By: /usr/share/keyrings/debian-archive-keyring.gpg
APTBASE
echo 'deb https://packages.buildkite.com/ncz-os/ncz/any/ any main' > "$r/etc/apt/sources.list"
audit() { bash build/check-installed-apt-config.sh "$r" >/dev/null; }
audit
prefs="$r/etc/apt/preferences.d"
touch "$prefs/empty.pref"
cp assets/dracut/99-ncz-initramfs-tool "$prefs/"
. post-install/lib/cuda-select.sh
ncz_cuda_pin_file turing-plus > "$prefs/ncz-nvidia-cuda.pref"
sed -n '/^cat > .*99-sky1-mesa26.pref /,/^PIN$/{ /^cat >/d; /^PIN$/d; p; }' \
    post-install/15-mesa-sky1-pin.sh > "$prefs/99-sky1-mesa26.pref"
test -s "$prefs/99-sky1-mesa26.pref"
audit
for fragment in unexpected.pref ncz-nvidia-cuda.pref 99-sky1-mesa26.pref; do
    for record in 'Pin-Priority: 1001' $'Package:*\nPin: version 1*\nPin-Priority: 1001' \
        $'\tPackage: *\nPin: release o=NCZ\nPin-Priority: 1001'; do
        printf '%s\n' "$record" > "$prefs/$fragment"
        if audit; then echo "accepted $fragment with $record" >&2; exit 1; fi
    done
    rm "$prefs/$fragment"
done
audit
echo 'Enabled: no' >> "$r/etc/apt/sources.list.d/ncz-base.sources"
if audit; then exit 1; fi
sed -i '$d' "$r/etc/apt/sources.list.d/ncz-base.sources"
echo 'Package: *' > "$r/etc/apt/preferences"
if audit; then exit 1; fi
rm "$r/etc/apt/preferences"
other=$r/etc/apt/sources.list.d/debian.sources
printf 'Types: deb\nURIs: https://deb.debian.org/debian\nEnabled: no\n' > "$other"
audit
printf '\nTypes: deb\nURIs: https://deb.debian.org/debian\n' >> "$other"
if audit; then exit 1; fi
