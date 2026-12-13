#!/bin/sh
# ncz-fetch-payload.sh -- Magnetar (NCZ_VARIANT=server) ONLINE payload fetch.
#
# Operator directive 2026-10-16: the Magnetar installer medium carries no
# multi-gigabyte payload. Everything that used to be baked onto the medium is
# pulled over the network at install time and sha256-verified before a single
# byte of it is used. The debootstrap stub (the r159 stub that replaces
# /usr/sbin/debootstrap) calls this script BEFORE it extracts anything, so the
# contract "anything needed during boot is on the medium or fetched BEFORE the
# stub runs" holds.
#
# What is fetched is driven by a MANIFEST the build wrote next to this script:
#
#     <name>\t<url>\t<sha256>\t<mode>        # mode: file | untar
#
# so adding or removing an online artifact is a build-side change, not a change
# to this script. When no manifest is present the script falls back to the
# original single-artifact contract (NCZ_PAYLOAD_URL / NCZ_PAYLOAD_SHA256 /
# NCZ_PAYLOAD_NAME), which is still what the base.squashfs-only media uses.
#
# Design constraints (all verified against the tree, none assumed):
#  - GNU wget (d-i's wget-udeb), else a busybox with a wget applet, is the
#    client that must always work. The converged profile path also uses the
#    pinned static aria2c beside this script when it is present and runs (see
#    "pinned-file download" below); wget stays the fallback for every file.
#  - the payload read path in the stub probes several dirs, so writing the
#    fetched tree into one of them is additive.
#
# SAFETY: this is the stage that decides whether a rootfs is trustworthy, so it
#  - verifies sha256 BEFORE handing the file on. A truncated or tampered
#    download must fail, never install.
#  - fails LOUDLY and BOUNDED. On a headless box there is nobody watching the
#    screen, so a silent hang is the worst possible outcome. Every failure path
#    writes to the serial console and exits non-zero.
#  - resumes with HTTP Range so a dropped link does not restart the fetch.
#  - is idempotent: an artifact already present with the pinned digest is
#    skipped, so a re-run of the install does not re-download gigabytes.
#  - every destination is checked to be writable BEFORE anything is fetched.
#    The medium is mounted read-only; a fetch into it would fail halfway and
#    leave a half-written tree that the next run would trust.

set -u

# Serial failure visibility on BOTH arm64 (Sky1 / O6N / MS-R1:
# the PL011 debug UART is ttyAMA0) and amd64 (the 16550 serial console
# ttyS0 of a headless server, and the on-screen console tty0 of a T2 box;
# d-i's own serial sidecar is diag-console.sh, not this script).
# The server medium is headless, so a FAILURE that lands on only some of the
# consoles is a silent box. ttyS0 was missing until 2026-10-26: on an amd64
# server (and the amd64 KVM gate, whose serial is ttyS0) no [FETCH] line
# reached the serial console at all. /dev/console is intentionally NOT
# written: it is one of these devices already, and on a d-i that reopened
# console the write would disturb the installer's console device.
# 2026-11-09: the consoles get ONLY the loud terminal lines ([FETCH] HARD
# FAIL / [FETCH] FATAL). Progress chatter overprints the installer dialog on
# the shared serial/VT (the kvm-gate screen check fails a garbled dialog row;
# measured: 8 captures failed "dialog without the branded header" because
# [FETCH] lines mangled the d-i progress dialog frame). Every line still goes
# to stderr (the installer log) and to the fetch transcript on the target,
# which is what the gate reads for the verified-lines evidence.
# NCZ_FETCH_CONSOLES overrides the list (tests); entries that are not a
# character device or a FIFO are skipped.
CONSOLES="${NCZ_FETCH_CONSOLES:-/dev/ttyAMA0 /dev/ttyS0 /dev/tty0}"
DEST_DIR="${NCZ_PAYLOAD_DIR:-/cdrom/ncz-payload}"
MANIFEST="${NCZ_FETCH_MANIFEST:-$DEST_DIR/ncz-fetch-payload.manifest}"
# The full [FETCH] transcript lands beside the fetched payload on the target
# (the gate extracts it with debugfs as its fetch evidence; the negative
# gate's no-rootfs assertions do not treat it as an installed rootfs).
TRANSCRIPT="${NCZ_FETCH_TRANSCRIPT:-$DEST_DIR/.ncz-fetch-transcript.log}"
MAX_TRIES="${NCZ_FETCH_MAX_TRIES:-10}"
CONNECT_TIMEOUT="${NCZ_FETCH_CONNECT_TIMEOUT:-10}"
OVERALL_TIMEOUT="${NCZ_FETCH_OVERALL_TIMEOUT:-1800}"
TMPDIR_FETCH="${NCZ_FETCH_TMPDIR:-/tmp}"

