#!/bin/bash
# test-fetch-aria2c.sh -- the installer's static aria2c is the pinned build.
#
#   * build/stage-fetch-aria2c.sh --check passes on the tree;
#   * controls on an isolated copy: a modified binary, a missing binary, a
#     binary for the other architecture, a dynamically linked binary, a patch
#     that is not in the build record and a missing licence text each fail
#     the check;
#   * the build recipe refuses a source tarball that differs from the pin
#     before it starts a container;
#   * the fetch helper never names a payload host of its own.
#
# Usage: bash build/test-fetch-aria2c.sh
set -uo pipefail
ROOT="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/.." && pwd)"
PASS=0; FAIL=0
ok()  { PASS=$((PASS + 1)); printf 'ok   %s\n' "$1"; }
bad() { FAIL=$((FAIL + 1)); printf 'FAIL %s\n' "$1" >&2; }
W="$(mktemp -d "${TMPDIR:-$ROOT}/.ncz-fetch-aria2c.XXXXXX")"
trap 'rm -rf "$W"' EXIT
CHECK="$ROOT/build/stage-fetch-aria2c.sh"

out="$(bash "$CHECK" --check 2>&1)"; rc=$?
[ "$rc" = 0 ] && ok "stage-fetch-aria2c.sh --check passes" || bad "stage-fetch-aria2c.sh --check rc=$rc: $(echo "$out" | grep FAIL | head -3)"

fresh() {   # an isolated copy of everything the check reads
    rm -rf "$W/repo"; mkdir -p "$W/repo/manifests" "$W/repo/assets" "$W/repo/build"
    cp "$ROOT/manifests/fetch-aria2c.tsv" "$W/repo/manifests/"
    cp -a "$ROOT/assets/fetch" "$W/repo/assets/"
    cp -a "$ROOT/build/aria2c" "$W/repo/build/"
}
control() {   # control <label> <expected text> [check args...]
    local label=$1 want=$2; shift 2
    out="$(NCZ_FETCH_ARIA2C_ROOT="$W/repo" bash "$CHECK" --check "$@" 2>&1)"; rc=$?
    if [ "$rc" = 1 ] && echo "$out" | grep >/dev/null -F "$want"; then ok "control: $label"
    else bad "control: $label not detected (rc=$rc): $(echo "$out" | tail -2 | tr '\n' ' ')"; fi
}
fresh; out="$(NCZ_FETCH_ARIA2C_ROOT="$W/repo" bash "$CHECK" --check 2>&1)"; rc=$?
[ "$rc" = 0 ] && ok "the isolated copy passes unmodified" || bad "isolated copy rc=$rc"
fresh; printf 'x' >> "$W/repo/assets/fetch/aria2c-arm64"
control "a modified binary fails the pin check" "arm64: assets/fetch/aria2c-arm64 sha256"
fresh; rm "$W/repo/assets/fetch/aria2c-amd64"
control "a missing binary fails" "amd64: assets/fetch/aria2c-amd64 missing"
fresh; cp "$W/repo/assets/fetch/aria2c-amd64" "$W/repo/assets/fetch/aria2c-arm64"
control "a binary for the other architecture fails" "arm64: ELF machine is amd64, want arm64"
fresh
if [ -x /bin/sh ] && python3 -I -c 'import sys; sys.exit(open("/bin/sh","rb").read(4) != b"\x7fELF")' 2>/dev/null; then
    case "$(uname -m)" in x86_64) H=amd64 ;; aarch64) H=arm64 ;; *) H="" ;; esac
    if [ -n "$H" ]; then
        cp /bin/sh "$W/repo/assets/fetch/aria2c-$H"
        control "a dynamically linked binary fails" "$H: binary is dynamic, want static" --arch "$H"
    fi
fi
fresh; printf '\n' >> "$W/repo/build/aria2c/0001-openssl-legacy-provider-only-with-bittorrent.patch"
control "a patch that is not in the build record fails" "does not list build/aria2c/0001-openssl-legacy-provider-only-with-bittorrent.patch"
fresh; rm "$W/repo/assets/fetch/licenses/COPYING.aria2"
control "a missing licence text fails" "licence text assets/fetch/licenses/COPYING.aria2 missing"
# the statically linked zlib and libstdc++/libgcc texts must travel too
fresh; rm "$W/repo/assets/fetch/licenses/ZLIB.txt"
control "a missing zlib licence text fails" "licence text assets/fetch/licenses/ZLIB.txt missing"
fresh; rm "$W/repo/assets/fetch/licenses/GCC-RUNTIME-LIBRARY-EXCEPTION.txt"
control "a missing GCC runtime exception text fails" "licence text assets/fetch/licenses/GCC-RUNTIME-LIBRARY-EXCEPTION.txt missing"
fresh; grep -v '^arm64' "$ROOT/manifests/fetch-aria2c.tsv" > "$W/repo/manifests/fetch-aria2c.tsv"
control "a missing pin row fails" "arm64: no row in manifests/fetch-aria2c.tsv"

# the recipe verifies its source before any container starts (no engine needed:
# a stub engine that would fail the test if it were reached)
mkdir -p "$W/bin"; printf '#!/bin/sh\necho ENGINE-REACHED\nexit 0\n' > "$W/bin/podman"; chmod +x "$W/bin/podman"
printf 'not the tarball\n' > "$W/aria2-wrong.tar.xz"
out="$(PATH="$W/bin:$PATH" bash "$ROOT/build/build-aria2c-static.sh" --arch amd64 --source "$W/aria2-wrong.tar.xz" --out "$W/out" 2>&1)"; rc=$?
if [ "$rc" = 1 ] && echo "$out" | grep >/dev/null "!= pinned" && ! echo "$out" | grep >/dev/null ENGINE-REACHED; then
    ok "build-aria2c-static.sh refuses a source tarball that differs from the pin"
else
    bad "build-aria2c-static.sh accepted an unpinned source (rc=$rc)"
fi
grep -q 'ALPINE_IMAGE="docker.io/library/alpine@sha256:[0-9a-f]\{64\}"' "$ROOT/build/build-aria2c-static.sh" \
    && ok "the recipe's container image is pinned by digest" || bad "the recipe's container image is not pinned by digest"

# the payload host is a build setting carried by the pin rows, never the helper's
if grep -n -E 'r2\.dev|cloudflare|https?://[A-Za-z0-9]' "$ROOT/preseed/ncz-fetch-payload.sh" | grep -v '^[0-9]*:#' | grep >/dev/null .; then
    bad "preseed/ncz-fetch-payload.sh names a host or URL of its own"
else
    ok "preseed/ncz-fetch-payload.sh names no payload host: URLs come only from the pin rows"
fi

echo "# test-fetch-aria2c: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
