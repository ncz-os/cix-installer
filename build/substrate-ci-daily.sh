#!/bin/bash
# substrate-ci-daily.sh -- rollout phase 1 of the automatic substrate CI
# (docs/automatic-substrate-ci.md section 6): a daily, read-only proposal.
#
# Check mirror health, commit a prepared re-pin in a temporary Git worktree,
# and run the provenance and pin checks against that commit. A green run
# saves the local report and branch and can publish the branch to the internal
# remote. See docs/automatic-substrate-ci.md for the prepared inputs.
#
# The job refuses to start while build-image.sh or another daily run is active on
# this host, refuses on low disk (the same ~20 GiB floor build-image uses), uses
# ~/Projects scratch (never tmpfs) and cleans its per-run scratch on exit.
#
# Usage: build/substrate-ci-daily.sh [--root DIR] [--dry-run] [--no-push]
#
#   --root DIR    the checkout to work on (default: this checkout)
#   --dry-run     do everything read-only: print the plan, write nothing, push nothing
#   --no-push     save the validated candidate branch and delta report locally
#
# Environment (all optional, no host path or IP baked in):
#   NCZ_CI_CANDIDATE_DIR      prepared pin files and measured build inputs
#   NCZ_SUBSTRATE_CI_STORE    where the mirror cache lives (default: the
#                             NCZ_BUILD_INPUTS_DIR style store; see docs)
#   NCZ_CI_PUSH_REMOTE        the internal remote name to push to (default origin)
#   NCZ_CI_MIN_DISK_MIB       disk floor in MiB (default 20480, the build-image floor)
#   NCZ_CI_AUTOMERGE          must stay false for phase 1; anything else is refused
#   NCZ_CI_SCRATCH            scratch root (default ~/Projects/ncz-substrate-ci)
#   NCZ_CI_BUSY_DIR           busy marker dir (default ~/.config/hive-worker/busy.d)
#   NCZ_BASE_MIRROR           snapshot.debian.org base URL
set -euo pipefail

HERE="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
ROOT="$(cd "$HERE/.." && pwd)"
DRY=0
NO_PUSH=0
while [ $# -gt 0 ]; do
    case "$1" in
        --root)   ROOT="${2:?--root needs a directory}"; shift 2 ;;
        --dry-run) DRY=1; shift ;;
        --no-push) NO_PUSH=1; shift ;;
        -h|--help) sed -n '2,45p' "${BASH_SOURCE[0]}"; exit 0 ;;
        *) echo "usage: $0 [--root DIR] [--dry-run] [--no-push]" >&2; exit 2 ;;
    esac
done

if [ "$DRY" = 1 ]; then
    export PYTHONDONTWRITEBYTECODE=1
fi

# shellcheck source=lib/mirror-apt-opts.sh source-path=SCRIPTDIR
. "$HERE/lib/mirror-apt-opts.sh"

PY="${NCZ_CI_PYTHON:-python3}"
CORE="$HERE/substrate-ci.py"
[ -f "$CORE" ] || { echo "substrate-ci-daily: missing $CORE" >&2; exit 2; }
log() { printf '[substrate-ci-daily] %s\n' "$*"; }
die() { printf '[substrate-ci-daily] REFUSED: %s\n' "$*" >&2; exit 3; }

# --- phase 1 never merges: the switch must be false -------------------------
case "${NCZ_CI_AUTOMERGE:-false}" in
    false|0|"") : ;;
    *) die "NCZ_CI_AUTOMERGE is set to '${NCZ_CI_AUTOMERGE}'; phase 1 is read-only" ;;
esac

# --- scratch: a real disk under ~/Projects, never tmpfs ---------------------
SCRATCH="${NCZ_CI_SCRATCH:-$HOME/Projects/ncz-substrate-ci}"
WORK=
CANDIDATE=
BUSY_DIR="${NCZ_CI_BUSY_DIR:-$HOME/.config/hive-worker/busy.d}"
MARKER="$BUSY_DIR/substrate-ci-daily.marker"
MARKER_FD=

cleanup() {
    local rc=$?
    if [ -n "$CANDIDATE" ] && [ -f "$CANDIDATE/.git" ]; then
        if ! git -C "$ROOT" worktree remove --force -- "$CANDIDATE"; then
            log "could not remove temporary worktree $CANDIDATE" >&2
            WORK=
        fi
    fi
    if [ -n "$WORK" ]; then
        rm -rf -- "$WORK" 2>/dev/null || true
    fi
    if [ -n "$MARKER_FD" ] && [ "$MARKER" -ef "/proc/$$/fd/$MARKER_FD" ]; then
        rm -f -- "$MARKER" || true
    fi
    return "$rc"
}