# Every line goes to stderr (the r159 stub forwards it to the installer log
# and tells the operator to "see the [FETCH] lines above") and to the fetch
# transcript beside the payload. ONLY the loud terminal lines also go to each
# console that exists, so the installer dialog on the shared serial/VT is
# never overprinted (see the CONSOLES comment above). Writes are independent:
# a console that exists but is not writable must not silence the others, the
# log or the transcript.
say() {
    _line="$*"
    printf '%s\n' "$_line" >&2 2>/dev/null || true
    [ -n "${TRANSCRIPT:-}" ] && printf '%s\n' "$_line" >>"$TRANSCRIPT" 2>/dev/null || true
    case "$_line" in
        "[FETCH] BACKOFF"*) [ "${NCZ_FETCH_CONSOLE_BACKOFF:-0}" = 1 ] || return 0 ;;
        "[FETCH] HARD FAIL"*|"[FETCH] FATAL"*) ;;
        *) return 0 ;;
    esac
    for _c in $CONSOLES; do
        [ -c "$_c" ] || [ -p "$_c" ] || continue
        printf '%s\n' "$_line" 2>/dev/null >>"$_c" || true
    done
}

start=$(date +%s 2>/dev/null || echo 0)
elapsed() { echo $(($(date +%s 2>/dev/null || echo 0) - start)); }

sha_of() {
    if command -v sha256sum >/dev/null 2>&1; then
        sha256sum "$1" 2>/dev/null | cut -d" " -f1
    elif command -v shasum >/dev/null 2>&1; then
        shasum -a 256 "$1" 2>/dev/null | cut -d" " -f1
    else
        echo ""
    fi
}

verify() {
    got=$(sha_of "$1")
    [ -n "$got" ] || { say "[FETCH] FAIL: no sha256 tool available; refusing to use an unverified payload"; return 1; }
    if [ "$got" != "$2" ]; then
        say "[FETCH] FAIL: sha256 mismatch for $3"
        say "[FETCH]   expected $2"
        say "[FETCH]   got      $got"
        return 1
    fi
    return 0
}

verify_size() {
    _size=$(wc -c < "$1" 2>/dev/null | tr -d ' ')
    [ -n "$_size" ] && [ "$_size" = "$2" ] || {
        say "[FETCH] FAIL: size mismatch for $3 (expected $2, got ${_size:-unknown})"
        return 1
    }
}

safe_relative_path() {
    case "$1" in ''|/*|.|../*|*/../*|*/..|*//*|*[!A-Za-z0-9._/-]*) return 1 ;; esac
    return 0
}

# Converged pin rows are: relative path<TAB>sha256<TAB>size[<TAB>URL].
# The profile's rows are the complete allow-list; an empty URL means the file
# must already be present on the medium. Only these three/four fields are used.
fetch_converged_pins() {
    _manifest=$1
    _destroot=$2
    [ -r "$_manifest" ] || { say "[FETCH] FATAL: profile pin file is unavailable"; return 1; }
    _tab=$(printf '\t')
    _count=0
    _base=0 _assets=0 _pool=0 _desktop=0 _overlay=0 _hotfix=0 _hotfix_overlay=0
    while IFS="$_tab" read -r _path _sha _size _url; do
        case "$_path" in ''|\#*) continue ;; esac
        safe_relative_path "$_path" || { say "[FETCH] FATAL: invalid profile pin path"; return 1; }
        case "$_path" in
            base.squashfs) _base=1 ;;
            */base.squashfs) _base=1 ;;
        esac
        if [ "$_profile" = server ]; then
            case "$_path" in
                *desktop*|*Desktop*) say "[FETCH] FATAL: server pin set contains a desktop path"; return 1 ;;
                base.squashfs|*/base.squashfs) : ;;
                ncz-assets-*.tar.gz|*/ncz-assets-*.tar.gz) _assets=1 ;;
                ncz-pool-*.tar.gz|*/ncz-pool-*.tar.gz) _pool=1 ;;
                *) say "[FETCH] FATAL: unexpected server profile layer $_path"; return 1 ;;
            esac
        else
            case "${_path##*/}" in
                base.squashfs) : ;;
                desktop.squashfs) _desktop=1 ;;
                desktop.overlay-manifest) _overlay=1 ;;
                desktop-hotfix.squashfs) _hotfix=1 ;;
                desktop-hotfix.overlay-manifest) _hotfix_overlay=1 ;;
                *) say "[FETCH] FATAL: unexpected desktop profile layer $_path"; return 1 ;;
            esac
        fi
        case "$_sha" in *[!a-fA-F0-9]*|'') say "[FETCH] FATAL: invalid profile pin digest"; return 1 ;; esac
        [ "${#_sha}" = 64 ] || { say "[FETCH] FATAL: invalid profile pin digest"; return 1; }
        case "$_size" in ''|*[!0-9]*) say "[FETCH] FATAL: invalid profile pin size"; return 1 ;; esac
        # The URL is passed as a bare positional token to wget/aria2c, so a
        # leading dash would be read as an option. Keep the trust boundary
        # explicit: a pin URL never starts with '-'.
        case "$_url" in
            -*) say "[FETCH] FATAL: invalid pin URL"; return 1 ;;
        esac
        _file="$_destroot/$_path"
        if [ -n "${_url:-}" ]; then
            mkdir -p "$(dirname "$_file")" || return 1
            # The partial file keeps one name for the whole run so a retry
            # resumes it. fetch_pin returns 0 only for a file that passed the
            # size and sha256 checks; both are repeated here before the move.
            _part="${_file}.ncz-part"
            fetch_pin "$_path" "$_part" "$_url" "$_size" "$_sha" || {
                rm -f "$_part" "$_part.aria2" "$_part.log"
                say "[FETCH] FATAL: profile payload fetch failed"
                return 1
            }
            verify_size "$_part" "$_size" "$_path" && verify "$_part" "$_sha" "$_path" || { rm -f "$_part"; return 1; }
            mv "$_part" "$_file" || { rm -f "$_part"; return 1; }
        else
            [ -f "$_file" ] || { say "[FETCH] FATAL: pinned profile payload is missing"; return 1; }
            verify_size "$_file" "$_size" "$_path" && verify "$_file" "$_sha" "$_path" || return 1
        fi
        say "[FETCH] $_path verified sha256=$_sha"
        _count=$((_count + 1))
    done < "$_manifest"
    [ "$_count" -gt 0 ] || { say "[FETCH] FATAL: selected profile pin set is empty"; return 1; }
    [ "$_base" = 1 ] || { say "[FETCH] FATAL: selected profile pin set omits the common base"; return 1; }
    if [ "$_profile" = server ]; then
        [ "$_assets" = 1 ] && [ "$_pool" = 1 ] || { say "[FETCH] FATAL: server pin set must include assets and pool archives"; return 1; }
    else
        [ "$_desktop" = 1 ] && [ "$_overlay" = 1 ] && [ "$_hotfix" = "$_hotfix_overlay" ] || {
            say "[FETCH] FATAL: desktop pin set must include the desktop layer, overlay manifest and any complete hotfix pair"
            return 1
        }
    fi
    say "[FETCH] selected profile pins verified ($_count files)"
}

