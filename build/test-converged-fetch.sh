#!/bin/bash
# Local fixture checks for profile pin selection, the aria2c/wget downloader
# choice for profile pins, and legacy fetch behavior.
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
T="$ROOT/.converged-fetch-test.$$"
trap 'rm -rf "$T"' EXIT
mkdir -p "$T/media" "$T/root" "$T/bin"
printf '#!/bin/sh\nexit 0\n' > "$T/bin/nc"
# Exercise GNU wget arguments without leaving the fixture or opening sockets.
cat > "$T/bin/wget" <<'EOF'
#!/bin/sh
[ "$1" != --version ] || { echo "GNU Wget"; exit 0; }
while [ "$1" != -O ]; do shift; done
case "$3" in
    https://payload.example.org/run/*)
        printf '%s\n' "$3" >> "$FETCH_REQUESTS"
        cp "$FETCH_MEDIA/${3##*/}" "$2" ;;
    *) exit 1 ;;
esac
EOF
chmod +x "$T/bin/nc" "$T/bin/wget"
export PATH="$T/bin:$PATH" FETCH_REQUESTS="$T/requests" FETCH_MEDIA="$T/media"
printf 'base bytes\n' > "$T/media/base.squashfs"
printf 'server assets\n' > "$T/media/ncz-assets-amd64.tar.gz"
printf 'server pool\n' > "$T/media/ncz-pool-amd64.tar.gz"
printf 'desktop bytes\n' > "$T/media/desktop.squashfs"
pin() { sha256sum "$1" | awk '{print $1}'; }
size() { wc -c < "$1" | tr -d ' '; }
{
    printf 'base.squashfs\t%s\t%s\n' "$(pin "$T/media/base.squashfs")" "$(size "$T/media/base.squashfs")"
    printf 'ncz-assets-amd64.tar.gz\t%s\t%s\n' "$(pin "$T/media/ncz-assets-amd64.tar.gz")" "$(size "$T/media/ncz-assets-amd64.tar.gz")"
    printf 'ncz-pool-amd64.tar.gz\t%s\t%s\n' "$(pin "$T/media/ncz-pool-amd64.tar.gz")" "$(size "$T/media/ncz-pool-amd64.tar.gz")"
} > "$T/media/profile-server.tsv"
cp "$T/media/base.squashfs" "$T/root/"
cp "$T/media/ncz-assets-amd64.tar.gz" "$T/root/"
cp "$T/media/ncz-pool-amd64.tar.gz" "$T/root/"
NCZ_MEDIUM_VARIANT=converged NCZ_PROFILE=server \
NCZ_PROFILE_MANIFEST="$T/media/profile-server.tsv" NCZ_PROFILE_PAYLOAD_ROOT="$T/root" \
NCZ_PAYLOAD_DIR="$T/root" NCZ_FETCH_TRANSCRIPT="$T/server.log" NCZ_FETCH_CONSOLES='/dev/null' \
sh "$ROOT/preseed/ncz-fetch-payload.sh"
if grep -q 'desktop' "$T/server.log"; then exit 1; fi
test ! -e "$T/root/desktop.squashfs"
echo 'PASS server verifies only selected profile paths'

printf 'tampered\n' > "$T/root/ncz-assets-amd64.tar.gz"
if NCZ_MEDIUM_VARIANT=converged NCZ_PROFILE=server \
   NCZ_PROFILE_MANIFEST="$T/media/profile-server.tsv" NCZ_PROFILE_PAYLOAD_ROOT="$T/root" \
   NCZ_PAYLOAD_DIR="$T/root" NCZ_FETCH_TRANSCRIPT="$T/tamper.log" NCZ_FETCH_CONSOLES='/dev/null' \
   sh "$ROOT/preseed/ncz-fetch-payload.sh" >/dev/null 2>&1; then
    echo 'FAIL tampered profile payload was accepted' >&2
    exit 1
fi
echo 'PASS tampered profile payload is refused'

