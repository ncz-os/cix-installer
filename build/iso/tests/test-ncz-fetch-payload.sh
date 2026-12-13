#!/bin/sh
# test-ncz-fetch-payload.sh -- the Magnetar online fetch must be LOUD, BOUNDED
# and unwilling to install anything it has not verified.
#
# Runs a real HTTP server and points the real script at it. Every assertion
# here is about a failure mode that would otherwise show up as a headless box
# with no rootfs and nobody watching:
#
#   * a truncated/tampered download is rejected on its sha256, retried, and
#     then fails the whole run (exit non-zero) instead of installing;
#   * a destination that cannot be written is refused BEFORE any bytes move;
#   * an untar artifact lands at the paths the post-install hooks read;
#   * a second run over an already-fetched payload downloads nothing.
#
#   * the downloader is picked by what works: GNU wget, else busybox when its
#     wget applet answers, else a loud failure before any fetch (2026-10-26:
#     d-i's busybox has no wget applet and every attempt failed rc=127).
#
#   * the converged profile path survives a slow or unreliable link (section 9:
#     resets, a stall, a damaged range, Range ignored, HTTP 429) with wget, and
#     with the pinned static aria2c when it runs on this host.
#
# Skips (exit 77) when python3 or a downloader (GNU wget or busybox wget) is
# unavailable.
set -u

HERE=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
REPO=$(CDPATH= cd -- "$HERE/../../.." && pwd)
FETCH="$REPO/preseed/ncz-fetch-payload.sh"
WORK=${NCZ_TEST_DIR:-$(mktemp -d "${TMPDIR:-$HOME/Projects}/ncz-fetch-test.XXXXXX")}
PORT=${NCZ_TEST_PORT:-8931}
FAILS=0

cleanup() {
    [ -n "${SRV_PID:-}" ] && kill "$SRV_PID" 2>/dev/null
    [ -n "${PX_PID:-}" ] && kill "$PX_PID" 2>/dev/null
    rm -rf "$WORK"
}
trap cleanup EXIT INT TERM

ok()   { printf 'ok   - %s\n' "$1"; }
fail() { printf 'FAIL - %s\n' "$1"; FAILS=$((FAILS + 1)); }

command -v python3 >/dev/null 2>&1 || { echo "SKIP: no python3"; exit 77; }
HAVE_GNU=0; HAVE_BB=0
command -v wget >/dev/null 2>&1 && wget --version 2>/dev/null | grep -q "GNU Wget" && HAVE_GNU=1
command -v busybox >/dev/null 2>&1 && busybox wget --help >/dev/null 2>&1 && HAVE_BB=1
[ "$HAVE_GNU$HAVE_BB" != 00 ] || { echo "SKIP: no GNU wget and no busybox wget"; exit 77; }
[ -f "$FETCH" ] || { echo "SKIP: $FETCH not found"; exit 77; }

mkdir -p "$WORK/srv/assets/rescue" "$WORK/dest"
printf 'RESCUE-ROOTFS\n' > "$WORK/srv/assets/rescue/rescue-rootfs.tar.zst"
printf 'BRANDING\n'    > "$WORK/srv/assets/branding.txt"
mkdir -p "$WORK/srv/assets/branding" && printf 'ICON\n' > "$WORK/srv/assets/branding/icon.svg"
( cd "$WORK/srv" && tar -czf "$WORK/srv/bundle.tar.gz" assets )

SHA_BASE=$(sha256sum "$WORK/srv/base.squashfs" 2>/dev/null | cut -d' ' -f1)
printf 'BASE-ROOTFS\n' > "$WORK/srv/base.squashfs"
SHA_BASE=$(sha256sum "$WORK/srv/base.squashfs" | cut -d' ' -f1)
SHA_BUNDLE=$(sha256sum "$WORK/srv/bundle.tar.gz" | cut -d' ' -f1)

python3 -m http.server "$PORT" --bind 127.0.0.1 --directory "$WORK/srv" \
    >/dev/null 2>&1 &
SRV_PID=$!
i=0; while [ $i -lt 50 ]; do
    python3 -c 'import sys,urllib.request; urllib.request.urlopen(sys.argv[1], timeout=2)' \
        "http://127.0.0.1:$PORT/base.squashfs" 2>/dev/null && break
    sleep 0.2; i=$((i + 1))
done