# ------------------------------------------------------------- downloader ---
# Picked by what actually works, never assumed. The 2026-10-26 Magnetar KVM
# gate: this script called `busybox wget`, d-i's busybox has no wget applet
# (rc=127 on every attempt), and the install died with no rootfs. d-i ships
# GNU wget (wget-udeb; build/iso/patch-initrd-t2-kernel.py fails the build if
# the final initrd lacks it); use it first, busybox only when
# its wget applet answers, and fail LOUDLY before any fetch otherwise. Every
# file is still sha256-verified below whichever client fetched it.
DOWNLOADER=""
if command -v wget >/dev/null 2>&1 && wget --version 2>/dev/null | grep -q "GNU Wget"; then
    DOWNLOADER=gnu
elif command -v busybox >/dev/null 2>&1 && busybox wget --help >/dev/null 2>&1; then
    DOWNLOADER=busybox
fi
# download <-c|""> <out> <url>: one attempt; the retry loop below owns retries.
download() {
    if [ "$DOWNLOADER" = gnu ]; then
        # --tries=1: GNU wget retries 20 times by itself, which would hide the
        # bounded loop and its serial-console reporting.
        wget -q $1 --tries=1 --timeout="$CONNECT_TIMEOUT" -O "$2" "$3" 2>/dev/null
    else
        busybox wget -q $1 --timeout="$CONNECT_TIMEOUT" -O "$2" "$3" 2>/dev/null
    fi
}

