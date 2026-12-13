#!/bin/bash
# build-aria2c-static.sh -- build recipe of the installer's static aria2c
# (assets/fetch/aria2c-<arch>, pinned in manifests/fetch-aria2c.tsv).
#
# This is NOT part of an image build. An image build only verifies and copies
# the committed binary (build/iso/write-usb-image.py refuses a missing or
# different one; build/stage-fetch-aria2c.sh --check is the offline check).
# This script is how that binary is produced, and is the build half of the
# source offer in docs/SOURCE-RELEASES.md.
#
# What it builds
#   aria2 from the pinned upstream release tarball (version and sha256 in the
#   "source" row of manifests/fetch-aria2c.tsv), in an Alpine container pinned
#   by image digest, with exact apk package versions, statically linked
#   against musl, OpenSSL (libssl/libcrypto) and zlib, then stripped. The
#   patches in build/aria2c/ are applied first (our only source changes).
#
# Why Alpine/musl and not Debian/glibc
#   A static glibc binary still loads the host's NSS libraries for name
#   resolution at run time; inside the installer initrd those are either
#   absent or a different glibc build. musl resolves names itself, so the
#   binary has no run-time library dependency at all. That is also why c-ares
#   is not linked: musl's resolver is enough for a sequential file fetch.
#
# Features: HTTP and HTTPS only. BitTorrent, Metalink, XML-RPC (no XML
#   library), WebSocket, SFTP (no libssh2), cookies database (no sqlite3),
#   NLS and libaria2 are off.
#
# TLS backend: OpenSSL. Alpine ships static OpenSSL libraries; it ships no
#   static GnuTLS. aria2 is GPL-2.0-or-later with an explicit OpenSSL linking
#   exception, so the combination is permitted. The CA bundle is a FILE path
#   (default /etc/ssl/certs/ca-certificates.crt, the bundle Debian's
#   ca-certificates writes); the fetch helper also passes --ca-certificate
#   explicitly, so the built-in default is only a fallback.
#   Size, measured 2026-12-01 on amd64 with the same flags, stripped:
#   OpenSSL 3.5 (Alpine static libraries) 7,515,968 bytes; GnuTLS 3.8.9 with
#   nettle, GnuTLS built from source in the same container, 3,935,136 bytes.
#   OpenSSL was kept: every linked library is an Alpine package at a pinned
#   version, there is no second source tarball to pin and build, and the
#   licence position is the one aria2 states explicitly. GnuTLS is the
#   option to take if the medium needs the 3.6 MB per architecture back.
#
# Usage
#   build/build-aria2c-static.sh --arch amd64|arm64 --source aria2-<ver>.tar.xz \
#       --out DIR [--no-pin-packages]
#   --source   the upstream tarball, already downloaded; its sha256 must match
#              the manifest (this script never downloads it).
#   --out      receives aria2c-<arch>, aria2c-<arch>.buildinfo (apk package
#              list, compiler, configure summary) and COPYING files.
#   --no-pin-packages  install the current Alpine package versions instead of
#              the pinned ones (use when repinning; record the new versions).
#   arm64 on an amd64 host needs qemu-user binfmt for linux/arm64.
# Env: NCZ_ARIA2C_ENGINE (podman|docker, default podman).
# Exit: 0 built, 1 build or verification failed, 2 usage/environment.
set -euo pipefail
HERE="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
ROOT="$(cd "$HERE/.." && pwd)"
PIN="$ROOT/manifests/fetch-aria2c.tsv"
ENGINE="${NCZ_ARIA2C_ENGINE:-podman}"

# Alpine 3.24 multi-arch index, by digest.
ALPINE_IMAGE="docker.io/library/alpine@sha256:f59abe656b692d901e184be3445e084786602108599d2a51d229c0f5a48c71bf"
# Exact package versions (Alpine 3.24 main). apk refuses a version the
# repository no longer carries, so drift is a loud failure, not a silent one.
APK_PINS="build-base=0.5-r4 gcc=15.2.0-r5 g++=15.2.0-r5 libstdc++-dev=15.2.0-r5 musl-dev=1.2.6-r3 binutils=2.45.1-r1 make=4.4.1-r4 patch=2.8.1-r0 linux-headers=7.0.0-r1 pkgconf=2.5.1-r0 openssl-dev=3.5.10-r0 openssl-libs-static=3.5.10-r0 zlib-dev=1.4-r0 zlib-static=1.4-r0"
APK_NAMES="build-base patch linux-headers pkgconf openssl-dev openssl-libs-static zlib-dev zlib-static"
# aria2 1.37.0 was released 2023-11-15.
SOURCE_DATE_EPOCH_PIN=1700006400

die() { echo "build-aria2c-static: $*" >&2; exit 2; }
ARCH=""; SRC=""; OUT=""; PINPK=1
while [ $# -gt 0 ]; do
    case "$1" in
        --arch) ARCH="${2:-}"; shift ;;
        --source) SRC="${2:-}"; shift ;;
        --out) OUT="${2:-}"; shift ;;
        --no-pin-packages) PINPK=0 ;;
        -h|--help) sed -n '2,54p' "$0"; exit 0 ;;
        *) die "unknown argument: $1" ;;
    esac
    shift
done
case "$ARCH" in amd64|arm64) ;; *) die "--arch amd64|arm64 is required" ;; esac
[ -f "$SRC" ] || die "--source: tarball not found: $SRC"
[ -n "$OUT" ] || die "--out DIR is required"
[ -f "$PIN" ] || die "pin file missing: $PIN"
command -v "$ENGINE" >/dev/null 2>&1 || die "$ENGINE not found"

