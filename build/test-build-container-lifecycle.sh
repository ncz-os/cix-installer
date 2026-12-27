#!/bin/bash
# test-build-container-lifecycle.sh -- a build container must never outlive
# its build (2026-12-21 orphan incident).
#
# WHY.  Two build hosts held localhost/ncz-imagebuild:trixie containers with
# RANDOM podman names (quizzical_snyder, elated_kapitsa) running
# `make offline-mirror ARCH=<arch> BUILD_SHA=<sha>` at ~100% CPU for 14 h and
# 5.6 days after their builds had died, with no child processes.  One had had
# its bind-mounted /work/cix-installer source deleted.  Each burned a core and
# kept the host at 95 C.  A bare `podman run` cannot be found again; a dead
# podman CLI removes nothing even with --rm; nothing reaped the orphans.
#
# RULE (pinned here, build/lib/ncz-container.sh):
#   1. every build container carries a deterministic name and the ncz.build=1
#      ownership label set (owner pid, run dir, arch, stage);
#   2. the launching shell registers EXIT/INT/TERM/HUP traps that stop and
#      remove it, and the run is explicitly stopped after every `podman run`;
#   3. at build start the reaper stops ONLY labeled containers whose owner pid
#      is gone. A missing run dir is used when no owner was recorded;
#   4. a hung attached run is bounded by a ceiling and fails with rc 124
#      instead of waiting forever.
#
# A STUB podman (not a real one) is used throughout: it records every
# invocation to an args log and answers `inspect`/`ps` from a tiny state
# directory, so the whole lifecycle is asserted without a container runtime.
#
#   build/test-build-container-lifecycle.sh   exit 0 all pass, 1 any FAIL
set -uo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
LIB="$ROOT/build/lib/ncz-container.sh"
BIN="$ROOT/build/build-image.sh"
PASS=0; FAIL=0
ok()  { PASS=$((PASS + 1)); printf 'ok   %s\n' "$*"; }
bad() { FAIL=$((FAIL + 1)); printf 'FAIL %s\n' "$*"; }

SCRATCH="${NCZ_TEST_SCRATCH:-$ROOT/build/.ctlife.$$}"
rm -rf "$SCRATCH"; mkdir -p "$SCRATCH"
trap 'rm -rf "$SCRATCH" 2>/dev/null' EXIT

# --- 0. the library exists, is sourceable, and defines the contract -------
if [ -r "$LIB" ]; then
    ok "build/lib/ncz-container.sh is present"
else
    bad "build/lib/ncz-container.sh is missing"
    printf 'RESULT: PASS=%d FAIL=%d\n' "$PASS" "$FAIL"
    exit 1
fi
if bash -n "$LIB" 2>/dev/null; then
    ok "ncz-container.sh parses"
else
    bad "ncz-container.sh has a syntax error"
fi
# Sourcing must define functions and install NO trap (tests source it).
probe="$(mktemp "$SCRATCH/probe.XXXXXX")"
{
    echo 'set -uo pipefail'
    echo ". '$LIB'"
    echo 'trap -p EXIT 2>/dev/null || true'
    echo 'declare -F ncz_container_reap_stale >/dev/null && echo has_reaper'
} > "$probe"
ps_out="$(bash "$probe" 2>/dev/null)"
if grep -q has_reaper <<<"$ps_out"; then
    ok "sourcing defines ncz_container_reap_stale"
else
    bad "sourcing does not define ncz_container_reap_stale"
fi
if grep -q 'trap --' <<<"$ps_out"; then
    bad "sourcing the library installed a trap (it must define functions only)"
else
    ok "sourcing installs no trap by itself"
fi