# ------------------------------------------------------ pinned-file download ---
# Used by fetch_converged_pins for every row that carries a URL. Two clients:
#
#   aria2c  first, when the pinned static binary staged beside this script
#           (aria2c-<arch>, manifests/fetch-aria2c.tsv) is present and runs:
#           several range connections, its own retry and resume.
#   wget    always available as the fallback, for every file: a bounded retry
#           loop that keeps the partial file and resumes it (wget -c).
#
# Whatever fetched the file, it is accepted only after the size and sha256
# checks. A partial file is thrown away only when it cannot be the start of
# the pinned file: it is larger than the pin, a complete file failed its
# sha256, the server did not honour the resume request, or aria2c wrote it
# with several connections (its segments are not one contiguous prefix).
#
# The payload host is whatever the pin rows name; nothing here knows a host.
# Public object stores rate-limit (HTTP 429/503): both clients treat those
# statuses as "wait, then retry with fewer connections", say so with a
# [FETCH] BACKOFF line, and never keep an error body as file data.
#
#   NCZ_FETCH_DOWNLOADER     auto | aria2c | wget          (default auto)
#   NCZ_FETCH_CONNECTIONS    aria2c connections, 1-8       (default 4)
#   NCZ_FETCH_PIN_TRIES      attempts per file             (default 6)
#   NCZ_FETCH_READ_TIMEOUT   seconds without data = stall  (default 30)
#   NCZ_FETCH_RETRY_WAIT     base wait between attempts    (default 3)
#   NCZ_FETCH_THROTTLE_WAIT  base wait after HTTP 429/503  (default 20)
#   NCZ_FETCH_ARIA2C         path of the aria2c binary     (default: beside this script)
#   NCZ_FETCH_CA_BUNDLE      CA bundle file for aria2c     (default: the system bundle)
#   NCZ_FETCH_CONSOLE_BACKOFF=1  also print BACKOFF lines on the consoles
num_or() { case "$1" in ''|*[!0-9]*) echo "$2" ;; *) echo "$1" ;; esac; }
PIN_TRIES=$(num_or "${NCZ_FETCH_PIN_TRIES:-}" 6)
[ "$PIN_TRIES" -ge 1 ] || PIN_TRIES=6
READ_TIMEOUT=$(num_or "${NCZ_FETCH_READ_TIMEOUT:-}" 30)
RETRY_WAIT=$(num_or "${NCZ_FETCH_RETRY_WAIT:-}" 3)
THROTTLE_WAIT=$(num_or "${NCZ_FETCH_THROTTLE_WAIT:-}" 20)
PROGRESS_EVERY=$(num_or "${NCZ_FETCH_PROGRESS_INTERVAL:-}" 15)
[ "$PROGRESS_EVERY" -ge 1 ] || PROGRESS_EVERY=15
ARIA2_RUNS=$(num_or "${NCZ_FETCH_ARIA2_RUNS:-}" 2)
FETCH_CONNECTIONS=$(num_or "${NCZ_FETCH_CONNECTIONS:-}" 4)
[ "$FETCH_CONNECTIONS" -ge 1 ] || FETCH_CONNECTIONS=1
[ "$FETCH_CONNECTIONS" -le 8 ] || FETCH_CONNECTIONS=8
FETCH_DOWNLOADER=${NCZ_FETCH_DOWNLOADER:-auto}
case "$FETCH_DOWNLOADER" in auto|aria2c|wget) ;; *) FETCH_DOWNLOADER=auto ;; esac

fsize() {
    [ -f "$1" ] || { echo 0; return 0; }
    _fs=$(stat -c %s "$1" 2>/dev/null) || _fs=$(wc -c < "$1" 2>/dev/null | tr -d ' ')
    echo "${_fs:-0}"
}
mb() { echo $(($1 / 1048576)); }
# The client's own messages name the status: GNU wget "ERROR 429", busybox
# wget "HTTP/1.1 429", aria2c "status=429".
throttled() { grep -E 'ERROR (429|503)|HTTP/[0-9.]+ (429|503)|status=(429|503)' "$1" >/dev/null 2>&1; }
# backoff <label> <log> <step>: wait before the next attempt. Returns 0 when
# the server answered 429/503 (the caller then reduces its connections).
backoff() {
    if throttled "$2"; then
        _bw=$((THROTTLE_WAIT * $3)); [ "$_bw" -le 120 ] || _bw=120
        say "[FETCH] BACKOFF $1: the server answered HTTP 429/503 (rate limited); waiting ${_bw}s before the next attempt"
        sleep "$_bw"
        return 0
    fi
    _bw=$((RETRY_WAIT * $3)); [ "$_bw" -le 30 ] || _bw=30
    sleep "$_bw"
    return 1
}

# The aria2c to use, or empty. It must answer --version: a binary for another
# architecture, a truncated copy or a medium mounted noexec all fail here and
# the wget path is used instead. A copy that is not executable in place is
# tried once from the fetch scratch directory.
ARIA2C=""
find_aria2c() {
    [ "$FETCH_DOWNLOADER" != wget ] || return 0
    case "$(uname -m 2>/dev/null)" in
        x86_64|amd64) _fa=amd64 ;;
        aarch64|arm64) _fa=arm64 ;;
        *) _fa="" ;;
    esac
    _fd=$(dirname "$0" 2>/dev/null)
    for _fc in "${NCZ_FETCH_ARIA2C:-}" ${_fa:+"$_fd/aria2c-$_fa"}; do
        [ -n "$_fc" ] && [ -f "$_fc" ] || continue
        if "$_fc" --version 2>/dev/null | grep "^aria2 version" >/dev/null 2>&1; then
            ARIA2C=$_fc; return 0
        fi
        _ft="$TMPDIR_FETCH/ncz-aria2c.$$"
        if mkdir -p "$TMPDIR_FETCH" 2>/dev/null && cp "$_fc" "$_ft" 2>/dev/null && chmod 0755 "$_ft" 2>/dev/null \
           && "$_ft" --version 2>/dev/null | grep "^aria2 version" >/dev/null 2>&1; then
            ARIA2C=$_ft; ARIA2C_TMP=$_ft; return 0
        fi
        rm -f "$_ft" 2>/dev/null
        say "[FETCH] aria2c at $_fc does not run on this system; using wget"
    done
    [ "$FETCH_DOWNLOADER" != aria2c ] || [ -n "$ARIA2C" ] || say "[FETCH] WARN: NCZ_FETCH_DOWNLOADER=aria2c but no runnable aria2c was found; using wget"
    return 0
}
ARIA2C_TMP=""
ARIA2C_CA=""
for _ca in "${NCZ_FETCH_CA_BUNDLE:-}" /etc/ssl/certs/ca-certificates.crt /etc/ssl/cert.pem /etc/pki/tls/certs/ca-bundle.crt; do
    [ -n "$_ca" ] && [ -r "$_ca" ] && { ARIA2C_CA=$_ca; break; }
