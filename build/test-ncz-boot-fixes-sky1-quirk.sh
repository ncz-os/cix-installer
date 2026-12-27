#!/bin/bash
# The cpu-controller slice drop-in (Sky1 audio workaround) must be activated on
# Sky1 only, and removed on other platforms when NCZ wrote it.
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
work=$(mktemp -d "$root/build/sky1-quirk-test.XXXXXX")
trap 'rm -rf -- "$work"' EXIT
src="$root/packaging/ncz-boot-fixes"
quirk=systemd/system/-.slice.d/10-ncz-rt-sched.conf
packaged="/usr/share/ncz-boot-fixes/defaults/$quirk"
other=udev/rules.d/71-ncz-dma-heap.rules
fails=0
ok() { echo "PASS $1"; }
bad() { echo "FAIL $1"; fails=$((fails + 1)); }

# fixture NAME: a disposable root laid out as the built package installs it
fixture() {
    r="$work/$1"
    mkdir -p "$r/usr/lib/ncz-boot-fixes" "$r/usr/share/ncz-boot-fixes/defaults/${quirk%/*}" \
        "$r/usr/share/ncz-boot-fixes/defaults/${other%/*}" "$r/etc/${quirk%/*}" "$r/etc/ncz"
    cp "$src/root/usr/lib/$quirk" "$r$packaged"
    cp "$src/root/usr/lib/$other" "$r/usr/share/ncz-boot-fixes/defaults/$other"
    cp "$src/legacy.sha256" "$r/usr/share/ncz-boot-fixes/legacy.sha256"
    install -m 0755 "$root/packaging/adopt-ncz-files" "$r/usr/lib/ncz-boot-fixes/adopt"
    link="$r/etc/$quirk"
}
# activate ARCH
activate() { env DPKG_ROOT="$r" NCZ_TARGET_ARCH="$1" sh "$src/activate"; }
absent() { [ ! -e "$link" ] && [ ! -L "$link" ]; }
linked() { [ -L "$link" ] && [ "$(readlink "$link")" = "$packaged" ]; }

fixture sky1; activate arm64
if linked; then ok "Sky1 activates the drop-in"; else bad "Sky1 drop-in missing"; fi
activate arm64
if linked; then ok "Sky1 upgrade keeps the drop-in"; else bad "Sky1 upgrade lost the drop-in"; fi

fixture amd64; activate amd64
if absent; then ok "non-Sky1 does not activate the drop-in"; else bad "non-Sky1 got the drop-in"; fi
if [ -L "$r/etc/$other" ]; then ok "non-Sky1 keeps the other defaults"; else bad "non-Sky1 lost other defaults"; fi

fixture upgrade-link; ln -s "$packaged" "$link"; activate amd64
if absent; then ok "non-Sky1 upgrade removes the packaged link"; else bad "packaged link survived"; fi

fixture upgrade-hook
# The exact bytes the retired installer hook wrote.
tar -xzOf "$root/build/testdata/ncz-fixes/legacy-payloads.tar.gz" \
    legacy/8d39202024be1db01ca66b532db64fc9bb76a1cb8213d9a6796018991e7a31ee > "$link"
activate amd64
if absent; then ok "non-Sky1 upgrade removes the hook-written file"; else bad "hook-written file survived"; fi

fixture edited; printf '[Slice]\nDisableControllers=io\n' > "$link"; activate amd64
if [ ! -L "$link" ] && grep -qx 'DisableControllers=io' "$link"; then
    ok "non-Sky1 keeps a locally edited file"
else
    bad "edited file changed"
fi

fixture foreign; ln -s /dev/null "$link"; activate amd64
if [ -L "$link" ] && [ "$(readlink "$link")" = /dev/null ]; then
    ok "non-Sky1 keeps a link it did not create"
else
    bad "foreign link changed"
fi

fixture stamp; mkdir -p "$r/usr/local/lib/cix-installer"
echo amd64 > "$r/usr/local/lib/cix-installer/BUILD_ARCH"
activate ""
if absent; then ok "BUILD_ARCH stamp selects the platform"; else bad "BUILD_ARCH stamp ignored"; fi

[ "$fails" -eq 0 ] || { echo "$fails check(s) failed"; exit 1; }
