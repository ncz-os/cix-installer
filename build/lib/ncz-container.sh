#!/bin/bash
# ncz-container.sh -- lifecycle for podman BUILD containers: deterministic
# names, ownership labels, parent-side traps, a start-of-build reaper and a
# hard ceiling on every attached container wait.
#
# WHY (seen 2026-12-21 on two build hosts). Each host held a
# localhost/ncz-imagebuild:trixie container with a RANDOM podman name
# (quizzical_snyder, elated_kapitsa) running
# `make offline-mirror ARCH=<arch> BUILD_SHA=<sha>` at ~100% CPU for 14 h and
# 5.6 days AFTER their builds had died, with no child processes. One
# bind-mounted /work/cix-installer source had been deleted. Each burned a CPU
# core and kept its host hot (95 C). Root causes, all addressed here:
#   * `podman run` without --name cannot be found again afterwards;
#   * `podman run --rm` still orphans the container when the CLI itself is
#     killed (SIGHUP on ssh drop, SIGKILL, OOM): the --rm removal is the
#     CLI's job and a dead CLI removes nothing;
#   * nothing reaped the orphans at the next build start;
#   * the attached `podman run` wait itself had no timeout, so one hung stage
#     waited forever instead of failing with an error.
# The 100%-CPU spin inside the orphan was audited and is NOT repo code: every
# loop reachable from `make offline-mirror` (the Makefile recipes, the three
# mirror builders, the verifiers, the kernel-debs chain, the components.py
# query path) is bounded or reads finite input, and GNU make itself was shown
# to exit -- not spin -- when its tree is deleted mid-run. Whatever hangs
# down there (an apt acquire/resolve pathology on vanished file:// inputs or
# a runtime quirk), the lifecycle here bounds it: the stage fails with an
# error at the ceiling (rc 124) and the container is stopped and removed.
#
# Contract (EVERY podman build container, EVERY launcher):
#   * --name ncz-build-<arch>-<stage>-<pid>  (deterministic; pid = the build)
#   * --label ncz.build=1                    (selector: the reaper ONLY looks
#     --label ncz.build.owner-pid=<pid>       at containers carrying it and
#     --label ncz.build.owner-start=<ticks>   never touches anything else)
#     --label ncz.build.run-dir=<path>
#     --label ncz.build.arch=<arch>
#     --label ncz.build.stage=<stage>
#     --label ncz.build.started=<utc>
#   * --rm (kept) + an EXIT/INT/TERM/HUP trap in the launching shell that
#     stops and removes the tracked container + an explicit stop/remove after
#     every run (covers rc != 0 including the timeout) + the reaper below for
#     the untrappable cases (SIGKILL: the owner pid is dead).
#   * rootless and rootful podman are SEPARATE stores: every launcher reaps
#     with the SAME engine it launches with (ncz_sudo podman, sudo podman or
#     bare podman). No cross-store logic; each store reaps itself.
#
# Two-shell shape (build-image.sh runs each stage body in a SUBSHELL piped to
# tee, so a subshell trap cannot see a signal sent to the main build shell):
#   * the launching (sub)shell tracks via ncz_container_track(): in-shell
#     EXIT/INT/TERM/HUP traps plus, when NCZ_CONTAINER_STATE_FILE names a
#     file, that file records the live container for the main shell;
#   * the main shell arms ncz_container_arm_main_cleanup() ONCE at build
#     start: its EXIT/INT/TERM/HUP trap stops whatever the state file names.
#     A signal to EITHER shell stops the container; a crash of either is
#     covered by the reaper at the next build start.
#
# Sourcing this file defines functions only; it starts no container and
# installs no trap by itself (safe to source from tests).
#
# Engine arguments: every function taking <engine...> reads words up to a
# literal `--`, e.g. `ncz_container_track ncz_sudo podman -- "$name"`.

# ---------------------------------------------------------------------------
# Naming and labels
# ---------------------------------------------------------------------------

