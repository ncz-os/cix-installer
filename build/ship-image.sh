#!/bin/bash
# ship-image.sh -- publish a GATED image: the image archive + the operator's workstation ~/Downloads, verify sha256 at each
# destination, record the gate marker, then show (or, with --reap-apply, perform) the reap of superseded images.
#
#   ship-image.sh IMAGE [--run-dir DIR] [--gate-log FILE] [--reap-apply] [--no-mac]
#
# Password auth (no key dependence): the workstation copy uses
# `sshpass -e` with SSHPASS read from $NCZ_SHIP_PASS_FILE (default ~/.config/ncz/ship.pass, mode 0600); the
# value is never printed or placed on a command line.
set -uo pipefail
HERE="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
. "$HERE/lib/ncz-site.sh"
IMG=""; RUN_DIR=""; GATELOG=""; REAP_APPLY=0; MAC=1
while [ $# -gt 0 ]; do
    case "$1" in
        --run-dir) RUN_DIR="$2"; shift 2 ;;
        --gate-log) GATELOG="$2"; shift 2 ;;
        --reap-apply) REAP_APPLY=1; shift ;;
        --no-mac) MAC=0; shift ;;
        *) IMG="$1"; shift ;;
    esac
done
[ -f "$IMG" ] || { echo "ship-image: no such image: $IMG" >&2; exit 2; }
[ -n "$RUN_DIR" ] || [ -n "$GATELOG" ] || { echo "ship-image: specify --run-dir or --gate-log" >&2; exit 2; }
ARCHIVE="$(ncz_site_value NCZ_IMAGE_ARCHIVE image-archive-dir)"
MAC_DEST="$(ncz_site_value NCZ_MAC_DEST ship-dest)"
[ -n "$ARCHIVE" ] || { echo "ship-image: no image archive configured (NCZ_IMAGE_ARCHIVE or ~/.config/ncz/image-archive-dir)" >&2; exit 2; }
[ "$MAC" = 0 ] || [ -n "$MAC_DEST" ] || { echo "ship-image: no workstation destination (NCZ_MAC_DEST or ~/.config/ncz/ship-dest, [user@]host), or pass --no-mac" >&2; exit 2; }
PASSFILE="${NCZ_SHIP_PASS_FILE:-$HOME/.config/ncz/ship.pass}"
NAME="$(basename "$IMG")"; ARCH="$(echo "$NAME" | sed -n 's/^ncz-os-\([a-z0-9]*\)-.*/\1/p')"
[ -n "$ARCH" ] || { echo "ship-image: cannot derive the architecture from $NAME" >&2; exit 2; }
RUN_DIR=${RUN_DIR:-$(dirname "$GATELOG")/..}
admit_image() {
    python3 -I "$HERE/run-evidence.py" admit "$RUN_DIR" "$IMG.gates.json" "$IMG" "$ARCH"
}
admit_image || { echo "ship-image: matching gate receipt required" >&2; exit 3; }
# Final ship gate: the live NCZ repos must satisfy the apt separation policy. Always fail mode (the environment cannot
# weaken it; only NCZ_SHIP_ALLOW_APT_GATE_OVERRIDE=1 + NCZ_APT_LIVE_GATE=warn|skip, loudly); unreachable index = failure.
# Provenance gate (2026-10-08: no Ubuntu debs ever; only Debian forky, NCZ-built or reviewed vendor debs): every package in
# the FINISHED image (offline pool, base/desktop/hotfix layers, rescue + mgmt rootfs) must be NCZ, a sha-pinned vendor deb, or
# byte-identical to the pinned forky snapshot, and the apt sources/pins/os-release must be forky-only. No override.
# Owned, unique scratch; never rm a caller-supplied tree.  The verifier makes its
# own unique subdirectory and cleans up after itself.
PROV_BASE="${NCZ_PROVENANCE_WORK_BASE:-$HOME/Projects/.ncz-ship-provenance}"
mkdir -p "$PROV_BASE" || { echo "ship-image: cannot create provenance base $PROV_BASE" >&2; exit 2; }
PROV_WORK="$(mktemp -d "$PROV_BASE/run.XXXXXX")" \
    || { echo "ship-image: cannot create provenance scratch" >&2; exit 2; }