awk -F'\t' '{print $0 "\thttps://payload.example.org/run/" $1}' "$T/media/profile-server.tsv" > "$T/server-online.tsv"
mkdir "$T/online"
NCZ_MEDIUM_VARIANT=converged NCZ_PROFILE=server NCZ_PROFILE_MANIFEST="$T/server-online.tsv" \
NCZ_PAYLOAD_DIR="$T/online" NCZ_FETCH_TRANSCRIPT="$T/online.log" sh "$ROOT/preseed/ncz-fetch-payload.sh"
cut -f4 "$T/server-online.tsv" > "$T/expected"
cmp "$T/requests" "$T/expected"
# shellcheck source=/dev/null
. "$ROOT/build/kvm-gate-profile-lib.sh"
ncz_gate_profile_fetched "$T/server-online.tsv" "$T/online.log"
grep -vF 'ncz-pool-' "$T/online.log" > "$T/missing.log"
if ncz_gate_profile_fetched "$T/server-online.tsv" "$T/missing.log"; then exit 1; fi
sed 's/sha256=/sha256=0/' "$T/online.log" > "$T/wrong.log"
if ncz_gate_profile_fetched "$T/server-online.tsv" "$T/wrong.log"; then exit 1; fi
echo '[FETCH] desktop.squashfs verified sha256=0000' >> "$T/online.log"
if ncz_gate_profile_fetched "$T/server-online.tsv" "$T/online.log"; then exit 1; fi
echo 'PASS only selected online URLs were requested and KVM rejects incomplete, wrong or extra verified files'

# Exercise the test-copy rewrite with debugfs backed by a directory. No
# filesystem creation, block devices or network are needed for this fixture.
mkdir -p "$T/data/ncz-payload" "$T/evidence"
touch "$T/data.raw"
echo converged > "$T/data/ncz-payload/MEDIUM_VARIANT"
cp "$T/server-online.tsv" "$T/data/ncz-payload/profile-server.tsv"
for file in base.squashfs desktop.squashfs; do
    printf '%s\t%s\t%s\thttps://payload.example.org/run/%s\n' "$file" "$(pin "$T/media/$file")" \
        "$(size "$T/media/$file")" "$file"
done > "$T/data/ncz-payload/profile-desktop.tsv"
cat > "$T/bin/debugfs" <<'EOF'
#!/bin/sh
set -eu
[ "$1" != -w ] || shift
read -r op src dst <<ARGS
$2
ARGS
case "$op" in
    dump) cp "$TEST_FS/$src" "$dst" ;;
    rm) rm "$TEST_FS/$src" ;;
    write) cp "$src" "$TEST_FS/$dst" ;;
    *) exit 1 ;;
esac
EOF
chmod +x "$T/bin/debugfs"
export TEST_FS="$T/data"
DEBUGFS="$T/bin/debugfs" TMPDIR="$T" "$ROOT/build/kvm-gate-dead-manifest.sh" "$T/data.raw" \
    http://10.0.2.2:1234 converged "$T/evidence"
for p in desktop server; do
    sed 's|https://payload.example.org/run/|http://10.0.2.2:1234/|' "$T/evidence/profile-$p.tsv" > "$T/local.tsv"
    cmp "$T/local.tsv" "$T/data/ncz-payload/profile-$p.tsv"
done
cmp "$T/evidence/profile-server.tsv" "$T/server-online.tsv"
echo 'PASS KVM redirects online fetch locations on the copy and retains the release pins as evidence'

desktop_online() {
    NCZ_MEDIUM_VARIANT=converged NCZ_PROFILE=desktop NCZ_PROFILE_MANIFEST="$T/desktop-online.tsv" \
    NCZ_PAYLOAD_DIR="$T/online" NCZ_FETCH_TRANSCRIPT="$T/desktop.log" sh "$ROOT/preseed/ncz-fetch-payload.sh"
}
for file in desktop.overlay-manifest desktop-hotfix.squashfs desktop-hotfix.overlay-manifest; do
    printf '%s bytes\n' "$file" > "$T/media/$file"
done
for file in base.squashfs desktop.squashfs desktop.overlay-manifest desktop-hotfix.squashfs desktop-hotfix.overlay-manifest; do
    printf '%s\t%s\t%s\thttps://payload.example.org/run/%s\n' "$file" "$(pin "$T/media/$file")" \
        "$(size "$T/media/$file")" "$file"
