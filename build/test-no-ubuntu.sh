#!/bin/bash
# test-no-ubuntu.sh -- positive AND negative fixtures for the no-Ubuntu /
# forky-provenance gates:
#   build/check-no-ubuntu.sh       (offline; Ubuntu evidence only)
#   build/forky-provenance.py      (verified signed snapshot index + ledger)
#
# The full gate is exercised against an ISOLATED trust root ($T/repo): a copy of
# the verifier with its own release.conf, manifests/ and a throwaway keyring, plus
# a snapshot index signed by that key.  This is the sanctioned "isolated copy of
# trusted metadata/keyring" the shipped verifier has no bypass for.  No test path
# can weaken the trust root of the real checkout.
#
# The leaked Ubuntu build fonts-liberation 1:2.1.5-3build1 MUST fail; Debian's
# 1:2.1.5-3 MUST pass; a package that is only NAMED ncz-*/cix-* MUST fail.
#
# Usage: build/test-no-ubuntu.sh
set -uo pipefail
HERE="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
ROOT="$HERE/.."
# The suite builds .deb fixtures. If the host cannot, say so once instead of
# letting every assertion fail on an empty archive (see build/lib/deb-fixture.sh).
# shellcheck source=lib/deb-fixture.sh
. "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/lib/deb-fixture.sh"
ncz_deb_fixture_check || { echo "no-ubuntu: ENVIRONMENT: this host cannot build deb fixtures; not a code failure" >&2; exit 3; }

T="$(mktemp -d "${TMPDIR:-$HOME}/.no-ubuntu-test.XXXXXX")"; trap 'rm -rf "$T"' EXIT
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); echo "  PASS  $1"; }
bad() { FAIL=$((FAIL+1)); echo "  FAIL  $1"; [ -n "${2:-}" ] && printf '%s\n' "$2" | sed 's/^/        /'; }
expect_rc() {  # label want-rc cmd...
    local label="$1" want="$2" rc=0 out; shift 2
    out="$("$@" 2>&1)" || rc=$?
    if [ "$rc" = "$want" ]; then ok "$label (rc=$rc)"; else bad "$label: rc=$rc, wanted $want" "$out"; fi
    LAST="$out"
}
NOUB="$ROOT/build/check-no-ubuntu.sh"

# Required fixture tools: absent tools are a loud failure, never a silent
# green (a skipped fixture suite proves nothing).
for t in dpkg-deb gpg gpgv python3 xz cpio; do
    command -v "$t" >/dev/null 2>&1 || { echo "FAIL: required test tool not available: $t" >&2; exit 1; }
done

mkdeb() {  # out name ver arch maintainer [payload]
    local w="$T/w.$RANDOM"; mkdir -p "$w/DEBIAN" "$w/usr/share/x"
    printf 'Package: %s\nVersion: %s\nArchitecture: %s\nMaintainer: %s\nDescription: t\n' "$2" "$3" "$4" "$5" > "$w/DEBIAN/control"
    echo "${6:-p}" > "$w/usr/share/x/f"
    dpkg-deb --root-owner-group -b "$w" "$1" >/dev/null 2>&1
}
sha() { sha256sum "$1" | awk '{print $1}'; }

DEB_MAINT='Debian Fonts Task Force <debian-fonts@lists.debian.org>'
UBU_MAINT='Ubuntu Developers <ubuntu-devel-discuss@lists.ubuntu.com>'

# --- fixtures: debs --------------------------------------------------------------------------
mkdir -p "$T/ubuntu-pool" "$T/debian-pool" "$T/ncz-pool" "$T/ubuntu-ver-pool" "$T/tpm-pool" \
         "$T/vendor-pool" "$T/vendor-bad-pool" "$T/nameonly-pool" "$T/plusncz-pool" "$T/unknown"
mkdeb "$T/ubuntu-pool/fonts-liberation_1%3a2.1.5-3build1_all.deb" fonts-liberation 1:2.1.5-3build1 all "$UBU_MAINT"
mkdeb "$T/ubuntu-ver-pool/fonts-liberation_x.deb" fonts-liberation 1:2.1.5-3build1 all "$DEB_MAINT"
mkdeb "$T/debian-pool/fonts-liberation_1%3a2.1.5-3_all.deb" fonts-liberation 1:2.1.5-3 all "$DEB_MAINT"
mkdeb "$T/tpm-pool/libtss2-rc0t64_4.1.3-7_amd64.deb" libtss2-rc0t64 4.1.3-7 amd64 'Mathieu Trudel-Lapierre <cyphermox@ubuntu.com>'
mkdir -p "$T/tpm-other"; mkdeb "$T/tpm-other/libtss2-rc0t64_4.1.3-7_amd64.deb" libtss2-rc0t64 4.1.3-7 amd64 'Mathieu Trudel-Lapierre <cyphermox@ubuntu.com>' DIFFERENT-BYTES
mkdeb "$T/ncz-pool/ncz-widget_1.0_all.deb" ncz-widget 1.0 all 'Jason Perlow <jperlow@gmail.com>'
mkdeb "$T/ncz-pool/libdrm2_2.4.134-3+ncz2_amd64.deb" libdrm2 2.4.134-3+ncz2 amd64 'Debian X Strike Force <debian-x@lists.debian.org>'
mkdeb "$T/vendor-pool/acme-browser_1.0-1_amd64.deb" acme-browser 1.0-1 amd64 'Acme Corp <pkg@acme.example>'
mkdeb "$T/vendor-bad-pool/acme-browser_1.0-1_amd64.deb" acme-browser 1.0-1 amd64 'Acme Corp <pkg@acme.example>' tampered
# name-only/prefix-only NCZ claims that MUST fail (no ledger entry):
mkdeb "$T/nameonly-pool/cix-gpu-umd_2.0.0_arm64.deb" cix-gpu-umd 2.0.0 arm64 'CIX Technology <support@cixtech.com>'
mkdeb "$T/nameonly-pool/ncz-apt-policy_1.0_all.deb" ncz-apt-policy 1.0 all 'Jason Perlow <jperlow@gmail.com>'
mkdeb "$T/plusncz-pool/mystery_1.0+ncz1_amd64.deb" mystery 1.0+ncz1 amd64 'Nobody <n@example.invalid>'
mkdeb "$T/unknown/mystery_1.0_all.deb" mystery 1.0 all 'Someone <s@example.invalid>'
mkdir -p "$T/shadow-bad"
mkdeb "$T/shadow-bad/fonts-liberation_1%3a2.1.5-3_all.deb" fonts-liberation 1:2.1.5-3 all "$DEB_MAINT" DIFFERENT-BYTES

# di_suite fixtures: the netinst substrate's d-i udebs are built from the SAME
# snapshot's development suite (sid).  A d-i udeb present ONLY in sid's
# debian-installer index MUST be authorized; a runtime (non-d-i) package present
# only in sid's main/binary-* MUST NOT be (the allowance is d-i only).
mkdir -p "$T/sid-di-pool" "$T/sid-di-badpool" "$T/sid-rt-pool"
mkdeb "$T/sid-di-pool/base-modules-7.2.9+deb14-amd64-di_7.2.9-1_amd64.udeb" \
  base-modules-7.2.9+deb14-amd64-di 7.2.9-1 amd64 "$DEB_MAINT"
mkdeb "$T/sid-di-pool/base-modules-7.2.9+deb14-arm64-di_7.2.9-1_arm64.udeb" \
  base-modules-7.2.9+deb14-arm64-di 7.2.9-1 arm64 "$DEB_MAINT"
mkdeb "$T/sid-di-pool/mdcfg-utils_1.87_all.udeb" mdcfg-utils 1.87 all "$DEB_MAINT"
mkdeb "$T/sid-di-badpool/base-modules-7.2.9+deb14-amd64-di_7.2.9-1_amd64.udeb" \
  base-modules-7.2.9+deb14-amd64-di 7.2.9-1 amd64 "$DEB_MAINT" DIFFERENT-BYTES
mkdeb "$T/sid-rt-pool/libsidonly_9.9_amd64.deb" libsidonly 9.9 amd64 "$DEB_MAINT"

DEBSHA="$(sha "$T/debian-pool/fonts-liberation_1%3a2.1.5-3_all.deb")"
TPMSHA="$(sha "$T/tpm-pool/libtss2-rc0t64_4.1.3-7_amd64.deb")"
VSHA="$(sha "$T/vendor-pool/acme-browser_1.0-1_amd64.deb")"
DEBSIZE="$(wc -c < "$T/debian-pool/fonts-liberation_1%3a2.1.5-3_all.deb")"
TPMSIZE="$(wc -c < "$T/tpm-pool/libtss2-rc0t64_4.1.3-7_amd64.deb")"
SIDDI_SHA="$(sha "$T/sid-di-pool/base-modules-7.2.9+deb14-amd64-di_7.2.9-1_amd64.udeb")"
SIDDI_SIZE="$(wc -c < "$T/sid-di-pool/base-modules-7.2.9+deb14-amd64-di_7.2.9-1_amd64.udeb")"
SIDDI_A64_SHA="$(sha "$T/sid-di-pool/base-modules-7.2.9+deb14-arm64-di_7.2.9-1_arm64.udeb")"
SIDDI_A64_SIZE="$(wc -c < "$T/sid-di-pool/base-modules-7.2.9+deb14-arm64-di_7.2.9-1_arm64.udeb")"
SIDDI_ALL_SHA="$(sha "$T/sid-di-pool/mdcfg-utils_1.87_all.udeb")"
SIDDI_ALL_SIZE="$(wc -c < "$T/sid-di-pool/mdcfg-utils_1.87_all.udeb")"
SIDRT_SHA="$(sha "$T/sid-rt-pool/libsidonly_9.9_amd64.deb")"
SIDRT_SIZE="$(wc -c < "$T/sid-rt-pool/libsidonly_9.9_amd64.deb")"

# --- isolated trust root ---------------------------------------------------------------------
mkdir -p "$T/repo/build" "$T/repo/manifests/keys"
cp "$ROOT/build/forky-provenance.py" "$T/repo/build/"
printf 'NCZ_BASE_NAME="Debian"\nNCZ_BASE_CODENAME="forky"\nNCZ_BASE_MIRROR_SNAPSHOT="20260101T000000Z"\n' > "$T/repo/release.conf"
cat > "$T/repo/manifests/vendor-debs.tsv" <<EOF
# name	version	arch	vendor	source	sha256	note
acme-browser	1.0-1	amd64	Acme Corp	https://acme.example/x.deb	$VSHA	test vendor
EOF
NW_SHA="$(sha "$T/ncz-pool/ncz-widget_1.0_all.deb")"
LD_SHA="$(sha "$T/ncz-pool/libdrm2_2.4.134-3+ncz2_amd64.deb")"
cat > "$T/repo/manifests/ncz-packages.tsv" <<EOF
# name	version	arch	sha256	recipe	source_revision	note
ncz-widget	1.0	all	$NW_SHA	build/build-widget.sh	test revision 1	test NCZ build
libdrm2	2.4.134-3+ncz2	amd64	$LD_SHA	build/build-libdrm-debs.sh	test revision 1	test NCZ repack
linux-image-test	1.0	amd64	$(printf '1%.0s' {1..64})	build/build-kernel-debs.sh	test revision 1	test NCZ kernel
linux-headers-test	1.0	amd64	$(printf '2%.0s' {1..64})	build/build-kernel-debs.sh	test revision 1	test NCZ kernel headers
linux-image-other	2.0	amd64	$(printf '3%.0s' {1..64})	build/build-kernel-debs.sh	test revision 1	second NCZ kernel (different version)
EOF
cat > "$T/repo/manifests/vendor-repos.tsv" <<'EOF'
# kind	scheme	host	path	suite	approved	vendor	note
debian-pin	https	snapshot.debian.org	/archive/debian/<pin>	forky	yes	Debian	test pin
debian-live	https	deb.debian.org	/debian	forky	yes	Debian	test runtime
ncz	https	packages.buildkite.com	/ncz-os/ncz/any/	any	yes	NCZ	test ncz
vendor	https	acme.example	/repo	stable	yes	Acme	test vendor
vendor	https	apt.repos.intel.com	/openvino	ubuntu24	pending	Intel	test pending
offline	file	-	/cdrom/ncz-payload/apt-repo	/	yes	NCZ-OS	test flat media pool
offline	file	-	/cdrom	forky	yes	NCZ-OS	test installer data root
EOF
cat > "$T/repo/manifests/overlay-layers.tsv" <<'EOF'
# layer	tree_root	recipe	source_revision	note
tinyoverlay.squashfs	opt/tiny	build/build-tiny-overlay.sh	test revision 1	reviewed partial overlay for the fixture
EOF
cat > "$T/repo/manifests/ncz-timestamped.tsv" <<'EOF'
# name	version_regex	arch	recipe	source_revision	note
tswidget	^1\.[0-9]+\+ts[0-9a-f]+$	all	build/build-tswidget.sh	test revision 1	timestamped fixture
EOF

# keyring + signed Release + Packages indexes -----------------------------------------------
export GNUPGHOME="$T/gnupg"; mkdir -p "$GNUPGHOME"; chmod 700 "$GNUPGHOME"
cat > "$T/keyparams" <<'EOF'
%no-protection
Key-Type: RSA
Key-Length: 2048
Name-Real: NCZ Test Signing Key
Name-Email: test@ncz.invalid
Expire-Date: 0
%commit
EOF
gpg --batch --gen-key "$T/keyparams" >/dev/null 2>&1 || { echo "SKIP: gpg key generation failed"; exit 0; }
gpg --batch --export > "$T/repo/manifests/keys/test-keyring.gpg"
KFPR="$(gpg --with-colons --fingerprint test@ncz.invalid | awk -F: '/^fpr:/{print $10; exit}')"

IDX="$T/idx"
COMPS="main/binary-amd64 main/binary-arm64 main/binary-all contrib/binary-amd64 contrib/binary-arm64 contrib/binary-all non-free/binary-amd64 non-free/binary-arm64 non-free/binary-all non-free-firmware/binary-amd64 non-free-firmware/binary-arm64 non-free-firmware/binary-all main/debian-installer/binary-amd64 main/debian-installer/binary-arm64 main/debian-installer/binary-all"
mkdir -p "$IDX/dists/forky"
REL="$T/Release.body"
{
  printf 'Origin: Debian\nLabel: Debian\nSuite: testing\nCodename: forky\n'
  printf 'Architectures: all amd64 arm64\nComponents: main contrib non-free non-free-firmware\n'
  printf 'SHA256:\n'
} > "$REL"
for rel in $COMPS; do
    mkdir -p "$IDX/dists/forky/$rel"
    pf="$IDX/dists/forky/$rel/Packages"
    {
      printf 'Package: fonts-liberation\nVersion: 1:2.1.5-3\nArchitecture: all\nMaintainer: %s\nFilename: pool/main/f/fonts-liberation/fonts-liberation_1%%3a2.1.5-3_all.deb\nSize: %s\nSHA256: %s\n\n' "$DEB_MAINT" "$DEBSIZE" "$DEBSHA"
      printf 'Package: libtss2-rc0t64\nVersion: 4.1.3-7\nArchitecture: amd64\nMaintainer: %s\nFilename: pool/main/libt/libtss2-rc0t64/libtss2-rc0t64_4.1.3-7_amd64.deb\nSize: %s\nSHA256: %s\n\n' 'Mathieu Trudel-Lapierre <cyphermox@ubuntu.com>' "$TPMSIZE" "$TPMSHA"
    } > "$pf"
    xz -f -k "$pf"
    printf ' %s %s %s\n' "$(sha "$pf.xz")" "$(wc -c < "$pf.xz")" "$rel/Packages.xz" >> "$REL"
