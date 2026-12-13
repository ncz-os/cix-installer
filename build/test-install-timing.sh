#!/bin/bash
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/.." && pwd)
W=$(mktemp -d "$ROOT/build/.install-timing.XXXXXX")
trap 'rm -rf "$W"' EXIT
LATE="$ROOT/preseed/late.sh"

# Compare the real online overlay loop with the previous copy loop.
mkdir -p "$W/fixture/assets/"{kernel,branding} "$W/baked/assets/branding" "$W/baked/post-install"
printf 'stub hook\n' > "$W/baked/post-install/run-all.sh"
dd if=/dev/zero of="$W/fixture/assets/kernel/image" bs=1M count=128 status=none
printf 'baked\n' > "$W/baked/assets/branding/logo"
printf 'media\n' > "$W/fixture/assets/branding/logo"
printf 'new\n' > "$W/fixture/assets/branding/new asset"
ln -s image "$W/fixture/assets/kernel/symlink"
cp -a "$W/baked" "$W/before"
cp -a "$W/baked" "$W/after"
cp -a "$W/baked" "$W/fallback"

cat > "$W/copy.sh" <<'COPY'
( cd "$NCZ_ONLINE/assets" && find . -type f ) | while read -r f; do
    d="$(dirname "$NCZ_DST/assets/$f")"
    mkdir -p "$d" 2>/dev/null || true
    [ -e "$NCZ_DST/assets/$f" ] || busybox cp -a "$NCZ_ONLINE/assets/$f" "$d/" 2>/dev/null || true
done
COPY
# shellcheck disable=SC2016 # Match the literal shell source.
sed -n '/( cd "\$NCZ_ONLINE\/assets" \&\& find . -type f )/,/^        done/p' "$LATE" > "$W/link.sh"
test -s "$W/link.sh"
printf 'Copy overlay (host wall time)\n'
time NCZ_ONLINE="$W/fixture" NCZ_DST="$W/before" busybox ash -e "$W/copy.sh"
printf 'Link overlay (host wall time)\n'
time NCZ_ONLINE="$W/fixture" NCZ_DST="$W/after" busybox ash -e "$W/link.sh"
test "$W/fixture/assets/kernel/image" -ef "$W/after/assets/kernel/image"
{
    printf '%s\n' 'ln() { return 1; }'
    cat "$W/link.sh"
} > "$W/fallback.sh"
NCZ_ONLINE="$W/fixture" NCZ_DST="$W/fallback" busybox ash -e "$W/fallback.sh"
rm -rf "$W/fixture"
inventory() (
    cd "$1"
    find . -printf '%y %p %l\n' | LC_ALL=C sort
    find . -type f -print0 | LC_ALL=C sort -z | xargs -0 sha256sum
)
diff -u <(inventory "$W/before") <(inventory "$W/after")
diff -u <(inventory "$W/before") <(inventory "$W/fallback")
echo 'PASS payload file lists and SHA-256 match after hard linking, copy fallback and staging removal'

mkdir "$W/bin"
cat > "$W/bin/chroot" <<'STUB'
#!/bin/sh
shift 2
exec python3 "$@"
STUB
cat > "$W/bin/wget" <<'STUB'
#!/bin/sh
set -eu
shift 5
out=$1 url=$2
case "$SCENARIO" in
    offline) exit 4 ;;
    slow|cancel) [ "${url##*/}" = 1.2.3 ] || sleep 1 ;;
    cap) : ;;
esac
case "$url" in
    */1.2.3)
        digest=$(printf 'fixture\n' | openssl dgst -sha512 -binary | base64 -w0)
        printf '{"version":"1.2.3","dist":{"integrity":"sha512-%s"}}\n' "$digest" > "$out"
        ;;
    *)
        printf 'partial\n' > "$out"
        case "$SCENARIO" in
            fail) exit 8 ;;
            cap) exec sleep 30 ;;
            cancel) printf '%s\n' "$$" > "$out.pid"; exec sleep 30 ;;
            bad-digest) exit 0 ;;
        esac
        printf 'fixture\n' > "$out"
        ;;