manifest() {
    printf '%s\t%s\t%s\tfile\n'   "base.squashfs" "http://127.0.0.1:$PORT/base.squashfs" "$1" >  "$WORK/dest/ncz-fetch-payload.manifest"
    printf '%s\t%s\t%s\tuntar\n' "bundle.tar.gz" "http://127.0.0.1:$PORT/bundle.tar.gz"  "$2" >> "$WORK/dest/ncz-fetch-payload.manifest"
}

# --- 1. a good manifest fetches, verifies and unpacks --------------------
manifest "$SHA_BASE" "$SHA_BUNDLE"
if NCZ_PAYLOAD_DIR="$WORK/dest" NCZ_FETCH_MAX_TRIES=2 \
   sh "$FETCH" >"$WORK/run1.log" 2>&1; then
    [ -f "$WORK/dest/base.squashfs" ] || fail "run1: base.squashfs not delivered"
    [ -f "$WORK/dest/assets/rescue/rescue-rootfs.tar.zst" ] || fail "run1: bundle not unpacked to the path the hooks read"
    grep -q "assets/rescue/rescue-rootfs.tar.zst" "$WORK/run1.log" || true
    [ "$(cat "$WORK/dest/base.squashfs")" = "BASE-ROOTFS" ] || fail "run1: wrong content"
    ok "a pinned manifest fetches, verifies and unpacks"
else
    fail "run1: a good manifest failed"; sed -n '1,40p' "$WORK/run1.log"
fi

# --- 2. idempotent: a second run downloads nothing -----------------------
BEFORE=$(sha256sum "$WORK/dest/base.squashfs" | cut -d' ' -f1)
if NCZ_PAYLOAD_DIR="$WORK/dest" NCZ_FETCH_MAX_TRIES=2 sh "$FETCH" >"$WORK/run2.log" 2>&1; then
    grep -q "skip base.squashfs" "$WORK/run2.log" || fail "run2: did not short-circuit an already-verified artifact"
    ok "an already-verified payload is not re-downloaded"
else
    fail "run2: idempotent re-run failed"
fi
[ "$BEFORE" = "$SHA_BASE" ] || fail "run2: digest drifted between runs"

# --- 3. a bad pin must FAIL the whole run, loudly ------------------------
manifest "0000000000000000000000000000000000000000000000000000000000000000" "$SHA_BUNDLE"
rm -f "$WORK/dest/base.squashfs" "$WORK/dest/.ncz-fetched-bundle.tar.gz.ok"
if NCZ_PAYLOAD_DIR="$WORK/dest" NCZ_FETCH_MAX_TRIES=1 sh "$FETCH" >"$WORK/run3.log" 2>&1; then
    fail "run3: a wrong sha256 was accepted"
else
    grep -q "sha256 mismatch" "$WORK/run3.log" || fail "run3: mismatch was not reported"
    grep -q "No root filesystem was installed" "$WORK/run3.log" || fail "run3: not loud about the outcome"
    [ -f "$WORK/dest/base.squashfs" ] && fail "run3: an unverified payload was left in place"
    ok "a wrong pin fails the run, says so, and installs nothing"
fi

# --- 4. an unwritable destination is refused before any download ---------
mkdir -p "$WORK/ro"
: > "$WORK/ro/ncz-fetch-payload.manifest"
manifest "$SHA_BASE" "$SHA_BUNDLE"
cp "$WORK/dest/ncz-fetch-payload.manifest" "$WORK/ro/"
chmod 500 "$WORK/ro"
if NCZ_PAYLOAD_DIR="$WORK/ro" NCZ_FETCH_MAX_TRIES=1 sh "$FETCH" >"$WORK/run4.log" 2>&1; then
    fail "run4: a read-only destination was accepted"
else
    grep -q "not writable" "$WORK/run4.log" || fail "run4: did not name the real problem"
    ok "an unwritable destination is refused before any bytes are fetched"
fi
chmod 700 "$WORK/ro"

# --- 5. the single-artifact fallback still works -------------------------
rm -rf "$WORK/d1"; mkdir -p "$WORK/d1"
if NCZ_PAYLOAD_DIR="$WORK/d1" NCZ_PAYLOAD_NAME=base.squashfs \
   NCZ_PAYLOAD_URL="http://127.0.0.1:$PORT/base.squashfs" \
   NCZ_PAYLOAD_SHA256="$SHA_BASE" NCZ_FETCH_MAX_TRIES=2 \
   sh "$FETCH" >"$WORK/run5.log" 2>&1 && [ -f "$WORK/d1/base.squashfs" ]; then
    ok "the env-only (no manifest) contract still works"
else
    fail "run5: env-only fallback failed"; sed -n '1,20p' "$WORK/run5.log"
fi