done
mkdir -p "$IDX/pool/main/f/fonts-liberation" "$IDX/pool/main/libt/libtss2-rc0t64"
cp "$T/debian-pool/fonts-liberation_1%3a2.1.5-3_all.deb" "$IDX/pool/main/f/fonts-liberation/"
cp "$T/tpm-pool/libtss2-rc0t64_4.1.3-7_amd64.deb" "$IDX/pool/main/libt/libtss2-rc0t64/"
gpg --batch --yes --clearsign -o "$IDX/dists/forky/InRelease" "$REL" >/dev/null 2>&1
IRSHA="$(sha "$IDX/dists/forky/InRelease")"; IRSIZE="$(wc -c < "$IDX/dists/forky/InRelease")"

# The SAME snapshot's development suite (sid) -- only its debian-installer
# indexes are loaded by the gate.  The runtime (main/binary-amd64) index is
# present in the signed Release and names a fixture deb, to prove the gate does
# NOT authorize sid runtime packages.
SIDCOMPS="main/debian-installer/binary-amd64 main/debian-installer/binary-arm64 main/debian-installer/binary-all"
mkdir -p "$IDX/dists/sid"
REL2="$T/Release-sid.body"
{
  printf 'Origin: Debian\nLabel: Debian\nSuite: unstable\nCodename: sid\n'
  printf 'Architectures: all amd64 arm64\nComponents: main contrib non-free non-free-firmware\n'
  printf 'SHA256:\n'
} > "$REL2"
for rel in $SIDCOMPS; do
  mkdir -p "$IDX/dists/sid/$rel"
  pf="$IDX/dists/sid/$rel/Packages"
  {
    if [ "$rel" = "main/debian-installer/binary-amd64" ]; then
      printf 'Package: base-modules-7.2.9+deb14-amd64-di\nVersion: 7.2.9-1\nArchitecture: amd64\nMaintainer: %s\nFilename: pool/main/b/base-modules-7.2.9+deb14-amd64-di/base-modules-7.2.9+deb14-amd64-di_7.2.9-1_amd64.udeb\nSize: %s\nSHA256: %s\n\n' "$DEB_MAINT" "$SIDDI_SIZE" "$SIDDI_SHA"
    elif [ "$rel" = "main/debian-installer/binary-arm64" ]; then
      printf 'Package: base-modules-7.2.9+deb14-arm64-di\nVersion: 7.2.9-1\nArchitecture: arm64\nMaintainer: %s\nFilename: pool/main/b/base-modules-7.2.9+deb14-arm64-di/base-modules-7.2.9+deb14-arm64-di_7.2.9-1_arm64.udeb\nSize: %s\nSHA256: %s\n\n' "$DEB_MAINT" "$SIDDI_A64_SIZE" "$SIDDI_A64_SHA"
    elif [ "$rel" = "main/debian-installer/binary-all" ]; then
      printf 'Package: mdcfg-utils\nVersion: 1.87\nArchitecture: all\nMaintainer: %s\nFilename: pool/main/m/mdcfg-utils/mdcfg-utils_1.87_all.udeb\nSize: %s\nSHA256: %s\n\n' "$DEB_MAINT" "$SIDDI_ALL_SIZE" "$SIDDI_ALL_SHA"
    fi
  } > "$pf"
  xz -f -k "$pf"
  printf ' %s %s %s\n' "$(sha "$pf.xz")" "$(wc -c < "$pf.xz")" "$rel/Packages.xz" >> "$REL2"
done
mkdir -p "$IDX/pool/main/b/base-modules-7.2.9+deb14-amd64-di" \
         "$IDX/pool/main/b/base-modules-7.2.9+deb14-arm64-di" \
         "$IDX/pool/main/m/mdcfg-utils"
cp "$T/sid-di-pool/base-modules-7.2.9+deb14-amd64-di_7.2.9-1_amd64.udeb" \
   "$IDX/pool/main/b/base-modules-7.2.9+deb14-amd64-di/"
cp "$T/sid-di-pool/base-modules-7.2.9+deb14-arm64-di_7.2.9-1_arm64.udeb" \
   "$IDX/pool/main/b/base-modules-7.2.9+deb14-arm64-di/"
cp "$T/sid-di-pool/mdcfg-utils_1.87_all.udeb" "$IDX/pool/main/m/mdcfg-utils/"
gpg --batch --yes --clearsign -o "$IDX/dists/sid/InRelease" "$REL2" >/dev/null 2>&1
SIDIRSHA="$(sha "$IDX/dists/sid/InRelease")"; SIDIRSIZE="$(wc -c < "$IDX/dists/sid/InRelease")"

cat > "$T/repo/manifests/forky-snapshot.tsv" <<EOF
snapshot	20260101T000000Z
codename	forky
components	main contrib non-free non-free-firmware
architectures	amd64 arm64 all
inrelease_path	dists/forky/InRelease
inrelease_sha256	$IRSHA
inrelease_size	$IRSIZE
di_suite	sid
di_inrelease_path	dists/sid/InRelease
di_inrelease_sha256	$SIDIRSHA
di_inrelease_size	$SIDIRSIZE
keyring	manifests/keys/test-keyring.gpg
keyring_sha256	$(sha "$T/repo/manifests/keys/test-keyring.gpg")
signer_keys	$KFPR
EOF

# The reviewed sid-exceptions LEDGER: the ONLY sid d-i content the gate
# authorizes.  Exact (name,version,arch,sha256) rows, chained to the signed sid
# index above.  A sid d-i package with no row FAILS (no blanket suite grant).
cat > "$T/repo/manifests/sid-exceptions.tsv" <<EOF
# name	version	arch	sha256	class	forky_version	gap	reason	first_seen	snapshot	owner_action	review_by	tracking_url
base-modules-7.2.9+deb14-amd64-di	7.2.9-1	amd64	$SIDDI_SHA	B	7.2.8-1	upstream-minor	fixture small gap	2026-01-01	20260101T000000Z	rebuild	2099-01-01	https://tracker.debian.org/pkg/base-modules
base-modules-7.2.9+deb14-arm64-di	7.2.9-1	arm64	$SIDDI_A64_SHA	B	7.2.8-1	upstream-minor	fixture small gap	2026-01-01	20260101T000000Z	rebuild	2099-01-01	https://tracker.debian.org/pkg/base-modules
mdcfg-utils	1.87	all	$SIDDI_ALL_SHA	B	1.86	upstream-minor	fixture small gap	2026-01-01	20260101T000000Z	rebuild	2099-01-01	https://tracker.debian.org/pkg/mdcfg-utils
EOF

PROV=("python3" "-I" "$T/repo/build/forky-provenance.py" "--index-dir" "$IDX")
prov() { "${PROV[@]}" "$@"; }

# =============================================================================================
echo "=== 1. check-no-ubuntu.sh (offline, Ubuntu evidence only) ==="
expect_rc "Ubuntu-maintained fonts-liberation 1:2.1.5-3build1 FAILS" 1 bash "$NOUB" --debs "$T/ubuntu-pool"
echo "$LAST" | grep >/dev/null 'Ubuntu-built' && ok "  reason names the Ubuntu build" || bad "reason missing" "$LAST"
expect_rc "Debian fonts-liberation 1:2.1.5-3 passes" 0 bash "$NOUB" --debs "$T/debian-pool"
expect_rc "NCZ debs pass" 0 bash "$NOUB" --debs "$T/ncz-pool"
expect_rc "@ubuntu.com Debian maintainer is only a WARN offline" 0 bash "$NOUB" --debs "$T/tpm-pool"
# BIN: committed ELF binaries under assets/ (non-git fixture roots; find mode)
mkbin() {  # root relpath content...
    local r="$1" p="$2"; shift 2
    mkdir -p "$r/$(dirname "$p")"; { printf '\177ELF\002\001\001'; printf '%s\0' "$@"; } > "$r/$p"
}
mkbin "$T/bin-ubuntu" assets/diag/busybox-amd64 'BusyBox v1.36.1 (Ubuntu 1:1.36.1-6ubuntu3.1) multi-call binary.'
mkbin "$T/bin-gcc" assets/kernel/x/7.2.0-sky1-ncz/x.ko 'GCC: (Ubuntu 13.3.0-6ubuntu2~24.04.1) 13.3.0'
mkbin "$T/bin-note" assets/diag/busybox-arm64 '{"type":"deb","os":"ubuntu","name":"busybox","version":"1:1.37.0-7ubuntu1","architecture":"arm64"}'
mkbin "$T/bin-debian" assets/diag/busybox-amd64 'BusyBox v1.38.0 (Debian 1:1.38.0-3+b1) multi-call binary.'
mkbin "$T/bin-debian" assets/kernel/x/7.3.0-rc7-sky1-ncz/x.ko 'GCC: (Debian 14.2.0-19) 14.2.0'
mkdir -p "$T/bin-text/assets/docs"; printf 'built on (Ubuntu 1:1.36.1-6ubuntu3.1)\n' > "$T/bin-text/assets/docs/notes.txt"
for c in ubuntu gcc note; do
    expect_rc "Ubuntu-built ELF in assets ($c) FAILS" 1 env NCZ_NO_UBUNTU_ROOT="$T/bin-$c" bash "$NOUB" --debs "$T/debian-pool"
    echo "$LAST" | grep >/dev/null '\[BIN\].*Ubuntu-built ELF' && ok "  reason is [BIN] Ubuntu-built ELF" || bad "[BIN] reason missing" "$LAST"
done
expect_rc "Debian-built ELF binaries in assets pass" 0 env NCZ_NO_UBUNTU_ROOT="$T/bin-debian" bash "$NOUB" --debs "$T/debian-pool"
expect_rc "a non-ELF file naming Ubuntu is not a BIN finding" 0 env NCZ_NO_UBUNTU_ROOT="$T/bin-text" bash "$NOUB" --debs "$T/debian-pool"

echo "=== 2. full gate: verified index (happy paths) ==="
expect_rc "fonts-liberation 1:2.1.5-3build1 (Ubuntu maintainer) FAILS" 1 prov --debs "$T/ubuntu-pool"
expect_rc "fonts-liberation 1:2.1.5-3build1 Debian-looking maintainer FAILS (not in snapshot)" 1 prov --debs "$T/ubuntu-ver-pool"
echo "$LAST" | grep >/dev/null 'ubuntu' && ok "  failure names Ubuntu" || bad "no Ubuntu mention" "$LAST"
expect_rc "fonts-liberation 1:2.1.5-3 byte-identical to the snapshot passes" 0 prov --debs "$T/debian-pool"
expect_rc "reviewed NCZ ledger entries pass" 0 prov --debs "$T/ncz-pool"
expect_rc "@ubuntu.com maintainer passes when byte-identical to the snapshot" 0 prov --debs "$T/tpm-pool"
expect_rc "same name/version, DIFFERENT bytes (Ubuntu rebuild) FAILS" 1 prov --debs "$T/tpm-other"
expect_rc "reviewed vendor deb with pinned sha passes" 0 prov --debs "$T/vendor-pool"
expect_rc "vendor deb with a different sha FAILS" 1 prov --debs "$T/vendor-bad-pool"
expect_rc "unknown-origin package FAILS (no escape hatch)" 1 prov --debs "$T/unknown"
expect_rc "no --index-dir => fails closed (rc 2)" 2 python3 -I "$T/repo/build/forky-provenance.py" --debs "$T/debian-pool"

echo "=== 2b. name/prefix is NOT proof of NCZ (regression) ==="
expect_rc "cix-* / ncz-* named debs with no ledger entry FAIL" 1 prov --debs "$T/nameonly-pool"
echo "$LAST" | grep >/dev/null 'unknown origin' && ok "  failure says unknown origin (not NCZ)" || bad "wrong reason" "$LAST"
expect_rc "a '+ncz' version with no ledger entry FAILS" 1 prov --debs "$T/plusncz-pool"
# schema: the reviewed NCZ ledger must carry a non-empty source revision (col 6),
# regardless of a non-empty free-text note (col 7).
cp -a "$T/repo" "$T/repo-badledger"
python3 - "$T/repo-badledger/manifests/ncz-packages.tsv" <<'PY'
import sys
p = sys.argv[1]; out = []
for line in open(p):
    if line.startswith("#") or not line.strip():
        out.append(line); continue
    f = line.rstrip("\n").split("\t")
    if len(f) >= 7:
        f[5] = ""          # blank source_revision; note (col 7) stays non-empty
    out.append("\t".join(f) + "\n")
open(p, "w").writelines(out)
PY
expect_rc "NCZ ledger with EMPTY source_revision FAILS (strict schema)" 2 \
  python3 -I "$T/repo-badledger/build/forky-provenance.py" --index-dir "$IDX" --debs "$T/debian-pool"
expect_rc "unchanged reviewed NCZ ledger still passes" 0 prov --debs "$T/ncz-pool"
# An NCZ identity whose bytes are NOT a reviewed NCZ sha may still be the pinned
# snapshot's upstream build (the base of a patched package, e.g. debootstrap-udeb).
cp -a "$T/repo" "$T/repo-nczshadow"
printf 'fonts-liberation\t1:2.1.5-3\tall\t%s\tbuild/x\trev\tpatch-base shadow\n' "$(printf '0%.0s' {1..64})" \
  >> "$T/repo-nczshadow/manifests/ncz-packages.tsv"
expect_rc "NCZ identity whose bytes ARE the pinned snapshot passes (patch base)" 0 \
  python3 -I "$T/repo-nczshadow/build/forky-provenance.py" --index-dir "$IDX" --debs "$T/debian-pool"
expect_rc "NCZ identity whose bytes are neither NCZ nor the snapshot FAILS" 1 \
  python3 -I "$T/repo-nczshadow/build/forky-provenance.py" --index-dir "$IDX" --debs "$T/shadow-bad"

echo "=== 2c. index integrity / env steering ==="
BADIDX="$T/badidx"; cp -a "$IDX" "$BADIDX"; printf 'tampered\n' >> "$BADIDX/dists/forky/InRelease"
expect_rc "tampered InRelease (signature/digest) FAILS closed" 1 python3 -I "$T/repo/build/forky-provenance.py" --index-dir "$BADIDX" --debs "$T/debian-pool"
BADIDX2="$T/badidx2"; cp -a "$IDX" "$BADIDX2"; truncate -s 20 "$BADIDX2/dists/forky/main/binary-amd64/Packages.xz" 2>/dev/null || head -c 20 "$IDX/dists/forky/main/binary-amd64/Packages.xz" > "$BADIDX2/dists/forky/main/binary-amd64/Packages.xz"
expect_rc "truncated Packages.xz FAILS closed" 1 python3 -I "$T/repo/build/forky-provenance.py" --index-dir "$BADIDX2" --debs "$T/debian-pool"
CFGIDX="$T/cfgidx"; cp -a "$IDX" "$CFGIDX"; rm -f "$CFGIDX/dists/forky/InRelease"
expect_rc "missing InRelease with fetch disabled FAILS closed" 1 python3 -I "$T/repo/build/forky-provenance.py" --index-dir "$CFGIDX" --debs "$T/debian-pool"
expect_rc "NCZ_APT_NCZ_HOSTS env override does NOT change the verdict" 0 env NCZ_APT_NCZ_HOSTS=evil.example.invalid "${PROV[@]}" --debs "$T/debian-pool"
expect_rc "NCZ_PROVENANCE_ROOT env override does NOT redirect the trust root" 0 env NCZ_PROVENANCE_ROOT=/nonexistent "${PROV[@]}" --debs "$T/debian-pool"
expect_rc "HOME pointing at a poisoned cache is irrelevant (explicit verified index)" 0 env HOME="$T/bad-home" "${PROV[@]}" --debs "$T/debian-pool"
expect_rc "--verify-mirror on the full upstream copy passes (rc 0)" 0 python3 -I "$T/repo/build/forky-provenance.py" --verify-mirror "$IDX" --index-dir "$IDX"
BADPOOL="$T/badpoolmir"; cp -a "$IDX" "$BADPOOL"; printf 'x' >> "$BADPOOL/pool/main/f/fonts-liberation/fonts-liberation_1%3a2.1.5-3_all.deb"
expect_rc "--verify-mirror rejects a tampered pool deb (real bytes)" 1 python3 -I "$T/repo/build/forky-provenance.py" --verify-mirror "$BADPOOL" --index-dir "$IDX"