# --- stub podman ----------------------------------------------------------
# mk_stub DIR -> creates DIR/podman, a fake engine whose subcommands record
# every invocation into DIR/args (one line per call, args NUL-separated into
# DIR/argv) and whose `inspect`/`ps` read DIR/containers/<id>.<field>.
# Layout: DIR/containers/<name>/status, /labels/<key>, /name
mk_stub() {
    local d="$1"
    mkdir -p "$d/bin" "$d/containers"
    cat > "$d/bin/podman" <<'STUB'
#!/bin/bash
# stub podman: record every call, answer ps/inspect from the fixture dir.
D="${NCZ_STUB_DIR:?}"
{ printf '>>'; printf ' %s' "$@"; printf '\n'; } >> "$D/args"

# First positional word is either the verb or a flag; find the verb.
args=("$@")
verb=""; vi=-1
for ((i=0; i<${#args[@]}; i++)); do
    case "${args[$i]}" in
        --*) continue ;;
        *) verb="${args[$i]}"; vi=$i; break ;;
    esac
done
rest=("${args[@]:$((vi+1))}")

field_of() { # <container> <format>
    local c="$1" f="$2" key
    case "$f" in
        '{{.State.Status}}') cat "$D/containers/$c/status" 2>/dev/null ;;
        '{{.Name}}')         cat "$D/containers/$c/name" 2>/dev/null ;;
        '{{index .Config.Labels "'*'"}}')
            key="${f#*Labels \"}"; key="${key%%\"*}"
            cat "$D/containers/$c/labels/$key" 2>/dev/null ;;
    esac
}