done
# The installer environment ships its roots as a directory of hashed files and no bundle file, and the static
# aria2c only reads a bundle file, so every TLS handshake failed with "unable to get local issuer certificate" and
# each file fell back to wget. Build a bundle from that directory.
if [ -z "$ARIA2C_CA" ] && [ -d /etc/ssl/certs ]; then
    _cb="${TMPDIR_FETCH:-/tmp}/ncz-ca-bundle.$$"
    cat /etc/ssl/certs/*.0 >"$_cb" 2>/dev/null
    grep "BEGIN CERTIFICATE" "$_cb" >/dev/null 2>&1 || cat /etc/ssl/certs/*.pem /etc/ssl/certs/*.crt >"$_cb" 2>/dev/null
    if grep "BEGIN CERTIFICATE" "$_cb" >/dev/null 2>&1; then ARIA2C_CA=$_cb; else rm -f "$_cb"; fi
fi

# aria2_once <label> <part> <url> <connections> <log>: one aria2c run. aria2c
# retries and resumes by itself inside the run (its .aria2 control file sits
# beside the partial file). Certificate checking is never turned off.
aria2_once() {
    _ad=$(dirname "$2"); _af=${2##*/}
    "$ARIA2C" --no-conf=true --enable-rpc=false \
        --continue=true --always-resume=false --max-resume-failure-tries=0 \
        --max-connection-per-server="$4" --split="$4" --min-split-size=1M \
        --max-tries="$PIN_TRIES" --retry-wait="$RETRY_WAIT" \
        --connect-timeout="$CONNECT_TIMEOUT" --timeout="$READ_TIMEOUT" \
        --file-allocation=none --auto-file-renaming=false --remote-time=false \
        --check-certificate=true "${ARIA2C_CA:+"--ca-certificate=$ARIA2C_CA"}" \
        --summary-interval="$PROGRESS_EVERY" --show-console-readout=false \
        --console-log-level=warn --download-result=hide \
        --dir="$_ad" --out="$_af" "$3" >"$5" 2>&1 &
    _apid=$!
    _at=0
    while kill -0 "$_apid" 2>/dev/null; do
        sleep 1
        _at=$((_at + 1))
        [ $((_at % PROGRESS_EVERY)) = 0 ] || continue
        _al=$(grep '^\[#' "$5" 2>/dev/null | tail -n 1)
        [ -z "$_al" ] || say "[FETCH] $1 aria2c $_al"
    done
    wait "$_apid"
}

# fetch_pin_aria2 <label> <part> <url> <size> <sha256>
#   0  the file is complete and passed the size and sha256 checks
#   1  aria2c failed; the caller falls back to wget
fetch_pin_aria2() {
    _ac=$FETCH_CONNECTIONS; _ar=0; _amulti=0
    _alog="$2.log"
    while [ "$_ar" -lt "$ARIA2_RUNS" ]; do
        _ar=$((_ar + 1))
        [ "$_ac" -le 1 ] || _amulti=1
        _ah=$(fsize "$2")
        if [ "$_ah" -gt 0 ]; then
            say "[FETCH] $1 aria2c run $_ar/$ARIA2_RUNS: $_ac connection(s), resumed at $(mb "$_ah") MB of $(mb "$4") MB"
        else
            say "[FETCH] $1 aria2c run $_ar/$ARIA2_RUNS: $_ac connection(s), $(mb "$4") MB"
        fi
        aria2_once "$1" "$2" "$3" "$_ac" "$_alog"
        _arc=$?
        if [ "$_arc" = 0 ]; then
            rm -f "$2.aria2" "$_alog"
            if [ "$(fsize "$2")" = "$4" ] && verify "$2" "$5" "$1"; then
                return 0
            fi
            say "[FETCH] $1: the aria2c result failed its size or sha256 check; discarding it"
            rm -f "$2"
            return 1
        fi
        say "[FETCH] $1 aria2c run $_ar/$ARIA2_RUNS failed (rc=$_arc) at $(mb "$(fsize "$2")") MB"
        # 126/127: the binary could not be executed at all; do not try again
        case "$_arc" in 126|127) break ;; esac
        [ "$_ar" -lt "$ARIA2_RUNS" ] || break
        if backoff "$1" "$_alog" "$_ar" && [ "$_ac" -gt 1 ]; then
            say "[FETCH] BACKOFF $1: reducing aria2c from $_ac connections to 1"
            _ac=1
        fi
    done
    if throttled "$_alog"; then
        say "[FETCH] BACKOFF $1: the server kept answering HTTP 429/503 to aria2c; continuing with one wget connection"
        backoff "$1" "$_alog" "$_ar" || :
    fi
    # Segments written by several connections are not a contiguous prefix,
    # so wget cannot resume that file. A one-connection partial is kept.
    rm -f "$2.aria2" "$_alog"
    if [ "$_amulti" = 1 ] && [ -f "$2" ]; then
        say "[FETCH] $1: discarding the multi-connection partial file ($(mb "$(fsize "$2")") MB); wget starts this file again"
        rm -f "$2"
    fi
    return 1
}