echo "=== 2d. build-timestamped NCZ rule (exact name + version regex + receipt sha) ==="
cat > "$T/ts_probe.py" <<'PY'
import importlib.util, sys
ver, idx = sys.argv[1], sys.argv[2]
spec = importlib.util.spec_from_file_location("fp", ver)
fp = importlib.util.module_from_spec(spec); spec.loader.exec_module(fp)
class A:
    ubuntu_only = False; index_dir = idx; fetch_index = False; verify_mirror = None
ref = fp.Ref(A())
def run(name, v, arch, sha, receipt):
    fp.FAILS.clear(); ref.receipt_ts.clear(); ref.receipt_ts.update(receipt)
    fp.classify(ref, "t", name, v, arch, "", sha)
    return 1 if fp.FAILS else 0
sha = "a" * 64
cases = [
    ("timestamped pkg with NO receipt entry FAILS", run("tswidget", "1.2+tsabc", "all", sha, {}), 1),
    ("timestamped pkg with a DIFFERENT receipt sha FAILS", run("tswidget", "1.2+tsabc", "all", sha, {("tswidget", "1.2+tsabc", "all"): "b" * 64}), 1),
    ("timestamped pkg matching the receipt sha passes", run("tswidget", "1.2+tsabc", "all", sha, {("tswidget", "1.2+tsabc", "all"): sha}), 0),
    ("timestamped pkg whose VERSION misses the regex FAILS (unknown origin)", run("tswidget", "9.9", "all", sha, {("tswidget", "9.9", "all"): sha}), 1),
    ("a non-listed name with a timestamped-looking version FAILS", run("evilwidget", "1.2+tsabc", "all", sha, {("evilwidget", "1.2+tsabc", "all"): sha}), 1),
]
bad = 0
for label, got, want in cases:
    print(("PASS " if got == want else "MISMATCH ") + label)
    if got != want: bad += 1
sys.exit(1 if bad else 0)
PY
expect_rc "build-timestamped NCZ rule (receipt-pinned, both directions)" 0 \
  python3 -I "$T/ts_probe.py" "$T/repo/build/forky-provenance.py" "$IDX"
# strict schema: the timestamped ledger must carry a non-empty source revision.
cp -a "$T/repo" "$T/repo-badts"
python3 - "$T/repo-badts/manifests/ncz-timestamped.tsv" <<'PY'
import sys
p = sys.argv[1]; out = []
for line in open(p):
    if line.startswith("#") or not line.strip():
        out.append(line); continue
    f = line.rstrip("\n").split("\t")
    if len(f) >= 6: f[4] = ""
    out.append("\t".join(f) + "\n")
open(p, "w").writelines(out)
PY
expect_rc "timestamped ledger with EMPTY source_revision FAILS (strict schema)" 2 \
  python3 -I "$T/repo-badts/build/forky-provenance.py" --index-dir "$IDX" --debs "$T/debian-pool"

echo "=== 2e. two-line kernel policy (only OUR kernels, only the KERNEL-LINES pair) ==="
# A fixture contract: amd64 stable 1.0 / next 2.0, arm64 stable 3.0 / next 4.0 (package versions).
cat > "$T/kernel-lines-fixture" <<'KL'
LINES_SCHEMA=1
PKG_stable_amd64=1.0
PKG_next_amd64=2.0
PKG_stable_arm64=3.0
PKG_next_arm64=4.0
KL
cat > "$T/kernel_probe.py" <<'PY'
import importlib.util, os, sys
ver, idx, contract = sys.argv[1], sys.argv[2], sys.argv[3]
spec = importlib.util.spec_from_file_location("fp", ver)
fp = importlib.util.module_from_spec(spec); spec.loader.exec_module(fp)
class A:
    ubuntu_only = False; index_dir = idx; fetch_index = False; verify_mirror = None
ref = fp.Ref(A())
for n, v, a in [("linux-image-arm-stable", "3.0", "arm64"), ("linux-image-arm-next", "4.0", "arm64"),
                ("linux-image-arm-old", "2.9", "arm64"), ("linux-image-amd-third", "9.0", "amd64")]:
    ref.ncz.setdefault((n, v, a), set()).add("x")
def run(seen, pair=False, contract_file=contract):
    os.environ["NCZ_KERNEL_LINES_FILE"] = contract_file
    fp.FAILS.clear(); ref.seen_kernel.clear(); ref.seen_kernel.update(seen)
    fp.audit_kernel_purity(ref, "t", require_pair=pair)
    return 1 if fp.FAILS else 0
T1 = ("linux-image-test", "1.0", "amd64"); T2 = ("linux-image-other", "2.0", "amd64")
H1 = ("linux-headers-test", "1.0", "amd64")
AS = ("linux-image-arm-stable", "3.0", "arm64"); AN = ("linux-image-arm-next", "4.0", "arm64")
cases = [
    ("one NCZ kernel line (image+headers) passes the subset check", run([T1, H1]), 0),
    ("BOTH amd64 lines (stable + next) pass", run([T1, T2]), 0),
    ("a third amd64 version FAILS", run([T1, ("linux-image-amd-third", "9.0", "amd64")]), 1),
    ("a Debian linux-image FAILS (non-NCZ kernel)", run([T1, ("linux-image-6.12.0-1-amd64", "6.12.0-1", "amd64")]), 1),
    ("a d-i *-modules-*-di kernel udeb FAILS", run([T1, ("base-modules-7.2.9+deb14-amd64-di", "7.2.9-1", "amd64")]), 1),
    ("no kernel artifact at all passes", run([]), 0),
    ("arm64 stable+next pass (finished image)", run([AS, AN], pair=True), 0),
    ("arm64 stable+next+a stale rc FAILS", run([AS, AN, ("linux-image-arm-old", "2.9", "arm64")], pair=True), 1),
    ("arm64 with only one line FAILS the finished-image check", run([AS], pair=True), 1),
    ("arm64 with only one line passes outside the finished-image check", run([AS]), 0),
    ("arm64 stale version alone FAILS even though it is only one", run([("linux-image-arm-old", "2.9", "arm64")]), 1),
    ("an unreadable contract FAILS closed", run([T1], contract_file="/nonexistent/KERNEL-LINES"), 1),
]
bad = 0
for label, got, want in cases:
    print(("PASS " if got == want else "MISMATCH ") + label)
    if got != want: bad += 1
sys.exit(1 if bad else 0)
PY
expect_rc "two-line kernel policy (both directions)" 0 \
  python3 -I "$T/kernel_probe.py" "$T/repo/build/forky-provenance.py" "$IDX" "$T/kernel-lines-fixture"

echo "=== 2f. sid-exceptions ledger: per-package, no blanket suite grant ==="
# A d-i udeb the LEDGER names, from sid's debian-installer index at the SAME
# pinned timestamp, is authorized (chained to the signed sid index).
expect_rc "ledgered sid d-i udeb (same snapshot) passes" 0 prov --debs "$T/sid-di-pool"
# NO blanket suite grant: a sid d-i package with no ledger row FAILS.
cp -a "$T/repo" "$T/repo-noledger"
printf '# empty ledger -- no rows\n' > "$T/repo-noledger/manifests/sid-exceptions.tsv"
expect_rc "sid d-i udeb NOT in the ledger FAILS (no blanket grant)" 1 \
  python3 -I "$T/repo-noledger/build/forky-provenance.py" --index-dir "$IDX" --debs "$T/sid-di-pool"
echo "$LAST" | grep >/dev/null 'no blanket sid grant' && ok "  failure says no blanket sid grant" || bad "wrong reason" "$LAST"
# A runtime (non-d-i) package is NEVER authorized from the di_suite: only the
# suite's main/debian-installer indexes are requested, its binary-* indexes are
# not (code-level assertion), so a runtime deb fails closed.
expect_rc "sid RUNTIME package (not d-i) FAILS (narrow allowance)" 1 prov --debs "$T/sid-rt-pool"
echo "$LAST" | grep >/dev/null 'unknown origin' && ok "  failure says unknown origin (sid runtime not authorized)" || bad "wrong reason" "$LAST"
cat > "$T/index_need_probe.py" <<'PY'
import importlib.util, sys
spec = importlib.util.spec_from_file_location("fp", sys.argv[1])
fp = importlib.util.module_from_spec(spec); spec.loader.exec_module(fp)
t = {"codename": "forky", "components": "main contrib non-free non-free-firmware",
     "architectures": "amd64 arm64 all", "inrelease_path": "dists/forky/InRelease",
     "inrelease_sha256": "a" * 64, "inrelease_size": "1",
     "di_suite": "sid", "di_inrelease_path": "dists/sid/InRelease",
     "di_inrelease_sha256": "b" * 64, "di_inrelease_size": "2"}
need = fp.index_need(t)
sid = [n for n in need if n[0] == "sid"]
sid_comps = sorted({n[1] for n in sid})
sid_archs = sorted(n[2] for n in sid)
only_di = sid_comps == ["main/debian-installer"]
ok = only_di and sid_archs == ["all", "amd64", "arm64"]
print("sid need comps:", sid_comps, "archs:", sid_archs)
print("ONLY debian-installer from sid:", only_di)
sys.exit(0 if ok else 1)
PY
expect_rc "index_need requests ONLY sid debian-installer (never sid runtime)" 0 \
  python3 -I "$T/index_need_probe.py" "$T/repo/build/forky-provenance.py"
# Same identity as the sid d-i index but DIFFERENT bytes: the ledger sha chain
# fails closed (the ledger pins the signed sid bytes).
expect_rc "ledgered sid d-i udeb with different bytes FAILS (sha enforced)" 1 prov --debs "$T/sid-di-badpool"
# A ledger row whose package forky NOW provides at >= version is GRADUATED: the
# gate fails with "use forky" (the ledger may only shrink).
cp -a "$T/repo" "$T/repo-graduated"
printf 'fonts-liberation\t1:2.1.5-3\tall\t%s\tB\t1:2.1.5-3\trevision\tgraduated fixture\t2026-01-01\t20260101T000000Z\treplace\t2099-01-01\thttps://tracker.debian.org/pkg/fonts-liberation\n' "$DEBSHA" \
  >> "$T/repo-graduated/manifests/sid-exceptions.tsv"
expect_rc "GRADUATED ledger row (forky now provides it) FAILS (use forky)" 1 \
  python3 -I "$T/repo-graduated/build/forky-provenance.py" --index-dir "$IDX" --debs "$T/sid-di-pool"
echo "$LAST" | grep >/dev/null 'GRADUATED' && ok "  failure says GRADUATED (use forky)" || bad "wrong reason" "$LAST"
# A ledger row pinned to a different snapshot must be regenerated on re-pin.
cp -a "$T/repo" "$T/repo-wrongsnap"
python3 - "$T/repo-wrongsnap/manifests/sid-exceptions.tsv" <<'PY'
import sys
p = sys.argv[1]; out = []
for line in open(p):
    if line.startswith("mdcfg-utils\t"):
        f = line.rstrip("\n").split("\t"); f[9] = "20990101T000000Z"
        line = "\t".join(f) + "\n"
    out.append(line)
open(p, "w").writelines(out)
PY
expect_rc "ledger row pinned to another snapshot FAILS" 1 \
  python3 -I "$T/repo-wrongsnap/build/forky-provenance.py" --index-dir "$IDX" --debs "$T/sid-di-pool"
# An EXPIRED review_by is a hard failure (re-review required).
cp -a "$T/repo" "$T/repo-expired"
python3 - "$T/repo-expired/manifests/sid-exceptions.tsv" <<'PY'
import sys
p = sys.argv[1]; out = []
for line in open(p):
    if line.startswith("mdcfg-utils\t"):
        f = line.rstrip("\n").split("\t"); f[11] = "2000-01-01"
        line = "\t".join(f) + "\n"
    out.append(line)
open(p, "w").writelines(out)
PY
expect_rc "EXPIRED review_by FAILS (re-review required)" 1 \
  python3 -I "$T/repo-expired/build/forky-provenance.py" --index-dir "$IDX" --debs "$T/sid-di-pool"
# Strict schema: Class A must not be listed (it is forky-provided).
cp -a "$T/repo" "$T/repo-badclass"
python3 - "$T/repo-badclass/manifests/sid-exceptions.tsv" <<'PY'
import sys
p = sys.argv[1]; out = []
for line in open(p):
    if line.startswith("mdcfg-utils\t"):
        f = line.rstrip("\n").split("\t"); f[4] = "A"
        line = "\t".join(f) + "\n"
    out.append(line)
open(p, "w").writelines(out)
PY
expect_rc "ledger entry with class A FAILS (strict schema)" 2 \
  python3 -I "$T/repo-badclass/build/forky-provenance.py" --index-dir "$IDX" --debs "$T/sid-di-pool"
cp -a "$T/repo" "$T/repo-badaction"
python3 - "$T/repo-badaction/manifests/sid-exceptions.tsv" <<'PY'
import sys
p = sys.argv[1]; out = []
for line in open(p):
    if line.startswith("mdcfg-utils\t"):
        f = line.rstrip("\n").split("\t"); f[10] = "ignore-forever"
        line = "\t".join(f) + "\n"
    out.append(line)
open(p, "w").writelines(out)
PY
expect_rc "ledger entry with a bad owner_action FAILS (strict schema)" 2 \
  python3 -I "$T/repo-badaction/build/forky-provenance.py" --index-dir "$IDX" --debs "$T/sid-di-pool"
# Without di_suite declared there is no signed sid index to chain to: FAIL.
cp -a "$T/repo" "$T/repo-nodisuite"
python3 - "$T/repo-nodisuite/manifests/forky-snapshot.tsv" <<'PY'
import sys
p = sys.argv[1]
lines = list(open(p))
with open(p, "w") as out:
    out.writelines(l for l in lines
                   if not (l.startswith("di_suite\t") or l.startswith("di_inrelease_")))
PY
expect_rc "without di_suite declared, the sid d-i udeb FAILS" 1 \
  python3 -I "$T/repo-nodisuite/build/forky-provenance.py" --index-dir "$IDX" --debs "$T/sid-di-pool"
# A wrong sid InRelease digest fails closed (fetch disabled => no silent pass).
cp -a "$T/repo" "$T/repo-baddi"
python3 - "$T/repo-baddi/manifests/forky-snapshot.tsv" <<'PY'
import sys
p = sys.argv[1]; out = []
for line in open(p):
    if line.startswith("di_inrelease_sha256\t"):
        line = "di_inrelease_sha256\t" + "0" * 64 + "\n"
    out.append(line)
open(p, "w").writelines(out)
PY
expect_rc "wrong di_inrelease_sha256 FAILS closed (fetch disabled)" 1 \
  python3 -I "$T/repo-baddi/build/forky-provenance.py" --index-dir "$IDX" --debs "$T/sid-di-pool"
# A mirror whose sid d-i content IS ledgered is authorized (same chain).
expect_rc "--verify-mirror passes with the ledgered d-i content (rc 0)" 0 \
  python3 -I "$T/repo/build/forky-provenance.py" --verify-mirror "$IDX" --index-dir "$IDX"
# A mirror with sid d-i content but an empty ledger fails closed.
expect_rc "--verify-mirror with sid d-i content and NO ledger FAILS" 1 \
  python3 -I "$T/repo-noledger/build/forky-provenance.py" --verify-mirror "$IDX" --index-dir "$IDX"