# Print the deterministic container name for this build: arch, stage and the
# build pid (NCZ_BUILD_PID when the launcher exports it, else $$). A name is
# unique per live build; a stale same-name container can only come from a
# dead build (same pid reused) and is pre-cleaned, never adopted.
ncz_container_name() {
    local arch="${1:-unknown}" stage="${2:-run}"
    arch="$(printf '%s' "$arch" | tr -c 'a-zA-Z0-9_.-' '_')"
    stage="$(printf '%s' "$stage" | tr -c 'a-zA-Z0-9_.-' '_')"
    [ -n "$arch" ] || arch="unknown"
    [ -n "$stage" ] || stage="run"
    printf 'ncz-build-%s-%s-%s\n' "$arch" "$stage" "${NCZ_BUILD_PID:-$$}"
}

# Fill the named array with the --label arguments for a build container.
# Kernel start time of a process in clock ticks since boot: field 22 of
# /proc/<pid>/stat. The command name (field 2) may contain spaces or
# parentheses, so count from after its last ")".
_ncz_container_proc_start() {
    local line
    { IFS= read -r -d '' line < "/proc/$1/stat" || [ -n "$line" ]; } 2>/dev/null || return 1
    line="${line##*) }"
    # shellcheck disable=SC2086
    set -- $line
    [ -n "${20:-}" ] || return 1
    printf '%s\n' "${20}"
}

# <run-dir> is the build's ephemeral run directory.
ncz_container_label_args() {
    local -n _ncz_out="$1"
    local arch="${2:-unknown}" stage="${3:-run}" rundir="${4:-$PWD}"
    local started; started="$(date -u +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || date -u)"
    # Owner start time pins the pid against reuse: a dead owner's pid may be
    # recycled by an unrelated process, but not with the same fork time.
    # Linux-only; empty elsewhere and the reaper falls back to a plain
    # aliveness check.
    local ostart=""
    if [ -r "/proc/${NCZ_BUILD_PID:-$$}" ]; then
        ostart="$(_ncz_container_proc_start "${NCZ_BUILD_PID:-$$}" || true)"
    fi
    _ncz_out=(
        --label "ncz.build=1"
        --label "ncz.build.owner-pid=${NCZ_BUILD_PID:-$$}"
        --label "ncz.build.arch=$arch"
        --label "ncz.build.stage=$stage"
        --label "ncz.build.run-dir=$rundir"
        --label "ncz.build.started=$started"
    )
    [ -n "$ostart" ] && _ncz_out+=(--label "ncz.build.owner-start=$ostart")
}

# NOTE on engine arguments: each function below parses its "<engine...> --"
# prefix with a tiny inline loop (`while ... != "--" ...; shift`), because
# `shift` cannot cross a function boundary. The loop shape is identical
# everywhere by construction.

# Remove a stale same-name container BEFORE launching, but ONLY when it
# carries our label (a dead build's leftover, possibly under a reused pid).
# A same-name container WITHOUT our label is refused loudly: never touch
# what is not provably ours. Missing container (or missing engine) is OK.
ncz_container_preclean() {
    local -a eng=()
    while [ "$#" -gt 0 ] && [ "${1:-}" != "--" ]; do eng+=("$1"); shift; done
    [ "${1:-}" = "--" ] && shift
    local name="${1:-}"
    [ -n "$name" ] || { echo "[container] ERROR: preclean needs a name" >&2; return 2; }
    [ "${#eng[@]}" -gt 0 ] || { echo "[container] ERROR: preclean needs an engine" >&2; return 2; }
    "${eng[@]}" inspect --format '{{.Name}}' "$name" >/dev/null 2>&1 || return 0
    local ours
    ours="$("${eng[@]}" inspect --format '{{index .Config.Labels "ncz.build"}}' "$name" 2>/dev/null || true)"
    if [ "$ours" = "1" ]; then
        echo "[container] removing stale same-name build container: $name" >&2
        "${eng[@]}" rm -f "$name" >/dev/null 2>&1 || true
        return 0
    fi
    echo "[container] ERROR: container name $name is taken by a container WITHOUT the ncz.build label; refusing to touch it" >&2
    return 1
}