esac
STUB
cat > "$W/bin/npm" <<'STUB'
#!/bin/sh
printf '%s\n' "$3" >> "$NPM_LOG"
STUB
printf '#!/bin/sh\nexit 0\n' > "$W/bin/apt-get"
cat > "$W/bin/debconf-get" <<'STUB'
#!/bin/sh
printf '%s\n' "${PRESEED_IO:-1}"
STUB
chmod +x "$W/bin/"*
export PATH="$W/bin:$PATH" NPM_LOG="$W/npm.log"
export NCZ_CLAUDE_DOWNLOADER="$W/bin/wget" NCZ_CLAUDE_CHROOT="$W/bin/chroot" NCZ_CLAUDE_VERSION=1.2.3

for scenario in success slow fail offline bad-digest; do
    export SCENARIO="$scenario" NCZ_CLAUDE_CACHE="$W/$scenario"
    mkdir "$NCZ_CLAUDE_CACHE"
    : > "$NPM_LOG"
    busybox ash "$ROOT/preseed/claude-prefetch.sh" "$NCZ_CLAUDE_CACHE" "$W" &
    pid=$!
    bash "$ROOT/post-install/40-claude-code.sh" > "$W/hook.log"
    wait "$pid" || true
    test ! -e "$NCZ_CLAUDE_CACHE/claude-code.tgz.partial"
    case "$scenario" in
        success|slow) test "$(cat "$NPM_LOG")" = "$NCZ_CLAUDE_CACHE/claude-code.tgz" ;;
        *) test "$(cat "$NPM_LOG")" = '@anthropic-ai/claude-code@2.1.332' ;;
    esac
    echo "PASS Claude prefetch $scenario"
done

export SCENARIO=cancel
mkdir "$W/cancel"
busybox ash "$ROOT/preseed/claude-prefetch.sh" "$W/cancel" "$W" &
pid=$!
for ((i=0; i<50; i++)); do
    [ ! -s "$W/cancel/claude-code.tgz.partial.pid" ] || break
    sleep .1
done
read -r downloader < "$W/cancel/claude-code.tgz.partial.pid"
kill "$pid"
wait "$pid" || true
if kill -0 "$downloader" 2>/dev/null; then
    echo 'FAIL Claude downloader is still running'
    exit 1
fi
test ! -e "$W/cancel/claude-code.tgz.partial"
echo 'PASS Claude prefetch cancels and reaps the downloader'

mkdir "$W/no-timeout"
for cmd in date sleep rm mv; do
    ln -s "$(command -v busybox)" "$W/no-timeout/$cmd"
done
for cmd in openssl base64 python3; do
    ln -s "$(command -v "$cmd")" "$W/no-timeout/$cmd"
done
outer_timeout=$(command -v timeout)
busybox_path=$(command -v busybox)
for mode in timeout-present timeout-absent; do
    mkdir "$W/cap-$mode"
    cap_rc=0
    cap_path="$PATH"
    [ "$mode" != timeout-absent ] || cap_path="$W/no-timeout"
    SCENARIO=cap PATH="$cap_path" NCZ_CLAUDE_DOWNLOAD_TIMEOUT=1 "$outer_timeout" 5 "$busybox_path" ash "$ROOT/preseed/claude-prefetch.sh" "$W/cap-$mode" "$W" || cap_rc=$?
    test "$cap_rc" = 124
    test "$(cat "$W/cap-$mode/status")" = 124
    test ! -e "$W/cap-$mode/claude-code.tgz.partial"
    echo "PASS Claude $mode stops a partial tarball download at its wall-clock cap (rc=$cap_rc)"
done

sed -n '/NCZ-LATE-CLEANUP-BEGIN/,/NCZ-LATE-CLEANUP-END/p' "$LATE" |
    sed "s|/target|$W/target|g" > "$W/cleanup.sh"
export W ROOT
: > "$W/cmdline"
for mode in success failure reboot cmdline-opt-out preseed-opt-out; do
    rc=0
    # shellcheck disable=SC2016 # Expand in ash.
    MODE="$mode" busybox ash -ec '
        late_timing_finish() { printf "%s\n" "$1" > "$W/timing-rc"; }
        sync() { printf "%s\n" synced >> "$W/sync-count"; }
        . "$W/cleanup.sh"
        . "$ROOT/preseed/install-unsafe-io.sh"
        case "$MODE" in
            cmdline-opt-out) printf "%s\n" "quiet ncz_unsafe_io=0" > "$W/cmdline" ;;
            preseed-opt-out) : > "$W/cmdline"; export PRESEED_IO=0 ;;
        esac
        ncz_install_unsafe_io "$W/target" "$W/cmdline"
        case "$MODE" in
            *opt-out) [ ! -e "$INSTALL_IO_CONFIG" ] ;;
            *) [ "$(cat "$INSTALL_IO_CONFIG")" = force-unsafe-io ] ;;
        esac
        case "$MODE" in
            failure) (exit 17) ;;
            reboot) late_cleanup 0 ;;
        esac
    ' || rc=$?
    test ! -e "$W/target/etc/dpkg/dpkg.cfg.d/ncz-install-unsafe-io"
    test "$(cat "$W/timing-rc")" = "$rc"
    if [ "$mode" = failure ]; then
        test "$rc" = 17
    else
        test "$rc" = 0
    fi
    echo "PASS unsafe-io $mode and cleanup"