echo "=== 2g. check-substrate-pin preflight (freshness + coverage + consistency) ==="
SUBBASE="$T/subrepo"; mkdir -p "$SUBBASE/build/lib" "$SUBBASE/manifests"
cp "$ROOT/build/check-substrate-pin.sh" "$SUBBASE/build/"
cp "$ROOT/build/lib/mirror-apt-opts.sh" "$SUBBASE/build/lib/"
cp "$ROOT/manifests/base.pin" "$SUBBASE/manifests/base.pin"
cp "$ROOT/release.conf" "$SUBBASE/"
# The "fresh" case gets a substrate dated now: the real pin ages, and a test of the freshness rule must not fail
# because the committed substrate is old (2026-11-25: the real pin was 15d old and this case failed on every tree).
NOW_DATE="$(python3 -c 'import datetime; print(datetime.datetime.now(datetime.timezone.utc).strftime("%a, %d %b %Y %H:%M:%S UTC"))')"
python3 - "$SUBBASE/manifests/base.pin" "$NOW_DATE" <<'PY'
import sys
p, d = sys.argv[1], sys.argv[2]
out = []
for l in open(p):
    f = l.rstrip("\n").split("\t")
    if f and f[0] == "amd64" and len(f) >= 5:
        f[2] = d; l = "\t".join(f) + "\n"
    out.append(l)
open(p, "w").writelines(out)
PY
expect_rc "check-substrate-pin: fresh + covered + consistent passes" 0 \
  bash "$SUBBASE/build/check-substrate-pin.sh" amd64
OLD_DATE="$(python3 -c 'import datetime; print((datetime.datetime.utcnow()-datetime.timedelta(days=30)).strftime("%a, %d %b %Y %H:%M:%S UTC"))')"
mk_sub() { cp -a "$SUBBASE" "$1"; }
mk_sub "$T/sub-stale"
python3 - "$T/sub-stale/manifests/base.pin" "$OLD_DATE" <<'PY'
import sys
p, d = sys.argv[1], sys.argv[2]
out = []
for l in open(p):
    f = l.rstrip("\n").split("\t")
    if f and f[0] == "amd64" and len(f) >= 5:
        f[2] = d; l = "\t".join(f) + "\n"
    out.append(l)
open(p, "w").writelines(out)
PY
expect_rc "check-substrate-pin: STALE substrate (>8d) FAILS" 1 \
  bash "$T/sub-stale/build/check-substrate-pin.sh" amd64
mk_sub "$T/sub-cov"
python3 - "$T/sub-cov/manifests/base.pin" <<'PY'
import sys
p = sys.argv[1]
out = []
for l in open(p):
    f = l.rstrip("\n").split("\t")
    if f and f[0] == "amd64" and len(f) >= 5:
        f[4] = "90.0"; l = "\t".join(f) + "\n"
    out.append(l)
open(p, "w").writelines(out)
PY
expect_rc "check-substrate-pin: coverage <99% FAILS" 1 \
  bash "$T/sub-cov/build/check-substrate-pin.sh" amd64
mk_sub "$T/sub-mism"
python3 - "$T/sub-mism/release.conf" <<'PY'
import sys
p = sys.argv[1]
out = []
for l in open(p):
    if l.startswith("NCZ_BASE_MIRROR_SNAPSHOT="):
        l = 'NCZ_BASE_MIRROR_SNAPSHOT="20260101T000000Z"\n'
    out.append(l)
open(p, "w").writelines(out)
PY
expect_rc "check-substrate-pin: snapshot != release.conf FAILS" 1 \
  bash "$T/sub-mism/build/check-substrate-pin.sh" amd64

echo "=== 3. dpkg status / Packages inputs (fail closed) ==="
printf 'Package: fonts-liberation\nStatus: install ok installed\nVersion: 1:2.1.5-3build1\nArchitecture: all\nMaintainer: %s\n\n' "$UBU_MAINT" > "$T/status.bad"
printf 'Package: fonts-liberation\nStatus: install ok installed\nVersion: 1:2.1.5-3\nArchitecture: all\nMaintainer: %s\n\n' "$DEB_MAINT" > "$T/status.good"
expect_rc "installed Ubuntu fonts-liberation FAILS" 1 prov --status "$T/status.bad"
expect_rc "installed Debian fonts-liberation passes" 0 prov --status "$T/status.good"
printf 'Package: fonts-liberation\nVersion: 1:2.1.5-3build1\nArchitecture: all\nMaintainer: %s\n\n' "$UBU_MAINT" > "$T/status.nostatus"
expect_rc "status record with NO Status field FAILS (not silently skipped)" 1 prov --status "$T/status.nostatus"
printf 'Package: fonts-liberation\nStatus: install ok unpacked\nVersion: 1:2.1.5-3build1\nArchitecture: all\nMaintainer: %s\n\n' "$UBU_MAINT" > "$T/status.unpacked"
expect_rc "unpacked Ubuntu record FAILS (no longer skipped)" 1 prov --status "$T/status.unpacked"
printf 'Package: x\nStatus: install ok installed\nArchitecture: all\n\n' > "$T/status.malformed"
expect_rc "malformed status record (missing Version) FAILS" 1 prov --status "$T/status.malformed"
expect_rc "missing --status file FAILS" 1 prov --status "$T/nope.status"
printf 'Package: fonts-liberation\nVersion: 1:2.1.5-3build1\nArchitecture: all\nMaintainer: %s\nSHA256: %064d\n\n' "$UBU_MAINT" 0 > "$T/Packages.leak"
expect_rc "a Packages index carrying the leaked Ubuntu build FAILS" 1 bash "$NOUB" --packages "$T/Packages.leak"
expect_rc "missing --packages file FAILS" 1 prov --packages "$T/nope.Packages"
mkdir -p "$T/empty-pool"
expect_rc "empty --debs pool FAILS (no silent zero)" 1 prov --debs "$T/empty-pool"
expect_rc "missing --debs dir FAILS" 1 prov --debs "$T/nope-dir"

echo "=== 4. rootfs: os-release, apt sources, pins ==="
mkroot() {
    mkdir -p "$1/etc/apt/sources.list.d" "$1/etc/apt/preferences.d" "$1/var/lib/dpkg"
    printf 'PRETTY_NAME="Debian GNU/Linux forky/sid"\nID=debian\nVERSION_CODENAME=forky\n' > "$1/etc/os-release"
    printf 'Package: fonts-liberation\nStatus: install ok installed\nVersion: 1:2.1.5-3\nArchitecture: all\nMaintainer: %s\n\n' "$DEB_MAINT" > "$1/var/lib/dpkg/status"
}
mkroot "$T/r-good"
printf 'deb [check-valid-until=no] https://snapshot.debian.org/archive/debian/20260101T000000Z forky main contrib non-free non-free-firmware\n' > "$T/r-good/etc/apt/sources.list"
printf 'Types: deb\nURIs: https://packages.buildkite.com/ncz-os/ncz/any/\nSuites: any\nComponents: main\n' > "$T/r-good/etc/apt/sources.list.d/ncz.sources"
printf 'Package: *\nPin: release n=forky\nPin-Priority: 500\n' > "$T/r-good/etc/apt/preferences.d/00.pref"
expect_rc "forky rootfs (pinned snapshot + NCZ repo + forky pin) passes" 0 prov --rootfs "$T/r-good"
rootcase() { local n="$1" want="$2"; shift 2; cp -a "$T/r-good" "$T/r-$n"; ( cd "$T/r-$n" && eval "$@" ); expect_rc "rootfs $n" "$want" prov --rootfs "$T/r-$n"; }
rootcase osrel-ubuntu 1 "printf 'ID=ubuntu\nVERSION_CODENAME=resolute\n' > etc/os-release"
rootcase osrel-idlike 1 "printf 'ID=ncz\nID_LIKE=ubuntu\n' > etc/os-release"
rootcase osrel-ubucodename 1 "printf 'ID=ncz\nID_LIKE=debian\nUBUNTU_CODENAME=forky\n' > etc/os-release"
rootcase ubuntu-ports 1 "echo 'deb http://ports.ubuntu.com/ubuntu-ports resolute main universe' > etc/apt/sources.list"
rootcase ubuntu-deb822 1 "printf 'Types: deb\nURIs: http://archive.ubuntu.com/ubuntu\nSuites: noble\nComponents: main\n' > etc/apt/sources.list.d/u.sources"
rootcase other-snapshot 1 "echo 'deb https://snapshot.debian.org/archive/debian/20200101T000000Z forky main' > etc/apt/sources.list"
rootcase pin-trailing-slash 0 "echo 'deb [check-valid-until=no] https://snapshot.debian.org/archive/debian/20260101T000000Z/ forky main' > etc/apt/sources.list"
rootcase live-forky 0 "echo 'deb https://deb.debian.org/debian forky main' > etc/apt/sources.list"
rootcase live-trixie 1 "echo 'deb https://deb.debian.org/debian trixie main' > etc/apt/sources.list"
rootcase ncz-wrong-suite 1 "echo 'deb https://packages.buildkite.com/ncz-os/ncz/any/ resolute main' > etc/apt/sources.list.d/x.list"
rootcase ncz-any-ok 0 "echo 'deb https://packages.buildkite.com/ncz-os/ncz/any/ any main' > etc/apt/sources.list.d/x.list"
rootcase vendor-exact-ok 0 "echo 'deb https://acme.example/repo stable main' > etc/apt/sources.list.d/v.list"
rootcase vendor-wrong-suite 1 "echo 'deb https://acme.example/repo noble main' > etc/apt/sources.list.d/v.list"
rootcase intel-pending 1 "echo 'deb https://apt.repos.intel.com/openvino ubuntu24 main' > etc/apt/sources.list.d/i.list"
rootcase offline-focal 1 "echo 'deb file:/mnt/pool focal main' > etc/apt/sources.list"
rootcase offline-not-bound 1 "echo 'deb file:/cdrom forky main' > etc/apt/sources.list"
rootcase offline-unknown-root 1 "echo 'deb file:/mnt/pool forky main' > etc/apt/sources.list"
rootcase offline-unscanned-child 1 "echo 'deb file:///cdrom/unscanned-repo forky main' > etc/apt/sources.list"
rootcase pin-forky 0 "printf 'Package: *\nPin: release n=forky\nPin-Priority: 900\n' > etc/apt/preferences.d/01.pref"
rootcase pin-focal 1 "printf 'Package: *\nPin: release n=focal\nPin-Priority: 900\n' > etc/apt/preferences.d/01.pref"
rootcase pin-trixie 1 "printf 'Package: *\nPin: release n=trixie\nPin-Priority: 900\n' > etc/apt/preferences.d/01.pref"
rootcase pin-ubuntu-origin 1 "printf 'Package: *\nPin: release o=Ubuntu\nPin-Priority: 500\n' > etc/apt/preferences.d/01.pref"
rootcase pin-noblank-noble 1 "printf 'Package: *\nPin: release n=forky\nPin-Priority: -1\nPackage: *\nPin: release n=noble\nPin-Priority: 900\n' > etc/apt/preferences.d/01.pref"
rootcase pin-ncz-origin 0 "printf 'Package: *\nPin: origin packages.buildkite.com\nPin-Priority: 990\n' > etc/apt/preferences.d/01.pref"
rootcase aptdir-symlink 1 "rm -rf etc/apt/sources.list.d && ln -s /tmp etc/apt/sources.list.d"
rootcase osrelease-symlink 1 "rm -f etc/os-release && ln -s /etc/os-release etc/os-release"
rootcase installed-ubuntu-pkg 1 "printf 'Package: fonts-liberation\nStatus: install ok installed\nVersion: 1:2.1.5-3build1\nArchitecture: all\nMaintainer: %s\n\n' '$UBU_MAINT' > var/lib/dpkg/status"
rootcase disabled-source-ignored 0 "echo 'deb http://ports.ubuntu.com/ubuntu-ports resolute main' > etc/apt/sources.list.d/old.list.disabled"
rootcase no-status 1 "rm -f var/lib/dpkg/status"
rootcase status-missing-field 1 "printf 'Package: fonts-liberation\nVersion: 1:2.1.5-3\nArchitecture: all\nMaintainer: %s\n\n' '$DEB_MAINT' > var/lib/dpkg/status"
rootcase empty-status 1 ": > var/lib/dpkg/status"
rootcase status-no-package 1 "printf 'Version: 1\nArchitecture: all\nStatus: install ok installed\n\n' > var/lib/dpkg/status"
rootcase uri-query 1 "echo 'deb https://acme.example/repo?x=1 stable main' > etc/apt/sources.list.d/v.list"
rootcase uri-cred 1 "echo 'deb https://user@acme.example/repo stable main' > etc/apt/sources.list.d/v.list"
rootcase uri-port 1 "echo 'deb https://acme.example:8443/repo stable main' > etc/apt/sources.list.d/v.list"
rootcase uri-traversal 1 "echo 'deb https://acme.example/repo/../evil stable main' > etc/apt/sources.list.d/v.list"
rootcase dup-pin 1 "printf 'Package: *\nPin: release n=noble\nPin: release n=trixie\nPin-Priority: 900\n' > etc/apt/preferences.d/01.pref"
rootcase deb822-dup-field 1 "printf 'Types: deb\nURIs: https://acme.example/repo\nURIs: https://evil.example/x\nSuites: stable\nComponents: main\n' > etc/apt/sources.list.d/d.sources"
rootcase deb822-no-types 1 "printf 'URIs: https://acme.example/repo\nSuites: stable\nComponents: main\n' > etc/apt/sources.list.d/d.sources"
rootcase deb822-empty-uris 1 "printf 'Types: deb\nURIs:\nSuites: stable\nComponents: main\n' > etc/apt/sources.list.d/d.sources"

echo "=== 4b. real squashfs layer (unsquashfs) ==="
SQ="$T/sq"; rm -rf "$SQ"; mkdir -p "$SQ/var/lib/dpkg" "$SQ/etc/apt/preferences.d"
printf 'ID=debian\nID_LIKE=debian\nVERSION_CODENAME=forky\n' > "$SQ/etc/os-release"
printf 'Package: fonts-liberation\nStatus: install ok installed\nVersion: 1:2.1.5-3\nArchitecture: all\nMaintainer: %s\n\n' "$DEB_MAINT" > "$SQ/var/lib/dpkg/status"
printf 'Package: *\nPin: release n=forky\nPin-Priority: 500\n' > "$SQ/etc/apt/preferences.d/00.pref"
mksquashfs "$SQ" "$T/good.squashfs" -noappend -quiet -processors 1 >/dev/null 2>&1
expect_rc "real squashfs with a Debian package passes" 0 "${PROV[@]}" --squashfs "$T/good.squashfs"
printf 'this is not a squashfs image' > "$T/trunc.squashfs"
expect_rc "truncated squashfs FAILS closed" 1 "${PROV[@]}" --squashfs "$T/trunc.squashfs"
printf 'Package: fonts-liberation\nStatus: install ok unpacked\nVersion: 1:2.1.5-3build1\nArchitecture: all\nMaintainer: %s\n\n' "$UBU_MAINT" > "$SQ/var/lib/dpkg/status"
mksquashfs "$SQ" "$T/ubuntu.squashfs" -noappend -quiet -processors 1 >/dev/null 2>&1
expect_rc "squashfs carrying an unpacked Ubuntu package FAILS" 1 "${PROV[@]}" --squashfs "$T/ubuntu.squashfs"