# ---------------------------------------------------------------------------
# Tracking + traps (launching shell)
# ---------------------------------------------------------------------------
NCZ_CONTAINER_ACTIVE_NAME=""
NCZ_CONTAINER_ENGINE=()
NCZ_CONTAINER_PREV_EXIT=""

# Stop and remove the tracked container, if any. Self-clearing: the first
# call in a trap chain does the work and later links no-op, so repeated
# installs across stages cost nothing at exit. Never fails the caller.
_ncz_container_stop_now() {
    [ -n "$NCZ_CONTAINER_ACTIVE_NAME" ] || return 0
    [ "${#NCZ_CONTAINER_ENGINE[@]}" -gt 0 ] || return 0
    local name="$NCZ_CONTAINER_ACTIVE_NAME"
    NCZ_CONTAINER_ACTIVE_NAME=""
    "${NCZ_CONTAINER_ENGINE[@]}" stop -t 10 "$name" >/dev/null 2>&1 || true
    "${NCZ_CONTAINER_ENGINE[@]}" rm -f "$name" >/dev/null 2>&1 || true
    return 0
}

# Remember the live container for the MAIN shell (two-shell shape). One
# printf = one short write, so a concurrent reader sees the old or the new
# content, never a torn one. Only when NCZ_CONTAINER_STATE_FILE is set.
_ncz_container_state_write() {
    [ -n "${NCZ_CONTAINER_STATE_FILE:-}" ] || return 0
    [ -n "$NCZ_CONTAINER_ACTIVE_NAME" ] || return 0
    printf '%s\n%s\n' "$NCZ_CONTAINER_ACTIVE_NAME" "${NCZ_CONTAINER_ENGINE[*]}" \
        > "$NCZ_CONTAINER_STATE_FILE" 2>/dev/null || true
}

_ncz_container_state_clear() {
    [ -n "${NCZ_CONTAINER_STATE_FILE:-}" ] || return 0
    rm -f "$NCZ_CONTAINER_STATE_FILE" 2>/dev/null || true
}

# EXIT handler: stop the tracked container, then run the previously chained
# command. The previous command is CLEARED before eval so an alternating
# chain (ours -> chown-back -> ours -> ...) terminates: the second visit
# finds nothing left to run. Chown-back links are idempotent (same dirs),
# so skipping their repeats loses nothing.
_ncz_container_trap_exit() {
    local rc=$?
    _ncz_container_stop_now
    local prev="$NCZ_CONTAINER_PREV_EXIT"
    NCZ_CONTAINER_PREV_EXIT=""
    [ -n "$prev" ] && { eval "$prev" || true; }
    return "$rc"
}

# INT/TERM/HUP handler: stop the container, then exit with the conventional
# code. The EXIT trap fires next (a no-op for us now) and runs the rest of
# the chain.
_ncz_container_trap_sig() {
    _ncz_container_stop_now
    exit "${1:-143}"
}