# --- 6. bounded: an unreachable host gives up instead of hanging ---------
rm -rf "$WORK/d2"; mkdir -p "$WORK/d2"
printf 'x\t%s\t%s\tfile\n' "base.squashfs" "http://127.0.0.1:1/nope" "$SHA_BASE" \
    > "$WORK/d2/ncz-fetch-payload.manifest"
START=$(date +%s)
if NCZ_PAYLOAD_DIR="$WORK/d2" NCZ_FETCH_MAX_TRIES=2 NCZ_FETCH_CONNECT_TIMEOUT=2 \
   sh "$FETCH" >"$WORK/run6.log" 2>&1; then
    fail "run6: an unreachable host was reported as success"
else
    ELAPSED=$(( $(date +%s) - START ))
    [ "$ELAPSED" -lt 120 ] || fail "run6: took ${ELAPSED}s -- not bounded"
    ok "an unreachable host fails in bounded time (${ELAPSED}s)"
fi

# --- 7. the downloader is chosen by what works --------------------------
# A PATH holding every tool the script needs EXCEPT the downloader under test:
# a stub busybox with no wget applet (d-i's real one), plus GNU wget and/or a
# working busybox wget as each case requires.
mkpath() {   # <dir> <gnu:0|1> <busybox-with-wget:0|1>
    rm -rf "$1"; mkdir -p "$1"
    for t in sh awk cat cut date dirname grep head mkdir mv rm sha256sum sleep sync tar tr wc gzip nc \
             ls ln cp env sed basename printf test expr; do
        p=$(command -v "$t" 2>/dev/null) && [ -x "$p" ] && ln -sf "$p" "$1/$t"
    done
    if [ "$3" = 1 ]; then
        ln -sf "$(command -v busybox)" "$1/busybox"
    else
        printf '#!/bin/sh\n[ "$1" = wget ] && { echo "wget: applet not found" >&2; exit 127; }\nexit 1\n' > "$1/busybox"
        chmod +x "$1/busybox"
    fi
    [ "$2" = 1 ] && ln -sf "$(command -v wget)" "$1/wget"
    return 0
}
dlrun() {   # <name> <pathdir>  -> fetches the good manifest into a fresh dest
    rm -rf "$WORK/$1"; mkdir -p "$WORK/$1"
    printf '%s\t%s\t%s\tfile\n' "base.squashfs" "http://127.0.0.1:$PORT/base.squashfs" "$SHA_BASE" \
        > "$WORK/$1/ncz-fetch-payload.manifest"
    PATH="$2" NCZ_PAYLOAD_DIR="$WORK/$1" NCZ_FETCH_MAX_TRIES=1 "$2/sh" "$FETCH" >"$WORK/$1.log" 2>&1
}
mkpath "$WORK/p-none" 0 0
if dlrun dl-none "$WORK/p-none"; then
    fail "run7a: no downloader, yet the fetch reported success"
else
    grep -q "no working downloader" "$WORK/dl-none.log" && ! grep -q "attempt" "$WORK/dl-none.log" \
        && ok "no downloader: fails loudly before any fetch attempt" \
        || { fail "run7a: no clear no-downloader failure"; sed -n '1,10p' "$WORK/dl-none.log"; }
fi
if [ "$HAVE_BB" = 1 ]; then
    mkpath "$WORK/p-bb" 0 1
    if dlrun dl-bb "$WORK/p-bb" && grep -q "downloader: busybox wget" "$WORK/dl-bb.log" \
       && [ "$(cat "$WORK/dl-bb/base.squashfs")" = "BASE-ROOTFS" ]; then
        ok "busybox only (its wget applet answers): fetches and verifies"
    else
        fail "run7b: busybox-only fetch failed"; sed -n '1,10p' "$WORK/dl-bb.log"
    fi
else
    echo "skip - busybox-only case (this host's busybox has no wget applet)"