IFS=$'\t' read -r _k VERSION SRC_URL SRC_SHA SRC_SIZE < <(awk -F'\t' '$1=="source"' "$PIN")
[ -n "${VERSION:-}" ] || die "no source row in ${PIN#"$ROOT"/}"
[ -n "${SRC_SHA:-}" ] || die "source row in ${PIN#"$ROOT"/} has an empty sha256"
[ -n "${SRC_SIZE:-}" ] || die "source row in ${PIN#"$ROOT"/} has an empty size"
# The version, size and digest are interpolated into the container command;
# refuse anything that is not exactly the shape the manifest promises.
case "$VERSION" in ''|*[!0-9A-Za-z._+-]*) die "invalid source version: $VERSION" ;; esac
case "$SRC_SHA" in *[!0-9a-f]*) die "invalid source sha256: $SRC_SHA" ;; esac
case "$SRC_SIZE" in ''|*[!0-9]*) die "invalid source size: $SRC_SIZE" ;; esac
GOT="$(sha256sum "$SRC" | awk '{print $1}')"
[ "$GOT" = "$SRC_SHA" ] || { echo "build-aria2c-static: FAIL: $SRC sha256 $GOT != pinned $SRC_SHA" >&2; exit 1; }
[ "$(wc -c < "$SRC" | tr -d ' ')" = "$SRC_SIZE" ] || { echo "build-aria2c-static: FAIL: $SRC size != pinned $SRC_SIZE" >&2; exit 1; }
echo "ok    source aria2-$VERSION matches the pinned sha256"

mkdir -p "$OUT"
OUT="$(cd "$OUT" && pwd)"
SRCDIR="$(cd "$(dirname "$SRC")" && pwd)"
SRCNAME="$(basename "$SRC")"
if [ "$PINPK" = 1 ]; then PKGS="$APK_PINS"; else PKGS="$APK_NAMES"; fi

"$ENGINE" run --rm --platform "linux/$ARCH" \
    -e ARCH="$ARCH" -e VERSION="$VERSION" -e SRCNAME="$SRCNAME" -e PKGS="$PKGS" \
    -e SOURCE_DATE_EPOCH="$SOURCE_DATE_EPOCH_PIN" \
    -v "$SRCDIR:/src:ro" -v "$HERE/aria2c:/patches:ro" -v "$OUT:/out" \
    "$ALPINE_IMAGE" sh -euc '
        # shellcheck disable=SC2086
        apk add --no-cache $PKGS >/dev/null
        mkdir /b && cd /b
        tar -xJf "/src/$SRCNAME"
        cd "aria2-$VERSION"
        for p in /patches/*.patch; do patch -s -p1 < "$p"; done
        export LC_ALL=C TZ=UTC
        FLAGS="-Os -ffunction-sections -fdata-sections -ffile-prefix-map=/b=."
        ./configure --quiet ARIA2_STATIC=yes \
            --disable-bittorrent --disable-metalink --disable-websocket \
            --disable-nls --disable-libaria2 --disable-dependency-tracking \
            --with-openssl --without-gnutls --without-appletls --without-wintls \
            --without-libnettle --without-libgcrypt --without-libgmp \
            --without-libxml2 --without-libexpat --without-sqlite3 \
            --without-libssh2 --without-libcares --without-libuv --with-libz \
            --with-ca-bundle=/etc/ssl/certs/ca-certificates.crt \
            CFLAGS="$FLAGS" CXXFLAGS="$FLAGS" LDFLAGS="-static -Wl,--gc-sections -Wl,--build-id=none" \
            > /b/configure.log
        make -j"$(nproc)" >/b/make.log 2>&1 || { tail -40 /b/make.log; exit 1; }
        strip --strip-all src/aria2c
        install -m 0755 src/aria2c "/out/aria2c-$ARCH"
        install -m 0644 COPYING "/out/COPYING.aria2"
        install -m 0644 LICENSE.OpenSSL "/out/LICENSE.OpenSSL.aria2"
        {
            echo "aria2 $VERSION static build for linux/$ARCH"
            echo "alpine $(cat /etc/alpine-release)"
            echo "compiler $(g++ --version | head -1)"
            echo "source_date_epoch $SOURCE_DATE_EPOCH"
            echo "patches:"
            sha256sum /patches/*.patch | sed "s|/patches/||; s/^/  /"
            echo "packages:"
            apk info -v | LC_ALL=C sort | sed "s/^/  /"
            echo "features:"
            src/aria2c --version | grep -E "^(Enabled Features|Hash Algorithms|Libraries|Compiler):" | sed "s/^/  /"
        } > "/out/aria2c-$ARCH.buildinfo"
    ' || { echo "build-aria2c-static: FAIL: container build failed" >&2; exit 1; }

BIN="$OUT/aria2c-$ARCH"
[ -s "$BIN" ] || { echo "build-aria2c-static: FAIL: no binary produced" >&2; exit 1; }
echo "ok    built $BIN"
echo "      sha256 $(sha256sum "$BIN" | awk '{print $1}')  size $(wc -c < "$BIN" | tr -d ' ')"
echo "      install it as assets/fetch/aria2c-$ARCH and update the $ARCH row of ${PIN#"$ROOT"/}"
