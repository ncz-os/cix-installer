#!/bin/bash
# install-substrate-ci-daily.sh -- install the phase-1 daily substrate-CI user
# timer.  Ships the units; the orchestrator (or the operator) runs this on the
# host that should run the job -- it is NOT run during CI.
#
# Installs (user units, no root):
#   ~/.config/systemd/user/ncz-substrate-ci-daily.service
#   ~/.config/systemd/user/ncz-substrate-ci-daily.timer
#   ~/.config/hive-worker/busy.d/                (the busy-marker directory)
# and enables + starts the timer.
#
# Usage: build/install-substrate-ci-daily.sh [--now] [--uninstall] [--dry-run]
#
#   --now        enable and start the timer now (default is to print the
#                commands a human should run)
#   --uninstall  disable the timer and remove the installed units
#   --dry-run    print what would be done; touch nothing
#
# Host-specific settings (repo path, mirror store, remote) go in
# /etc/ncz/substrate-ci.env -- see build/systemd/substrate-ci.env.example.
# Nothing host-specific is baked into the unit: the repo defaults to
# %h/Projects/cix-installer.
set -euo pipefail

HERE="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
ROOT="$(cd "$HERE/.." && pwd)"
SRC="$HERE/systemd"
UNIT_DIR="${XDG_CONFIG_HOME:-$HOME/.config}/systemd/user"
BUSY_DIR="${XDG_CONFIG_HOME:-$HOME/.config}/hive-worker/busy.d"
DO_NOW=0
UNINSTALL=0
DRY=0
while [ $# -gt 0 ]; do
    case "$1" in
        --now) DO_NOW=1; shift ;;
        --uninstall) UNINSTALL=1; shift ;;
        --dry-run) DRY=1; shift ;;
        -h|--help) sed -n '2,26p' "${BASH_SOURCE[0]}"; exit 0 ;;
        *) echo "usage: $0 [--now] [--uninstall] [--dry-run]" >&2; exit 2 ;;
    esac
done

run() {
    if [ "$DRY" = 1 ]; then printf '+ %s\n' "$*"; else "$@"; fi
}

UNITS=(ncz-substrate-ci-daily.service ncz-substrate-ci-daily.timer)
for u in "${UNITS[@]}"; do
    [ -f "$SRC/$u" ] || { echo "install-substrate-ci-daily: missing $SRC/$u" >&2; exit 2; }
done

if [ "$UNINSTALL" = 1 ]; then
    run systemctl --user disable --now ncz-substrate-ci-daily.timer || true
    for u in "${UNITS[@]}"; do run rm -f "$UNIT_DIR/$u"; done
    run systemctl --user daemon-reload || true
    echo "ncz-substrate-ci-daily: uninstalled (the busy-marker dir and mirror cache were left alone)"
    exit 0
fi

run mkdir -p "$UNIT_DIR" "$BUSY_DIR"
for u in "${UNITS[@]}"; do run install -m 0644 "$SRC/$u" "$UNIT_DIR/$u"; done
echo "installed units into $UNIT_DIR"

if [ "$DO_NOW" = 1 ]; then
    run systemctl --user daemon-reload
    run systemctl --user enable --now ncz-substrate-ci-daily.timer
    # is-enabled exits non-zero when the unit is disabled; capture the state
    # itself so the report never mixes two lines together.
    _state="$(systemctl --user is-enabled ncz-substrate-ci-daily.timer 2>/dev/null || true)"
    echo "enabled: ${_state:-unknown}"
else
    cat <<EOF
Run these to enable it (or re-run with --now):
  systemctl --user daemon-reload
  systemctl --user enable --now ncz-substrate-ci-daily.timer
Check it:
  systemctl --user list-timers ncz-substrate-ci-daily.timer
  journalctl --user -u ncz-substrate-ci-daily.service
Stop it:
  systemctl --user disable --now ncz-substrate-ci-daily.timer
  $0 --uninstall
EOF
fi
echo "ncz-substrate-ci-daily: done (repo $ROOT)"