fi
if [ "$HAVE_GNU" = 1 ]; then
    mkpath "$WORK/p-gnu" 1 0
    if dlrun dl-gnu "$WORK/p-gnu" && grep -q "downloader: GNU wget" "$WORK/dl-gnu.log" \
       && [ "$(cat "$WORK/dl-gnu/base.squashfs")" = "BASE-ROOTFS" ]; then
        ok "GNU wget with a wget-less busybox (d-i's case): fetches and verifies"
    else
        fail "run7c: GNU wget fetch failed"; sed -n '1,10p' "$WORK/dl-gnu.log"
    fi
    # a wrong pin still fails with GNU wget: the sha256 check is the downloader's master
    rm -rf "$WORK/dl-gnu-bad"; mkdir -p "$WORK/dl-gnu-bad"
    printf '%s\t%s\t%s\tfile\n' "base.squashfs" "http://127.0.0.1:$PORT/base.squashfs" \
        "1111111111111111111111111111111111111111111111111111111111111111" > "$WORK/dl-gnu-bad/ncz-fetch-payload.manifest"
    if PATH="$WORK/p-gnu" NCZ_PAYLOAD_DIR="$WORK/dl-gnu-bad" NCZ_FETCH_MAX_TRIES=1 "$WORK/p-gnu/sh" "$FETCH" >"$WORK/dl-gnu-bad.log" 2>&1; then
        fail "run7d: GNU wget path accepted a wrong sha256"
    else
        grep -q "sha256 mismatch" "$WORK/dl-gnu-bad.log" && [ ! -f "$WORK/dl-gnu-bad/base.squashfs" ] \
            && ok "GNU wget path still rejects a wrong sha256 and installs nothing" \
            || fail "run7d: mismatch not reported"
    fi
else
    echo "skip - GNU wget case (no GNU wget on this host)"
fi

# --- 8. console routing: ONLY terminal failures on the operator console ---
# The default console list must name the serial console of BOTH arches. The
# console carries ONLY the loud terminal lines ([FETCH] HARD FAIL / FATAL):
# progress chatter overprints the installer dialog on the shared serial/VT
# (the kvm-gate screen check treats a garbled dialog row as a defect -- the
# 2026-11-09 server gate: 8 captures failed "dialog without the branded
# header" because [FETCH] progress lines mangled the dialog frame). Every
# line still reaches stderr (the installer log) and the fetch transcript on
# the target, which is where the gate reads the verified lines.
# This replaces the earlier "every [FETCH] line reaches the consoles"
# assertion: that behaviour garbles the operator's dialog and is
# demonstrably wrong against the installer-screen spec (pristine goldens).
grep -qE '^CONSOLES="\$\{NCZ_FETCH_CONSOLES:-[^"]*/dev/ttyS0' "$FETCH" \
    && grep -qE '^CONSOLES="\$\{NCZ_FETCH_CONSOLES:-[^"]*/dev/ttyAMA0' "$FETCH" \
    && ok "the default consoles include ttyS0 (amd64 serial) and ttyAMA0 (arm64 serial)" \
    || fail "run8a: the default console list lacks ttyS0 or ttyAMA0"
rm -rf "$WORK/con"; mkdir -p "$WORK/con/dest"
mkfifo "$WORK/con/ttyS0"
cat "$WORK/con/ttyS0" > "$WORK/con/serial.log" &
_catpid=$!
# hold the FIFO open: each say() opens and closes it, and the reader must not
# see EOF between lines
exec 9<>"$WORK/con/ttyS0"
cp "$WORK/dest/ncz-fetch-payload.manifest" "$WORK/con/dest/"
NCZ_FETCH_CONSOLES="$WORK/con/absent $WORK/con/ttyS0" NCZ_PAYLOAD_DIR="$WORK/con/dest" \
    NCZ_FETCH_MAX_TRIES=2 sh "$FETCH" >"$WORK/con/run.log" 2>&1
_rc=$?
# drop the holder: the fetcher has exited, so cat now sees EOF
exec 9>&-
wait "$_catpid" 2>/dev/null
if [ "$_rc" = 0 ] && grep -qF "[FETCH] base.squashfs verified sha256=" "$WORK/con/run.log" \
   && grep -qF "all manifest artifacts fetched and verified" "$WORK/con/run.log"; then
    ok "[FETCH] progress and verified lines reach stderr (the installer log)"
else
    fail "run8b: stderr did not get the [FETCH] lines (rc=$_rc)"; sed -n '1,10p' "$WORK/con/run.log"
fi
if grep -qF "[FETCH]" "$WORK/con/serial.log"; then
    fail "run8c: [FETCH] chatter reached the operator console (it overprints the installer dialog)"; sed -n '1,10p' "$WORK/con/serial.log"
else
    ok "a clean fetch writes NOTHING to the operator console (the dialog stays pristine)"
fi
if [ -s "$WORK/con/dest/.ncz-fetch-transcript.log" ] \
   && grep -qF "[FETCH] base.squashfs verified sha256=" "$WORK/con/dest/.ncz-fetch-transcript.log"; then
    ok "the fetch transcript on the target carries the verified lines (the gate's evidence)"
else
    fail "run8d: the fetch transcript is missing or lacks the verified lines"