# Use an existing ancestor when the run directory has yet to be created.
existing_ancestor() {
    local p="$1"
    while [ ! -e "$p" ]; do p="$(dirname -- "$p")"; done
    printf '%s\n' "$p"
}
fstype_of() {
    local out
    out="$(df -P -T "$1" 2>/dev/null | awk 'NR==2{print $2}')" || out=
    printf '%s\n' "${out:-unknown}"
}

# --- refuse on a running build, on low disk, on a tmpfs scratch -------------
# All three checks go through phase1_preconditions in the core so they are testable
# offline; this probe just supplies the numbers.  The busy check looks for the
# build's marker/lock and for a live build-image.sh.
build_pids() { pgrep -af '(^|/)build-image\.sh' 2>/dev/null | grep -v "pgrep" || true; }
disk_free_mib() { df -Pm "$1" 2>/dev/null | awk 'NR==2{print $4}' || echo 0; }
has_build_marker() { [ -e "$BUSY_DIR/build-image.marker" ] || [ -e "$BUSY_DIR/build-image.lock" ]; }
RUNNING_BUILD=0
if [ -n "$(build_pids)" ] || has_build_marker; then RUNNING_BUILD=1; fi

SCRATCH_PROBE="$(existing_ancestor "$SCRATCH")"
FSTYPE="$(fstype_of "$SCRATCH_PROBE")"
FREE="$(disk_free_mib "$SCRATCH_PROBE")"
FREE="${FREE:-0}"
MIN_DISK="${NCZ_CI_MIN_DISK_MIB:-20480}"
MARKER_OK=1
has_daily_marker() { [ -e "$MARKER" ] || [ -L "$MARKER" ]; }
if [ "$DRY" = 0 ]; then
    trap cleanup EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM
    if ! mkdir -p -- "$BUSY_DIR" 2>/dev/null; then
        MARKER_OK=0
    else
        # Keep the descriptor open so cleanup can identify this run's marker.
        set -o noclobber
        if ! has_daily_marker && { exec {MARKER_FD}> "$MARKER"; } 2>/dev/null; then
            printf 'job=substrate-ci-daily pid=%s\n' "$$" >&"$MARKER_FD" || MARKER_OK=0
        elif has_daily_marker; then
            die "another substrate CI run holds $MARKER"
        else
            MARKER_OK=0
        fi
        set +o noclobber
    fi
fi
PREC_ARGS=(--disk-free-mib "$FREE" --min-disk-mib "$MIN_DISK" --scratch-fstype "$FSTYPE")
[ "$RUNNING_BUILD" = 1 ] && PREC_ARGS+=(--build-running)
[ "$MARKER_OK" = 1 ] || PREC_ARGS+=(--marker-dir-not-writable)
if ! PREC="$("$PY" "$CORE" phase1-preconditions "${PREC_ARGS[@]}")"; then
    printf '%s' "$PREC" | "$PY" -c 'import sys,json; [print("  - "+r) for r in json.load(sys.stdin)["reasons"]]' >&2
    die "preconditions not met"
fi
log "preconditions ok (disk ${FREE}MiB >= ${MIN_DISK}MiB, scratch on ${FSTYPE})"

if [ "$DRY" = 0 ]; then
    mkdir -p -- "$SCRATCH"
    SCRATCH="$(cd -- "$SCRATCH" && pwd)"
    WORK="$(mktemp -d -- "$SCRATCH/run.XXXXXXXX")" || die "could not create run directory"
fi

# --- helpers ---------------------------------------------------------------
# The delta report and the branch name come from the core; the shell never
# re-implements the decision.  Every value that comes from a file (a snapshot
# id, a store path) is passed as a JSON argv element to `phase1-eval`, never
# interpolated into Python source: values read from release.conf are data, and a
# snapshot id containing a quote must stay data.
json_argv() { "$PY" -c 'import json,sys; print(json.dumps(sys.argv[1:]))' "$@"; }
p1() { "$PY" "$CORE" phase1-eval "$1" "$2"; }

# --- step 0: preflight ------------------------------------------------------
PINNED="$(ncz_pin_snapshot "$ROOT")" || die "release.conf has no valid NCZ_BASE_MIRROR_SNAPSHOT"
MIRROR_BASE="${NCZ_BASE_MIRROR:-https://snapshot.debian.org/archive/debian/$PINNED}"
PREFLIGHT_ALERT=0
for arch in amd64 arm64; do
    log "stage 0 preflight ($arch)"
    if [ "$DRY" = 1 ]; then log "  (dry run: skipping network preflight)"; continue; fi
    if "$PY" "$CORE" preflight --base "$MIRROR_BASE" --json > "$WORK/preflight-$arch.json" 2>&1 &&
        decision="$("$PY" -c 'import json, sys; print(json.load(sys.stdin)["decision"])' < "$WORK/preflight-$arch.json")"; then
        case "$decision" in
            proceed) continue ;;
            proceed-expiry-warning)
                cat "$WORK/preflight-$arch.json"
                continue
                ;;
        esac
    fi
    log "  ALERT: preflight not green ($arch); no pin motion"
    printf 'gate=preflight\nstatus=alert\narch=%s\n' "$arch"
    cat "$WORK/preflight-$arch.json"
    PREFLIGHT_ALERT=1