echo "=== 4b2. reviewed partial overlay allow-list (bug c) ==="
# A status-less layer listed in manifests/overlay-layers.tsv (fixture:
# tinyoverlay.squashfs -> opt/tiny) whose declared root is present passes; any
# other status-less layer still fails closed; a listed name with a missing
# declared root fails too (a stale/mislabelled layer is not waved through).
OV="$T/ov"; rm -rf "$OV"; mkdir -p "$OV/opt/tiny"; echo x > "$OV/opt/tiny/f"
mksquashfs "$OV" "$T/tinyoverlay.squashfs" -noappend -quiet -processors 1 >/dev/null 2>&1
expect_rc "listed status-less overlay (declared root present) passes" 0 prov --squashfs "$T/tinyoverlay.squashfs"
NOV="$T/nov"; rm -rf "$NOV"; mkdir -p "$NOV/opt/other"; echo x > "$NOV/opt/other/f"
mksquashfs "$NOV" "$T/unlisted.squashfs" -noappend -quiet -processors 1 >/dev/null 2>&1
expect_rc "UNLISTED status-less layer FAILS closed" 1 prov --squashfs "$T/unlisted.squashfs"
WOV="$T/wov"; rm -rf "$WOV"; mkdir -p "$WOV/opt/elsewhere"; echo x > "$WOV/opt/elsewhere/f"
mkdir -p "$T/ovbad"; mksquashfs "$WOV" "$T/ovbad/tinyoverlay.squashfs" -noappend -quiet -processors 1 >/dev/null 2>&1
expect_rc "listed overlay with a MISSING declared root FAILS" 1 prov --squashfs "$T/ovbad/tinyoverlay.squashfs"
# schema: the reviewed overlay ledger must carry a non-empty source revision.
cp -a "$T/repo" "$T/repo-badov"
python3 - "$T/repo-badov/manifests/overlay-layers.tsv" <<'PY'
import sys
p = sys.argv[1]; out = []
for line in open(p):
    if line.startswith("#") or not line.strip():
        out.append(line); continue
    f = line.rstrip("\n").split("\t")
    if len(f) >= 5: f[3] = ""      # blank source_revision
    out.append("\t".join(f) + "\n")
open(p, "w").writelines(out)
PY
expect_rc "overlay ledger with EMPTY source_revision FAILS (strict schema)" 2 \
  python3 -I "$T/repo-badov/build/forky-provenance.py" --index-dir "$IDX" --squashfs "$T/tinyoverlay.squashfs"

echo "=== 4c. real initrd (magic sniff + concatenated newc + escapes) ==="
IRD="$T/ird"; rm -rf "$IRD"; mkdir -p "$IRD"
# POSITIVE fixtures are produced by GNU cpio (never a hand serializer): bare
# "initrd", gzip/xz/zstd, two concatenated archives, a raw-newc +
# compressed-tail mix, and a valid 070702 crc archive.  NEGATIVES mutate the
# GNU output (names/targets) or flip a data byte.
cat > "$T/mkinitrd.py" <<'PY'
import gzip, lzma, os, shutil, subprocess, sys
outdir, deb, ubu = sys.argv[1], sys.argv[2], sys.argv[3]
deb_b = open(deb, "rb").read(); ubu_b = open(ubu, "rb").read()
status = (b"Package: fonts-liberation\nStatus: install ok installed\n"
          b"Version: 1:2.1.5-3\nArchitecture: all\n"
          b"Maintainer: Debian Fonts Task Force <debian-fonts@lists.debian.org>\n\n")

def mkroot(name):
    d = os.path.join(outdir, "tree_" + name)
    shutil.rmtree(d, ignore_errors=True); os.makedirs(d); return d

def add(root, rel, data):
    p = os.path.join(root, rel); os.makedirs(os.path.dirname(p), exist_ok=True)
    with open(p, "wb") as f:
        f.write(data)

def names(root):
    out = []
    for dp, dns, fns in os.walk(root):
        for n in dns + fns:
            out.append(os.path.relpath(os.path.join(dp, n), root))
    return sorted(out)

def cpio(root, fmt):
    r = subprocess.run(["cpio", "-o", "-H", fmt], cwd=root,
                       input=("\n".join(names(root)) + "\n").encode(),
                       capture_output=True)
    if r.returncode != 0:
        sys.stderr.write(r.stderr.decode()); raise SystemExit(1)
    return r.stdout

r = mkroot("main"); add(r, "boot/fonts-liberation_1%3a2.1.5-3_all.deb", deb_b)
add(r, "var/lib/dpkg/status", status)
nc = cpio(r, "newc")
open(os.path.join(outdir, "initrd"), "wb").write(nc)          # bare, no suffix
open(os.path.join(outdir, "nc.gz"), "wb").write(gzip.compress(nc))
open(os.path.join(outdir, "nc.xz"), "wb").write(lzma.compress(nc))
open(os.path.join(outdir, "nc.raw"), "wb").write(nc)

r2 = mkroot("main2"); add(r2, "boot/x.deb", deb_b)
nc2 = cpio(r2, "newc")
open(os.path.join(outdir, "concat"), "wb").write(nc + nc2)     # two archives
open(os.path.join(outdir, "mixed"), "wb").write(nc + gzip.compress(nc2))

r3 = mkroot("crc"); add(r3, "boot/y.deb", deb_b)
crc = bytearray(cpio(r3, "crc"))
open(os.path.join(outdir, "crc"), "wb").write(bytes(crc))
at = bytes(crc).find(deb_b[:24])
if at < 0:
    at = max(i for i, b in enumerate(crc) if b) - 1
bad = bytearray(crc); bad[at] ^= 0xFF
open(os.path.join(outdir, "crc_bad"), "wb").write(bytes(bad))

r4 = mkroot("esc"); add(r4, "aaaaaa", b"x")
esc = cpio(r4, "newc")
open(os.path.join(outdir, "escape"), "wb").write(esc.replace(b"aaaaaa\x00", b"../xxx\x00", 1))
open(os.path.join(outdir, "abs"), "wb").write(esc.replace(b"aaaaaa\x00", b"/etc/x\x00", 1))

r5 = mkroot("sym"); os.symlink("aaaaaa", os.path.join(r5, "link"))
sy = cpio(r5, "newc")
# absolute symlink TARGET: legitimate (etc/mtab -> /proc/mounts); must be allowed
open(os.path.join(outdir, "symlink"), "wb").write(sy.replace(b"aaaaaa", b"/etc/p", 1))
# relative symlink target that resolves OUTSIDE the root: must fail
r5b = mkroot("symrel"); os.symlink("../../etc/passwd", os.path.join(r5b, "link"))
open(os.path.join(outdir, "symrel_escape"), "wb").write(cpio(r5b, "newc"))
# relative symlink target that stays INSIDE the root (usr/link -> ../lib/x): must pass
r5c = mkroot("symin"); os.makedirs(os.path.join(r5c, "usr"))
os.symlink("../lib/x", os.path.join(r5c, "usr", "link"))
open(os.path.join(outdir, "symrel_inside"), "wb").write(cpio(r5c, "newc"))

r6 = mkroot("ubu"); add(r6, "boot/ubuntu.deb", ubu_b)
open(os.path.join(outdir, "ubuntu"), "wb").write(cpio(r6, "newc"))
open(os.path.join(outdir, "unknown.bin"), "wb").write(b"\x00\x01\x02\x03NOTACPIO_MAGIC")
PY
python3 -I "$T/mkinitrd.py" "$IRD" "$T/debian-pool/fonts-liberation_1%3a2.1.5-3_all.deb" "$T/ubuntu-pool/fonts-liberation_1%3a2.1.5-3build1_all.deb"
zstd -q -f "$IRD/nc.raw" -o "$IRD/nc.zst"
cat > "$T/initrd_probe.py" <<'PY'
import importlib.util, os, sys
ver, idx, owned = sys.argv[1], sys.argv[2], sys.argv[3]
spec = importlib.util.spec_from_file_location("fp", ver)
fp = importlib.util.module_from_spec(spec); spec.loader.exec_module(fp)
class A:
    ubuntu_only = False; index_dir = idx; fetch_index = False; verify_mirror = None
ref = fp.Ref(A())
bad = 0
for c in sys.argv[4:]:
    name, want = c.split("="); want = int(want)
    fp.FAILS.clear()
    fp._scan_initrd(ref, os.path.join(owned, name), owned)
    got = 1 if fp.FAILS else 0
    print(("PASS " if got == want else "MISMATCH ") + f"{name} want={want} got={got}")
    if got != want:
        bad += 1
sys.exit(1 if bad else 0)
PY
expect_rc "initrd: concatenated newc/gz/xz/zst scanned; escapes/unknown/CRC/Ubuntu FAIL" 0 \
  python3 -I "$T/initrd_probe.py" "$T/repo/build/forky-provenance.py" "$IDX" "$IRD" \
  initrd=0 nc.gz=0 nc.xz=0 nc.zst=0 concat=0 mixed=0 crc=0 \
  escape=1 abs=1 symlink=0 symrel_escape=1 symrel_inside=0 unknown.bin=1 crc_bad=1 ubuntu=1
echo "$LAST" | grep >/dev/null MISMATCH && bad "initrd fixture mismatch" "$LAST" || ok "  initrd fixtures all matched expectation"
echo "$LAST" | grep >/dev/null 'symlink=0' && ok "  absolute symlink target allowed (bug b)" || true
echo "$LAST" | grep >/dev/null 'symrel_escape=1' && ok "  relative escaping symlink still FAILS (bug b)" || true
echo "$LAST" | grep >/dev/null 'abs=1' && ok "  absolute MEMBER path still FAILS (bug b)" || true


echo "=== 4c2. cpio trailer completeness + hard links (GNU-produced) ==="
cat > "$T/mkcpio_fixtures.py" <<'PY'
import json, os, shutil, subprocess, sys
outdir = sys.argv[1]
def mkroot(n):
    d = os.path.join(outdir, "t_" + n); shutil.rmtree(d, ignore_errors=True); os.makedirs(d); return d
def add(r, rel, data):
    p = os.path.join(r, rel); d = os.path.dirname(p)
    if d: os.makedirs(d, exist_ok=True)
    with open(p, "wb") as f: f.write(data)
def cpio(root, names):
    r = subprocess.run(["cpio", "-o", "--format=newc"], cwd=root,
                       input=("\n".join(names) + "\n").encode(), capture_output=True)
    if r.returncode != 0:
        sys.stderr.write(r.stderr.decode()); raise SystemExit(1)
    return r.stdout
def w(name, data):
    p = os.path.join(outdir, name)
    with open(p, "wb") as f: f.write(data)
    return p
cases = []
def case(name, data, fail, files=None, allow_tail=False):
    p = w(name, data)
    c = {"archive": p, "out": os.path.join(outdir, "o_" + name),
         "expect_fail": fail, "allow_tail": allow_tail}
    if files: c["files"] = files
    cases.append(c)