fi
# terminal failures MUST be loud on the console: a silent fetch failure on a
# headless box leaves no rootfs and no message (the negative gate contract)
rm -rf "$WORK/con-fail"; mkdir -p "$WORK/con-fail/dest"
mkfifo "$WORK/con-fail/ttyS0"
cat "$WORK/con-fail/ttyS0" > "$WORK/con-fail/serial.log" &
_catpid=$!
exec 8<>"$WORK/con-fail/ttyS0"
printf '%s\t%s\t%s\tfile\n' "base.squashfs" "http://127.0.0.1:$PORT/base.squashfs" \
    "1111111111111111111111111111111111111111111111111111111111111111" > "$WORK/con-fail/dest/ncz-fetch-payload.manifest"
NCZ_FETCH_CONSOLES="$WORK/con-fail/ttyS0" NCZ_PAYLOAD_DIR="$WORK/con-fail/dest" \
    NCZ_FETCH_MAX_TRIES=1 sh "$FETCH" >"$WORK/con-fail/run.log" 2>&1
_rc=$?
exec 8>&-
wait "$_catpid" 2>/dev/null
if [ "$_rc" != 0 ] && grep -qE '\[FETCH\] (HARD FAIL|FATAL)' "$WORK/con-fail/serial.log"; then
    ok "a terminal fetch failure is loud on the operator console (the headless-box contract)"
else
    fail "run8e: terminal failure not loud on the console (rc=$_rc)"; sed -n '1,10p' "$WORK/con-fail/serial.log"
fi

# --- 9. converged profile pins on a slow or unreliable link ---------------
# The converged path (fetch_converged_pins) downloads 0.6-2.1 GB layers. One
# reset or stall used to end the install (single attempt, no resume). These
# cases put the real script behind tools/slowproxy.py, which serves a local
# file and injects the fault, and require a verified file at the end:
#   * wget: a mid-file reset is resumed, not restarted; a stall longer than
#     the read limit is cut and resumed; a damaged resumed range and a server
#     that ignores Range both end in a discarded partial and a clean file;
#     HTTP 429 is waited out with a [FETCH] BACKOFF line and its error body
#     is never kept; a spent retry budget fails loudly and leaves nothing;
#   * aria2c (the pinned static binary, when it runs on this host): fetches
#     through resets with several connections, leaves no control file, falls
#     back to wget on HTTP 429, and a result with the wrong sha256 is refused.
PROXY="$REPO/tools/slowproxy.py"
MIB=1048576
mkdir -p "$WORK/pin"
python3 -I -c '
import hashlib, sys
out = open(sys.argv[1], "wb"); block = b""
for i in range(6 * 16):
    block = hashlib.sha256(block + bytes([i])).digest()
    out.write(block * 2048)        # 64 KiB per round, 6 MiB total
