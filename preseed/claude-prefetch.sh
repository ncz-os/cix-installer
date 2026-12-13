#!/bin/sh
# shellcheck shell=busybox
# Run under d-i so downloads use the installer's network configuration.
set -eu
cache=$1
target=$2
registry=https://registry.npmjs.org/@anthropic-ai/claude-code
# Pinned release (must equal assets/claude-code/package.json; build/test-pinned-installs.sh checks it).
pin=${NCZ_CLAUDE_VERSION:-2.1.332}
download_pid=
watchdog_pid=

finish() {
    trap '' HUP INT TERM
    if [ -n "$watchdog_pid" ]; then
        kill "$watchdog_pid" 2>/dev/null || true
        wait "$watchdog_pid" 2>/dev/null || true
    fi
    if [ -n "$download_pid" ]; then
        kill "$download_pid" 2>/dev/null || true
        wait "$download_pid" 2>/dev/null || true
    fi
    rm -f "$cache/metadata.json" "$cache/claude-code.tgz.partial" "$cache/download-timed-out"
    printf '%s\n' "$1" > "$cache/status"
}
trap 'finish "$?"' EXIT
trap 'exit 1' HUP INT TERM

download() {
    local rc=0
    rm -f "$cache/download-timed-out"
    "${NCZ_CLAUDE_DOWNLOADER:-/usr/bin/wget}" -q --tries=1 --timeout=15 \
        --ca-certificate="$target/etc/ssl/certs/ca-certificates.crt" -O "$1" "$2" &
    download_pid=$!
    (
        sleep "${NCZ_CLAUDE_DOWNLOAD_TIMEOUT:-180}" >/dev/null 2>&1 &
        sleeper=$!
        trap 'kill "$sleeper" 2>/dev/null || true; wait "$sleeper" 2>/dev/null || true; exit 0' HUP INT TERM
        if wait "$sleeper"; then
            : > "$cache/download-timed-out"
            kill "$download_pid" 2>/dev/null || true
        fi
    ) &
    watchdog_pid=$!
    wait "$download_pid" || rc=$?
    download_pid=
    if [ -n "$watchdog_pid" ]; then
        kill "$watchdog_pid" 2>/dev/null || true
        wait "$watchdog_pid" 2>/dev/null || true
        watchdog_pid=
        [ ! -e "$cache/download-timed-out" ] || rc=124
        rm -f "$cache/download-timed-out"
    fi
    return "$rc"
}

# Hook 05 can correct the clock if it was still wrong at late_command entry.
tries=0
while [ "$(date -u +%Y 2>/dev/null || echo 0)" -lt 2020 ]; do
    [ "$tries" -lt 180 ] || exit 1
    tries=$((tries + 1))
    sleep 1
done
download "$cache/metadata.json" "$registry/$pin"
# Parse the same integrity metadata npm uses. Only fetch from the npm registry.
dist=$("${NCZ_CLAUDE_CHROOT:-chroot}" "$target" /usr/bin/python3 -c '
import base64
import json
import re
import sys

doc = json.load(sys.stdin)
version = doc["version"]
if version != sys.argv[1]:
    raise ValueError("registry returned an unexpected Claude Code version")
integrity = doc["dist"]["integrity"]
if not re.fullmatch(r"[0-9]+\.[0-9]+\.[0-9]+(?:[-+][A-Za-z0-9.+-]+)?", version):
    raise ValueError("invalid Claude Code version")
if not integrity.startswith("sha512-"):
    raise ValueError("missing Claude Code SHA-512 integrity")
digest = base64.b64decode(integrity[7:], validate=True)
if len(digest) != 64:
    raise ValueError("invalid Claude Code SHA-512 integrity")
print(version, digest.hex())
' "$pin" < "$cache/metadata.json")
version=${dist%% *}
digest=${dist#* }
download "$cache/claude-code.tgz.partial" "$registry/-/claude-code-$version.tgz"
printf '%s  claude-code.tgz\n' "$digest" > "$cache/sha512"
mv "$cache/claude-code.tgz.partial" "$cache/claude-code.tgz"