done
if [ "$PREFLIGHT_ALERT" = 1 ]; then exit 0; fi

# --- step 1: identify the current pin and the prepared candidate ------------
PREPARED="${NCZ_CI_CANDIDATE_DIR:-}"
SNAP="$PINNED"
if [ -n "$PREPARED" ]; then
    PREPARED="$(cd -- "$PREPARED" && pwd)" || die "candidate directory is unavailable"
    SNAP="$(ncz_pin_snapshot "$PREPARED")" || die "candidate release.conf has no valid snapshot pin"
fi
if [ "$DRY" = 0 ]; then
    if [ -z "$PREPARED" ] || [ "$SNAP" = "$PINNED" ]; then
        log "no prepared pin advance from $PINNED"
        exit 0
    fi
    [[ "$SNAP" > "$PINNED" ]] || die "candidate $SNAP does not advance $PINNED"
fi
log "current pin: $PINNED"
log "candidate snapshot: $SNAP"
BRANCH="$(p1 candidate_branch "$(json_argv "$SNAP")")" || die "invalid candidate branch"
log "candidate branch: $BRANCH"

# --- step 2: plan retention of the snapshot-keyed mirror cache --------------
STORE="${NCZ_SUBSTRATE_CI_STORE:-${NCZ_BUILD_INPUTS_DIR:-}}"
MIRROR="$PREPARED/forky"
if [ -n "$STORE" ]; then
    MIRROR="$(p1 mirror_cache_dir "$(json_argv "$STORE" "$SNAP" forky)")" || die "bad mirror store"
    log "mirror cache: $MIRROR"
    KEEP="${NCZ_SUBSTRATE_CI_KEEP-2}"
    case "$KEEP" in
        ''|*[!0-9]*) die "NCZ_SUBSTRATE_CI_KEEP must be a nonnegative integer" ;;
    esac
    RETAIN="$(p1 prune_mirror_cache "$(json_argv "$STORE" "$PINNED" "$KEEP" "$SNAP")")" ||
        die "could not plan mirror cache retention"
    log "retention: $RETAIN"
fi

if [ "$DRY" = 1 ]; then
    log "dry run: skipping candidate commit, gates, delta report, and push"
    exit 0
fi

BASE_COMMIT="$(git -C "$ROOT" rev-parse --verify HEAD)" || die "could not resolve the base commit"
CANDIDATE="$WORK/candidate"
git -C "$ROOT" worktree add --detach --quiet -- "$CANDIDATE" "$BASE_COMMIT" ||
    die "could not create candidate worktree"
PATHS="$("$PY" "$CORE" phase1-stage --root "$CANDIDATE" --prepared "$PREPARED" \
    --snapshot "$SNAP" --pinned "$PINNED")" || die "could not stage the candidate pin files"
[ "$(ncz_pin_snapshot "$CANDIDATE")" = "$SNAP" ] || die "prepared snapshot changed during staging"
mapfile -t pin_paths <<< "$PATHS"
git -C "$CANDIDATE" add -- "${pin_paths[@]}" || die "could not add candidate pin files"
git -C "$CANDIDATE" commit --quiet -m "Update substrate pin to $SNAP" ||
    die "could not commit candidate"
VALIDATED="$(git -C "$CANDIDATE" rev-parse --verify HEAD)" || die "could not resolve candidate commit"

# Stage the ISOs at the paths used by the existing build checks.
mkdir -p -- "$CANDIDATE/downloads"
for arch in amd64 arm64; do
    input="debian-testing-$arch-netinst.iso"
    if [ -f "$PREPARED/downloads/$input" ]; then
        ln -sT -- "$PREPARED/downloads/$input" "$CANDIDATE/downloads/$input"
    fi
done

