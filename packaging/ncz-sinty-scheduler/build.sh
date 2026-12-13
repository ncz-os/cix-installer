#!/bin/sh
# build.sh -- build the pinned sinty-schedd daemon for one architecture.
#
# Output: assets/sinty-scheduler/sinty-schedd (gitignored), the file
# post-install/91-ncz-sinty-scheduler.sh installs as /usr/libexec/sinty-schedd and
# manifests/build-inputs.tsv pins per architecture. Publish a new build with
#   build/stage-build-inputs.sh --arch <arch> --only assets/sinty-scheduler --publish
#
# The source is the upstream archive at REVISION, checked against SOURCE_SHA256 (the
# same archive and checksum singularityos-lab/os pins in package/sinty-scheduler).
# The build flags are upstream's: ReleaseSafe, x86_64_v2 on amd64, baseline on arm64.
# The data files under assets/sinty-scheduler/ are tracked copies of the archive's
# data/ directory; the build stops if any of them differs from the archive.
#
# Needs: zig $ZIG_VERSION, pkgconf, libglib2.0-dev for the target architecture,
# llvm-strip, curl, sha256sum. A Debian forky container has all of it; both
# architectures build on an amd64 host:
#   podman run --rm --network host -v "$PWD":/src -v /path/to/zig-0.16.0:/zig debian:forky sh -c '
#     dpkg --add-architecture arm64 && apt-get update &&
#     apt-get install -y --no-install-recommends ca-certificates curl pkgconf llvm \
#         libglib2.0-dev libglib2.0-dev:arm64 &&
#     PATH=/zig:$PATH /src/packaging/ncz-sinty-scheduler/build.sh --arch arm64'
#
# Usage: build.sh [--arch amd64|arm64] [--out FILE]
#   NCZ_SINTY_ARCH            same as --arch (default: this host's architecture)
#   NCZ_SINTY_SOURCE_TARBALL  use this already downloaded archive (still checksum-verified)
#   BUILD_DIR                 work directory (default: ./.sinty-build, removed first)
set -eu

REVISION=f94210b3d2f01b91d85fab571e4cf81323550e80
SOURCE_SHA256=f2f157934febb2d1adc8a664e22b414e3b5d210e53ad65f2e68849d57a715126
ZIG_VERSION=0.16.0
DATA_FILES="sinty-schedd.service dev.sinty.Scheduler.service dev.sinty.Scheduler.conf dev.sinty.scheduler.policy fsync-heavy.conf"

RECIPE_DIR=$(CDPATH="" cd -- "$(dirname "$0")" && pwd)
REPO_ROOT=$(CDPATH="" cd -- "$RECIPE_DIR/../.." && pwd)
ASSET_DIR="$REPO_ROOT/assets/sinty-scheduler"
ARCH_SOURCE="${NCZ_SINTY_ARCH:-}"
OUT=""
while [ "$#" -gt 0 ]; do
    case "$1" in
        --arch) ARCH_SOURCE="${2:?--arch needs a value}"; shift 2 ;;
        --out)  OUT="${2:?--out needs a value}"; shift 2 ;;
        -h|--help) sed -n '2,29p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
        *) echo "build.sh: unknown argument '$1'" >&2; exit 2 ;;
    esac
done
if [ -z "$ARCH_SOURCE" ]; then
    ARCH_SOURCE=$(dpkg --print-architecture 2>/dev/null || uname -m 2>/dev/null || true)
fi
case "$ARCH_SOURCE" in
    amd64|x86_64)  ARCH=amd64; ZIG_TARGET=x86_64-linux-gnu.x86_64_v2; TRIPLET=x86_64-linux-gnu;  MACHINE=3e ;;
    arm64|aarch64) ARCH=arm64; ZIG_TARGET=aarch64-linux-gnu.baseline; TRIPLET=aarch64-linux-gnu; MACHINE=b7 ;;
    *) echo "build.sh: unsupported build architecture '$ARCH_SOURCE' (amd64|arm64)" >&2; exit 2 ;;
esac
[ -n "$OUT" ] || OUT="$ASSET_DIR/sinty-schedd"
WORK=${BUILD_DIR:-"$(pwd)/.sinty-build"}

# Every tool below is needed to produce the daemon, so a missing one must stop
# the build NOW, with the name of the missing tool. A `command -v a && command -v
# b` chain only EVALUATES the lookups: it prints nothing and its exit status is
# discarded, so the recipe carried on and failed later, inside curl or the
# linker, with a message that named the wrong cause.
for tool in curl sha256sum tar zig pkg-config llvm-strip cmp od; do
    command -v "$tool" >/dev/null 2>&1 || { echo "build.sh: required tool not found: $tool" >&2; exit 1; }
done
[ "$(zig version)" = "$ZIG_VERSION" ] \
    || { echo "build.sh: zig $ZIG_VERSION is required, found $(zig version)" >&2; exit 1; }
PKG_CONFIG_LIBDIR="/usr/lib/$TRIPLET/pkgconfig:/usr/share/pkgconfig"
PKG_CONFIG_ALLOW_SYSTEM_LIBS=1
export PKG_CONFIG_LIBDIR PKG_CONFIG_ALLOW_SYSTEM_LIBS
pkg-config --exists gio-2.0 \
    || { echo "build.sh: gio-2.0 for $TRIPLET is required (libglib2.0-dev:$ARCH)" >&2; exit 1; }

rm -rf "$WORK"
mkdir -p "$WORK/src" "$WORK/out" "$WORK/cache"
archive="$WORK/source.tar.gz"
if [ -n "${NCZ_SINTY_SOURCE_TARBALL:-}" ]; then
    cp "$NCZ_SINTY_SOURCE_TARBALL" "$archive"
else
    curl --fail --location --silent --show-error \
        "https://github.com/singularityos-lab/sinty-scheduler/archive/$REVISION.tar.gz" -o "$archive"
fi
printf '%s  %s\n' "$SOURCE_SHA256" "$archive" | sha256sum --check --status \
    || { echo "build.sh: source archive checksum mismatch" >&2; exit 1; }
tar -xzf "$archive" -C "$WORK/src" --strip-components=1

for f in $DATA_FILES; do
    cmp -s "$WORK/src/data/$f" "$ASSET_DIR/$f" \
        || { echo "build.sh: assets/sinty-scheduler/$f differs from the pinned source data/$f" >&2; exit 1; }
done

(
    cd "$WORK/src"
    ZIG_GLOBAL_CACHE_DIR="$WORK/cache/global" ZIG_LOCAL_CACHE_DIR="$WORK/cache/local" \
        zig build -Doptimize=ReleaseSafe -Dtarget="$ZIG_TARGET" \
            --search-prefix /usr --prefix "$WORK/out"
)
binary="$WORK/out/libexec/sinty-schedd"
[ -f "$binary" ] || { echo "build.sh: sinty-schedd output is missing" >&2; exit 1; }
llvm-strip --strip-all "$binary"
machine=$(od -An -tx1 -j18 -N1 "$binary" | tr -d ' \n')
[ "$machine" = "$MACHINE" ] || { echo "build.sh: output is not an $ARCH binary" >&2; exit 1; }
mkdir -p "$(dirname "$OUT")"
install -m 0755 "$binary" "$OUT"
echo "build.sh: $ARCH sinty-schedd $(sha256sum "$OUT" | cut -d' ' -f1) $(wc -c < "$OUT") bytes -> $OUT"