# wget_pin_once <part> <url> <log>: one attempt, resuming a partial file. The
# connect and DNS limits stay short; READ_TIMEOUT is the separate stall limit.
wget_pin_once() {
    _wc=""
    [ ! -s "$1" ] || _wc=-c
    if [ "$DOWNLOADER" = gnu ]; then
        # --tries=1: the loop in fetch_pin_wget owns the retries and reports them.
        wget -nv $_wc --tries=1 --connect-timeout="$CONNECT_TIMEOUT" --dns-timeout="$CONNECT_TIMEOUT" \
            --read-timeout="$READ_TIMEOUT" -O "$1" "$2" 2>"$3"
    else
        busybox wget -q $_wc -T "$READ_TIMEOUT" -O "$1" "$2" 2>"$3"
    fi
}

# fetch_pin_wget <label> <part> <url> <size> <sha256>: bounded retry with resume.
fetch_pin_wget() {
    _wt=0; _wstuck=0; _wbad=0
    _wlog="$2.log"
    while [ "$_wt" -lt "$PIN_TRIES" ]; do
        _wt=$((_wt + 1))
        _wh=$(fsize "$2")
        if [ "$_wh" -ge "$4" ] && [ "$_wh" -gt 0 ]; then
            # as large as the pin or larger without having verified: not a resumable prefix
            rm -f "$2"; _wh=0
        fi
        if [ "$_wh" -gt 0 ]; then
            say "[FETCH] $1 retry $_wt/$PIN_TRIES: resumed at $(mb "$_wh") MB of $(mb "$4") MB"
        elif [ "$_wt" -gt 1 ]; then
            say "[FETCH] $1 retry $_wt/$PIN_TRIES: starting again from 0 MB of $(mb "$4") MB"
        else
            say "[FETCH] $1 attempt $_wt/$PIN_TRIES: $(mb "$4") MB"
        fi
        wget_pin_once "$2" "$3" "$_wlog"
        _wrc=$?
        _wn=$(fsize "$2")
        if [ "$_wn" = "$4" ]; then
            if verify "$2" "$5" "$1"; then
                rm -f "$_wlog"
                return 0
            fi
            rm -f "$2"
            _wbad=$((_wbad + 1))
            # A complete file fetched in one piece that fails twice is the
            # wrong file, not a damaged transfer: stop spending the budget.
            if [ "$_wh" = 0 ] && [ "$_wbad" -ge 2 ]; then
                say "[FETCH] $1: two complete downloads failed the sha256 check; giving up on this file"
                break
            fi
            say "[FETCH] $1: the complete file failed its sha256 check; discarded, starting again"
        elif [ "$_wn" -gt "$4" ] || { [ "$_wrc" = 0 ] && [ "$_wh" = 0 ]; }; then
            # larger than the pin, or the server ended a fresh transfer
            # cleanly at another length: this is not the pinned file
            verify_size "$2" "$4" "$1" || :
            rm -f "$2"
            _wbad=$((_wbad + 1))
            if [ "$_wh" = 0 ] && [ "$_wbad" -ge 2 ]; then
                say "[FETCH] $1: the server does not serve a file of the pinned size; giving up on this file"
                break
            fi
        else
            say "[FETCH] $1 attempt $_wt/$PIN_TRIES stopped (rc=$_wrc) at $(mb "$_wn") MB of $(mb "$4") MB"
            if [ "$_wh" -gt 0 ] && [ "$_wn" -le "$_wh" ]; then
                # a resume that added nothing
                _wstuck=$((_wstuck + 1))
                if grep -E 'Refusing to truncate|conflicts with' "$_wlog" >/dev/null 2>&1 || [ "$_wstuck" -ge 2 ]; then
                    say "[FETCH] $1: the server did not honour the resume request; discarding the partial file and starting again"
                    rm -f "$2"; _wstuck=0
                fi
            else
                _wstuck=0
            fi
        fi
        [ "$_wt" -lt "$PIN_TRIES" ] || break
        backoff "$1" "$_wlog" "$_wt" || :
    done
    rm -f "$_wlog"
    say "[FETCH] $1: not fetched after $_wt attempt(s) of $PIN_TRIES"
    return 1
}