# Track a live container in THIS shell: install chained EXIT/INT/TERM/HUP
# traps that stop and remove it. Call AFTER any other trap installs in this
# shell (e.g. ncz_trap_chown_back) so the chain order is deterministic:
# container cleanup first, then the previous handler. Re-arming in the same
# shell just updates the tracked name (no chain growth).
# Usage: ncz_container_track <engine...> -- <name>
ncz_container_track() {
    local -a eng=()
    while [ "$#" -gt 0 ] && [ "${1:-}" != "--" ]; do eng+=("$1"); shift; done
    [ "${1:-}" = "--" ] && shift
    local name="${1:-}"
    [ -n "$name" ] || { echo "[container] ERROR: track needs a name" >&2; return 2; }
    [ "${#eng[@]}" -gt 0 ] || { echo "[container] ERROR: track needs an engine" >&2; return 2; }
    NCZ_CONTAINER_ENGINE=("${eng[@]}")
    NCZ_CONTAINER_ACTIVE_NAME="$name"
    _ncz_container_state_write
    local cur; cur="$(trap -p EXIT 2>/dev/null || true)"
    case "$cur" in
        "trap -- '_ncz_container_trap_exit' EXIT") return 0 ;;
    esac
    # Chain the previous EXIT trap (build-image.sh: the lock removal;
    # per-stage subshells: the chown-back handler). Only bash's canonical
    # `trap -- 'CMD' EXIT` form is accepted, so eval never sees an
    # unrecognised string (same rule as ncz_trap_chown_back).
    NCZ_CONTAINER_PREV_EXIT=""
    case "$cur" in
        "trap -- '"*"' EXIT")
            NCZ_CONTAINER_PREV_EXIT="${cur#trap -- \'}"
            NCZ_CONTAINER_PREV_EXIT="${NCZ_CONTAINER_PREV_EXIT%\' EXIT}" ;;
    esac
    trap '_ncz_container_trap_exit' EXIT
    trap '_ncz_container_trap_sig 130' INT
    trap '_ncz_container_trap_sig 143' TERM HUP
}

# Stop whatever is tracked RIGHT NOW (explicit post-run cleanup: covers a
# timed-out or failed `podman run`, where the shell itself survives and no
# trap fires) and clear the tracking, including the main-shell state file.
ncz_container_stop_tracked() {
    _ncz_container_stop_now
    _ncz_container_state_clear
}

# Forget the tracked container WITHOUT stopping it (the run already removed
# it, e.g. a clean --rm exit). Clears the main-shell state file too.
ncz_container_untrack() {
    NCZ_CONTAINER_ACTIVE_NAME=""
    _ncz_container_state_clear
}

# ---------------------------------------------------------------------------
# Main-shell cleanup (two-shell shape: build-image.sh)
# ---------------------------------------------------------------------------
NCZ_CONTAINER_MAIN_PREV_EXIT=""

_ncz_container_main_stop() {
    [ -n "${NCZ_CONTAINER_STATE_FILE:-}" ] || return 0
    [ -s "$NCZ_CONTAINER_STATE_FILE" ] || return 0
    local name="" engline=""
    name="$(sed -n '1p' "$NCZ_CONTAINER_STATE_FILE" 2>/dev/null || true)"
    engline="$(sed -n '2p' "$NCZ_CONTAINER_STATE_FILE" 2>/dev/null || true)"
    [ -n "$name" ] && [ -n "$engline" ] || return 0
    # Engine words are ours (e.g. "ncz_sudo podman"); word-splitting here is
    # intentional. The state file is never deleted here: the launching
    # subshell owns it and may still be running.
    # shellcheck disable=SC2086
    $engline stop -t 10 "$name" >/dev/null 2>&1 || true
    # shellcheck disable=SC2086
    $engline rm -f "$name" >/dev/null 2>&1 || true
}

_ncz_container_main_trap_exit() {
    local rc=$?
    _ncz_container_main_stop
    local prev="$NCZ_CONTAINER_MAIN_PREV_EXIT"
    NCZ_CONTAINER_MAIN_PREV_EXIT=""
    [ -n "$prev" ] && { eval "$prev" || true; }
    return "$rc"
}

_ncz_container_main_trap_sig() {
    _ncz_container_main_stop
    exit "${1:-143}"
}

# Arm the MAIN shell once per build: on EXIT/INT/TERM/HUP, stop whatever
# container the state file names (written by the launching subshell via
# ncz_container_track). Requires NCZ_CONTAINER_STATE_FILE to be set.
# Chains the previous EXIT trap (the build lock removal).
ncz_container_arm_main_cleanup() {
    [ -n "${NCZ_CONTAINER_STATE_FILE:-}" ] || {
        echo "[container] ERROR: arm_main_cleanup needs NCZ_CONTAINER_STATE_FILE" >&2; return 2; }
    local cur; cur="$(trap -p EXIT 2>/dev/null || true)"
    case "$cur" in
        "trap -- '_ncz_container_main_trap_exit' EXIT") return 0 ;;
    esac
    NCZ_CONTAINER_MAIN_PREV_EXIT=""
    case "$cur" in
        "trap -- '"*"' EXIT")
            NCZ_CONTAINER_MAIN_PREV_EXIT="${cur#trap -- \'}"
            NCZ_CONTAINER_MAIN_PREV_EXIT="${NCZ_CONTAINER_MAIN_PREV_EXIT%\' EXIT}" ;;
    esac
    trap '_ncz_container_main_trap_exit' EXIT
    trap '_ncz_container_main_trap_sig 130' INT
    trap '_ncz_container_main_trap_sig 143' TERM HUP
}

