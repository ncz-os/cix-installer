#!/bin/bash
# test-sid-pin.sh -- exact-pinned sid updates: only the reviewed bytes, only
# from the pinned snapshot (build/lib/sid-pin.sh).

# shellcheck source=lib/deb-fixture.sh
. "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/lib/deb-fixture.sh"
ncz_deb_fixture_check || { echo "test-sid-pin: ENVIRONMENT: this host cannot build deb fixtures; not a code failure" >&2; exit 3; }

set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"; ROOT="$(cd "$HERE/.." && pwd)"
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); echo "ok   $*"; }
bad() { FAIL=$((FAIL+1)); echo "FAIL $*"; }
T="$(mktemp -d "${TMPDIR:-/var/tmp}/sidpin.XXXXXX")"; trap 'rm -rf "$T"' EXIT
S=20260101T000000Z
mkdir -p "$T/r/manifests" "$T/archive/debian/$S/pool" "$T/p/DEBIAN"
printf 'Package: demo\nVersion: 1:2.0-2\nArchitecture: amd64\nMaintainer: t <t@example.invalid>\nDescription: t\n' > "$T/p/DEBIAN/control"
dpkg-deb --root-owner-group -b "$T/p" "$T/archive/debian/$S/pool/demo.deb" >/dev/null
sha="$(sha256sum "$T/archive/debian/$S/pool/demo.deb" | cut -d' ' -f1)"
url="file://$T/archive/debian/$S/pool/demo.deb"
row() { printf '%s\t%s\tamd64\tDebian sid\t%s\t%s\tn\n' "$1" "$2" "$url" "$3" > "$T/r/manifests/vendor-debs.tsv"; }
. "$ROOT/build/lib/sid-pin.sh"
run() { rm -rf "$T/out"; ncz_sid_fetch "$T/r" "${1:-amd64}" "${2:-$S}" "$T/out" >/dev/null 2>&1; }
row demo 1:2.0-2 "$sha"
run && [ -f "$T/out/demo_2.0-2.deb" ] && ok "the pinned deb is fetched" || bad "pinned deb not fetched"
run arm64 && [ -z "$(ls -A "$T/out")" ] && ok "another arch takes nothing" || bad "another arch took a deb"
run amd64 20260202T000000Z && bad "a row from another snapshot was accepted" || ok "a row from another snapshot fails"
row demo 1:2.0-2 "$(printf '0%.0s' {1..64})"
run && bad "another sha256 was accepted" || ok "another sha256 fails"
sed -i 's/^Architecture: amd64/Architecture: all/' "$T/p/DEBIAN/control"
dpkg-deb --root-owner-group -b "$T/p" "$T/archive/debian/$S/pool/demo.deb" >/dev/null
allsha="$(sha256sum "$T/archive/debian/$S/pool/demo.deb" | cut -d' ' -f1)"
printf 'demo\t1:2.0-2\tall\tDebian sid\t%s\t%s\tn\n' "$url" "$allsha" > "$T/r/manifests/vendor-debs.tsv"
run arm64 && [ -f "$T/out/demo_2.0-2.deb" ] && ok "an arch all row is taken for every arch" || bad "arch all row not taken"
row other 1:2.0-2 "$allsha"
run && bad "a different package was accepted" || ok "a different package fails"
grep -q 'is not in the resolved closure' "$ROOT/build/build-desktop-mirror.sh" && ok "a pin dropped from the closure fails the mirror" || bad "a dropped pin is not caught"
grep -q 'ncz_sid_fetch' "$ROOT/build/build-desktop-mirror.sh" && ok "the desktop mirror uses the pins" || bad "the desktop mirror ignores the pins"
echo "sid-pin tests: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
