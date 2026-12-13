#!/bin/bash
# stage-fetch-aria2c.sh -- the installer's static aria2c
# (assets/fetch/aria2c-<arch>) is the binary pinned in
# manifests/fetch-aria2c.tsv, built by build/build-aria2c-static.sh.
#
# Modes:
#   --check            (default) offline. For each arch: the committed binary
#                      has the pinned sha256 and size, is an ELF for that arch
#                      with no program interpreter (static), names the pinned
#                      aria2 version, its build record lists every patch in
#                      build/aria2c/ by sha256, and the licence texts that
#                      travel with it are present. The host-arch binary must
#                      also answer --version.
#   --install DIR      copy DIR/aria2c-<arch> and DIR/aria2c-<arch>.buildinfo
#                      (the output of build/build-aria2c-static.sh) into
#                      assets/fetch/ and rewrite that arch's manifest row,
#                      then run the check.
#   --arch amd64|arm64 limit to one arch (default: both)
# The image writer (build/iso/write-usb-image.py stage_fetch_aria2c) repeats
# the sha256 and size check on the bytes it copies and refuses a missing or
# different binary; nothing here or there downloads anything.
# NCZ_FETCH_ARIA2C_ROOT overrides the repository root (build/test-fetch-aria2c.sh).
# Exit: 0 ok, 1 verification failed, 2 usage/environment.
set -uo pipefail
HERE="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
ROOT="${NCZ_FETCH_ARIA2C_ROOT:-$(cd "$HERE/.." && pwd)}"
PIN="$ROOT/manifests/fetch-aria2c.tsv"
LICENSES="COPYING.aria2 LICENSE.OpenSSL.aria2 LICENSE.openssl COPYRIGHT.musl ZLIB.txt GCC-RUNTIME-LIBRARY-EXCEPTION.txt NOTICE.aria2c"
MODE=check; ARCHES="amd64 arm64"; FROM=""
die() { echo "stage-fetch-aria2c: $*" >&2; exit 2; }
while [ $# -gt 0 ]; do
    case "$1" in
        --check) MODE=check ;;
        --install) MODE=install; FROM="${2:-}"; shift ;;
        --arch) ARCHES="${2:-}"; shift ;;
        --arch=*) ARCHES="${1#--arch=}" ;;
        -h|--help) sed -n '2,23p' "$0"; exit 0 ;;
        *) die "unknown argument: $1" ;;
    esac
    shift
done
for a in $ARCHES; do case "$a" in amd64|arm64) ;; *) die "unsupported arch: $a" ;; esac; done
[ -f "$PIN" ] || die "pin file missing: $PIN"
[ "$MODE" != install ] || [ -d "$FROM" ] || die "--install needs the build output directory"

BAD=0
fail() { echo "FAIL  $*"; BAD=$((BAD + 1)); }
okm()  { echo "ok    $*"; }
sha()  { sha256sum "$1" | awk '{print $1}'; }
size() { wc -c < "$1" | tr -d ' '; }
pin_row() { awk -F'\t' -v a="$1" '!/^#/ && $1 == a' "$PIN"; }
elf_facts() {   # "<machine> <static|dynamic>" from the ELF headers, no file(1) needed
    python3 -I - "$1" <<'PY'
import struct, sys
try:
    with open(sys.argv[1], "rb") as f:
        d = f.read(1 << 16)
except OSError:
    print("unreadable -"); sys.exit(0)
if d[:4] != b"\x7fELF" or d[4] != 2 or d[5] != 1:
    print("not-elf64le -"); sys.exit(0)
machine = {62: "amd64", 183: "arm64"}.get(struct.unpack_from("<H", d, 18)[0], "other")
phoff, = struct.unpack_from("<Q", d, 32)
phentsize, phnum = struct.unpack_from("<HH", d, 54)
interp = any(struct.unpack_from("<I", d, phoff + i * phentsize)[0] == 3
             for i in range(phnum) if phoff + (i + 1) * phentsize <= len(d))
print(machine, "dynamic" if interp else "static")
PY
}

IFS=$'\t' read -r _k VERSION _url SRC_SHA _sz < <(pin_row source)
[ -n "${VERSION:-}" ] && [ -n "${SRC_SHA:-}" ] || die "no source row in ${PIN#"$ROOT"/}"