# ---------------------------------------------------------------------------
# Timeout ceiling for attached runs
# ---------------------------------------------------------------------------
NCZ_CONTAINER_TIMEOUT_WARNED=""

# Resolve the ceiling (seconds) for one attached run: a nonempty
# NCZ_CRUN_TIMEOUT overrides the default. Zero disables. Prints the
# seconds, or nothing when disabled.
ncz_container_timeout_secs() {
    local def="${1:-21600}"
    local t="${NCZ_CRUN_TIMEOUT:-$def}"
    case "$t" in
        *[!0-9]*)
            echo "[container] WARN: NCZ_CRUN_TIMEOUT='$t' is not seconds; using default $def" >&2
            printf '%s\n' "$def"; return 0 ;;
        *)
            if [ -n "${t//0/}" ]; then
                printf '%s\n' "$t"
            fi
            return 0 ;;
    esac
}

# Fill the named array with the timeout prefix for `podman run`, or leave it
# empty when disabled or when `timeout(1)` is unavailable (a loud one-line
# warning then; the run proceeds unprotected rather than failing a host
# that lacks coreutils-timeout). A populated prefix ends with the applied seconds.
# Usage: ncz_container_timeout_prefix PREFIX_ARR <default-secs>
ncz_container_timeout_prefix() {
    local -n _ncz_out="$1"
    local def="${2:-21600}"
    _ncz_out=()
    local secs; secs="$(ncz_container_timeout_secs "$def")"
    [ -n "$secs" ] || return 0
    if ! command -v timeout >/dev/null 2>&1; then
        if [ "$NCZ_CONTAINER_TIMEOUT_WARNED" != "1" ]; then
            NCZ_CONTAINER_TIMEOUT_WARNED="1"
            echo "[container] WARN: timeout(1) not found; running containers without a ceiling" >&2
        fi
        return 0
    fi
    _ncz_out=(timeout --signal=TERM --kill-after=30 "$secs")
}

# Per-stage default ceilings. Basis: the cold offline-mirror measured 788 s
# (docs/BUILD-STABILITY.md), so 7200 is ~9x headroom; the image assembly is
# local I/O and 10800 is several times a slow run. Unknown stages get 6 h:
# generous enough to never false-positive, tight enough that a 14-hour hang
# (the incident) is cut down by more than half. Override any of them with
# NCZ_CRUN_TIMEOUT=<seconds> (0 disables).
ncz_container_stage_timeout() {
    case "${1:-}" in
        offline-mirror) printf '7200\n' ;;
        image) printf '10800\n' ;;
        mkosi|mkosi-bootstrap) printf '7200\n' ;;
        deb_run|deb-run|packaging) printf '3600\n' ;;
        accel-overlays) printf '7200\n' ;;
        *) printf '21600\n' ;;
    esac
}

# ---------------------------------------------------------------------------
# Reaper: stop labeled orphans at build start
# ---------------------------------------------------------------------------