done
test "$(wc -l < "$W/sync-count")" -eq 5

mkdir -p "$W/hooks" "$W/hook-logs" "$W/shim"
: > "$W/ncz-baked"
sed "s|/usr/local/lib/cix-installer/INSTALL_IN_PROGRESS|$W/INSTALL_IN_PROGRESS|g;
     s|/boot/efi|$W/efi|g; s|/etc/ncz-baked|$W/ncz-baked|g;
     s|/etc/dpkg/dpkg.cfg.d/ncz-install-unsafe-io|$W/unsafe-io|g" \
    "$ROOT/post-install/run-all.sh" > "$W/hooks/run-all.sh"
for entry in 05-time-sync:3 10-amd64-kernel:0 40-claude-code:8 70-bootloader:0 99-diagnostics:4; do
    printf 'exit %s\n' "${entry#*:}" > "$W/hooks/${entry%:*}.sh"
done
printf 'force-unsafe-io\n' > "$W/unsafe-io"
printf '#!/bin/sh\n[ ! -e "$W/unsafe-io" ] || exit 1\nprintf "sync\n" >> "$W/boot-order"\n' > "$W/bin/sync"
chmod +x "$W/bin/sync"
printf '[ ! -e "$W/unsafe-io" ] && [ "$(cat "$W/boot-order")" = sync ]\n' > "$W/hooks/70-bootloader.sh"
NCZ_HOOK_DIR="$W/hooks" NCZ_LOGDIR="$W/hook-logs" NCZ_TTY=/dev/null NCZ_APT_SHIM_DIR="$W/shim" \
    NCZ_DISABLE_APT_SHIM=1 NCZ_TARGET_ARCH=amd64 bash "$W/hooks/run-all.sh" > "$W/runner.log" 2>&1 || { cat "$W/runner.log"; exit 1; }
awk -F '\t' '
    NF != 5 || $3 - $2 != $4 { bad=1 }
    { rc[$1]=$5 }
    END {
        exit (bad || NR != 5 || rc["05-time-sync.sh"] != 3 || rc["10-amd64-kernel.sh"] != 0 ||
              rc["40-claude-code.sh"] != 8 || rc["70-bootloader.sh"] != 0 || rc["99-diagnostics.sh"] != 4)
    }
' "$W/hook-logs/timing.tsv" || { cat "$W/hook-logs/timing.tsv"; exit 1; }
echo 'PASS runner times diagnostic, required, optional, bootloader and final diagnostics hooks'
echo 'PASS unsafe-io removal and sync precede the bootloader hook'

sed -n '/^late_timing_record()/,/^ttymsg()/{ /^ttymsg()/!p; }' "$LATE" > "$W/timing.sh"
# shellcheck disable=SC2016 # Expand in ash.
TIMING="$W/hook-logs/timing.tsv" busybox ash -ec '
    . "$W/timing.sh"
    LATE_T0=1 LATE_PHASE=offline-repo LATE_PHASE_START=$(date +%s)
    late_phase finalize 6
    late_timing_record online-payload 1 0 28
    late_timing_record media-assets 2 0 17
    late_timing_finish 7
    TIMING="$W/missing/timing.tsv"
    late_timing_record ignored 1 9 2
' > "$W/summary" 2> "$W/timing-errors"
awk -F '\t' '$1 == "offline-repo" && $5 == 6 { phase=1 }
               $1 == "late-total" && $5 == 7 { total=1 }
               END { exit !(phase && total) }' "$W/hook-logs/timing.tsv" || { cat "$W/hook-logs/timing.tsv"; exit 1; }
test "$(sed -n '3p' "$W/summary")" = '   27s    0  online-payload'
grep -q '^\[late timing\] Total: .* (rc=7)$' "$W/summary"
test ! -s "$W/timing-errors"
echo 'PASS late timing records phase status, sorts the summary and ignores write failures'