# fetch_pin <label> <part> <url> <size> <sha256>: aria2c when usable, wget as
# the fallback for the same file. Returns 0 only for a verified file.
ARIA2C_LOOKED=0
fetch_pin() {
    if [ "$ARIA2C_LOOKED" = 0 ]; then
        ARIA2C_LOOKED=1
        find_aria2c
        say "[FETCH] downloader: $([ -n "$ARIA2C" ] && echo "aria2c ($FETCH_CONNECTIONS connections), fallback " || :)$(case "$DOWNLOADER" in gnu) echo "GNU wget" ;; busybox) echo "busybox wget" ;; *) echo "no wget" ;; esac)"
    fi
    if [ -n "$ARIA2C" ]; then
        fetch_pin_aria2 "$@" && return 0
        [ -n "$DOWNLOADER" ] || return 1
        say "[FETCH] $1: falling back to wget"
    fi
    [ -n "$DOWNLOADER" ] || { say "[FETCH] FATAL: no working downloader (no GNU wget, no busybox wget applet, no runnable aria2c)"; return 1; }
    fetch_pin_wget "$@"
}

# The marker and profile are resolved by the installer stub before it invokes
# this helper. Legacy manifest handling below remains unchanged.
if [ "${NCZ_MEDIUM_VARIANT:-}" = converged ]; then
    _profile=${NCZ_PROFILE:-}
    case "$_profile" in desktop|server) ;; *)
        if [ -r /tmp/ncz-profile ]; then IFS= read -r _profile < /tmp/ncz-profile || :; fi
        case "$_profile" in desktop|server) ;; *) _profile=desktop ;; esac
    esac
    _profile_manifest=${NCZ_PROFILE_MANIFEST:-}
    if [ -z "$_profile_manifest" ]; then
        for _candidate in "$DEST_DIR/profile-$_profile.tsv" "$DEST_DIR/$_profile.manifest" \
                          "$(dirname "$DEST_DIR")/profile-$_profile.tsv"; do
            [ -r "$_candidate" ] && { _profile_manifest=$_candidate; break; }
        done
    fi
    _profile_root=${NCZ_PROFILE_PAYLOAD_ROOT:-$DEST_DIR}
    [ -d "$_profile_root" ] || mkdir -p "$_profile_root" || exit 1
    fetch_converged_pins "$_profile_manifest" "$_profile_root"
    _rc=$?
    [ -z "$ARIA2C_TMP" ] || rm -f "$ARIA2C_TMP"
    exit "$_rc"
fi

# ---------------------------------------------------------------- one artifact
# fetch_one <name> <url> <sha256> <mode>
#   mode=file  -> $DEST_DIR/<name> is the downloaded file
#   mode=untar -> $DEST_DIR/<name> is downloaded and unpacked into $DEST_DIR
fetch_one() {
    _name="$1"; _url="$2"; _sha="$3"; _mode="${4:-file}"
    _dest="$DEST_DIR/$_name"
    _stamp="$DEST_DIR/.ncz-fetched-$_name.ok"

    if [ "$_mode" = untar ]; then
        if [ -f "$_stamp" ] && [ "$(cat "$_stamp" 2>/dev/null)" = "$_sha" ]; then
            say "[FETCH] skip $_name: already fetched and unpacked (sha256=$_sha)"
            return 0
        fi
    elif [ -f "$_dest" ] && verify "$_dest" "$_sha" "$_name"; then
        say "[FETCH] skip $_name: already present and verified"
        return 0
    fi

    # The staging dir must exist BEFORE any fetch: the r159 stub creates
    # $NCZ_FETCH_TMPDIR as a sibling of the writable staging root, but a
    # direct invocation (tests, manual re-runs) may point it at a path that
    # does not exist yet. mkdir -p is a no-op when it already does.
    mkdir -p "$TMPDIR_FETCH" 2>/dev/null || true
    _part="$TMPDIR_FETCH/ncz-fetch.$$.part"
    _got_sz=""
    _attempt=1
    while [ "$_attempt" -le "$MAX_TRIES" ]; do
        if [ "$(elapsed)" -gt "$OVERALL_TIMEOUT" ]; then
            say "[FETCH] FAIL: $_name -- overall timeout ${OVERALL_TIMEOUT}s exceeded after ${_attempt} attempt(s)"
            break
        fi
        if [ -s "$_part" ]; then
            _got_sz=$(wc -c < "$_part" 2>/dev/null | tr -d " ")
            say "[FETCH] $_name attempt $_attempt: resuming from ${_got_sz} bytes"
            download -c "$_part" "$_url"
        else
            say "[FETCH] $_name attempt $_attempt: starting fresh"
            download "" "$_part" "$_url"
        fi
        _rc=$?

        if [ -s "$_part" ] && verify "$_part" "$_sha" "$_name"; then
            say "[FETCH] $_name verified sha256=$_sha ($(elapsed)s)"
            if [ "$_mode" = untar ]; then
                say "[FETCH] $_name: unpacking into $DEST_DIR"
                if ! tar -xzf "$_part" -C "$DEST_DIR"; then
                    say "[FETCH] FAIL: could not unpack $_name into $DEST_DIR"
                    rm -f "$_part" 2>/dev/null
                    return 1
                fi
                printf '%s\n' "$_sha" > "$_stamp"
                rm -f "$_part" 2>/dev/null
            else
                mkdir -p "$(dirname "$_dest")" 2>/dev/null
                if ! mv "$_part" "$_dest" 2>/dev/null; then
                    say "[FETCH] FAIL: could not place $_name at $_dest (is $DEST_DIR writable?)"
                    rm -f "$_part" 2>/dev/null
                    return 1
                fi
                sync
            fi
            say "[FETCH] OK: $_name"
            return 0
        fi

        say "[FETCH] $_name attempt $_attempt failed (rc=$_rc), backing off"
        _attempt=$((_attempt + 1))
        sleep $((_attempt * 5 > 30 ? 30 : _attempt * 5))
    done

    _sz=""
    [ -f "$_part" ] && _sz=$(wc -c < "$_part" 2>/dev/null | tr -d " ")
    say "[FETCH] HARD FAIL: could not fetch a verified $_name after ${_attempt} attempt(s) in $(elapsed)s"
    [ -n "$_sz" ] && say "[FETCH]   partial: ${_sz} bytes (discarded, never installed)"
    say "[FETCH]   url: $_url"
    rm -f "$_part" 2>/dev/null
    return 1
}