if [ "$MODE" = install ]; then
    NEW="$(mktemp "$ROOT/manifests/.fetch-aria2c.XXXXXX")" || die "cannot write the manifest"
    cp -p "$PIN" "$NEW"
    for a in $ARCHES; do
        [ -f "$FROM/aria2c-$a" ] && [ -f "$FROM/aria2c-$a.buildinfo" ] || { fail "$a: $FROM has no aria2c-$a and aria2c-$a.buildinfo"; continue; }
        mkdir -p "$ROOT/assets/fetch"
        install -m 0755 "$FROM/aria2c-$a" "$ROOT/assets/fetch/aria2c-$a"
        install -m 0644 "$FROM/aria2c-$a.buildinfo" "$ROOT/assets/fetch/aria2c-$a.buildinfo"
        # Replace this arch's row in place on the working copy, so each arch
        # sees the previous arch's new row and there is exactly one write back.
        awk -F'\t' -v a="$a" '$1 != a' "$NEW" > "$NEW.next"
        printf '%s\tassets/fetch/aria2c-%s\t%s\t%s\n' "$a" "$a" \
            "$(sha "$ROOT/assets/fetch/aria2c-$a")" "$(size "$ROOT/assets/fetch/aria2c-$a")" >> "$NEW.next"
        mv "$NEW.next" "$NEW"
        okm "$a: installed assets/fetch/aria2c-$a and repinned it"
    done
    # One atomic replace of the manifest, after every arch has been staged.
    chmod 0644 "$NEW" && mv "$NEW" "$PIN"
fi

case "$(uname -m)" in x86_64) HOST=amd64 ;; aarch64) HOST=arm64 ;; *) HOST="" ;; esac
for a in $ARCHES; do
    row="$(pin_row "$a")"
    [ -n "$row" ] || { fail "$a: no row in ${PIN#"$ROOT"/}"; continue; }
    IFS=$'\t' read -r _arch dest bsha bsz <<< "$row"
    f="$ROOT/$dest"
    [ -f "$f" ] || { fail "$a: $dest missing"; continue; }
    got="$(sha "$f")"
    [ "$got" = "$bsha" ] && okm "$a: $dest sha256 matches the pin" || fail "$a: $dest sha256 $got != pinned $bsha"
    [ "$(size "$f")" = "$bsz" ] || fail "$a: $dest size $(size "$f") != pinned $bsz"
    read -r machine linkage <<< "$(elf_facts "$f")"
    [ "$machine" = "$a" ] && okm "$a: ELF machine $machine" || fail "$a: ELF machine is $machine, want $a"
    [ "$linkage" = static ] && okm "$a: statically linked (no program interpreter)" || fail "$a: binary is $linkage, want static"
    if LC_ALL=C grep -a -q -F "aria2/$VERSION" "$f"; then okm "$a: binary names aria2 $VERSION"
    else fail "$a: binary does not name aria2 $VERSION"; fi
    info="$f.buildinfo"
    if [ -f "$info" ]; then
        for p in "$ROOT"/build/aria2c/*.patch; do
            [ -f "$p" ] || continue
            grep -q -F "$(sha "$p")  $(basename "$p")" "$info" \
                || fail "$a: $(basename "$info") does not list build/aria2c/$(basename "$p") at its current sha256"
        done
        grep -q -F "aria2 $VERSION static build for linux/$a" "$info" || fail "$a: $(basename "$info") is not the record of an aria2 $VERSION $a build"
    else
        fail "$a: build record $dest.buildinfo missing"
    fi
    if [ "$a" = "$HOST" ] && [ "$got" = "$bsha" ]; then
        if "$f" --version 2>/dev/null | grep >/dev/null "^aria2 version $VERSION"; then okm "$a: runs on this host (--version)"
        else fail "$a: does not run on this host"; fi
    fi
done
for l in $LICENSES; do
    [ -s "$ROOT/assets/fetch/licenses/$l" ] || fail "licence text assets/fetch/licenses/$l missing"
done
[ "$BAD" -gt 0 ] || okm "licence texts present"

if [ "$BAD" -gt 0 ]; then echo "stage-fetch-aria2c: FAIL ($BAD)"; exit 1; fi
echo "stage-fetch-aria2c: OK"