# True when the owner described by (pid, start-epoch) could still be the same
# live process. Prefers /proc (robust across users, unlike kill -0 which fails
# with EPERM); falls back to kill -0 without /proc. An empty pid is never
# alive (caller treats "no owner recorded" as unverifiable, not stale).
_ncz_container_owner_alive() {
    local pid="${1:-}" ostart="${2:-}"
    case "$pid" in ""|*[!0-9]*) return 1 ;; esac
    if [ -d /proc ]; then
        [ -e "/proc/$pid" ] || return 1
        if [ -n "$ostart" ]; then
            local cur
            # A failed lookup cannot establish that this PID was reused.
            if cur="$(_ncz_container_proc_start "$pid")" &&
                [ -n "$cur" ] && [ "$cur" != "$ostart" ]; then
                return 1
            fi
        fi
        return 0
    fi
    kill -0 "$pid" 2>/dev/null
}

# Stop (when running) and remove every container carrying the ncz.build
# label whose owner is gone. If no owner was recorded, use a missing run
# directory as evidence of staleness. Logs every action.
# ONLY label-selected containers are listed, so unlabeled containers are
# never even inspected. A container that records neither owner nor run dir
# is skipped (staleness unprovable). Never fails the caller: a broken
# engine must not abort a build (it logs and returns 0).
# Usage: ncz_container_reap_stale <engine...>
ncz_container_reap_stale() {
    local -a eng=("$@")
    [ "${#eng[@]}" -gt 0 ] || { echo "[container-reaper] ERROR: reap needs an engine" >&2; return 0; }
    # Last engine word is the binary (podman in all three engine shapes);
    # a host without it (e.g. --no-container runs) skips loudly, not silently.
    local bin="${eng[${#eng[@]}-1]}"
    command -v "$bin" >/dev/null 2>&1 || {
        echo "[container-reaper] $bin not available; skipping"
        return 0
    }
    local ids
    ids="$("${eng[@]}" ps -a --filter label=ncz.build=1 --format '{{.ID}}' 2>/dev/null || true)"
    if [ -z "$ids" ]; then
        echo "[container-reaper] no ncz.build containers to examine"
        return 0
    fi
    local reaped=0 kept=0 skipped=0
    local id status owner ostart rundir stage cname
    while IFS= read -r id; do
        [ -n "$id" ] || continue
        status="$("${eng[@]}" inspect --format '{{.State.Status}}' "$id" 2>/dev/null || true)"
        [ -n "$status" ] || { skipped=$((skipped + 1)); continue; }  # raced away
        owner="$("${eng[@]}" inspect --format '{{index .Config.Labels "ncz.build.owner-pid"}}' "$id" 2>/dev/null || true)"
        ostart="$("${eng[@]}" inspect --format '{{index .Config.Labels "ncz.build.owner-start"}}' "$id" 2>/dev/null || true)"
        rundir="$("${eng[@]}" inspect --format '{{index .Config.Labels "ncz.build.run-dir"}}' "$id" 2>/dev/null || true)"
        stage="$("${eng[@]}" inspect --format '{{index .Config.Labels "ncz.build.stage"}}' "$id" 2>/dev/null || true)"
        cname="$("${eng[@]}" inspect --format '{{.Name}}' "$id" 2>/dev/null || true)"
        [ -n "$cname" ] || cname="$id"
        local stale="" why=""
        if [ -n "$owner" ] && ! _ncz_container_owner_alive "$owner" "$ostart"; then
            stale="1"; why="owner pid $owner is gone"
        elif [ -z "$owner" ] && [ -n "$rundir" ] && [ ! -e "$rundir" ]; then
            stale="1"; why="run dir $rundir is gone"
        fi
        if [ -z "$stale" ]; then
            if [ -z "$owner" ] && [ -z "$rundir" ]; then
                skipped=$((skipped + 1))
            else
                kept=$((kept + 1))
            fi
            continue
        fi
        echo "[container-reaper] stopping stale build container $cname (stage ${stage:-?}: $why)"
        if [ "$status" = "running" ]; then
            "${eng[@]}" stop -t 10 "$id" >/dev/null 2>&1 || true
        fi
        "${eng[@]}" rm -f "$id" >/dev/null 2>&1 || true
        reaped=$((reaped + 1))
    done <<<"$ids"
    echo "[container-reaper] done: $reaped reaped, $kept live (kept), $skipped skipped"
    return 0
}