r = mkroot("hl"); add(r, "a", b"HL-CONTENT\n"); os.link(os.path.join(r, "a"), os.path.join(r, "b"))
hl = cpio(r, ["a", "b"])
case("hl", hl, False, {"a": "HL-CONTENT\n", "b": "HL-CONTENT\n"})
case("trunc_notrailer", hl[:hl.rfind(b"070701")], True)
case("trunc_mid", hl[:len(hl) // 2], True)
bad = bytearray(hl); bad[6:12] = b"ZZZZZZ"
case("bad_header", bytes(bad), True)
r2 = mkroot("main"); add(r2, "f.deb", b"X" * 64)
real = cpio(r2, ["f.deb"])
empty = real[real.rfind(b"070701"):]
case("concat_empty", empty + real, False, {"f.deb": "X" * 64})
r3 = mkroot("c1"); add(r3, "x", b"AAA"); os.link(os.path.join(r3, "x"), os.path.join(r3, "x2"))
c1 = cpio(r3, ["x", "x2"])
r4 = mkroot("c2"); add(r4, "y", b"BBB"); os.link(os.path.join(r4, "y"), os.path.join(r4, "y2"))
c2 = cpio(r4, ["y", "y2"])
ino = c1[6:14]
c2m = c2.replace(b"070701" + c2[6:14], b"070701" + ino).replace(b"070702" + c2[6:14], b"070702" + ino)
case("concat_inode_reuse", c1 + c2m, False, {"x": "AAA", "x2": "AAA", "y": "BBB", "y2": "BBB"})
# duplicate pathname WITHIN one archive is malformed and must FAIL
r6 = mkroot("dupwithin"); add(r6, "p", b"DUPDATA")
case("dup_within", cpio(r6, ["p", "p"]), True)
# the SAME pathname in two CONCATENATED archives is normal initramfs override
# semantics: allowed, and both copies are still scanned (a later archive must
# not be able to hide an earlier file)
r7 = mkroot("dupacross"); add(r7, "g.deb", b"G" * 48)
g1 = cpio(r7, ["g.deb"])
case("dup_across", g1 + g1, False, {"g.deb": "G" * 48})
json.dump(cases, open(os.path.join(outdir, "cases.json"), "w"))
PY
python3 -I "$T/mkcpio_fixtures.py" "$T/cpio"
cat > "$T/cpio_check.py" <<'PY'
import importlib.util, json, os, sys
ver, jsonpath = sys.argv[1], sys.argv[2]
spec = importlib.util.spec_from_file_location("fp", ver)
fp = importlib.util.module_from_spec(spec); spec.loader.exec_module(fp)
bad = 0
for c in json.load(open(jsonpath)):
    fp.FAILS.clear()
    out = c["out"]; os.makedirs(out, exist_ok=True)
    fp._extract_newc(open(c["archive"], "rb").read(), out, c["archive"],
                     allow_tail=c.get("allow_tail", False))
    got = 1 if fp.FAILS else 0
    ok = got == int(c["expect_fail"])
    if not got and "files" in c:
        for rel, want in c["files"].items():
            p = os.path.join(out, rel)
            if not os.path.isfile(p) or open(p, "rb").read() != want.encode():
                ok = False
                print("content mismatch " + rel + " in " + os.path.basename(c["archive"]))
    print(("PASS " if ok else "FAIL ") + os.path.basename(c["archive"]) +
          " expect_fail=" + str(c["expect_fail"]) + " got=" + str(got))
    if not ok: bad += 1
sys.exit(1 if bad else 0)
PY
expect_rc "cpio trailer/hardlink/inode-reuse fixtures" 0 \
  python3 -I "$T/cpio_check.py" "$T/repo/build/forky-provenance.py" "$T/cpio/cases.json"
expect_rc "compressed-tail staging ignores unusable TMPDIR (owned scratch)" 0 \
  env TMPDIR=/nonexistent-ncz-tmp python3 -I "$T/initrd_probe.py" "$T/repo/build/forky-provenance.py" "$IDX" "$IRD" mixed=0

echo "=== 4c3. rootfs tar.zst: absolute symlinks OK, traversal/abs-member/hardlink FAIL (bug b) ==="
TARD="$T/tardir"; rm -rf "$TARD"; mkdir -p "$TARD"
cat > "$T/mktar.py" <<'PY'
import os, subprocess, sys, shutil
out = os.path.abspath(sys.argv[1])
def mk(n):
    d = os.path.join(out, "r_" + n); shutil.rmtree(d, ignore_errors=True)
    os.makedirs(d); return d
def w(r, rel, data):
    p = os.path.join(r, rel); os.makedirs(os.path.dirname(p), exist_ok=True)
    with open(p, "w") as f: f.write(data)
def gtar(root, args, outname, transform=None):
    a = ["tar", "-cf", os.path.join(out, outname + ".tar")]
    if transform: a += ["-P", "--transform", transform]
    a += args
    subprocess.run(a, cwd=root, check=True, capture_output=True)
# POSITIVE: a real rootfs with legitimate absolute symlinks (var/run -> /run,
# var/lock -> /run/lock).  GNU tar output, never hand-serialized.
r = mk("good")
os.makedirs(r + "/var/lib/dpkg", exist_ok=True)
w(r, "var/lib/dpkg/status", "Package: x\n")
os.symlink("/run", r + "/var/run")
os.symlink("/run/lock", r + "/var/lock")
gtar(r, ["var"], "good")
# NEGATIVE: absolute MEMBER path (real GNU tar --transform; -P keeps the slash)
r2 = mk("abs"); w(r2, "etc/x", "y")
gtar(r2, ["etc/x"], "abs", "s|^etc/x$|/etc/x|")
# NEGATIVE: '..' MEMBER traversal
r3 = mk("dd"); w(r3, "etc/x", "y")
gtar(r3, ["etc/x"], "dd", "s|^etc/x$|../x|")
# NEGATIVE: relative symlink TARGET that escapes the root
r4 = mk("symesc"); os.makedirs(r4 + "/usr")
os.symlink("../../etc/passwd", r4 + "/usr/link")
gtar(r4, ["usr"], "symesc")
# NEGATIVE: write-through escape (symlink then a member under it)
wt = os.path.join(out, "wt-target"); os.makedirs(wt, exist_ok=True)
w(wt, "evil", "pwn")
r5 = mk("wt"); os.makedirs(r5 + "/sub"); os.symlink(wt, r5 + "/sub/link")
gtar(r5, ["sub/link", "sub/link/evil"], "wt")
PY
python3 -I "$T/mktar.py" "$TARD"
for t in "$TARD"/*.tar; do zstd -q -f -o "$t.zst" "$t"; done
cat > "$T/tar_probe.py" <<'PY'
import importlib.util, os, shutil, sys
ver, d = sys.argv[1], sys.argv[2]
spec = importlib.util.spec_from_file_location("fp", ver)
fp = importlib.util.module_from_spec(spec); spec.loader.exec_module(fp)
bad = 0
for case in sys.argv[3:]:
    name, want = case.split("="); want = int(want)
    fp.FAILS.clear()
    out = os.path.join(d, "o_" + name); shutil.rmtree(out, ignore_errors=True)
    os.makedirs(out)
    fp.safe_extract_zst(os.path.join(d, name + ".tar.zst"), out, name)
    got = 1 if fp.FAILS else 0
    print(("PASS " if got == want else "MISMATCH ") + f"{name} want={want} got={got}")
    if got != want: bad += 1
sys.exit(1 if bad else 0)
PY
expect_rc "rootfs tar.zst: abs symlink OK; abs-member/..-member/rel-escape/write-through FAIL" 0 \
  python3 -I "$T/tar_probe.py" "$T/repo/build/forky-provenance.py" "$TARD" \
  good=0 abs=1 dd=1 symesc=1 wt=1
echo "$LAST" | grep >/dev/null MISMATCH && bad "tar fixture mismatch" "$LAST" || ok "  tar fixtures all matched expectation"

echo "=== 4d. real subset offline mirror (build-forky-mirror style) ==="
MDIR="$T/candmir"; rm -rf "$MDIR"; mkdir -p "$MDIR/dists/forky/main/binary-amd64" "$MDIR/pool/main/f/fonts-liberation"
DEBREL="pool/main/f/fonts-liberation/fonts-liberation_1%3a2.1.5-3_all.deb"
cp "$T/debian-pool/fonts-liberation_1%3a2.1.5-3_all.deb" "$MDIR/$DEBREL"
printf 'Package: fonts-liberation\nVersion: 1:2.1.5-3\nArchitecture: all\nMaintainer: %s\nFilename: %s\nSize: %s\nSHA256: %s\n\n' \
  "$DEB_MAINT" "$DEBREL" "$DEBSIZE" "$DEBSHA" > "$MDIR/dists/forky/main/binary-amd64/Packages"
printf 'Origin: NCZ-OS\nLabel: NCZ-OS-forky\nSuite: forky\nCodename: forky\nArchitectures: amd64\nComponents: main\n' > "$MDIR/dists/forky/Release"
expect_rc "self-signed subset mirror authorized by the verified upstream index passes" 0 "${PROV[@]}" --verify-mirror "$MDIR"
BADM="$T/badmir"; cp -a "$MDIR" "$BADM"; printf 'x' >> "$BADM/$DEBREL"
expect_rc "subset mirror with a tampered pool deb FAILS" 1 "${PROV[@]}" --verify-mirror "$BADM"
ORPH="$T/orphmir"; cp -a "$MDIR" "$ORPH"; cp "$T/unknown/mystery_1.0_all.deb" "$ORPH/pool/orphan.deb"
expect_rc "subset mirror with an orphan pool deb FAILS" 1 "${PROV[@]}" --verify-mirror "$ORPH"
UNA="$T/unamir"; cp -a "$MDIR" "$UNA"; cp "$T/unknown/mystery_1.0_all.deb" "$UNA/$DEBREL.mystery"
printf 'Package: mystery\nVersion: 1.0\nArchitecture: all\nMaintainer: %s\nFilename: %s.mystery\nSize: %s\nSHA256: %s\n\n' \
  "Someone <s@example.invalid>" "$DEBREL" "$(wc -c < "$UNA/$DEBREL.mystery")" "$(sha "$UNA/$DEBREL.mystery")" >> "$UNA/dists/forky/main/binary-amd64/Packages"
expect_rc "subset mirror with an unauthorized package FAILS" 1 "${PROV[@]}" --verify-mirror "$UNA"

echo "=== 4e. real GPT image: offline /cdrom + flat media binding, debugfs/FAT/initrd ==="
PATH="$PATH:/usr/sbin:/sbin"   # sfdisk, mkfs.* and debugfs; not on a plain user PATH
missing_img_tool=0
for t in sfdisk mkfs.ext4 debugfs mkfs.vfat mdir mcopy mmd mksquashfs tar zstd dd truncate; do
    command -v "$t" >/dev/null 2>&1 || { echo "  FAIL  required image-fixture tool missing: $t"; missing_img_tool=1; }
done
if [ "$missing_img_tool" != 0 ]; then
    FAIL=$((FAIL+1))
else
    mkimg() {  # DIR OUTIMG
        dd if=/dev/zero of="$T/data.ext4" bs=1M count=150 status=none
        mkfs.ext4 -q -F -d "$1" "$T/data.ext4" >/dev/null 2>&1
        dd if=/dev/zero of="$T/esp.vfat" bs=1M count=8 status=none
        mkfs.vfat "$T/esp.vfat" >/dev/null 2>&1
        mmd -i "$T/esp.vfat" ::/ncz ::/ncz/ssh-udebs ::/boot >/dev/null 2>&1
        mcopy -i "$T/esp.vfat" "$T/debian-pool/fonts-liberation_1%3a2.1.5-3_all.deb" "::/ncz/ssh-udebs/" >/dev/null 2>&1
        mcopy -i "$T/esp.vfat" "$IRD/nc.gz" "::/boot/initrd.gz" >/dev/null 2>&1
        dd if=/dev/zero of="$2" bs=1M count=190 status=none
        sfdisk "$2" >/dev/null 2>&1 <<'SFD'
label: gpt
start=4096, size=16384, type=C12A7328-F81F-11D2-BA4B-00A0C93EC93B
start=20480, size=300000, type=0FC63DAF-8483-4772-8E79-3D69D8477DE4
SFD
        dd if="$T/esp.vfat" of="$2" bs=512 seek=4096 conv=notrunc status=none
        dd if="$T/data.ext4" of="$2" bs=512 seek=20480 conv=notrunc status=none
    }
    # one squashfs layer + rescue/mgmt rootfs tarballs, all with real apt config
    mk_layer() {  # DIR
        mkdir -p "$1/var/lib/dpkg" "$1/etc/apt/preferences.d"
        printf 'ID=debian\nID_LIKE=debian\nVERSION_CODENAME=forky\n' > "$1/etc/os-release"
        printf 'Package: fonts-liberation\nStatus: install ok installed\nVersion: 1:2.1.5-3\nArchitecture: all\nMaintainer: %s\n\n' "$DEB_MAINT" > "$1/var/lib/dpkg/status"
        printf 'deb file:///cdrom forky main\ndeb [trusted=yes] file:///cdrom/ncz-payload/apt-repo /\n' > "$1/etc/apt/sources.list"
        [ -n "${NCZ_TEST_EXTRA_SOURCES:-}" ] && printf '%s\n' "$NCZ_TEST_EXTRA_SOURCES" >> "$1/etc/apt/sources.list"
    }
    build_root() {  # DIR
        rm -rf "$1"
        mkdir -p "$1/dists/forky/main/binary-amd64" "$1/pool/main/f/fonts-liberation" \
                 "$1/pool/main/libt/libtss2-rc0t64" "$1/ncz-payload/assets/cix-debs" \
                 "$1/ncz-payload/apt-repo"
        # /cdrom offline index: the snapshot records plus a reviewed NCZ deb, so
        # the pool-binding path exercises the NCZ-ledger authorization (a bug in
        # which regressed the /cdrom binding for every NCZ pool deb).
        xz -dc "$IDX/dists/forky/main/binary-amd64/Packages.xz" > "$1/dists/forky/main/binary-amd64/Packages"
        printf 'Package: ncz-widget\nVersion: 1.0\nArchitecture: all\nFilename: pool/main/n/ncz-widget/ncz-widget_1.0_all.deb\nSize: %s\nSHA256: %s\n\n' \
          "$(wc -c < "$T/ncz-pool/ncz-widget_1.0_all.deb")" "$(sha "$T/ncz-pool/ncz-widget_1.0_all.deb")" \
          >> "$1/dists/forky/main/binary-amd64/Packages"
        local k n v
        mkdir -p "$1/pool/main/l/linux-test"
        for k in "$T"/kimg/*.deb; do
          [ -f "$k" ] || continue
          n="$(basename "$k")"; v="${n#*_}"; v="${v%_amd64.deb}"
          cp "$k" "$1/pool/main/l/linux-test/"
          printf 'Package: %s\nVersion: %s\nArchitecture: amd64\nFilename: pool/main/l/linux-test/%s\nSize: %s\nSHA256: %s\n\n' \
            "${n%%_*}" "$v" "$n" "$(wc -c < "$k")" "$(sha "$k")" >> "$1/dists/forky/main/binary-amd64/Packages"
        done
        xz -f "$1/dists/forky/main/binary-amd64/Packages"
        mkdir -p "$1/pool/main/n/ncz-widget"
        cp "$T/ncz-pool/ncz-widget_1.0_all.deb" "$1/pool/main/n/ncz-widget/"
        cp "$T/debian-pool/fonts-liberation_1%3a2.1.5-3_all.deb" "$1/pool/main/f/fonts-liberation/"
        cp "$T/tpm-pool/libtss2-rc0t64_4.1.3-7_amd64.deb" "$1/pool/main/libt/libtss2-rc0t64/"
        cp "$T/debian-pool/fonts-liberation_1%3a2.1.5-3_all.deb" "$1/ncz-payload/apt-repo/fonts-liberation_1%3a2.1.5-3_all.deb"
        printf 'Package: fonts-liberation\nVersion: 1:2.1.5-3\nArchitecture: all\nFilename: fonts-liberation_1%%3a2.1.5-3_all.deb\nSize: %s\nSHA256: %s\n\n' \
          "$DEBSIZE" "$DEBSHA" > "$1/ncz-payload/apt-repo/Packages"
        rm -rf "$T/ilayer"; mk_layer "$T/ilayer"
        mksquashfs "$T/ilayer" "$1/ncz-payload/base.squashfs" -noappend -quiet -processors 1 >/dev/null 2>&1
        for r in rescue mgmt; do
            rm -rf "$T/irf-$r"; mk_layer "$T/irf-$r"
            # real rootfs layout: legitimate absolute symlinks must not be
            # treated as escapes (gate bug (b)); the tarball must still extract.
            mkdir -p "$T/irf-$r/var"
            ln -sf /run/lock "$T/irf-$r/var/lock"
            ln -sf /run "$T/irf-$r/var/run"
            tar -C "$T/irf-$r" -cf - . | zstd -q -o "$1/ncz-payload/$r-rootfs.tar.zst"
        done
    }
    mkdir -p "$T/imgwork"

    cat > "$T/source_ok_probe.py" <<'PY'
import importlib.util, sys, types
spec = importlib.util.spec_from_file_location("fp", sys.argv[1])
fp = importlib.util.module_from_spec(spec); spec.loader.exec_module(fp)
def row(path, suite):
    return {"kind": "offline", "scheme": "file", "host": "-", "path": path,
            "suite": suite, "approved": "yes", "vendor": "NCZ-OS", "note": "t", "line": 1}
r = types.SimpleNamespace(sources=[row("/cdrom", "forky"),
                                   row("/cdrom/ncz-payload/apt-repo", "/")],
                          bound_offline={"/cdrom", "/cdrom/ncz-payload/apt-repo"})
cases = [("file:///cdrom", "forky", None), ("file:///cdrom/", "forky", None),
         ("file:///cdrom/ncz-payload/apt-repo", "/", None),
         ("file:///cdrom/unscanned-repo", "forky", "fail"),
         ("file:///cdrom/../etc", "forky", "fail"),
         ("file://otherhost/cdrom", "forky", "fail"),
         ("file:///data/pool", "forky", "fail")]
bad = 0
for uri, suite, want in cases:
    got = fp.source_ok(r, uri, suite)
    ok = (got is None) if want is None else (got is not None)
    print(("PASS " if ok else "FAIL ") + uri + " => " + str(got))
    if not ok: bad += 1
sys.exit(1 if bad else 0)
PY
    expect_rc "source_ok exact-path binding (parent never authorizes a child)" 0 \
      python3 -I "$T/source_ok_probe.py" "$T/repo/build/forky-provenance.py"

    # a finished image must carry both reviewed kernel lines (KERNEL-LINES)
    mkdir -p "$T/kimg" "$T/repo/assets/kernel"
    for a in amd64 arm64; do printf 'PKG_stable_%s=1.0\nPKG_next_%s=2.0\n' "$a" "$a"; done \
      > "$T/repo/assets/kernel/KERNEL-LINES"
    for v in 1.0 2.0; do
      n="linux-image-test$v"; f="$T/kimg/${n}_${v}_amd64.deb"
      mkdeb "$f" "$n" "$v" amd64 'Jason Perlow <jperlow@gmail.com>'
      printf '%s\t%s\tamd64\t%s\tbuild/build-kernel-debs.sh\ttest revision 1\ttest NCZ kernel\n' \
        "$n" "$v" "$(sha "$f")" >> "$T/repo/manifests/ncz-packages.tsv"
    done
    build_root "$T/imgroot"; mkimg "$T/imgroot" "$T/tiny.img"
    # an image scan takes the target architecture from the image receipt
    IMG_RECEIPT='{"arch":"amd64","ncz_timestamped_debs":[]}'
    printf '%s' "$IMG_RECEIPT" > "$T/tiny.img.receipt.json"
    expect_rc "real GPT image with authorized file:///cdrom + flat media passes --image" 0 \
      "${PROV[@]}" --image "$T/tiny.img" --work "$T/imgwork"
    echo "$LAST" | grep >/dev/null "packages checked" && ok "  image scan reported counts" || bad "no image scan summary" "$LAST"

    # the image receipt (ncz_timestamped_debs) is read and validated fail-closed
    printf '{"ncz_timestamped_debs":[{"name":"x","version":"1","arch":"all","sha256":"NOTHEX"}]}' \
      > "$T/tiny.img.receipt.json"
    expect_rc "malformed receipt timestamped entry FAILS the image scan" 1 \
      "${PROV[@]}" --image "$T/tiny.img" --work "$T/imgwork"
    rm -f "$T/tiny.img.receipt.json"
    expect_rc "image without a receipt FAILS closed (no architecture)" 1 \
      "${PROV[@]}" --image "$T/tiny.img" --work "$T/imgwork"
    echo "$LAST" | grep >/dev/null 'missing image architecture' && ok "  reason: no architecture" || bad "wrong reason" "$LAST"
    printf '%s' "$IMG_RECEIPT" > "$T/tiny.img.receipt.json"

    # negative: tampered pool deb -> /cdrom not authorized -> file:///cdrom fails
    cp -a "$T/imgroot" "$T/imgbad"; printf 'x' >> "$T/imgbad/pool/main/f/fonts-liberation/fonts-liberation_1%3a2.1.5-3_all.deb"
    mkimg "$T/imgbad" "$T/badpool.img"
    expect_rc "tampered pool deb => file:///cdrom fails closed" 1 "${PROV[@]}" --image "$T/badpool.img" --work "$T/imgwork"

    # negative: partial pool (record references a missing deb)
    cp -a "$T/imgroot" "$T/imgpart"; rm -f "$T/imgpart/pool/main/libt/libtss2-rc0t64/libtss2-rc0t64_4.1.3-7_amd64.deb"
    mkimg "$T/imgpart" "$T/partpool.img"
    expect_rc "partial pool => file:///cdrom fails closed" 1 "${PROV[@]}" --image "$T/partpool.img" --work "$T/imgwork"

    # negative: foreign package in the pool (not in the verified index/ledgers)
    cp -a "$T/imgroot" "$T/imgfor"; cp "$T/unknown/mystery_1.0_all.deb" "$T/imgfor/pool/mystery_1.0_all.deb"
    printf 'Package: mystery\nVersion: 1.0\nArchitecture: all\nFilename: mystery_1.0_all.deb\nSize: %s\nSHA256: %s\n\n' \
      "$(wc -c < "$T/imgfor/pool/mystery_1.0_all.deb")" "$(sha "$T/imgfor/pool/mystery_1.0_all.deb")" \
      >> "$T/imgfor/dists/forky/main/binary-amd64/Packages"
    mkimg "$T/imgfor" "$T/forpool.img"
    expect_rc "foreign/orphan pool package => file:///cdrom fails closed" 1 "${PROV[@]}" --image "$T/forpool.img" --work "$T/imgwork"

    # negative: flat media source referenced but the apt-repo is absent
    cp -a "$T/imgroot" "$T/imgflat"; rm -rf "$T/imgflat/ncz-payload/apt-repo"
    mkimg "$T/imgflat" "$T/noflat.img"
    expect_rc "missing flat apt-repo => its file: source fails closed" 1 "${PROV[@]}" --image "$T/noflat.img" --work "$T/imgwork"

    # negative: a bound parent (/cdrom) must not authorize an unscanned child
    # root (/cdrom/unscanned-repo) even if such a directory exists.
    NCZ_TEST_EXTRA_SOURCES='deb file:///cdrom/unscanned-repo forky main' build_root "$T/imgunscanned"
    mkdir -p "$T/imgunscanned/unscanned-repo"
    cp "$T/unknown/mystery_1.0_all.deb" "$T/imgunscanned/unscanned-repo/"
    mkimg "$T/imgunscanned" "$T/unscanned.img"
    expect_rc "unscanned /cdrom child source FAILS closed (exact-path binding)" 1 \
      "${PROV[@]}" --image "$T/unscanned.img" --work "$T/imgwork"
    echo "$LAST" | grep >/dev/null 'unknown offline source root' && ok "  reason: unknown offline root" || bad "wrong reason" "$LAST"

    # leak test: binding must be restored per image, so the SAME ref scanning a
    # standalone rootfs with file:///cdrom afterwards must still fail.
    mk_layer "$T/leakrootfs"
    cat > "$T/leak_probe.py" <<'PY'
import importlib.util, os, sys
ver, idx, img, work, rootfs = sys.argv[1:6]
spec = importlib.util.spec_from_file_location("fp", ver)
fp = importlib.util.module_from_spec(spec); spec.loader.exec_module(fp)
class A:
    ubuntu_only = False; index_dir = idx; fetch_index = False; verify_mirror = None
ref = fp.Ref(A())
fp.scan_image(ref, img, work)          # binds /cdrom, then restores in finally
if fp.FAILS:
    print("image unexpectedly failed"); sys.exit(3)
fp.FAILS.clear()
fp.scan_rootfs(ref, rootfs, "leak-rootfs")   # must NOT inherit the binding
sys.exit(1 if fp.FAILS else 2)
PY
    expect_rc "offline binding does not leak from one image to a later rootfs scan" 1 \
      python3 -I "$T/leak_probe.py" "$T/repo/build/forky-provenance.py" "$IDX" "$T/tiny.img" "$T/imgwork" "$T/leakrootfs"

    # negative: truncated image
    head -c 14000000 "$T/tiny.img" > "$T/trunc.img"
    expect_rc "truncated image FAILS closed" 1 "${PROV[@]}" --image "$T/trunc.img" --work "$T/imgwork"
fi

echo "=== 5. SRC scan: Ubuntu archives / defaults in the build sources ==="
mkdir -p "$T/srcrepo/build" "$T/srcrepo/post-install/lib" "$T/srcrepo/manifests"
cp "$ROOT/build/forky-provenance.py" "$ROOT/build/check-no-ubuntu.sh" "$T/srcrepo/build/"
cp "$ROOT/post-install/lib/apt-separation.sh" "$T/srcrepo/post-install/lib/"; cp "$ROOT/release.conf" "$T/srcrepo/"
cp -a "$ROOT/manifests" "$T/srcrepo/"
echo '# ports.ubuntu.com is mentioned only in this comment' > "$T/srcrepo/build/ok.sh"
export NCZ_NO_UBUNTU_ROOT="$T/srcrepo"
expect_rc "comment-only mention passes" 0 bash "$T/srcrepo/build/check-no-ubuntu.sh" --debs "$T/debian-pool"
echo 'MIRROR="${5:-http://ports.ubuntu.com/ubuntu-ports}"' > "$T/srcrepo/build/bad.sh"
expect_rc "Ubuntu ports mirror default FAILS" 1 bash "$T/srcrepo/build/check-no-ubuntu.sh" --debs "$T/debian-pool"
echo "$LAST" | grep >/dev/null 'bad.sh' && ok "  finding names the file" || bad "file not named" "$LAST"
echo 'SUITE="${3:-resolute}"' > "$T/srcrepo/build/bad.sh"
expect_rc "'resolute' default suite FAILS" 1 bash "$T/srcrepo/build/check-no-ubuntu.sh" --debs "$T/debian-pool"
printf 'FROM ubuntu:26.04\n' > "$T/srcrepo/build/bad.sh"
expect_rc "ubuntu base container FAILS" 1 bash "$T/srcrepo/build/check-no-ubuntu.sh" --debs "$T/debian-pool"
rm -f "$T/srcrepo/build/bad.sh"; unset NCZ_NO_UBUNTU_ROOT

echo "=== 6. the real tree ==="
expect_rc "check-no-ubuntu.sh on this repo passes" 0 bash "$NOUB"
# The released pin is read from release.conf at test time with a parser
# independent of ncz_pin_snapshot (never a literal: build/test-no-pin-literals.sh),
# so a re-pin needs no edit here.
REL_PIN="$(sed -n 's/^NCZ_BASE_MIRROR_SNAPSHOT="\{0,1\}\([^"]*\)"\{0,1\}$/\1/p' "$ROOT/release.conf")"
expect_rc "builders refuse non-Debian/unpinned mirrors" 0 bash -c '
  . "$1/build/lib/mirror-apt-opts.sh"; pin="$2"
  [ -n "$pin" ] && [ "$pin" != 20200101T000000Z ] &&
  ! ncz_require_debian_forky forky https://deb.debian.org/debian Debian 2>/dev/null &&
  ! ncz_require_debian_forky forky /nonexistent-local-mirror Debian 2>/dev/null &&
  ncz_require_debian_forky forky "https://snapshot.debian.org/archive/debian/$pin" Debian &&
  ! ncz_require_debian_forky resolute http://ports.ubuntu.com/ubuntu-ports Ubuntu 2>/dev/null &&
  ! ncz_require_debian_forky forky http://ports.ubuntu.com/ubuntu-ports Debian 2>/dev/null &&
  ! ncz_require_debian_forky forky https://snapshot.debian.org/archive/debian/20200101T000000Z Debian 2>/dev/null' _ "$ROOT" "$REL_PIN"
expect_rc "ncz_pin_snapshot parses the released pin exactly (well formed, = both base.pin rows)" 0 bash -c '
  . "$1/build/lib/mirror-apt-opts.sh"; pin="$2"
  printf "%s\n" "$pin" | grep -Ex "[0-9]{8}T[0-9]{6}Z" >/dev/null &&
  [ "$(ncz_pin_snapshot "$1")" = "$pin" ] &&
  [ "$(awk -F"\t" "\$1==\"amd64\"{print \$4}" "$1/manifests/base.pin")" = "$pin" ] &&
  [ "$(awk -F"\t" "\$1==\"arm64\"{print \$4}" "$1/manifests/base.pin")" = "$pin" ]' _ "$ROOT" "$REL_PIN"
mkdir -p "$T/badconf"
printf 'NCZ_BASE_MIRROR_SNAPSHOT="20260101T000000Zjunk"\n' > "$T/badconf/release.conf"
expect_rc "ncz_pin_snapshot rejects a malformed/oversized pin" 0 bash -c '
  . "'"$ROOT"'/build/lib/mirror-apt-opts.sh"; ! ncz_pin_snapshot "'"$T"'/badconf"'
printf 'NCZ_BASE_MIRROR_SNAPSHOT="20260101T000000Z"\nNCZ_BASE_MIRROR_SNAPSHOT="20200101T000000Z"\n' > "$T/badconf/release.conf"
expect_rc "ncz_pin_snapshot rejects a duplicate assignment" 0 bash -c '
  . "'"$ROOT"'/build/lib/mirror-apt-opts.sh"; ! ncz_pin_snapshot "'"$T"'/badconf"'
expect_rc "build-mgmt-rootfs.sh calls ncz_require_debian_forky" 0 grep  ncz_require_debian_forky "$ROOT/build/build-mgmt-rootfs.sh" >/dev/null
expect_rc "build-rescue-rootfs.sh calls ncz_require_debian_forky" 0 grep  ncz_require_debian_forky "$ROOT/build/build-rescue-rootfs.sh" >/dev/null
expect_rc "build-baked-rootfs.sh calls ncz_require_debian_forky" 0 grep  ncz_require_debian_forky "$ROOT/build/build-baked-rootfs.sh" >/dev/null
expect_rc "trust metadata pin matches release.conf" 0 bash -c '
  [ "$(sed -n "s/^snapshot\t//p" "'"$ROOT"'/manifests/forky-snapshot.tsv")" = "$(sed -n "s/^NCZ_BASE_MIRROR_SNAPSHOT=\"\{0,1\}\([0-9TZ]*\)\"\{0,1\}.*/\1/p" "'"$ROOT"'/release.conf")" ]'
# build/testdata/forky-snapshot/InRelease is the pinned snapshot's real signed
# InRelease, bound to the pin through manifests/forky-snapshot.tsv.  On a re-pin
# it is regenerated by build/refresh-forky-inrelease-fixture.sh, never edited
# here (that generator's own assertions: build/test-forky-inrelease-fixture.sh).
expect_rc "production keyring verifies the real pinned InRelease" 0 \
  gpgv --status-fd 1 --keyring "$ROOT/manifests/keys/debian-archive-keyring.gpg" "$ROOT/build/testdata/forky-snapshot/InRelease"
echo "$LAST" | grep >/dev/null 'VALIDSIG' && ok "  gpgv emitted machine-readable VALIDSIG" || bad "no VALIDSIG" "$LAST"
expect_rc "pinned InRelease sha256+size match trust metadata" 0 bash -c '
  f="'"$ROOT"'/build/testdata/forky-snapshot/InRelease"
  [ "$(sha256sum "$f" | cut -d" " -f1)" = "$(sed -n "s/^inrelease_sha256\t//p" "'"$ROOT"'/manifests/forky-snapshot.tsv")" ] &&
  [ "$(wc -c < "$f")" = "$(sed -n "s/^inrelease_size\t//p" "'"$ROOT"'/manifests/forky-snapshot.tsv")" ]'
expect_rc "--ubuntu-only refuses --image (shipping scan cannot downgrade)" 2 "${PROV[@]}" --ubuntu-only --image "$T/x.img" --work "$T"
expect_rc "--ubuntu-only refuses --verify-mirror" 2 "${PROV[@]}" --ubuntu-only --verify-mirror "$T/m"

echo "=== 9. Magnetar server media (--variant server) ==="
expect_rc "--variant server without --image is a usage error" 2 "${PROV[@]}" --variant server --debs "$T/debian-pool"
expect_rc "--server-payload without --variant server is a usage error" 2 "${PROV[@]}" --image "$T/x.img" --work "$T" --server-payload "$T"
mkdir -p "$T/srv/work" "$T/srv/payload"
printf 'not really an image\n' > "$T/srv/medium.img"
expect_rc "server receipt / pins / manifest / payload sha checks" 0 python3 -I - "$T/repo/build/forky-provenance.py" "$T/srv" <<'PY'
import hashlib, importlib.util, json, os, sys
spec = importlib.util.spec_from_file_location("fp", sys.argv[1]); fp = importlib.util.module_from_spec(spec)
spec.loader.exec_module(fp)
d = sys.argv[2]; img = os.path.join(d, "medium.img"); pay = os.path.join(d, "payload")
open(os.path.join(pay, "base.squashfs"), "wb").write(b"base-bytes")
open(os.path.join(pay, "ncz-assets-amd64.tar.gz"), "wb").write(b"bundle-bytes")
open(os.path.join(pay, "ncz-pool-amd64.tar.gz"), "wb").write(b"pool-bytes")
sha = lambda p: hashlib.sha256(open(p, "rb").read()).hexdigest()
pins = {"payload_name": "base.squashfs", "payload_url": "http://10.0.2.2/base.squashfs",
        "payload_sha256": sha(os.path.join(pay, "base.squashfs")),
        "assets_name": "ncz-assets-amd64.tar.gz", "assets_url": "http://10.0.2.2/ncz-assets-amd64.tar.gz",
        "assets_sha256": sha(os.path.join(pay, "ncz-assets-amd64.tar.gz")),
        "pool_name": "ncz-pool-amd64.tar.gz", "pool_url": "http://10.0.2.2/ncz-pool-amd64.tar.gz",
        "pool_sha256": sha(os.path.join(pay, "ncz-pool-amd64.tar.gz"))}
def receipt(variant, of=pins):
    # Real receipt shapes (write-usb-image.py): a server receipt records only
    # variant=server with the server pins (payload/assets/pool). An online
    # DESKTOP receipt records variant=desktop, ncz_payload.desktop_payload=online
    # and the desktop-layer pins (payload/desktop/manifest -- never the server
    # asset/pool pins). A desktop receipt that lacks the flag is a self-
    # contained medium.
    rec = {"variant": variant, "ncz_payload": {"online_fetch": dict(of)}}
    if variant == "desktop":
        rec["ncz_payload"]["desktop_payload"] = "online"
        rec["ncz_payload"]["online_fetch"].update({
            "desktop_name": "desktop.squashfs",
            "desktop_url": "http://10.0.2.2/desktop.squashfs",
            "desktop_sha256": "d" * 64,
            "manifest_name": "desktop.overlay-manifest",
            "manifest_url": "http://10.0.2.2/desktop.overlay-manifest",
            "manifest_sha256": "e" * 64})
    json.dump(rec, open(img + ".receipt.json", "w"))
def fails(fn):
    # The fake fixture image is not a real GPT disk, so scan_image reaches the
    # scratch scan and sfdisk raises CalledProcessError.  Restrict the guard to
    # Exception (never BaseException / KeyboardInterrupt / SystemExit) and
    # record the error in the standard (category, identifier, message) failure
    # tuple so the result is consistent and traceable.
    before = len(fp.FAILS)
    try:
        fn()
    except Exception as e:
        fp.FAILS.append(("image", img, f"scan_image raised {type(e).__name__}: {e}"))
    return fp.FAILS[before:]
class Ref:  # scan_image only touches these before the variant checks return
    bound_offline = set(); receipt_ts = {}; seen_kernel = set()
bad = []
# every pin is required
for k in pins:
    of = dict(pins); del of[k]
    if fp.server_pins(img, {"variant": "server", "ncz_payload": {"online_fetch": of}}) is not None:
        bad.append(f"missing pin {k} accepted")
if fp.server_pins(img, {"ncz_payload": {"online_fetch": dict(pins, payload_sha256="x")}}) is not None:
    bad.append("non-sha256 pin accepted")
if fp.server_pins(img, {"ncz_payload": {"online_fetch": dict(pins, assets_name="../x")}}) is not None:
    bad.append("path-like pin name accepted")
if fp.server_pins(img, {"ncz_payload": {"online_fetch": pins}}) != pins:
    bad.append("complete pins rejected")
# the medium's manifest must pin exactly what the receipt pins
mf = os.path.join(d, "manifest")
open(mf, "w").write(f"base.squashfs\t{pins['payload_url']}\t{pins['payload_sha256']}\tfile\n"
                    f"ncz-assets-amd64.tar.gz\t{pins['assets_url']}\t{pins['assets_sha256']}\tuntar\n"
                    f"ncz-pool-amd64.tar.gz\t{pins['pool_url']}\t{pins['pool_sha256']}\tuntar\n")
if fails(lambda: fp.check_server_manifest(img, mf, pins)):
    bad.append("matching manifest failed")
if not fails(lambda: fp.check_server_manifest(img, mf, dict(pins, payload_sha256="0" * 64))):
    bad.append("manifest/receipt mismatch passed")
if not fails(lambda: fp.check_server_manifest(img, mf + ".absent", pins)):
    bad.append("missing manifest passed")
if not fails(lambda: fp.check_server_manifest(img, mf, dict(pins, pool_sha256="0" * 64))):
    bad.append("manifest/receipt pool-pin mismatch passed")
f = fails(lambda: fp.scan_server_payload(None, img, pay, dict(pins, pool_sha256="1" * 64), os.path.join(d, "owned")))
if not any("does not match the receipt pin pool_sha256" in x[2] for x in f):
    bad.append(f"pool sha mismatch not caught: {f}")
# a payload file that is not the pinned bytes fails before anything is scanned
os.makedirs(os.path.join(d, "owned"), exist_ok=True)
f = fails(lambda: fp.scan_server_payload(None, img, pay, dict(pins, payload_sha256="1" * 64), os.path.join(d, "owned")))
if not any("does not match the receipt pin" in x[2] for x in f):
    bad.append(f"payload sha mismatch not caught: {f}")
f = fails(lambda: fp.scan_server_payload(None, img, os.path.join(d, "nowhere"), pins, os.path.join(d, "owned")))
if not any("missing" in x[2] for x in f):
    bad.append("missing payload file not caught")
# receipt variant vs requested variant (checked before the medium is read)
w = os.path.join(d, "work")
# A self-contained desktop receipt (no desktop_payload flag, no online pins)
# must be refused with the specific desktop-medium message.
open(img + ".receipt.json", "w").write(json.dumps(
    {"variant": "desktop", "ncz_payload": {"staged_files": ["sqtools"]}}))
_f = fails(lambda: fp.scan_image(Ref(), img, w, "server", pay))
if not any("self-contained desktop medium" in x[2] for x in _f):
    bad.append(f"--variant server on a self-contained desktop receipt passed (fails={[x[2][:60] for x in _f]})")
receipt("server")
if not any("--variant server" in x[2] for x in fails(lambda: fp.scan_image(Ref(), img, w, "desktop", None))):
    bad.append("a server receipt scanned in desktop mode passed")
receipt("server", {k: v for k, v in pins.items() if k != "assets_sha256"})
if not any("pin assets_sha256 is missing" in x[2] for x in fails(lambda: fp.scan_image(Ref(), img, w, "server", pay))):
    bad.append("server receipt with a missing pin passed")
os.remove(img + ".receipt.json")
if not any("needs the image receipt" in x[2] for x in fails(lambda: fp.scan_image(Ref(), img, w, "server", pay))):
    bad.append("--variant server without a receipt passed")
receipt("server")
if not any("--server-payload" in x[2] for x in fails(lambda: fp.scan_image(Ref(), img, w, "server", None))):
    bad.append("--variant server without --server-payload passed")
for b in bad:
    print("BAD:", b)
sys.exit(1 if bad else 0)
PY

# Through the real CLI and scan_image(): a minimal GPT medium (FAT ESP + ext4 data)
# proves the server checks are wired to what the medium carries.
for t in mkfs.ext4 mkfs.vfat sgdisk sfdisk debugfs; do
    command -v "$t" >/dev/null 2>&1 || PATH="$PATH:/usr/sbin:/sbin"
    command -v "$t" >/dev/null 2>&1 || { bad "fixture tool $t missing" ""; }
done
mk_srv_medium() {   # <name> <bad|good|tampered|withpool> <payload dir>
    local r="$T/srvmed/$1" kind="$2" pd="$3"
    rm -rf "$r"; mkdir -p "$r/data/dists/forky/main/debian-installer/binary-amd64" "$r/data/pool/main" "$r/data/ncz-payload"
    : > "$r/data/dists/forky/main/debian-installer/binary-amd64/Packages"
    if [ "$kind" = bad ] || [ "$kind" = withpool ]; then
        # option A's shape: the offline apt closure on the medium (option B
        # fetches it as the pinned pool payload, so this must fail)
        mkdir -p "$r/data/dists/forky/main/binary-amd64"
        cp "$T/debian-pool/fonts-liberation_1%3a2.1.5-3_all.deb" "$r/data/pool/main/"
        printf 'Package: fonts-liberation\nVersion: 1:2.1.5-3\nArchitecture: all\nMaintainer: %s\nFilename: pool/main/fonts-liberation_1%%3a2.1.5-3_all.deb\nSize: %s\nSHA256: %s\nDescription: fixture\n\n' \
            "$DEB_MAINT" "$DEBSIZE" "$DEBSHA" > "$r/data/dists/forky/main/binary-amd64/Packages"
    fi
    if [ "$kind" = bad ]; then
        printf 'layer' > "$r/data/ncz-payload/base.squashfs"
    else
        local psha asha
        psha="$(sha "$pd/base.squashfs")"; asha="$(sha "$pd/ncz-assets-amd64.tar.gz")"; lsha="$(sha "$pd/ncz-pool-amd64.tar.gz" 2>/dev/null || printf '3%.0s' {1..64})"
        [ "$kind" = tampered ] && psha="$(printf '2%.0s' {1..64})"
        printf 'base.squashfs\thttp://10.0.2.2/base.squashfs\t%s\tfile\nncz-assets-amd64.tar.gz\thttp://10.0.2.2/ncz-assets-amd64.tar.gz\t%s\tuntar\nncz-pool-amd64.tar.gz\thttp://10.0.2.2/ncz-pool-amd64.tar.gz\t%s\tuntar\n' \
            "$psha" "$asha" "$lsha" > "$r/data/ncz-payload/ncz-fetch-payload.manifest"
    fi
    mkfs.ext4 -q -F -L NCZDATA -d "$r/data" "$r/data.img" 16M >/dev/null 2>&1 || return 1
    mkfs.vfat -C "$r/esp.img" 4096 -n NCZESP >/dev/null 2>&1 || return 1
    truncate -s 24M "$r/m.img"
    sgdisk --clear --new=1:2048:+8192 --typecode=1:ef00 --new=2:0:+32768 --typecode=2:8300 \
        --change-name=2:NCZDATA "$r/m.img" >/dev/null 2>&1 || return 1
    dd if="$r/esp.img" of="$r/m.img" bs=512 seek=2048 conv=notrunc status=none
    dd if="$r/data.img" of="$r/m.img" bs=512 seek="$(sgdisk -i 2 "$r/m.img" | sed -n 's/^First sector: \([0-9]*\).*/\1/p')" conv=notrunc status=none
    python3 - "$r/m.img.receipt.json" "$pd" <<'PY'
import hashlib, json, os, sys
d = sys.argv[2]
def sha(n):
    p = os.path.join(d, n)
    return hashlib.sha256(open(p, "rb").read()).hexdigest() if os.path.isfile(p) else "3" * 64
json.dump({"variant": "server", "ncz_payload": {"online_fetch": {
    "payload_name": "base.squashfs", "payload_url": "http://10.0.2.2/base.squashfs", "payload_sha256": sha("base.squashfs"),
    "assets_name": "ncz-assets-amd64.tar.gz", "assets_url": "http://10.0.2.2/ncz-assets-amd64.tar.gz",
    "assets_sha256": sha("ncz-assets-amd64.tar.gz"),
    "pool_name": "ncz-pool-amd64.tar.gz", "pool_url": "http://10.0.2.2/ncz-pool-amd64.tar.gz",
    "pool_sha256": sha("ncz-pool-amd64.tar.gz")}}}, open(sys.argv[1], "w"))
PY
}
mkdir -p "$T/srvmed/work" "$T/srv/payload-good/b/rescue"
# a REAL (tiny) gzip bundle for the positive case; $T/srv/payload's bundle is junk bytes
printf 'base-bytes' > "$T/srv/payload-good/base.squashfs"
printf 'r\n' > "$T/srv/payload-good/b/rescue/README"
tar -C "$T/srv/payload-good/b" -czf "$T/srv/payload-good/ncz-assets-amd64.tar.gz" .
# option B: a REAL (tiny) offline apt pool payload: repo/{dists,pool} with the
# snapshot-authorized fonts-liberation deb and an index that names it
mkdir -p "$T/srv/poolsrc/repo/dists/forky/main/binary-amd64" "$T/srv/poolsrc/repo/pool/main"
cp "$T/debian-pool/fonts-liberation_1%3a2.1.5-3_all.deb" "$T/srv/poolsrc/repo/pool/main/"
printf 'Package: fonts-liberation\nVersion: 1:2.1.5-3\nArchitecture: all\nMaintainer: %s\nFilename: pool/main/fonts-liberation_1%%3a2.1.5-3_all.deb\nSize: %s\nSHA256: %s\nDescription: fixture\n\n' \
    "$DEB_MAINT" "$DEBSIZE" "$DEBSHA" > "$T/srv/poolsrc/repo/dists/forky/main/binary-amd64/Packages"
tar -C "$T/srv/poolsrc" -czf "$T/srv/payload-good/ncz-pool-amd64.tar.gz" repo
cp "$T/srv/payload-good/ncz-pool-amd64.tar.gz" "$T/srv/payload/"
mkdir -p "$T/srv/payload-nopool"; cp "$T/srv/payload-good/base.squashfs" "$T/srv/payload-good/ncz-assets-amd64.tar.gz" "$T/srv/payload-nopool/"
# a pool with an orphan deb its index does not name: must not authorize
mkdir -p "$T/srv/payload-orphan"; cp "$T/srv/payload-good/base.squashfs" "$T/srv/payload-good/ncz-assets-amd64.tar.gz" "$T/srv/payload-orphan/"
cp -a "$T/srv/poolsrc" "$T/srv/poolsrc-orphan"
cp "$(ls "$T/tpm-pool"/*.deb | head -1)" "$T/srv/poolsrc-orphan/repo/pool/main/"
tar -C "$T/srv/poolsrc-orphan" -czf "$T/srv/payload-orphan/ncz-pool-amd64.tar.gz" repo
mk_srv_medium bad bad "$T/srv/payload" || bad "fixture: server medium bad" ""
mk_srv_medium good good "$T/srv/payload-good" || bad "fixture: server medium good" ""
mk_srv_medium tampered tampered "$T/srv/payload-good" || bad "fixture: server medium tampered" ""
mk_srv_medium junk good "$T/srv/payload" || bad "fixture: server medium junk-bundle" ""
mk_srv_medium withpool withpool "$T/srv/payload-good" || bad "fixture: server medium carrying the pool" ""
mk_srv_medium nopoolpay good "$T/srv/payload-nopool" || bad "fixture: server medium whose payload lacks the pool" ""
mk_srv_medium orphanpool good "$T/srv/payload-orphan" || bad "fixture: server medium with an orphan-carrying pool" ""
srvscan() { "${PROV[@]}" --image "$T/srvmed/$1/m.img" --work "$T/srvmed/work" --variant server --server-payload "${2:-$T/srv/payload-good}" 2>&1; }
out="$(srvscan bad "$T/srv/payload")"
for msg in "medium carries squashfs layer" "medium carries an offline apt pool" "no ncz-payload/ncz-fetch-payload.manifest"; do
    grep  "$msg" <<<"$out" >/dev/null && ok "scan_image server: '$msg' on a medium that has that defect" || bad "server wiring: '$msg' not reported" "$out"
done
out="$(srvscan withpool)"
grep  "medium carries an offline apt pool" <<<"$out" >/dev/null && ok "scan_image server: a medium that still carries the offline apt pool fails (option B)" \
    || bad "server wiring: a pool-carrying server medium passed" "$out"
out="$(srvscan nopoolpay "$T/srv/payload-nopool")"
grep  "ncz-pool-amd64.tar.gz :: server payload file is missing" <<<"$out" >/dev/null && ok "scan_image server: a payload without the pool fails" \
    || bad "server wiring: a missing pool payload passed" "$out"
out="$(srvscan good)"
if grep -E "medium carries|fetch manifest|does not pin what|does not match the receipt pin|offline apt pool is not fully authorized" <<<"$out" >/dev/null; then
    bad "server wiring: a server-shaped medium with matching pins drew a server-check FAIL" "$out"
else
    ok "scan_image server: a server-shaped medium whose manifest matches the receipt passes the server checks"
fi
grep  "PAYLOAD  base.squashfs: sha256 matches the pin" <<<"$out" >/dev/null && ok "scan_image server: the payload is hashed against the pin and scanned" \
    || bad "server wiring: the payload was not scanned" "$out"
grep  "PAYLOAD  ncz-pool-amd64.tar.gz: sha256 matches the pin, 1 pool packages checked" <<<"$out" >/dev/null \
    && ok "scan_image server: the pool payload is hashed, unpacked, scanned and authorized" || bad "server wiring: the pool was not scanned" "$out"
grep  "offline apt pool is not fully authorized" <<<"$out" >/dev/null && bad "server wiring: a snapshot-authorized pool was not authorized" "$out" \
    || ok "scan_image server: a snapshot-authorized pool binds"
out="$(srvscan orphanpool "$T/srv/payload-orphan")"
grep  "offline apt pool is not fully authorized" <<<"$out" >/dev/null && ok "scan_image server: a pool with an orphan deb is not authorized" \
    || bad "server wiring: an orphan-carrying pool was authorized" "$out"
grep  "the asset bundle carries no rescue rootfs tarball" <<<"$out" >/dev/null && ok "scan_image server: the gzip bundle is extracted and must carry the rescue rootfs" \
    || bad "server wiring: the bundle was not extracted/checked" "$out"
out="$(srvscan junk "$T/srv/payload")"
grep  "the asset bundle is neither a gzip nor a zstd tar" <<<"$out" >/dev/null && ok "scan_image server: a bundle that is not a gzip/zstd tar fails (decided by its bytes)" \
    || bad "server wiring: a junk asset bundle was not refused" "$out"
out="$(NCZ_PROV_MAX_TAR_BYTES=10 srvscan good)"
grep  "gzip expands past 10 bytes" <<<"$out" >/dev/null && ok "a bundle that expands past the cap is refused" || bad "decompression cap not enforced" "$out"
out="$(srvscan tampered)"
grep  "does not pin what the receipt pins" <<<"$out" >/dev/null && ok "scan_image server: a medium manifest that differs from the receipt fails" \
    || bad "server wiring: manifest/receipt mismatch not reported" "$out"
out="$("${PROV[@]}" --image "$T/srvmed/good/m.img" --work "$T/srvmed/work" 2>&1)"
grep  "receipt records variant=server" <<<"$out" >/dev/null && ok "scan_image: a server medium scanned in desktop mode fails" \
    || bad "server medium accepted in desktop mode" "$out"
printf '["not", "an", "object"]' > "$T/srvmed/good/m.img.receipt.json"
out="$(srvscan good)"
grep  "receipt is not a JSON object" <<<"$out" >/dev/null && ok "a non-object receipt is reported as such" || bad "non-object receipt not reported" "$out"

echo
echo "no-ubuntu tests: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