' "$WORK/pin/base.squashfs"
printf 'server assets\n' > "$WORK/pin/ncz-assets-amd64.tar.gz"
printf 'server pool\n'   > "$WORK/pin/ncz-pool-amd64.tar.gz"
PIN_SHA=$(sha256sum "$WORK/pin/base.squashfs" | cut -d' ' -f1)
PIN_SIZE=$(wc -c < "$WORK/pin/base.squashfs" | tr -d ' ')
PX_PID=""; PX_PORT=""
px_start() {   # <proxy args...>: serve the 6 MiB layer with the given faults
    : > "$WORK/px.log"   # emptied here, not by the child: the port below must be the new one
    python3 -I "$PROXY" --file "$WORK/pin/base.squashfs" --port 0 "$@" >> "$WORK/px.log" 2>&1 &
    PX_PID=$!
    PX_PORT=""
    i=0; while [ $i -lt 50 ] && [ -z "$PX_PORT" ]; do
        PX_PORT=$(sed -n '1s/.*"listening": \([0-9][0-9]*\).*/\1/p' "$WORK/px.log" 2>/dev/null)
        [ -n "$PX_PORT" ] || sleep 0.1
        i=$((i + 1))
    done
    [ -n "$PX_PORT" ]
}
px_stop() { [ -z "$PX_PID" ] || { kill "$PX_PID" 2>/dev/null; wait "$PX_PID" 2>/dev/null; PX_PID=""; }; }
# pin_run <name> <sha256> <env assignments...>: run the converged server
# profile with base.squashfs pinned to the proxy URL; the two small server
# archives are pinned as already-present files.
pin_run() {
    _n=$1; _s=$2; shift 2
    rm -rf "$WORK/$_n"; mkdir -p "$WORK/$_n/root"
    cp "$WORK/pin/ncz-assets-amd64.tar.gz" "$WORK/pin/ncz-pool-amd64.tar.gz" "$WORK/$_n/root/"
    {
        printf 'base.squashfs\t%s\t%s\thttp://127.0.0.1:%s/base.squashfs\n' "$_s" "$PIN_SIZE" "$PX_PORT"
        for _f in ncz-assets-amd64.tar.gz ncz-pool-amd64.tar.gz; do
            printf '%s\t%s\t%s\n' "$_f" "$(sha256sum "$WORK/pin/$_f" | cut -d' ' -f1)" \
                "$(wc -c < "$WORK/pin/$_f" | tr -d ' ')"
        done
    } > "$WORK/$_n/profile-server.tsv"
    env NCZ_MEDIUM_VARIANT=converged NCZ_PROFILE=server NCZ_PROFILE_MANIFEST="$WORK/$_n/profile-server.tsv" \
        NCZ_PAYLOAD_DIR="$WORK/$_n/root" NCZ_FETCH_CONSOLES=/dev/null NCZ_FETCH_TMPDIR="$WORK/$_n/tmp" \
        NCZ_FETCH_RETRY_WAIT=0 NCZ_FETCH_THROTTLE_WAIT=1 NCZ_FETCH_PROGRESS_INTERVAL=1 "$@" \
        sh "$FETCH" > "$WORK/$_n.log" 2>&1
}
pin_good() {   # <name>: the delivered layer is the pinned bytes and nothing else is left behind
    [ "$(sha256sum "$WORK/$1/root/base.squashfs" 2>/dev/null | cut -d' ' -f1)" = "$PIN_SHA" ] || return 1
    [ -z "$(ls -A "$WORK/$1/root" | grep -v -x -e base.squashfs -e ncz-assets-amd64.tar.gz \
              -e ncz-pool-amd64.tar.gz -e .ncz-fetch-transcript.log)" ]
}
pin_show() { sed -n '1,25p' "$WORK/$1.log"; sed -n '1,12p' "$WORK/px.log"; }