# ------------------------------------------------------------------ readiness --
# Probe each resolver separately so a failure says WHICH resolver is broken
# instead of a generic "network error".
ready=0
for h in $(awk '/^nameserver/{print $2}' /etc/resolv.conf 2>/dev/null | head -3); do
    if command -v nc >/dev/null 2>&1; then
        if nc -z -w "$CONNECT_TIMEOUT" "$h" 53 2>/dev/null; then ready=1; break; fi
    fi
done
[ "$ready" = 1 ] || say "[FETCH] WARN: no DNS resolver answered on port 53 within ${CONNECT_TIMEOUT}s"

# -------------------------------------------------------------------- manifest --
# Refuse to start writing into a destination we cannot write. The install
# medium is mounted read-only; finding that out after a multi-GB download is
# the worst possible time to find out.
if [ -z "$DOWNLOADER" ]; then
    say "[FETCH] FATAL: no working downloader: GNU wget (wget-udeb) is not installed and busybox has no wget applet -- cannot download Magnetar Server"
    say "[FETCH] No root filesystem was installed."
    exit 1
fi
say "[FETCH] downloader: $([ "$DOWNLOADER" = gnu ] && echo "GNU wget" || echo "busybox wget")"
mkdir -p "$DEST_DIR" 2>/dev/null
if [ ! -d "$DEST_DIR" ] || [ ! -w "$DEST_DIR" ]; then
    say "[FETCH] FATAL: payload destination $DEST_DIR is not writable -- cannot download Magnetar Server"
    say "[FETCH] No root filesystem was installed."
    exit 1
fi

if [ -f "$MANIFEST" ]; then
    say "[FETCH] manifest $MANIFEST (dest=$DEST_DIR tries=$MAX_TRIES overall=${OVERALL_TIMEOUT}s)"
    _n=0
    # TAB-separated; blank lines and #-comments ignored. IFS is set per-field so
    # the read does not word-split a URL that legitimately contains spaces.
    while IFS="$(printf '\t')" read -r _name _url _sha _mode; do
        case "$_name" in ''|\#*) continue ;; esac
        [ -n "$_url" ] && [ -n "$_sha" ] || {
            say "[FETCH] FATAL: malformed manifest line for '$_name' (need name<TAB>url<TAB>sha256<TAB>mode)"
            exit 1
        }
        _n=$((_n + 1))
        say "[FETCH] artifact $_n: $_name"
        fetch_one "$_name" "$_url" "$_sha" "$_mode" || {
            say "[FETCH] FATAL: required online artifact $_name could not be fetched and verified."
            say "[FETCH] No root filesystem was installed."
            exit 1
        }
    done < "$MANIFEST"
    say "[FETCH] all manifest artifacts fetched and verified ($(elapsed)s)"
    exit 0
fi

# ------------------------------------------------- single-artifact fallback --
: "${NCZ_PAYLOAD_URL:?NCZ_PAYLOAD_URL required (no manifest at $MANIFEST)}"
: "${NCZ_PAYLOAD_SHA256:?NCZ_PAYLOAD_SHA256 required (no manifest at $MANIFEST)}"
: "${NCZ_PAYLOAD_NAME:=base.squashfs}"
say "[FETCH] start url=$NCZ_PAYLOAD_URL dest=$DEST_DIR tries=$MAX_TRIES overall=${OVERALL_TIMEOUT}s"
if ! fetch_one "$NCZ_PAYLOAD_NAME" "$NCZ_PAYLOAD_URL" "$NCZ_PAYLOAD_SHA256" file; then
    say "[FETCH] This Magnetar Server install needs the network to download the system."
    say "[FETCH] No root filesystem was installed."
    exit 1
fi
exit 0