case "$verb" in
    ps)
        want=""
        for a in "${rest[@]}"; do
            case "$a" in label=*) want="${a#label=}" ;; esac
        done
        for cdir in "$D"/containers/*/; do
            [ -d "$cdir" ] || continue
            c="$(basename "$cdir")"
            if [ -n "$want" ]; then
                k="${want%%=*}"; v="${want#*=}"
                [ "$(cat "$cdir/labels/$k" 2>/dev/null)" = "$v" ] || continue
            fi
            printf '%s\n' "$c"
        done
        ;;
    inspect)
        fmt=""; id=""
        for ((i=0; i<${#rest[@]}; i++)); do
            case "${rest[$i]}" in
                --format) fmt="${rest[$((i+1))]}"; i=$((i+1)) ;;
                -*) ;;
                *) [ -z "$id" ] && id="${rest[$i]}" ;;
            esac
        done
        v="$(field_of "$id" "$fmt")"
        [ -n "$v" ] && printf '%s\n' "$v"
        ;;
    stop|rm|start|kill|create)
        exit 0
        ;;
    *)
        exit 0
        ;;
esac
STUB
    chmod +x "$d/bin/podman"
}

# add_ctr DIR NAME LABEL_KV... -- register a fixture container.
# Labels are given as key=value pairs; status defaults to running.
add_ctr() {
    local d="$1" name="$2"; shift 2
    mkdir -p "$d/containers/$name/labels"
    printf 'running\n' > "$d/containers/$name/status"
    printf '%s\n' "$name" > "$d/containers/$name/name"
    local kv
    for kv in "$@"; do
        printf '%s\n' "${kv#*=}" > "$d/containers/$name/labels/${kv%%=*}"
    done
}

# ==========================================================================
# 1. naming + labels are deterministic and tied to the build
# ==========================================================================
echo "== 1. deterministic name + ownership labels =="
n1="$(NCZ_BUILD_PID=4242 bash -c ". '$LIB'; ncz_container_name amd64 offline-mirror")"
n2="$(NCZ_BUILD_PID=4242 bash -c ". '$LIB'; ncz_container_name amd64 offline-mirror")"
[ "$n1" = "$n2" ] && ok "the name is deterministic ($n1)" || bad "name not deterministic: $n1 vs $n2"
case "$n1" in ncz-build-amd64-offline-mirror-4242) ok "the name encodes arch, stage and build pid" ;;
    *) bad "unexpected container name: $n1" ;; esac
n3="$(NCZ_BUILD_PID=9999 bash -c ". '$LIB'; ncz_container_name arm64 image")"
case "$n3" in ncz-build-arm64-image-9999) ok "a different pid/arch/stage gives a different name" ;;
    *) bad "unexpected container name: $n3" ;; esac

# label args carry the selector + owner + run dir
lbls="$(NCZ_BUILD_PID=4242 bash -c ". '$LIB'; declare -a L; ncz_container_label_args L amd64 offline-mirror /tmp/run.42; printf '%s\n' \"\${L[@]}\"")"
grep -Fxq -- '--label' <<<"$lbls" && ok "label args are --label pairs" || bad "label args are not --label pairs"
for want in "ncz.build=1" "ncz.build.owner-pid=4242" "ncz.build.arch=amd64" \
            "ncz.build.stage=offline-mirror" "ncz.build.run-dir=/tmp/run.42"; do
    if grep -Fxq -- "$want" <<<"$lbls"; then
        ok "label set carries $want"
    else
        bad "label set is missing $want"
    fi
done

# ==========================================================================
# 2. the launcher in build-image.sh names + labels + removes + traps
# ==========================================================================
echo "== 2. ncz_container_run wires name, labels, --rm, trap and the ceiling =="
cr="$(awk '/^ncz_container_run\(\)[[:space:]]*\{/{p=1} p{print} p&&/^\}$/{exit}' "$BIN")"
[ -n "$cr" ] || bad "could not extract ncz_container_run from build-image.sh"
grep -q -- '--name "\$cname"' <<<"$cr" && ok "podman run gets --name \$cname" \
    || bad "ncz_container_run does not pass --name"
grep -q -- '--rm' <<<"$cr" && ok "podman run keeps --rm" || bad "ncz_container_run lost --rm"
grep -q 'ncz_container_label_args' <<<"$cr" && ok "ncz_container_run builds the ownership labels" \
    || bad "ncz_container_run does not build labels"
grep -q 'ncz_container_track' <<<"$cr" && ok "ncz_container_run registers the parent-side trap" \
    || bad "ncz_container_run does not register a trap"
grep -q 'ncz_container_stop_tracked' <<<"$cr" && ok "ncz_container_run stops the container after the run" \
    || bad "ncz_container_run does not stop the container after the run"
grep -q 'ncz_container_timeout_prefix' <<<"$cr" && ok "ncz_container_run bounds the attached wait" \
    || bad "ncz_container_run has no timeout ceiling"
grep -q 'ncz_container_preclean' <<<"$cr" && ok "ncz_container_run pre-cleans a stale same-name container" \
    || bad "ncz_container_run does not pre-clean a stale same-name container"

# build-image.sh arms the main-shell cleanup and reaps at build start
grep -q 'ncz_container_arm_main_cleanup' "$BIN" && ok "build-image.sh arms the main-shell cleanup" \
    || bad "build-image.sh does not arm the main-shell cleanup"
grep -q 'ncz_container_reap_stale' "$BIN" && ok "build-image.sh reaps stale build containers at start" \
    || bad "build-image.sh does not reap stale build containers"
grep -q 'ncz-container.sh' "$BIN" && ok "build-image.sh sources the container lifecycle library" \
    || bad "build-image.sh does not source build/lib/ncz-container.sh"

# ==========================================================================
# 3. parent killed -> the container is stopped and removed (trap)
# ==========================================================================
echo "== 3. a killed parent stops and removes its container =="
d3="$SCRATCH/t3"; mk_stub "$d3"
# The tracked container exists in the fixture as running.
add_ctr "$d3" "ncz-build-amd64-offline-mirror-777" "ncz.build=1"
# A child shell tracks the container, then gets SIGKILLed (the untrappable
# case is covered by the reaper in section 5; here SIGTERM proves the trap).
cat > "$d3/child.sh" <<CHILD
set -uo pipefail
. "$LIB"
track() { NCZ_CONTAINER_ACTIVE_NAME="\$1"; NCZ_CONTAINER_ENGINE=("$d3/bin/podman"); }
# Install the real traps (ncz_container_track does this and records state).
NCZ_BUILD_PID=777
ncz_container_track "$d3/bin/podman" -- "ncz-build-amd64-offline-mirror-777"
# Simulate the running container then wait to be signalled.
sleep 30
CHILD
NCZ_STUB_DIR="$d3" bash "$d3/child.sh" &
cpid=$!
sleep 0.4
kill -TERM "$cpid" 2>/dev/null
wait "$cpid" 2>/dev/null
# The trap must have called stop and rm on the tracked name.
if grep -qE "(^| )stop( |$)" "$d3/args" 2>/dev/null; then
    ok "TERM to the parent ran the trap and stopped the container"
else
    bad "TERM to the parent did not stop the container (args: $(tr '\n' ';' < "$d3/args" 2>/dev/null))"
fi
if grep -qE "(^| )rm( |$)" "$d3/args" 2>/dev/null; then
    ok "TERM to the parent ran the trap and removed the container"
else
    bad "TERM to the parent did not remove the container"
fi
if grep -q "ncz-build-amd64-offline-mirror-777" "$d3/args" 2>/dev/null; then
    ok "the trap named the deterministic container"
else
    bad "the trap did not name the tracked container"
fi

# ==========================================================================
# 4. reaper: stale labeled container with a DEAD owner -> stopped
# ==========================================================================
echo "== 4. the reaper stops a labeled container whose owner pid is gone =="
d4="$SCRATCH/t4"; mk_stub "$d4"
# A pid that cannot exist (pid 1 exists; use a very large pid unlikely to be live).
dead_pid=4194303
# Ensure the chosen pid is really dead.
if [ -e "/proc/$dead_pid" ]; then dead_pid=4194302; fi
mkdir -p "$d4/rundir-live"
add_ctr "$d4" "ncz-build-amd64-offline-mirror-100" \
    "ncz.build=1" "ncz.build.owner-pid=$dead_pid" "ncz.build.run-dir=$d4/rundir-live" \
    "ncz.build.arch=amd64" "ncz.build.stage=offline-mirror"
NCZ_STUB_DIR="$d4" bash -c ". '$LIB'; ncz_container_reap_stale '$d4/bin/podman'" >"$d4/out" 2>&1
if grep -qE "stop( |$)" "$d4/args" 2>/dev/null; then
    ok "reaper stopped the container with a dead owner pid"
else
    bad "reaper did not stop the container with a dead owner pid"
fi
if grep -qE "rm( |$)" "$d4/args" 2>/dev/null; then
    ok "reaper removed the container with a dead owner pid"
else
    bad "reaper did not remove the container with a dead owner pid"
fi
if grep -q "owner pid $dead_pid is gone" "$d4/out" 2>/dev/null; then
    ok "reaper logged WHY it stopped it (owner pid gone)"
else
    bad "reaper did not log the dead-owner reason"
fi

# ==========================================================================
# 5. reaper: a missing run dir is evidence only if no owner was recorded
# ==========================================================================
echo "== 5. the reaper checks the owner before using the run directory =="
d5="$SCRATCH/t5"; mk_stub "$d5"
live_pid=$$
add_ctr "$d5" "ncz-build-arm64-image-200" \
    "ncz.build=1" "ncz.build.owner-pid=$live_pid" \
    "ncz.build.run-dir=$d5/does-not-exist" "ncz.build.stage=image"
NCZ_STUB_DIR="$d5" bash -c ". '$LIB'; ncz_container_reap_stale '$d5/bin/podman'" >"$d5/out" 2>&1
if grep -q '0 reaped, 1 live' "$d5/out" &&
    ! grep -qE '(^| )(stop|rm)( |$)' "$d5/args"; then
    ok "reaper leaves a live owner's container alone when its run directory is gone"
else
    bad "reaper touched a live owner's container when its run directory was gone"
fi
d5="$SCRATCH/t5-no-owner"; mk_stub "$d5"
add_ctr "$d5" "ncz-build-arm64-image-201" \
    "ncz.build=1" "ncz.build.run-dir=$d5/does-not-exist" "ncz.build.stage=image"
NCZ_STUB_DIR="$d5" bash -c ". '$LIB'; ncz_container_reap_stale '$d5/bin/podman'" >"$d5/out" 2>&1
if grep -qE "stop( |$)" "$d5/args" 2>/dev/null; then
    ok "reaper stopped the container whose run dir is gone"
else
    bad "reaper did not stop the container whose run dir is gone"
fi
if grep -q "run dir .* is gone" "$d5/out" 2>/dev/null; then
    ok "reaper logged WHY it stopped it (run dir gone)"
else
    bad "reaper did not log the run-dir-gone reason"
fi

# ==========================================================================
# 6. reaper: live labeled container is KEPT (owner alive, run dir present)
# ==========================================================================
echo "== 6. the reaper leaves a live labeled container alone =="
d6="$SCRATCH/t6"; mk_stub "$d6"
mkdir -p "$d6/rundir-live"
add_ctr "$d6" "ncz-build-arm64-offline-mirror-300" \
    "ncz.build=1" "ncz.build.owner-pid=$$" "ncz.build.run-dir=$d6/rundir-live" \
    "ncz.build.stage=offline-mirror"
NCZ_STUB_DIR="$d6" bash -c ". '$LIB'; ncz_container_reap_stale '$d6/bin/podman'" >"$d6/out" 2>&1
if grep -qE "(^| )stop( |$)|(^| )rm( |$)" "$d6/args" 2>/dev/null; then
    bad "reaper touched a live container: $(tr '\n' ';' < "$d6/args")"
else
    ok "reaper left the live labeled container untouched"
fi

d6_start="$SCRATCH/t6-start"; mk_stub "$d6_start"
mkdir -p "$d6_start/rundir-live"
add_ctr "$d6_start" "ncz-build-arm64-offline-mirror-301" \
    "ncz.build=1" "ncz.build.owner-pid=$$" "ncz.build.owner-start=123" \
    "ncz.build.run-dir=$d6_start/rundir-live"
NCZ_STUB_DIR="$d6_start" bash -c '
    . "$1"
    _ncz_container_proc_start() { return 1; }
    ncz_container_reap_stale "$2"
' _ "$LIB" "$d6_start/bin/podman" >"$d6_start/out" 2>&1
if grep -q '0 reaped, 1 live' "$d6_start/out" &&
    ! grep -qE '(^| )(stop|rm)( |$)' "$d6_start/args"; then
    ok "reaper keeps the live owner when its start time cannot be read"
else
    bad "reaper did not keep the live owner when its start time could not be read"
fi

NCZ_STUB_DIR="$d6_start" bash -c '
    . "$1"
    _ncz_container_proc_start() { echo 456; }
    ncz_container_reap_stale "$2"
' _ "$LIB" "$d6_start/bin/podman" >"$d6_start/out" 2>&1
if grep -q '1 reaped, 0 live' "$d6_start/out"; then
    ok "reaper still removes the container when the owner PID was reused"
else
    bad "reaper kept a container after its owner PID was reused"
fi

# The owner label must be the kernel start time, which survives procfs inode
# eviction, not the timestamp of the procfs directory.
want=$(sed 's/.*) //' "/proc/$$/stat" | awk '{print $20}')
got=$(NCZ_BUILD_PID=$$ bash -c '. "$1"; ncz_container_label_args a amd64 run /tmp; printf "%s\n" "${a[@]}"' _ "$LIB" |
    sed -n 's/^ncz.build.owner-start=//p')
if [ -n "$want" ] && [ "$got" = "$want" ]; then
    ok "owner start label is the kernel process start time"
else
    bad "owner start label is '$got', expected '$want'"
fi

# ==========================================================================
# 7. reaper: an UNLABELED container is never touched
# ==========================================================================
echo "== 7. the reaper never touches an unlabeled container =="
d7="$SCRATCH/t7"; mk_stub "$d7"
# An unlabeled container (no ncz.build label) that LOOKS stale: dead owner-ish
# naming and a run dir that does not exist -- it must still be ignored.
add_ctr "$d7" "quizzical_snyder"
NCZ_STUB_DIR="$d7" bash -c ". '$LIB'; ncz_container_reap_stale '$d7/bin/podman'" >"$d7/out" 2>&1
if grep -qE "(^| )stop( |$)|(^| )rm( |$)" "$d7/args" 2>/dev/null; then
    bad "reaper touched an unlabeled container: $(tr '\n' ';' < "$d7/args")"
else
    ok "reaper left the unlabeled container untouched"
fi
if grep -q "quizzical_snyder" "$d7/args" 2>/dev/null; then
    bad "reaper even inspected the unlabeled container"
else
    ok "reaper never even inspected the unlabeled container (label-selected listing)"
fi
# A labeled stale container AND an unlabeled one in the same store: only the
# labeled one is reaped.
d7b="$SCRATCH/t7b"; mk_stub "$d7b"
add_ctr "$d7b" "elated_kapitsa"
add_ctr "$d7b" "ncz-build-amd64-offline-mirror-400" \
    "ncz.build=1" "ncz.build.owner-pid=$dead_pid" "ncz.build.run-dir=$d7b/rundir-live"
NCZ_STUB_DIR="$d7b" bash -c ". '$LIB'; ncz_container_reap_stale '$d7b/bin/podman'" >"$d7b/out" 2>&1
if grep -q "elated_kapitsa" "$d7b/args" 2>/dev/null; then
    bad "reaper acted on the unlabeled container in a mixed store"
else
    ok "reaper acted ONLY on the labeled container in a mixed store"
fi
grep -q "ncz-build-amd64-offline-mirror-400" "$d7b/args" 2>/dev/null \
    && ok "reaper still stopped the labeled stale container" \
    || bad "reaper missed the labeled stale container in the mixed store"

# ==========================================================================
# 8. preclean: a stale same-name labeled container is removed, an unlabeled
#    same-name one is refused (never touched)
# ==========================================================================
echo "== 8. preclean removes our stale same-name container, refuses a foreign one =="
d8="$SCRATCH/t8"; mk_stub "$d8"
add_ctr "$d8" "ncz-build-amd64-offline-mirror-500" "ncz.build=1"
NCZ_STUB_DIR="$d8" bash -c ". '$LIB'; ncz_container_preclean '$d8/bin/podman' -- 'ncz-build-amd64-offline-mirror-500'" >"$d8/out" 2>&1
grep -qE "(^| )rm( |$)" "$d8/args" 2>/dev/null && ok "preclean removed the stale same-name labeled container" \
    || bad "preclean did not remove the stale same-name labeled container"

d8b="$SCRATCH/t8b"; mk_stub "$d8b"
add_ctr "$d8b" "ncz-build-amd64-offline-mirror-600"   # no ncz.build label
NCZ_STUB_DIR="$d8b" bash -c ". '$LIB'; ncz_container_preclean '$d8b/bin/podman' -- 'ncz-build-amd64-offline-mirror-600'" >"$d8b/out" 2>&1
p_rc=$?
if grep -qE "(^| )rm( |$)" "$d8b/args" 2>/dev/null; then
    bad "preclean removed a same-name container WITHOUT our label"
else
    ok "preclean refused to touch a same-name container without our label"
fi
[ "$p_rc" != 0 ] && ok "preclean exits non-zero when the name is taken by a foreign container" \
    || bad "preclean exited 0 for a foreign same-name container"

d8_launcher="$SCRATCH/t8-launcher"; mk_stub "$d8_launcher"
add_ctr "$d8_launcher" "ncz-build-amd64-offline-mirror-600"   # no ncz.build label
printf '%s\n%s\n' ncz-build-amd64-previous-600 podman > "$d8_launcher/state"
NCZ_STUB_DIR="$d8_launcher" PATH="$d8_launcher/bin:$PATH" bash -c '
    . "$1"
    eval "$2"
    NCZ_CONTAINER_STATE_FILE="$NCZ_STUB_DIR/state"
    USE_CONTAINER=1 NCZ_BUILD_PID=600 NCZ_CRUN_STAGE=offline-mirror ARCH=amd64
    ROOT="$NCZ_STUB_DIR" RUN_DIR="$ROOT"
    ncz_trap_chown_back() { :; }
    ncz_sudo() { "$@"; }
    ncz_container_run "unused"
' _ "$LIB" "$cr" > "$d8_launcher/out" 2>&1
p_rc=$?
if [ "$p_rc" = 1 ] && [ ! -e "$d8_launcher/state" ] &&
    grep -q 'WITHOUT the ncz.build label' "$d8_launcher/out" &&
    ! grep -qE '(^| )(run|stop|rm)( |$)' "$d8_launcher/args"; then
    ok "launcher clears stale tracking on preclean refusal without touching the foreign container"
else
    bad "launcher left stale tracking or acted on a container after preclean refused"
fi

# ==========================================================================
# 9. the ceiling: a hung attached run fails with rc 124, not forever
# ==========================================================================
echo "== 9. a hung attached run is bounded and fails with rc 124 =="
d9="$SCRATCH/t9"; mk_stub "$d9"
# A stub `podman run` that never returns.
cat > "$d9/bin/podman" <<'HANG'
#!/bin/bash
printf 'HUNG %s\n' "$*" > "$NCZ_STUB_DIR/hung"
sleep 60
HANG
chmod +x "$d9/bin/podman"
t0=$SECONDS
NCZ_CRUN_TIMEOUT=2 NCZ_STUB_DIR="$d9" bash -c "
  set -uo pipefail
  . '$LIB'
  declare -a PREFIX=()
  ncz_container_timeout_prefix PREFIX 2
  \"\${PREFIX[@]}\" '$d9/bin/podman' run --rm sleep 60 >/dev/null 2>&1
  exit \$?
" >/dev/null 2>&1
ceil_rc=$?
elapsed=$((SECONDS - t0))
[ -s "$d9/hung" ] && ok "the stubbed podman run was actually launched under the ceiling" \
    || bad "the ceiling prefix did not launch the command"
if [ "$ceil_rc" = 124 ]; then
    ok "a hung run returns rc 124 at the ceiling (rc=$ceil_rc in ${elapsed}s)"
else
    bad "a hung run returned rc=$ceil_rc (expected 124) after ${elapsed}s"
fi
[ "$elapsed" -lt 30 ] && ok "the ceiling fired promptly (${elapsed}s, ceiling 2s)" \
    || bad "the ceiling did not fire promptly (${elapsed}s)"

# Per-stage defaults are sane and overridable.
d9_launcher="$SCRATCH/t9-launcher"; mk_stub "$d9_launcher"
cat > "$d9_launcher/bin/timeout" <<'TIMEOUT'
#!/bin/bash
printf '%s\n' "$*" > "$NCZ_STUB_DIR/timeout-args"
exit 124
TIMEOUT
chmod +x "$d9_launcher/bin/timeout"
for mode in invalid disabled; do
    NCZ_STUB_DIR="$d9_launcher" PATH="$d9_launcher/bin:$PATH" bash -c '
        set -euo pipefail
        . "$1"
        eval "$2"
        USE_CONTAINER=1 NCZ_CRUN_STAGE=offline-mirror ARCH=amd64
        ROOT="$NCZ_STUB_DIR" RUN_DIR="$NCZ_STUB_DIR"
        SOURCE_DATE_EPOCH=0 NCZ_IMAGEBUILD_TAG=fixture
        NCZ_CRUN_MOUNTS=() NCZ_CRUN_ENV=()
        NCZ_CRUN_TIMEOUT=bad-value
        [ "$3" != disabled ] || NCZ_CRUN_TIMEOUT=0
        ncz_trap_chown_back() { :; }
        ncz_kernel_staging_dir() { :; }
        ncz_container_mounts_for_stage() { :; }
        ncz_site_value() { :; }
        ncz_repro_env_assignments() { :; }
        ncz_sudo() {
            if [ "$1" = podman ] && [ "$2" = run ]; then return 124; fi
            "$@"
        }
        ncz_container_run unused
    ' _ "$LIB" "$cr" "$mode" > "$d9_launcher/$mode.out" 2>&1
    p_rc=$?
    if [ "$mode" = invalid ]; then
        if [ "$p_rc" = 124 ] && [ "$(grep -c 'not seconds' "$d9_launcher/$mode.out")" = 1 ] &&
            grep -q '^--signal=TERM --kill-after=30 7200 podman run ' "$d9_launcher/timeout-args" &&
            grep -q 'exited 124 with a 7200s ceiling' "$d9_launcher/$mode.out" &&
            grep -qE '(^| )stop( |$)' "$d9_launcher/args"; then
            ok "launcher resolves the ceiling once, cleans up and reports the applied limit"
        else
            bad "launcher did not resolve, apply and report one ceiling with cleanup ($(cat "$d9_launcher/$mode.out"))"
        fi
    elif [ "$p_rc" = 124 ] && ! grep -q 'with a .* ceiling' "$d9_launcher/$mode.out"; then
        ok "launcher preserves rc 124 without claiming a disabled ceiling"
    else
        bad "launcher reported a disabled ceiling or lost rc 124"
    fi
done

secs="$(bash -c ". '$LIB'; ncz_container_stage_timeout offline-mirror")"
[ "$secs" = "7200" ] && ok "offline-mirror has a 7200 s ceiling" \
    || bad "unexpected offline-mirror ceiling: $secs"
secs_i="$(bash -c ". '$LIB'; ncz_container_stage_timeout image")"
[ "$secs_i" = "10800" ] && ok "image has a 10800 s ceiling" || bad "unexpected image ceiling: $secs_i"
unset_secs="$(bash -c ". '$LIB'; ncz_container_timeout_secs 7200")"
[ "$unset_secs" = "7200" ] && ok "the default ceiling is used when NCZ_CRUN_TIMEOUT is unset" \
    || bad "default ceiling resolution is wrong: $unset_secs"
# NCZ_CRUN_TIMEOUT=0 disables the ceiling (documented escape hatch).
dis="$(NCZ_CRUN_TIMEOUT=0 bash -c ". '$LIB'; ncz_container_timeout_secs 7200")"
[ -z "$dis" ] && ok "NCZ_CRUN_TIMEOUT=0 disables the ceiling" \
    || bad "NCZ_CRUN_TIMEOUT=0 did not disable the ceiling (got '$dis')"
NCZ_CRUN_TIMEOUT=000 bash -c '
    . "$1"
    ncz_container_timeout_prefix prefix 7200
    [ "${#prefix[@]}" = 0 ]
' _ "$LIB" && ok "a zero ceiling with leading zeros leaves the timeout prefix empty" \
    || bad "a zero ceiling with leading zeros produced a timeout prefix"

# ==========================================================================
# 10. the mkosi launcher reaps its store before starting containers
# ==========================================================================
echo "== 10. the mkosi role builder reaps its own (rootful) store =="
mk="$ROOT/build/build-role-delta-mkosi.sh"
if grep -q 'ncz-container.sh' "$mk" && grep -q 'ncz_container_reap_stale sudo podman' "$mk"; then
    ok "build-role-delta-mkosi.sh sources the library and reaps sudo podman"
else
    bad "build-role-delta-mkosi.sh does not reap its own podman store"
fi

# ==========================================================================
# 11. the offline-mirror reachable loops are bounded (no poll without exit)
# ==========================================================================
echo "== 11. no unbounded polling loop in the offline-mirror path =="
# Every `while read` / `while [ ... ]` reachable from `make offline-mirror`
# either reads a finite file/pipe or has a timeout/sleep/bound.  A bare
# `while true` with no sleep/timeout/bound anywhere in these files would be
# this incident's 100%-CPU spin; assert there is none.
spin_hits=""
for f in "$ROOT/Makefile" \
         "$ROOT/build/build-forky-mirror.sh" \
         "$ROOT/build/build-vendor-mirror.sh" \
         "$ROOT/build/build-desktop-mirror.sh" \
         "$ROOT/build/verify-offline-mirror-seeds.sh" \
         "$ROOT/build/verify-firmware-bom.sh" \
         "$ROOT/build/build-ncz-fixes-debs.sh" \
         "$ROOT/build/build-ncz-boot-refresh-debs.sh" \
         "$ROOT/build/components.py"; do
    [ -r "$f" ] || continue
    # A `while true`/`while :`/`until false` that is not accompanied by a
    # sleep/timeout/break/limit on the same or next few lines is a spin risk.
    hit="$(awk '
        BEGIN{IGNORECASE=0}
        /while[[:space:]]+(true|:)[[:space:]]*;?[[:space:]]*(do)?[[:space:]]*$/ \
        || /until[[:space:]]+false[[:space:]]*;?[[:space:]]*(do)?[[:space:]]*$/ {
            # look ahead up to 8 lines for a sleep/timeout/break/bound
            buf=""; ok=0
            for (i=0; i<8; i++) {
                getline nxt
                buf = buf " " nxt
                if (nxt ~ /(sleep|timeout|break|exit|SECONDS|monotonic|deadline|max|limit)/) { ok=1; break }
            }
            if (!ok) print NR ": " $0
        }
    ' "$f" 2>/dev/null)"
    [ -n "$hit" ] && spin_hits="$spin_hits;$f:$hit"
done
if [ -z "$spin_hits" ]; then
    ok "no unguarded while-true/until-false loop in the offline-mirror path"
else
    bad "unguarded polling loop(s) found: $spin_hits"
fi

# The offline-mirror stage itself must be bounded by the ceiling: build-image.sh
# names the stage and ncz_container_run applies the per-stage ceiling to it.
grep -q 'NCZ_CRUN_STAGE=offline-mirror' "$BIN" \
    && ok "the offline-mirror stage is named so the ceiling applies to it" \
    || bad "the offline-mirror stage is not named for the ceiling"
# And the ceiling for it is finite (not the "no ceiling" path).
[ -n "$(bash -c ". '$LIB'; ncz_container_stage_timeout offline-mirror")" ] \
    && ok "the offline-mirror ceiling resolves to a finite number of seconds" \
    || bad "the offline-mirror ceiling resolves to nothing (unbounded)"

# A `make offline-mirror` whose input tree has vanished must FAIL, not spin:
# build-forky-mirror.sh requires the seed manifests and exits non-zero when
# they are gone (verify the guard exists rather than running a full build).
if grep -qE 'missing manifest|not readable|ERROR.*manifest' "$ROOT/build/verify-offline-mirror-seeds.sh" \
   || grep -qE 'missing manifest|ERROR' "$ROOT/build/build-forky-mirror.sh"; then
    ok "the mirror builders fail loudly (not hang) when their inputs are missing"
else
    bad "no input-missing guard found in the mirror builders"
fi

printf '\n== build-container-lifecycle tests: %d passed, %d failed ==\n' "$PASS" "$FAIL"
if [ "$FAIL" = 0 ]; then exit 0; else exit 1; fi