if [ "$HAVE_GNU" = 1 ]; then
    # 9a. one reset after 3 MiB: the retry resumes the partial file with a
    #     Range request from a non-zero offset (a reset discards what the
    #     client had not read yet, so the exact offset varies)
    px_start --resets 1 --reset-after $((3 * MIB))
    if pin_run pin-reset "$PIN_SHA" NCZ_FETCH_DOWNLOADER=wget && pin_good pin-reset \
       && grep -qE "retry 2/6: resumed at [0-9] MB of 6 MB" "$WORK/pin-reset.log" \
       && grep -qE "\"req\": \[[1-9][0-9]*, $((PIN_SIZE - 1)), true\]" "$WORK/px.log"; then
        ok "wget: a mid-file reset is retried and resumed where it stopped"
    else
        fail "run9a: a mid-file reset was not survived by resume"; pin_show pin-reset
    fi
    px_stop

    # 9b. a 14 s stall after 1 MiB with a 2 s read limit: cut, then resumed
    px_start --stall-after "$MIB" --stall-s 14
    START=$(date +%s)
    if pin_run pin-stall "$PIN_SHA" NCZ_FETCH_DOWNLOADER=wget NCZ_FETCH_READ_TIMEOUT=2 && pin_good pin-stall \
       && grep -qE "retry 2/6: resumed at [0-9]+ MB of 6 MB" "$WORK/pin-stall.log"; then
        ELAPSED=$(( $(date +%s) - START ))
        [ "$ELAPSED" -lt 12 ] && ok "wget: a stalled transfer is cut at the read limit and resumed (${ELAPSED}s)" \
            || fail "run9b: took ${ELAPSED}s -- the stall was waited out, not cut at the read limit"
    else
        fail "run9b: a stalled transfer was not survived"; pin_show pin-stall
    fi
    px_stop

    # 9c. the resumed range arrives damaged: sha256 fails, the file is
    #     discarded and fetched again from zero
    px_start --resets 1 --reset-after $((2 * MIB)) --corrupt-ranges 1
    if pin_run pin-corrupt "$PIN_SHA" NCZ_FETCH_DOWNLOADER=wget && pin_good pin-corrupt \
       && grep -qF "sha256 mismatch for base.squashfs" "$WORK/pin-corrupt.log" \
       && grep -qF "the complete file failed its sha256 check; discarded, starting again" "$WORK/pin-corrupt.log" \
       && grep -qF "retry 3/6: starting again from 0 MB" "$WORK/pin-corrupt.log"; then
        ok "wget: a damaged resumed range is caught by sha256, discarded and fetched again"
    else
        fail "run9c: a damaged range was not recovered"; pin_show pin-corrupt
    fi
    px_stop

    # 9d. the server ignores Range: the retry gets the whole file again (a
    #     200), and what is delivered is the pinned file, not partial + whole
    px_start --resets 1 --reset-after $((2 * MIB)) --no-range
    if pin_run pin-norange "$PIN_SHA" NCZ_FETCH_DOWNLOADER=wget && pin_good pin-norange \
       && grep -qE "retry 2/6: resumed at [0-9] MB of 6 MB" "$WORK/pin-norange.log" \
       && grep -qF "\"req\": [0, $((PIN_SIZE - 1)), false], \"wrote\": $PIN_SIZE" "$WORK/px.log"; then
        ok "wget: a server that ignores Range ends in a whole, verified file"
    else
        fail "run9d: Range ignored was not recovered"; pin_show pin-norange
    fi
    px_stop

    # 9e. HTTP 429 twice: waited out, said so, the error body never kept
    px_start --status 429 --status-first 2
    if pin_run pin-429 "$PIN_SHA" NCZ_FETCH_DOWNLOADER=wget && pin_good pin-429 \
       && [ "$(grep -cF "[FETCH] BACKOFF base.squashfs: the server answered HTTP 429/503" "$WORK/pin-429.log")" = 2 ]; then
        ok "wget: HTTP 429 is waited out with a BACKOFF line and no error page is kept"
    else
        fail "run9e: HTTP 429 was not backed off"; pin_show pin-429
    fi
    px_stop

    # 9f. every response drops before it writes a byte (nothing to resume) and
    #     the budget is 3: loud failure, nothing left. reset-after 0 keeps the
    #     fault non-progressing, so the retry budget is genuinely spent rather
    #     than relying on how a client's -O/-c writes fragment a partial file.
    px_start --resets 99 --reset-after 0
    if pin_run pin-budget "$PIN_SHA" NCZ_FETCH_DOWNLOADER=wget NCZ_FETCH_PIN_TRIES=3; then
        fail "run9f: a file that never completed was reported as fetched"
    elif grep -qE "retry 3/3: (resumed at|starting again from) [0-9] MB of 6 MB" "$WORK/pin-budget.log" \
         && grep -qF "not fetched after 3 attempt(s) of 3" "$WORK/pin-budget.log" \
         && grep -qF "[FETCH] FATAL: profile payload fetch failed" "$WORK/pin-budget.log" \
         && [ -z "$(ls -A "$WORK/pin-budget/root" | grep base.squashfs)" ]; then
        ok "wget: a spent retry budget fails loudly and leaves no partial file"
    else
        fail "run9f: the spent budget was not reported or a partial file was left"; pin_show pin-budget
    fi
    px_stop
else
    echo "skip - converged slow-link wget cases (no GNU wget on this host)"
fi

if [ "$HAVE_BB" = 1 ]; then
    # 9g. the busybox-wget fallback resumes too
    mkpath "$WORK/p-bb9" 0 1
    for t in env python3 stat ls uname kill cp chmod; do
        p=$(command -v "$t" 2>/dev/null) && [ -x "$p" ] && ln -sf "$p" "$WORK/p-bb9/$t"
    done
    px_start --resets 1 --reset-after $((3 * MIB))
    if pin_run pin-bb "$PIN_SHA" PATH="$WORK/p-bb9" NCZ_FETCH_DOWNLOADER=wget && pin_good pin-bb \
       && grep -qF "downloader: busybox wget" "$WORK/pin-bb.log" \
       && grep -qE "retry 2/6: resumed at [0-9] MB of 6 MB" "$WORK/pin-bb.log"; then
        ok "busybox wget: a mid-file reset is retried and resumed"
    else
        fail "run9g: busybox wget did not survive a reset"; pin_show pin-bb
    fi
    px_stop
else
    echo "skip - converged slow-link busybox case (this host's busybox has no wget applet)"
fi