trap 'rm -rf "$PROV_WORK"' EXIT
bash "$HERE/check-forky-provenance.sh" --image "$IMG" --work "$PROV_WORK" \
    --index-dir "$PROV_WORK/index" --fetch-index; _prov_rc=$?
[ "$_prov_rc" -eq 0 ] || { echo "ship-image: refusing: the image fails the forky-provenance / no-Ubuntu gate (rc=$_prov_rc)" >&2; exit 10; }
bash "$HERE/ship-apt-gate.sh" || { echo "ship-image: refusing: the live NCZ apt repos violate the separation policy" >&2; exit 9; }
admit_image || exit 3
SHA="$(sha256sum "$IMG" | cut -d' ' -f1)" || exit 3
echo "ship-image: $NAME sha256=$SHA"
echo "$SHA  $NAME" > "$IMG.sha256" || exit 4
bash "$HERE/reap-images.sh" --mark-gated "$IMG" --note "Verified gate receipt for $SHA" >/dev/null || exit 4
# 1. image archive
mkdir -p "$ARCHIVE" || exit 4
cp "$IMG" "$IMG.sha256" "$IMG.gated" "$IMG.gates.json" "$ARCHIVE/" || exit 4
if [ -f "$IMG.receipt.json" ]; then cp "$IMG.receipt.json" "$ARCHIVE/" || exit 4; fi
got="$(sha256sum "$ARCHIVE/$NAME" | cut -d' ' -f1)" || exit 4
[ "$got" = "$SHA" ] && echo "  image archive OK ($ARCHIVE)" || { echo "  archive copy sha256 MISMATCH" >&2; exit 4; }
# 2. the operator Mac
if [ "$MAC" = 1 ]; then
    [ -r "$PASSFILE" ] || { echo "ship-image: no password file at $PASSFILE (0600; set NCZ_SHIP_PASS_FILE)" >&2; exit 5; }
    SSHPASS="$(cat "$PASSFILE")" || exit 5
    export SSHPASS
    OPTS=(-o PubkeyAuthentication=no -o StrictHostKeyChecking=no -o ConnectTimeout=10)
    sshpass -e scp "${OPTS[@]}" "$IMG" "$IMG.sha256" "$IMG.receipt.json" "$MAC_DEST:Downloads/" || { echo "  scp to $MAC_DEST failed" >&2; exit 6; }
    rsha="$(sshpass -e ssh "${OPTS[@]}" "$MAC_DEST" "shasum -a 256 Downloads/$NAME")" || exit 7
    rsha=${rsha%% *}
    unset SSHPASS
    [ "$rsha" = "$SHA" ] && echo "  $MAC_DEST:~/Downloads OK (sha256 verified)" || { echo "  Mac copy sha256 MISMATCH ($rsha)" >&2; exit 7; }
fi
# 3. reap superseded images of this arch (dry run unless --reap-apply)
ARGS=(--arch "$ARCH" --archive "$ARCHIVE" --dir "$(dirname "$(readlink -f "$IMG")")")
if [ "$MAC" = 1 ]; then   # also reap on the Mac (password auth through the same wrapper)
    SSHPASS="$(cat "$PASSFILE")" || exit 5
    export SSHPASS
    export SSH="sshpass -e ssh -o PubkeyAuthentication=no -o StrictHostKeyChecking=no -o ConnectTimeout=10"
    ARGS+=(--remote "$MAC_DEST:Downloads")
fi
[ $REAP_APPLY = 1 ] && ARGS+=(--apply)
bash "$HERE/reap-images.sh" "${ARGS[@]}"; rc=$?
unset SSHPASS
exit $rc