done > "$T/complete.tsv"
for omitted in desktop.squashfs desktop.overlay-manifest desktop-hotfix.squashfs desktop-hotfix.overlay-manifest; do
    awk -F'\t' -v skip="$omitted" '$1 != skip' "$T/complete.tsv" > "$T/desktop-online.tsv"
    if desktop_online >/dev/null 2>&1; then echo "FAIL missing $omitted was accepted" >&2; exit 1; fi
done
grep -v '^desktop-hotfix' "$T/complete.tsv" > "$T/desktop-online.tsv"
desktop_online >/dev/null 2>&1
cp "$T/complete.tsv" "$T/desktop-online.tsv"
desktop_online >/dev/null 2>&1
echo 'PASS Desktop accepts a complete pin set with or without hotfix and rejects an incomplete pair'

mkdir -p "$T/legacy"
printf 'legacy bytes\n' > "$T/legacy/source"
printf 'legacy.squashfs\tfile://%s\t%s\tfile\n' "$T/legacy/source" "$(pin "$T/legacy/source")" > "$T/legacy/manifest"
mkdir -p "$T/legacy/out"
cp "$T/legacy/source" "$T/legacy/out/legacy.squashfs"
NCZ_FETCH_MANIFEST="$T/legacy/manifest" NCZ_PAYLOAD_DIR="$T/legacy/out" \
NCZ_FETCH_TRANSCRIPT="$T/legacy.log" NCZ_FETCH_CONSOLES='/dev/null' \
sh "$ROOT/preseed/ncz-fetch-payload.sh" >/dev/null 2>&1
cmp "$T/legacy/source" "$T/legacy/out/legacy.squashfs"
echo 'PASS legacy fetch manifest behavior is retained'

# aria2c is the first-choice downloader for profile pins when a runnable copy
# is found (NCZ_FETCH_ARIA2C here; aria2c-<arch> beside the helper on a
# medium); wget is the fallback for the same file. A stub stands in for both
# clients, so these cases need no network and no real binary.
mkdir -p "$T/aria"
cat > "$T/aria/aria2c" <<'EOF'
#!/bin/sh
[ "$1" != --version ] || { echo "aria2 version 0.0.0-stub"; exit 0; }
for arg in "$@"; do
    case "$arg" in --dir=*) dir=${arg#--dir=} ;; --out=*) out=${arg#--out=} ;; esac
    url=$arg
done
printf '%s\n' "$url" >> "$ARIA_REQUESTS"
case "$ARIA_MODE" in
    ok) cp "$FETCH_MEDIA/${url##*/}" "$dir/$out" ;;
    fail) printf 'part' > "$dir/$out"; : > "$dir/$out.aria2"; echo "errorCode=22 status=503" ; exit 22 ;;
    wrong) tr 'a-z' 'A-Z' < "$FETCH_MEDIA/${url##*/}" > "$dir/$out" ;;
esac
EOF
printf 'not a program\n' > "$T/aria/broken"
chmod +x "$T/aria/aria2c" "$T/aria/broken"
export ARIA_REQUESTS="$T/aria-requests"
aria_run() {   # aria_run <name> <aria2c path> <mode> [env assignments...]
    local name=$1 bin=$2 mode=$3; shift 3
    rm -rf "$T/$name"; mkdir "$T/$name"
    : > "$FETCH_REQUESTS"; : > "$ARIA_REQUESTS"
    env NCZ_MEDIUM_VARIANT=converged NCZ_PROFILE=server NCZ_PROFILE_MANIFEST="$T/server-online.tsv" \
        NCZ_PAYLOAD_DIR="$T/$name" NCZ_FETCH_TRANSCRIPT="$T/$name.log" NCZ_FETCH_CONSOLES=/dev/null \
        NCZ_FETCH_TMPDIR="$T/$name.tmp" NCZ_FETCH_RETRY_WAIT=0 NCZ_FETCH_THROTTLE_WAIT=0 \
        NCZ_FETCH_ARIA2C="$bin" ARIA_MODE="$mode" "$@" sh "$ROOT/preseed/ncz-fetch-payload.sh" >/dev/null 2>&1
}
delivered() {   # every pinned file is in place with its pinned bytes, and nothing else is
    local name=$1 f
    for f in base.squashfs ncz-assets-amd64.tar.gz ncz-pool-amd64.tar.gz; do cmp -s "$T/media/$f" "$T/$name/$f" || return 1; done
    [ "$(ls -A "$T/$name" | wc -l)" = 3 ]
}