# --- steps 3 and 4: candidate gates and local report ------------------------
DELTA="$WORK/delta-report.json"
# Shell gate snippets expand their arguments in the child process.
# shellcheck disable=SC2016
GATE_ARGS=(
    --snapshot "$SNAP"
    --provenance-predict "$(json_argv bash -c '
        for arch in amd64 arm64; do
            NCZ_SUBSTRATE_ISO_NAME="debian-testing-$arch-netinst.iso" bash "$1/build/stage-substrate.sh" --arch "$arch" --check || exit $?
            for input in assets/mgmt/ncz-mgmt-rootfs.tar.zst "assets/rescue/rescue-rootfs-$arch.tar.zst"; do
                NCZ_BUILD_INPUTS_TREE="$3/$arch" bash "$1/build/stage-build-inputs.sh" --arch "$arch" --check --only "$input" || exit $?
                mkdir -p -- "$1/$(dirname -- "$input")" || exit $?
                ln -sfT -- "$3/$arch/$input" "$1/$input" || exit $?
            done
            bash "$1/build/check-inputs-provenance.sh" --root "$1" --arch "$arch" \
                --work "$2/prov-$arch" --index-dir "$2/index" --fetch-index || exit $?
        done
    ' _ "$CANDIDATE" "$WORK" "$PREPARED")"
    --provenance-inputs "$(json_argv python3 -I "$CANDIDATE/build/forky-provenance.py" \
        --root-dir "$CANDIDATE" --verify-mirror "$MIRROR" --index-dir "$WORK/index" --fetch-index)"
    --check-pin-coherence "$(json_argv bash -c '
        TMPDIR="$2" bash "$1/build/refresh-forky-inrelease-fixture.sh" --check &&
            bash "$1/build/check-pin-coherence.sh" --root "$1"
    ' _ "$CANDIDATE" "$WORK")"
    --check-substrate-pin "$(json_argv bash -c '
        bash "$1/build/check-substrate-pin.sh" amd64 &&
            bash "$1/build/check-substrate-pin.sh" arm64
    ' _ "$CANDIDATE")"
)
if ! "$PY" "$CORE" phase1-gates "${GATE_ARGS[@]}" --out "$DELTA" > "$WORK/gates.out" 2>&1; then
    cat "$WORK/gates.out" >&2
    die "gates did not pass; candidate will not be pushed"
fi
log "gates: $(tr -d '\n' < "$WORK/gates.out" | cut -c1-400)"

# Create the ref only after the gates pass. Retries can reuse an identical
# candidate, and a different proposal at the same name requires review.
REF="refs/heads/$BRANCH"
if ! git -C "$ROOT" update-ref "$REF" "$VALIDATED" "" 2>/dev/null; then
    EXISTING="$(git -C "$ROOT" rev-parse --verify "$REF")" || die "could not create $BRANCH"
    [ "$(git -C "$ROOT" rev-parse "$EXISTING^" "$EXISTING^{tree}")" = \
      "$(git -C "$ROOT" rev-parse "$BASE_COMMIT" "$VALIDATED^{tree}")" ] ||
        die "$BRANCH already points to a different candidate"
    VALIDATED="$EXISTING"
fi
log "candidate commit: $VALIDATED ($BRANCH)"
REPORT="$SCRATCH/substrate-ci-delta-$SNAP.json"
mv -fT -- "$DELTA" "$REPORT" || die "could not save delta report"
log "delta report: $REPORT"

# Prune only after validation, and skip it if the checkout pin moved.
if [ -n "$STORE" ] && [ "$(ncz_pin_snapshot "$ROOT")" = "$PINNED" ]; then
    PRUNE="$(printf '%s' "$RETAIN" | "$PY" -c 'import sys,json
print(*json.load(sys.stdin)["prune"], sep="\n")')" || die "invalid retention plan"
    while IFS= read -r snap; do
        [ -n "$snap" ] || continue
        rm -rf -- "$STORE/ncz-mirror-cache/$snap" || die "could not prune snapshot $snap"
    done <<< "$PRUNE"
fi

# --- step 5: publish the validated commit to the internal remote only -------
if [ "$NO_PUSH" = 1 ]; then
    log "not pushing (--no-push)"
    exit 0
fi
REMOTE="${NCZ_CI_PUSH_REMOTE:-origin}"
URL="$(git -C "$ROOT" remote get-url --push --all "$REMOTE")" || die "could not read push URL for $REMOTE"
PLAN="$(p1 push_target_ok "$(json_argv "$REMOTE" "$URL" "$REMOTE")")" || die "could not check push target"
if ! printf '%s' "$PLAN" | "$PY" -c 'import sys,json; sys.exit(0 if json.load(sys.stdin)["ok"] else 1)'; then
    die "push target refused: $(printf '%s' "$PLAN" | "$PY" -c 'import sys,json; print(json.load(sys.stdin)["reason"])')"
fi
git -C "$ROOT" push --no-follow-tags -- "$REMOTE" "$VALIDATED:$REF" || die "push failed"
log "pushed $BRANCH to $REMOTE"