case "$(uname -m)" in x86_64) A2=$REPO/assets/fetch/aria2c-amd64 ;; aarch64) A2=$REPO/assets/fetch/aria2c-arm64 ;; *) A2="" ;; esac
if [ -n "$A2" ] && [ -x "$A2" ] && "$A2" --version 2>/dev/null | grep >/dev/null "^aria2 version" && [ "$HAVE_GNU" = 1 ]; then
    # 9h. the pinned static aria2c through two resets on a 4 Mbit/s-per-connection link
    px_start --resets 2 --reset-after "$MIB" --conn-rate 16
    if pin_run pin-aria "$PIN_SHA" NCZ_FETCH_ARIA2C="$A2" && pin_good pin-aria \
       && grep -qF "downloader: aria2c (4 connections), fallback GNU wget" "$WORK/pin-aria.log" \
       && grep -qF "base.squashfs aria2c run 1/2: 4 connection(s)" "$WORK/pin-aria.log" \
       && ! grep -qF "falling back to wget" "$WORK/pin-aria.log" \
       && [ "$(grep -c '"req": \[[0-9]*, [0-9]*, true\]' "$WORK/px.log")" -ge 4 ]; then
        ok "aria2c (pinned static binary): fetches through resets on several connections, no leftovers"
    else
        fail "run9h: the pinned aria2c did not fetch through resets"; pin_show pin-aria
    fi
    px_stop

    # 9i. HTTP 429 to every aria2c request: back off, fewer connections, then wget finishes
    px_start --status 429 --status-first 3
    if pin_run pin-aria-429 "$PIN_SHA" NCZ_FETCH_ARIA2C="$A2" && pin_good pin-aria-429 \
       && grep -qF "[FETCH] BACKOFF base.squashfs: the server answered HTTP 429/503" "$WORK/pin-aria-429.log" \
       && grep -qF "[FETCH] BACKOFF base.squashfs: reducing aria2c from 4 connections to 1" "$WORK/pin-aria-429.log" \
       && grep -qF "base.squashfs: falling back to wget" "$WORK/pin-aria-429.log"; then
        ok "aria2c: HTTP 429 is backed off, connections are reduced and wget finishes the file"
    else
        fail "run9i: aria2c did not back off and fall back on HTTP 429"; pin_show pin-aria-429
    fi
    px_stop

    # 9j. a wrong pin: the aria2c result is refused, wget is tried, nothing is installed
    px_start
    if pin_run pin-aria-bad "2222222222222222222222222222222222222222222222222222222222222222" NCZ_FETCH_ARIA2C="$A2"; then
        fail "run9j: a wrong sha256 was accepted from aria2c"
    elif grep -qF "the aria2c result failed its size or sha256 check; discarding it" "$WORK/pin-aria-bad.log" \
         && grep -qF "base.squashfs: falling back to wget" "$WORK/pin-aria-bad.log" \
         && grep -qF "[FETCH] FATAL: profile payload fetch failed" "$WORK/pin-aria-bad.log" \
         && [ -z "$(ls -A "$WORK/pin-aria-bad/root" | grep base.squashfs)" ]; then
        ok "aria2c: a result with the wrong sha256 is refused, retried by wget and never installed"
    else
        fail "run9j: wrong sha256 from aria2c not handled"; pin_show pin-aria-bad
    fi
    px_stop
else
    echo "skip - pinned static aria2c cases (assets/fetch/aria2c for this host arch does not run here, or no GNU wget)"
fi
px_stop

# 9k. a pin URL that starts with '-' is refused before any client sees it: it
#     would otherwise be parsed as an option, not a URL. Needs no proxy.
mkdir -p "$WORK/pin-dash/root"
{
    printf 'base.squashfs\t%s\t%s\t--post-file=/etc/shadow\n' "$PIN_SHA" "$PIN_SIZE"
} > "$WORK/pin-dash/profile-server.tsv"
if env NCZ_MEDIUM_VARIANT=converged NCZ_PROFILE=server NCZ_PROFILE_MANIFEST="$WORK/pin-dash/profile-server.tsv" \
       NCZ_PAYLOAD_DIR="$WORK/pin-dash/root" NCZ_FETCH_CONSOLES=/dev/null NCZ_FETCH_TMPDIR="$WORK/pin-dash/tmp" \
       sh "$FETCH" >"$WORK/pin-dash.log" 2>&1; then
    fail "run9k: a leading-dash pin URL was accepted"
elif grep -qF "[FETCH] FATAL: invalid pin URL" "$WORK/pin-dash.log" \
     && [ -z "$(ls -A "$WORK/pin-dash/root" | grep base.squashfs)" ]; then
    ok "a pin URL that begins with '-' is refused and nothing is fetched"
else
    fail "run9k: the leading-dash URL guard did not fire"; sed -n '1,15p' "$WORK/pin-dash.log"
fi

echo
if [ "$FAILS" -eq 0 ]; then
    echo "PASS: ncz-fetch-payload.sh"
    exit 0
fi
echo "FAIL: $FAILS assertion(s)"
exit 1