aria_run a-ok "$T/aria/aria2c" ok
delivered a-ok
cmp "$ARIA_REQUESTS" "$T/expected"
test ! -s "$FETCH_REQUESTS"
grep -qF '[FETCH] downloader: aria2c (4 connections), fallback GNU wget' "$T/a-ok.log"
ncz_gate_profile_fetched "$T/server-online.tsv" "$T/a-ok.log"
echo 'PASS aria2c fetches every selected pin, wget is not used, no control or partial files remain'

aria_run a-conn "$T/aria/aria2c" ok NCZ_FETCH_CONNECTIONS=64
grep -qF 'aria2c (8 connections)' "$T/a-conn.log"
aria_run a-conn1 "$T/aria/aria2c" ok NCZ_FETCH_CONNECTIONS=0
grep -qF 'aria2c (1 connections)' "$T/a-conn1.log"
echo 'PASS the aria2c connection count is clamped to 1-8'

for missing in "$T/aria/absent" "$T/aria/broken"; do
    aria_run a-missing "$missing" ok
    delivered a-missing
    test ! -s "$ARIA_REQUESTS"
    cmp "$FETCH_REQUESTS" "$T/expected"
    grep -qF '[FETCH] downloader: GNU wget' "$T/a-missing.log"
done
echo 'PASS a missing aria2c, or one that does not run, means wget fetches every pin'

aria_run a-wget "$T/aria/aria2c" ok NCZ_FETCH_DOWNLOADER=wget
delivered a-wget
test ! -s "$ARIA_REQUESTS"
cmp "$FETCH_REQUESTS" "$T/expected"
echo 'PASS NCZ_FETCH_DOWNLOADER=wget never starts aria2c'

aria_run a-fail "$T/aria/aria2c" fail
delivered a-fail
cmp "$FETCH_REQUESTS" "$T/expected"
test "$(grep -cF 'base.squashfs aria2c run' "$T/a-fail.log")" = 4   # two runs: a start and a failed line each
grep -qF '[FETCH] BACKOFF base.squashfs: the server answered HTTP 429/503' "$T/a-fail.log"
grep -qF '[FETCH] BACKOFF base.squashfs: reducing aria2c from 4 connections to 1' "$T/a-fail.log"
grep -qF 'base.squashfs: discarding the multi-connection partial file' "$T/a-fail.log"
test "$(grep -cF 'falling back to wget' "$T/a-fail.log")" = 3
echo 'PASS a failing aria2c backs off on 429/503, reduces connections and falls back to wget per file'

aria_run a-wrong "$T/aria/aria2c" wrong
delivered a-wrong
grep -qF 'base.squashfs: the aria2c result failed its size or sha256 check; discarding it' "$T/a-wrong.log"
cmp "$FETCH_REQUESTS" "$T/expected"
echo 'PASS an aria2c result with the wrong sha256 is discarded and fetched again by wget'

sed 's/\t[0-9a-f]\{64\}\t/\t3333333333333333333333333333333333333333333333333333333333333333\t/' \
    "$T/server-online.tsv" > "$T/wrong-pin.tsv"
if aria_run a-badpin "$T/aria/aria2c" ok NCZ_PROFILE_MANIFEST="$T/wrong-pin.tsv"; then
    echo 'FAIL a wrong sha256 pin was accepted' >&2; exit 1
fi
grep -qF 'two complete downloads failed the sha256 check; giving up on this file' "$T/a-badpin.log"
grep -qF '[FETCH] FATAL: profile payload fetch failed' "$T/a-badpin.log"
test -z "$(ls -A "$T/a-badpin")"
echo 'PASS a wrong sha256 pin is rejected by both clients and nothing is installed'
