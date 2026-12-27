#!/bin/bash
# test-build-image.sh -- unit tests for the single entrypoint's CLI, the layer
# plan/fingerprints, and the both-arch orchestration.  Companion to
# build/test-build-determinism.sh (which proves the deterministic primitives).
#
#   build/test-build-image.sh
#
# Covers the operator's flag requirements, both directions where a negative
# case exists:
#   1. argument parsing: every scope/option accepted; invalid/conflicting
#      combos rejected with exit 2 and an actionable message
#   2. dry-run plan per mode (full/respin/rebuild-*/components/only-image)
#      names the stages and the per-layer reuse decision
#   3. fingerprint invalidation: changing an input of layer L invalidates L and
#      its dependents ONLY (and switching the pin changes the derived UUIDs)
#   4. both-arch parallel orchestration with a fake stage command: one arch
#      failing does not kill the other and the combined rc is non-zero
#   5. preflight dry-run (tmpfs/privilege/substrate lines present)
#   5b. resume-from bypass: a run resumed AT or AFTER the mandatory
#       static-gates stage re-runs the suites first (it cannot be skipped),
#       and a failing suite still aborts before any layer work
#   5c. failing suite THROUGH the real stage: the test-only
#       NCZ_TEST_SUITES_DIR hook makes ONE of the two real suites (as
#       stage_static_gates itself runs it) exit non-zero, while the stage
#       body runs for real -- the stage must fail, the build must abort
#       before layers (no layers row in stages.tsv), and the failure must
#       name the failing suite.  amd64 (cuda suite) and arm64 (greeter
#       suite) are both covered, and a run with both suites passing must
#       still proceed -- that passing run ALSO runs the real stage body
#       (NCZ_TEST_SUITES_DIR stubs only; NCZ_TEST_STAGE_SKIP=layers stops
#       the run at layers so nothing past the stage actually builds).
#       (Without this, a stage that ignored a suite's rc would have gone
#       unnoticed: NCZ_TEST_STAGE_CMD replaces the whole stage body, so a
#       fake stage failure proved nothing about stage_static_gates itself.)
#
# Exit 0 all pass, 1 any FAIL.
set -uo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
BIN="$ROOT/build/build-image.sh"
LP="$ROOT/build/lib/layerplan.py"
PASS=0; FAIL=0
ok()  { PASS=$((PASS + 1)); printf 'ok   %s\n' "$*"; }
bad() { FAIL=$((FAIL + 1)); printf 'FAIL %s\n' "$*"; }

SCRATCH="${NCZ_TEST_SCRATCH:-$ROOT/build/.imgtest.$$}"
rm -rf "$SCRATCH"; mkdir -p "$SCRATCH"
cleanup() { rm -rf "$SCRATCH"; }
trap cleanup EXIT

# --- 1. argument parsing ----------------------------------------------------
echo "== 1. argument parsing =="
expect_rc() { # rc expected, description, args...
    local want="$1" desc="$2"; shift 2
    bash "$BIN" "$@" >/dev/null 2>&1; local rc=$?
    if [ "$rc" = "$want" ]; then ok "$desc (rc=$rc)"; else bad "$desc (want $want got $rc)"; fi
}
expect_ok()   { expect_rc 0 "$@"; }
expect_use()  { expect_rc 2 "$@"; }

expect_ok  "--help" --help
expect_use "no --arch rejected" --full --dry-run
expect_use "bad --arch rejected" --arch riscv --dry-run
expect_ok  "--full dry-run" --arch amd64 --full --dry-run
expect_ok  "--respin dry-run" --arch amd64 --respin --dry-run
expect_ok  "--quick-respin dry-run" --arch amd64 --quick-respin --dry-run
expect_ok  "--rebuild-base dry-run" --arch amd64 --rebuild-base --dry-run
expect_ok  "--rebuild-desktop dry-run" --arch amd64 --rebuild-desktop --dry-run
expect_ok  "--rebuild-hotfix dry-run" --arch amd64 --rebuild-hotfix --dry-run
expect_ok  "--only-image dry-run" --arch amd64 --only-image --dry-run
expect_ok  "--components valid" --arch amd64 --components kernel,singularity --dry-run
expect_ok  "--no-publish + gates" --arch amd64 --gates kvm --no-publish --dry-run
expect_ok  "--container override" --arch amd64 --container foo:trixie --dry-run
expect_ok  "--jobs" --arch amd64 --jobs 4 --dry-run
expect_ok  "--substrate pinned" --arch amd64 --substrate pinned --dry-run
expect_ok  "--offline" --arch amd64 --offline --dry-run
expect_use "duplicate scope rejected" --arch amd64 --full --respin --dry-run
expect_use "gates without --no-publish rejected" --arch amd64 --gates kvm --dry-run
expect_use "ui gate rejected" --arch amd64 --gates ui --no-publish --dry-run
expect_use "bad gate rejected" --arch amd64 --gates nope --no-publish --dry-run
expect_use "unknown component rejected" --arch amd64 --components frobnitz
expect_use "bad --substrate rejected" --arch amd64 --substrate sometimes
expect_use "bad --jobs rejected" --arch amd64 --jobs 0
expect_use "unknown flag rejected" --arch amd64 --frobnicate
expect_use "both + --host rejected" --arch both --host foo
expect_ok  "both dry-run" --arch both --full --dry-run

# --- 2. per-mode dry-run plan ----------------------------------------------
echo "== 2. per-mode plan =="
plan_layer() { # mode args... -> "mirror=.. base=.. desktop=.. hotfix=.."
    bash "$BIN" "$@" --dry-run 2>/dev/null \
        | awk '/layer plan/{f=1;next} f&&/fp=/{printf "%s=%s ",$1,$2} /fixed UUIDs/{f=0}'
}
for m in --full --respin --rebuild-base --rebuild-desktop --rebuild-hotfix --only-image; do
    out="$(plan_layer --arch amd64 $m)"
    [ -n "$out" ] && ok "plan '$m' produced layer decisions: $out" || bad "plan '$m' empty"
done
# only-image must be all-reuse
case "$(plan_layer --arch amd64 --only-image)" in
    *"base=reuse"*"desktop=reuse"*"hotfix=reuse"*) ok "only-image reuses every layer" ;;
    *) bad "only-image did not reuse every layer" ;;
esac
# full must be all-rebuild
case "$(plan_layer --arch amd64 --full)" in
    *"base=rebuild"*"desktop=rebuild"*"hotfix=rebuild"*) ok "full rebuilds every layer" ;;
    *) bad "full did not rebuild every layer" ;;
esac
# dry-run names the stages and the never-do list
p="$(bash "$BIN" --arch amd64 --full --dry-run 2>/dev/null)"
for s in preflight refresh-substrate stage-inputs provenance-predict refresh-sources offline-mirror provenance-inputs static-gates layers image provenance-gate kvm-gate receipt archive; do
    grep -q "$s" <<<"$p" && ok "plan names stage $s" || bad "plan missing stage $s"
done
grep -q 'NEVER (operator-only)' <<<"$p" && ok "plan states the never-do list" || bad "plan omits never-do list"
grep -q 'SOURCE_DATE_EPOCH' <<<"$p" && ok "plan shows SOURCE_DATE_EPOCH" || bad "plan omits SOURCE_DATE_EPOCH"
grep -q 'NCZ_REPRO_UUID_EXT4' <<<"$p" && ok "plan shows pin-derived UUIDs" || bad "plan omits UUIDs"

# --- 2b. stage ORDER (gate-order rule 2026-10-10) ----------------
echo "== 2b. stage order =="
plan_stages() { # -> "NN stage" per line, in plan order
    bash "$BIN" --arch amd64 --full --dry-run 2>/dev/null \
        | awk '/^  stages:/{f=1;next} f&&/^    \[/{print $3, $4}'
}
spos() { plan_stages | awk -v s="$1" '$2==s{print $1; exit}'; }
pi="$(spos provenance-inputs)"; lr="$(spos layers)"; om="$(spos offline-mirror)"
pg="$(spos provenance-gate)"; kg="$(spos kvm-gate)"; im="$(spos image)"
rs="$(spos refresh-sources)"
[ -n "$pi" ] && [ -n "$lr" ] && [ "$pi" -lt "$lr" ] && ok "provenance-inputs (#$pi) runs BEFORE layers (#$lr)" || bad "provenance-inputs must run before layers (pi=$pi lr=$lr)"
[ -n "$om" ] && [ -n "$pi" ] && [ "$om" -lt "$pi" ] && ok "provenance-inputs runs AFTER offline-mirror (#$om)" || bad "provenance-inputs must run after offline-mirror (om=$om pi=$pi)"
[ -n "$rs" ] && [ -n "$om" ] && [ "$rs" -lt "$om" ] && ok "refresh-sources runs before offline-mirror (it supplies the payload deb)" || bad "refresh-sources must run before offline-mirror (rs=$rs om=$om)"
# M1: the predictive gate must run BEFORE the 13-minute mirror and before
# refresh-sources, and after the inputs are staged.  That ordering is the whole
# point: a bad input must fail in minutes, not after hours of layers.
pp="$(spos provenance-predict)"; si="$(spos stage-inputs)"
[ -n "$pp" ] && [ -n "$om" ] && [ "$pp" -lt "$om" ] && ok "provenance-predict (#$pp) runs BEFORE offline-mirror (#$om)" || bad "provenance-predict must run before offline-mirror (pp=$pp om=$om)"
[ -n "$pp" ] && [ -n "$rs" ] && [ "$pp" -lt "$rs" ] && ok "provenance-predict (#$pp) runs BEFORE refresh-sources (#$rs)" || bad "provenance-predict must run before refresh-sources (pp=$pp rs=$rs)"
[ -n "$pp" ] && [ -n "$si" ] && [ "$pp" -gt "$si" ] && ok "provenance-predict (#$pp) runs AFTER stage-inputs (#$si)" || bad "provenance-predict must run after stage-inputs (pp=$pp si=$si)"
[ -n "$pp" ] && [ -n "$pi" ] && [ "$pp" -lt "$pi" ] && ok "provenance-predict (#$pp) runs BEFORE provenance-inputs (#$pi)" || bad "provenance-predict must run before provenance-inputs (pp=$pp pi=$pi)"
# ...and it must be ABLE to pass there.  The index dir is per-run, so --index-dir
# alone leaves it empty and every input fails closed with "no valid signed
# InRelease for snapshot suite forky": the first build in a fresh --run-dir could
# never get past stage 25 (measured on an amd64 build host, cycle 480 -- the store-staged inputs
# were fine and the gate still refused all three of them).
pp_body="$(awk '/^stage_provenance_predict\(\)/,/^}/' "$BIN")"
[ -n "$pp_body" ] && ok "the predict stage body is extractable" || bad "could not extract stage_provenance_predict"
grep -q -- '--index-dir "\$idx" --fetch-index' <<< "$pp_body" \
    && ok "the predict gate fetches its own index when online" \
    || bad "predict passes --index-dir without --fetch-index: a cold run dir cannot pass"
grep -q 'OFFLINE" = 1 ] || args+=' <<< "$pp_body" \
    && ok "and the fetch is still skipped in an --offline build" \
    || bad "the predict fetch is not gated on --offline"
# ...and it must authorize the pinned payload deb from the reviewed record.
# Stage 25 runs before refresh-sources writes the run receipt, but a clone that
# already ran refresh-sources (a CI re-run: assets/cix-debs is gitignored and
# survives) holds the pinned payload deb at stage 25.  Measured on an arm64 build host,
# 2026-11-07: that re-run failed "not recorded in the image receipt".  The stage
# must pass the reviewed pin row (manifests/singularity-payload.tsv) and, on a
# resume, the run receipt -- never a blanket skip of the deb dir.
grep -q -- '--payload-pin "\$ROOT/manifests/singularity-payload.tsv"' <<< "$pp_body" \
    && ok "the predict gate reads the reviewed payload pin row" \
    || bad "predict does not pass --payload-pin manifests/singularity-payload.tsv: a re-run in a used clone fails"
grep -q -- 'singularity-sources/payload-receipt.json' <<< "$pp_body" \
    && ok "the predict gate also reads this run's payload receipt when it exists" \
    || bad "predict ignores the run's payload receipt on a resume"
if grep -qE -- '--exclude.*cix-debs|--no-debs' <<< "$pp_body"; then
    bad "predict excludes the staged payload deb dir instead of authorizing it"
else
    ok "predict does not exclude the staged deb dir"
fi
[ -n "$pg" ] && [ -n "$kg" ] && [ "$pg" -lt "$kg" ] && ok "provenance-gate (#$pg) runs BEFORE kvm-gate (#$kg)" || bad "provenance-gate must run before kvm-gate (pg=$pg kg=$kg)"
[ -n "$im" ] && [ -n "$pg" ] && [ "$im" -lt "$pg" ] && ok "provenance-gate runs AFTER image (#$im)" || bad "provenance-gate must run after image (im=$im pg=$pg)"
# The shipped-artifact credential gate is MANDATORY and sits between the image
# and the KVM gate: it must never be skippable via --gates or a scope.
ss="$(spos secret-scan)"
[ -n "$ss" ] && [ -n "$im" ] && [ "$ss" -gt "$im" ] && ok "secret-scan (#$ss) runs AFTER image (#$im)" || bad "secret-scan must run after image (ss=$ss im=$im)"
[ -n "$ss" ] && [ -n "$kg" ] && [ "$ss" -lt "$kg" ] && ok "secret-scan (#$ss) runs BEFORE kvm-gate (#$kg)" || bad "secret-scan must run before kvm-gate (ss=$ss kg=$kg)"
if bash "$BIN" --arch amd64 --full --dry-run 2>/dev/null | grep -E  '^[[:space:]]+\[off *\] [0-9]+ secret-scan$'; then >/dev/null
    bad "secret-scan is switchable off (it must always run)"
else
    ok "secret-scan is never switched off by a gate/scope selection"
fi
# The MANDATORY static gate suites sit between provenance-inputs and the layers:
# they must run before any layer/image work on every scope and gate selection.
sg="$(spos static-gates)"
[ -n "$sg" ] && [ -n "$pi" ] && [ "$sg" -gt "$pi" ] && ok "static-gates (#$sg) runs AFTER provenance-inputs (#$pi)" || bad "static-gates must run after provenance-inputs (sg=$sg pi=$pi)"
[ -n "$sg" ] && [ -n "$lr" ] && [ "$sg" -lt "$lr" ] && ok "static-gates (#$sg) runs BEFORE layers (#$lr)" || bad "static-gates must run before layers (sg=$sg lr=$lr)"
for gsel in --gates\ kvm --gates\ provenance; do
    for scope in --full --respin --rebuild-base --rebuild-hotfix --only-image; do
        if bash "$BIN" --arch amd64 $scope --no-publish $gsel --dry-run 2>/dev/null | grep -E  '^[[:space:]]+\[off *\] [0-9]+ static-gates$'; then >/dev/null
            bad "static-gates is switchable off ($scope $gsel)"
        else
            ok "static-gates is never switched off ($scope $gsel)"
        fi
    done
done
gk_plan="$(bash "$BIN" --arch amd64 --full --no-publish --gates kvm --dry-run 2>/dev/null \
    | awk '/^  stages:/{f=1;next} f&&/^    \[/{print $0}')"
if printf '%s\n' "$gk_plan" | grep  'secret-scan'; then >/dev/null
    if printf '%s\n' "$gk_plan" | grep  '\[run *\] [0-9]* *secret-scan'; then >/dev/null
        ok "--gates kvm still RUNS the mandatory secret-scan"
    else
        bad "--gates kvm listed secret-scan but did not run it"
    fi
else
    bad "--gates kvm dropped secret-scan from the plan entirely"
fi

# --- 2b2. M11: one writer, so every log line appears once -------------------
echo "== 2b2. M11 log de-duplication =="
# Structural: the two places that used to append to the stage log themselves. run_stage
# pipes every stage's stdout through the log, so an inner tee made each of those lines
# appear twice and moved every line number in the file.
for fn in ncz_container_run stage_preflight; do
    body="$(awk -v f="$fn" '$0 ~ "^"f"\\(\\)" {p=1} p' "$BIN" | awk 'p{print} /^}/&&p{exit}')"
    if printf '%s\n' "$body" | grep  'tee -a "\$log"'; then >/dev/null
        bad "$fn still appends to the stage log itself (M11: run_stage is the only writer)"
    else
        ok "$fn does not append to the stage log"
    fi
done
# Functional: a fake stage that prints a marker must leave it in that stage's log exactly
# once. Two occurrences is the old double-tee; zero is a lost log.
DED="$SCRATCH/dedup"
NCZ_TEST_STAGE_CMD='echo "MARKER-{stage}"' \
    bash "$BIN" --arch amd64 --full --no-publish --run-dir "$DED" >/dev/null 2>&1
ded_ok=1; ded_checked=0
for f in "$DED"/logs/*.log; do
    [ -f "$f" ] || continue
    ded_checked=$((ded_checked + 1))
    n="$(grep -c 'MARKER-' "$f" 2>/dev/null || true)"
    [ "${n:-0}" = 1 ] || { ded_ok=0; bad "$(basename "$f") carries the marker ${n:-0} time(s), expected exactly 1"; }
done
if [ "$ded_checked" -gt 0 ] && [ "$ded_ok" = 1 ]; then
    ok "every stage log carries its line exactly once ($ded_checked logs)"
elif [ "$ded_checked" = 0 ]; then
    bad "no stage logs were produced - the de-duplication check proved nothing"
fi

# A stage log is a RESULT, not a history: re-running into an existing run dir must
# REPLACE each stage log, not stack the previous attempt's lines.  Cycle 489 was
# misled by exactly that -- a reused run dir's appended log looked like the current
# outcome and cost a wrong conclusion before a fresh run dir settled it.
REUSE="$SCRATCH/reuse"
NCZ_TEST_STAGE_CMD='echo "FIRST-{stage}"' \
    bash "$BIN" --arch amd64 --full --no-publish --run-dir "$REUSE" >/dev/null 2>&1
NCZ_TEST_STAGE_CMD='echo "SECOND-{stage}"' \
    bash "$BIN" --arch amd64 --full --no-publish --run-dir "$REUSE" >/dev/null 2>&1
reuse_checked=0; stale=0; lost=0
for f in "$REUSE"/logs/*.log; do
    [ -f "$f" ] || continue
    reuse_checked=$((reuse_checked + 1))
    if grep -q 'FIRST-' "$f" 2>/dev/null; then stale=$((stale + 1)); bad "$(basename "$f") still carries the previous run's line"; fi
    if ! grep -q 'SECOND-' "$f" 2>/dev/null; then lost=$((lost + 1)); bad "$(basename "$f") lost the current run's line"; fi
done
if [ "$reuse_checked" = 0 ]; then
    bad "no stage logs were produced by the re-run - the reuse check proved nothing"
elif [ "$stale" = 0 ] && [ "$lost" = 0 ]; then
    ok "a re-run in the same run dir replaces its stage logs ($reuse_checked logs)"
fi

# --- 2c-pf. --preflight-only never reaches a build stage (2026-11-25) --------
echo "== 2c-pf. --preflight-only =="
TP="$SCRATCH/pf-pass"
NCZ_TEST_STAGE_CMD='exit 0' bash "$BIN" --arch amd64 --full --no-publish --preflight-only --run-dir "$TP" >/dev/null 2>&1
rc=$?
[ "$rc" = 0 ] && ok "--preflight-only with a passing preflight exits 0" || bad "--preflight-only passing preflight rc=$rc"
if [ ! -s "$TP/stages.tsv" ]; then
    bad "--preflight-only left no stages.tsv (nothing proven)"
elif awk -F'\t' '$2!="preflight" && $2!="static-gates" && $3 !~ /^OFF/{f=1} END{exit !f}' "$TP/stages.tsv"; then
    bad "--preflight-only ran a build stage"
else
    ok "--preflight-only ran only preflight and static-gates"
fi
awk -F'\t' '$2=="static-gates"{f=1} END{exit !f}' "$TP/stages.tsv" \
    && ok "--preflight-only ran static-gates" || bad "--preflight-only skipped static-gates"
TL="$SCRATCH/pf-lint"
NCZ_TEST_STAGE_CMD='case "{stage}" in pre-image-lint) exit 1;; *) exit 0;; esac' \
    bash "$BIN" --arch amd64 --full --no-publish --preflight-only --run-dir "$TL" >/dev/null 2>&1
rc=$?
[ "$rc" = 3 ] && ok "--preflight-only fails rc=3 on a failing image lint" || bad "--preflight-only image lint failure rc=$rc (want 3)"
TQ="$SCRATCH/pf-fail"
NCZ_TEST_STAGE_CMD='case "{stage}" in preflight) exit 3;; *) exit 0;; esac' \
    bash "$BIN" --arch amd64 --full --no-publish --preflight-only --run-dir "$TQ" >/dev/null 2>&1
rc=$?
[ "$rc" != 0 ] && ok "--preflight-only with a failing preflight fails (rc=$rc)" || bad "--preflight-only hid a preflight failure"
TR="$SCRATCH/pf-resume"
NCZ_TEST_STAGE_CMD='exit 0' bash "$BIN" --arch amd64 --full --no-publish --run-dir "$TR" >/dev/null 2>&1
NCZ_TEST_STAGE_CMD='exit 0' bash "$BIN" --arch amd64 --full --no-publish --preflight-only --resume-from layers --run-dir "$TR" >/dev/null 2>&1
rc=$?
[ "$rc" = 3 ] && ok "--preflight-only with preflight skipped by --resume-from fails rc=3" || bad "--preflight-only skipped preflight rc=$rc (want 3)"

# --- 2c. fail-fast: a failing provenance stage stops the long stage -------
# (uses the entrypoint's test-only NCZ_TEST_STAGE_CMD hook so no real stage runs)
echo "== 2c. fail-fast ordering =="
T1="$SCRATCH/ff-inputs"; T2="$SCRATCH/ff-gate"
NCZ_TEST_STAGE_CMD='case "{stage}" in provenance-inputs) echo "[fake] provenance-inputs failure"; exit 1;; *) exit 0;; esac' \
    bash "$BIN" --arch amd64 --full --no-publish --run-dir "$T1" >/dev/null 2>&1
rc=$?
[ "$rc" != 0 ] && ok "a failing provenance-inputs fails the build (rc=$rc)" || bad "provenance-inputs failure was ignored"
awk -F'\t' '$2=="provenance-inputs" && $3 ~ /^FAIL/{f=1} END{exit !f}' "$T1/stages.tsv" \
    && ok "stages.tsv records provenance-inputs FAIL" || bad "stages.tsv missing provenance-inputs FAIL"
if awk -F'\t' '$2=="layers"{f=1} END{exit !f}' "$T1/stages.tsv"; then
    bad "layers ran after a failing provenance-inputs"
else
    ok "layers did NOT run after a failing provenance-inputs"
fi
# M1 / BUILD-STABILITY section 4: with the PREDICT stage failing, the
# 13-minute mirror must never start -- stages.tsv has no offline-mirror row.
T3="$SCRATCH/ff-predict"
NCZ_TEST_STAGE_CMD='case "{stage}" in provenance-predict) echo "[fake] provenance-predict failure"; exit 1;; *) exit 0;; esac' \
    bash "$BIN" --arch amd64 --full --no-publish --run-dir "$T3" >/dev/null 2>&1
rc=$?
[ "$rc" != 0 ] && ok "a failing provenance-predict fails the build (rc=$rc)" || bad "provenance-predict failure was ignored"
awk -F'\t' '$2=="provenance-predict" && $3 ~ /^FAIL/{f=1} END{exit !f}' "$T3/stages.tsv" \
    && ok "stages.tsv records provenance-predict FAIL" || bad "stages.tsv missing provenance-predict FAIL"
if awk -F'\t' '$2=="offline-mirror"{f=1} END{exit !f}' "$T3/stages.tsv"; then
    bad "offline-mirror ran after a failing provenance-predict"
else
    ok "stages.tsv has no offline-mirror row after a failing provenance-predict"
fi
NCZ_TEST_STAGE_CMD='case "{stage}" in provenance-gate) echo "[fake] provenance-gate failure"; exit 1;; *) exit 0;; esac' \
    bash "$BIN" --arch amd64 --full --no-publish --run-dir "$T2" >/dev/null 2>&1
rc=$?
[ "$rc" != 0 ] && ok "a failing provenance-gate fails the build (rc=$rc)" || bad "provenance-gate failure was ignored"
if awk -F'\t' '$2=="kvm-gate"{f=1} END{exit !f}' "$T2/stages.tsv"; then
    bad "kvm-gate ran after a failing provenance-gate"
else
    ok "kvm-gate did NOT run after a failing provenance-gate"
fi
# A failing static-gates stage must abort before any layer work.
T4="$SCRATCH/ff-static-gates"
NCZ_TEST_STAGE_CMD='case "{stage}" in static-gates) echo "[fake] static-gates failure"; exit 1;; *) exit 0;; esac' \
    bash "$BIN" --arch amd64 --full --no-publish --run-dir "$T4" >/dev/null 2>&1
rc=$?
[ "$rc" != 0 ] && ok "a failing static-gates fails the build (rc=$rc)" || bad "static-gates failure was ignored"
awk -F'\t' '$2=="static-gates" && $3 ~ /^FAIL/{f=1} END{exit !f}' "$T4/stages.tsv" \
    && ok "stages.tsv records static-gates FAIL" || bad "stages.tsv missing static-gates FAIL"
if awk -F'\t' '$2=="layers"{f=1} END{exit !f}' "$T4/stages.tsv"; then
    bad "layers ran after a failing static-gates"
else
    ok "layers did NOT run after a failing static-gates"
fi

# --- 2c2. resume-from must not bypass the mandatory static-gates -----------
# A run resumed at/after static-gates re-runs the suites BEFORE the resume
# point instead of recording SKIP (the r2 review finding: --resume-from layers
# used to SKIP the mandatory stage and reach image assembly without either
# suite).  The test hook replaces each stage body, so BOTH amd64 suites are
# observed as one logged stage; the assertion is that the stage actually ran.
echo "== 2c2. resume-from does not bypass the mandatory static-gates =="
# the plan: resume points before the stage keep it a normal "run"; resume
# points at/after it mark it a re-run -- never a skip
p5a="$(bash "$BIN" --arch amd64 --full --resume-from preflight --dry-run 2>/dev/null \
    | awk '/^  stages:/{f=1;next} f&&/^    \[/{print $0}')"
grep -q '\[run *\] [0-9]* *static-gates' <<<"$p5a" \
    && ok "resume-from preflight: static-gates is a normal run in the plan" \
    || bad "resume-from preflight plan wrong for static-gates: $(grep static-gates <<<"$p5a")"
for from in static-gates layers image; do
    p5b="$(bash "$BIN" --arch amd64 --full --resume-from "$from" --dry-run 2>/dev/null \
        | awk '/^  stages:/{f=1;next} f&&/^    \[/{print $0}')"
    if grep -q '\[skip *\] [0-9]* *static-gates' <<<"$p5b"; then
        bad "resume-from $from: the plan SKIPS the mandatory static-gates"
    elif grep -q '\[rerun *\] [0-9]* *static-gates' <<<"$p5b"; then
        ok "resume-from $from: the plan re-runs the mandatory static-gates"
    else
        bad "resume-from $from: plan has no run/rerun marker for static-gates: $(grep static-gates <<<"$p5b")"
    fi
done
# live run resumed from layers: static-gates must PASS (not SKIP) and the
# suites must have executed (their fake command logged) before layers ran
T5a="$SCRATCH/resume-layers"
NCZ_TEST_STAGE_CMD='case "{stage}" in static-gates) echo "[fake] static-gates suites ran"; exit 0;; *) exit 0;; esac' \
    bash "$BIN" --arch amd64 --full --no-publish --resume-from layers --run-dir "$T5a" >/dev/null 2>&1
rc=$?
[ "$rc" = 0 ] && ok "resume-from layers: build rc=0" || bad "resume-from layers rc=$rc"
awk -F'\t' '$2=="static-gates" && $3=="PASS"{f=1} END{exit !f}' "$T5a/stages.tsv" \
    && ok "resume-from layers: stages.tsv records static-gates PASS (the suites re-ran)" \
    || bad "resume-from layers: static-gates was not PASS in stages.tsv: $(awk -F'\t' '$2=="static-gates"' "$T5a/stages.tsv")"
if awk -F'\t' '$2=="static-gates" && $3=="SKIP"{f=1} END{exit !f}' "$T5a/stages.tsv"; then
    bad "resume-from layers: the mandatory static-gates was recorded SKIP"
else
    ok "resume-from layers: static-gates is NOT recorded SKIP"
fi
grep -q '\[fake\] static-gates suites ran' "$T5a"/logs/*static-gates.log 2>/dev/null \
    && ok "resume-from layers: the suites executed (fake command logged)" \
    || bad "resume-from layers: no suite output in the static-gates stage log"
# order: static-gates must precede layers in the same run
sg_t="$(awk -F'\t' '$2=="static-gates"{print NR; exit}' "$T5a/stages.tsv")"
lr_t="$(awk -F'\t' '$2=="layers"{print NR; exit}' "$T5a/stages.tsv")"
[ -n "$sg_t" ] && [ -n "$lr_t" ] && [ "$sg_t" -lt "$lr_t" ] \
    && ok "resume-from layers: static-gates ran BEFORE layers in the same run" \
    || bad "resume-from layers: static-gates/layers order wrong (sg=$sg_t lr=$lr_t)"
# live run resumed from the image stage (the --image PATH use case): the
# suites still run first, even though the resume point is past them
T5b="$SCRATCH/resume-image"
NCZ_TEST_STAGE_CMD='case "{stage}" in static-gates) echo "[fake] static-gates suites ran"; exit 0;; *) exit 0;; esac' \
    bash "$BIN" --arch amd64 --full --no-publish --resume-from image --run-dir "$T5b" >/dev/null 2>&1
awk -F'\t' '$2=="static-gates" && $3=="PASS"{f=1} END{exit !f}' "$T5b/stages.tsv" \
    && ok "resume-from image: static-gates still re-ran (PASS)" \
    || bad "resume-from image: static-gates did not re-run: $(awk -F'\t' '$2=="static-gates"' "$T5b/stages.tsv")"
# negative: a failing suite on a resumed-from-layers run must abort the build
# before any layer work
T5c="$SCRATCH/resume-layers-fail"
NCZ_TEST_STAGE_CMD='case "{stage}" in static-gates) echo "[fake] static-gates suite failure"; exit 1;; *) exit 0;; esac' \
    bash "$BIN" --arch amd64 --full --no-publish --resume-from layers --run-dir "$T5c" >/dev/null 2>&1
rc=$?
[ "$rc" != 0 ] && ok "resume-from layers: a failing suite aborts the build (rc=$rc)" || bad "resume-from layers: a failing suite was ignored"
awk -F'\t' '$2=="static-gates" && $3 ~ /^FAIL/{f=1} END{exit !f}' "$T5c/stages.tsv" \
    && ok "resume-from layers: stages.tsv records static-gates FAIL" \
    || bad "resume-from layers: stages.tsv missing static-gates FAIL"
if awk -F'\t' '$2=="layers"{f=1} END{exit !f}' "$T5c/stages.tsv"; then
    bad "resume-from layers: layers ran after a failing suite"
else
    ok "resume-from layers: layers did NOT run after a failing suite"
fi

# --- 2c3. a failing suite THROUGH the real stage_static_gates ----------------
# r3 review finding: 2c/2c2 fail the FAKE stage body (NCZ_TEST_STAGE_CMD
# replaces the whole stage), so stage_static_gates itself was never observed
# failing -- a stage that ignored a suite's nonzero rc would have passed them.
# The test-only NCZ_TEST_SUITES_DIR hook (build/build-image.sh, stage
# static-gates only) swaps ONE of the two real suites for a stub that exits
# non-zero while the rest of the stage runs untouched: the stage's own loop,
# rc capture and FAIL line.  A skipped stage leaves NO row in stages.tsv, so
# "no layers row" asserts the build genuinely stopped before the layers stage.
# The build aborts at the failed stage, so no real suite body (or any other
# stage body) is ever executed in these runs.
echo "== 2c3. a failing suite through the REAL static-gates stage =="
T6="$SCRATCH/static-gates-real"; mkdir -p "$T6"
sg_fail_run() { # arch dir suites_dir -> build rc
    # --resume-from static-gates: every stage before the suite stage is
    # recorded SKIP, so preflight's host checks (privilege, host tools,
    # substrate pin) are never run here -- only the real static-gates stage
    # and the plain-hook stage bodies are.
    NCZ_TEST_SUITES_DIR="$3" NCZ_BUILD_LOCK="$2/lock" \
        bash "$BIN" --arch "$1" --full --no-publish --resume-from static-gates --run-dir "$2" 2>&1
}
# amd64: the CUDA suite fails inside the stage (both real suites are in play)
sgf="$T6/cuda-fail"; mkdir -p "$sgf"
printf '#!/bin/bash\necho "stub: test-amd64-cuda-gates.sh forced failure (test hook)"; exit 1\n' \
    > "$sgf/test-amd64-cuda-gates.sh"
T6a="$T6/amd64-cuda-fail"; sgout="$(sg_fail_run amd64 "$T6a" "$sgf")"; rc=$?
[ "$rc" != 0 ] && ok "amd64+cuda-failing: the build fails (rc=$rc)" || bad "amd64+cuda-failing: a failing suite did not fail the build"
awk -F'\t' '$2=="static-gates" && $3 ~ /^FAIL/{f=1} END{exit !f}' "$T6a/stages.tsv" \
    && ok "amd64+cuda-failing: stages.tsv records static-gates FAIL" \
    || bad "amd64+cuda-failing: stages.tsv missing static-gates FAIL: $(cat "$T6a/stages.tsv" 2>/dev/null | tr '\n' ' ')"
if awk -F'\t' '$2=="layers"{f=1} END{exit !f}' "$T6a/stages.tsv"; then
    bad "amd64+cuda-failing: layers ran after a failing suite"
else
    ok "amd64+cuda-failing: the build aborted before layers (no layers row)"
fi
grep -q 'test-amd64-cuda-gates.sh FAILED' <<<"$sgout" \
    && ok "amd64+cuda-failing: the stage failure names the failing suite" \
    || bad "amd64+cuda-failing: the failure output does not name test-amd64-cuda-gates.sh"
# the stage log may be empty (tee's stdout is the captured build output, which
# the stage pipes into the log), so prove execution from both places:
if { grep -q 'running test-amd64-cuda-gates.sh' "$T6a"/logs/*static-gates.log 2>/dev/null; \
      grep -q 'stub: test-amd64-cuda-gates.sh forced failure' <<<"$sgout"; }; then
    ok "amd64+cuda-failing: the suite was executed by the stage"
else
    bad "amd64+cuda-failing: no evidence the stage executed the failing suite"
fi
# arm64: the greeter suite fails inside the stage (the arm64 path's only suite)
sgg="$T6/greeter-fail"; mkdir -p "$sgg"
printf '#!/bin/bash\necho "stub: test-greeter-console-fallback.sh forced failure (test hook)"; exit 1\n' \
    > "$sgg/test-greeter-console-fallback.sh"
T6b="$T6/arm64-greeter-fail"; sgout="$(sg_fail_run arm64 "$T6b" "$sgg")"; rc=$?
[ "$rc" != 0 ] && ok "arm64+greeter-failing: the build fails (rc=$rc)" || bad "arm64+greeter-failing: a failing suite did not fail the build"
awk -F'\t' '$2=="static-gates" && $3 ~ /^FAIL/{f=1} END{exit !f}' "$T6b/stages.tsv" \
    && ok "arm64+greeter-failing: stages.tsv records static-gates FAIL" \
    || bad "arm64+greeter-failing: stages.tsv missing static-gates FAIL: $(cat "$T6b/stages.tsv" 2>/dev/null | tr '\n' ' ')"
if awk -F'\t' '$2=="layers"{f=1} END{exit !f}' "$T6b/stages.tsv"; then
    bad "arm64+greeter-failing: layers ran after a failing suite"
else
    ok "arm64+greeter-failing: the build aborted before layers (no layers row)"
fi
grep -q 'test-greeter-console-fallback.sh FAILED' <<<"$sgout" \
    && ok "arm64+greeter-failing: the stage failure names the failing suite" \
    || bad "arm64+greeter-failing: the failure output does not name test-greeter-console-fallback.sh"
if { grep -q 'running test-greeter-console-fallback.sh' "$T6b"/logs/*static-gates.log 2>/dev/null; \
      grep -q 'stub: test-greeter-console-fallback.sh forced failure' <<<"$sgout"; }; then
    ok "arm64+greeter-failing: the suite was executed by the stage"
else
    bad "arm64+greeter-failing: no evidence the stage executed the failing suite"
fi
# a run with BOTH suites passing still proceeds past the stage: the REAL
# stage_static_gates runs (no NCZ_TEST_STAGE_CMD here -- replacing the stage
# body would not prove anything about a passing run), with the suites swapped
# for exit-0 stubs via NCZ_TEST_SUITES_DIR; NCZ_TEST_STAGE_SKIP stops every
# stage at/after layers so nothing past the stage actually builds (the hook
# cannot skip static-gates itself).
sgok="$T6/pass"; mkdir -p "$sgok"
printf '#!/bin/bash\nexit 0\n' > "$sgok/test-amd64-cuda-gates.sh"
printf '#!/bin/bash\nexit 0\n' > "$sgok/test-greeter-console-fallback.sh"
T6c="$T6/amd64-pass"; sgout="$(NCZ_TEST_SUITES_DIR="$sgok" NCZ_BUILD_LOCK="$T6c/lock" \
    NCZ_TEST_STAGE_SKIP='layers,image,secret-scan,provenance-gate,sbom-gate,kvm-gate,receipt,archive' \
    bash "$BIN" --arch amd64 --full --no-publish --resume-from static-gates --run-dir "$T6c" 2>&1)"; rc=$?
[ "$rc" = 0 ] && ok "both-suites-passing: the build proceeds (rc=0)" || bad "both-suites-passing: a passing run did not proceed: $sgout"
awk -F'\t' '$2=="static-gates" && $3=="PASS"{f=1} END{exit !f}' "$T6c/stages.tsv" \
    && ok "both-suites-passing: stages.tsv records static-gates PASS" \
    || bad "both-suites-passing: static-gates not PASS: $(cat "$T6c/stages.tsv" 2>/dev/null | tr '\n' ' ')"
awk -F'\t' '$2=="layers" && $3=="PASS"{f=1} END{exit !f}' "$T6c/stages.tsv" \
    && ok "both-suites-passing: the build reached layers" \
    || bad "both-suites-passing: layers did not run: $(cat "$T6c/stages.tsv" 2>/dev/null | tr '\n' ' ')"
# prove the REAL stage body ran (not a faked one): the stage log carries the
# suite the stage itself ran and its pass summary
if { grep -q 'running test-amd64-cuda-gates.sh' "$T6c"/logs/*static-gates.log 2>/dev/null; \
      grep -q 'running test-greeter-console-fallback.sh' "$T6c"/logs/*static-gates.log 2>/dev/null; \
      grep -q 'all static gate suites PASS' "$T6c"/logs/*static-gates.log 2>/dev/null; }; then
    ok "both-suites-passing: the real stage body executed both suites"
else
    bad "both-suites-passing: no real stage execution in the stage log: $(cat "$T6c"/logs/*static-gates.log 2>/dev/null | tr '\n' ' ')"
fi
# the same suite failure on a resumed-from-layers run still aborts before
# any layer work (the mandatory re-run path, this time through the real stage)
sgf2="$T6/cuda-fail-resume"; mkdir -p "$sgf2"
printf '#!/bin/bash\nexit 1\n' > "$sgf2/test-amd64-cuda-gates.sh"
T6d="$T6/resume-layers-fail-real"; sgout="$(NCZ_TEST_SUITES_DIR="$sgf2" NCZ_BUILD_LOCK="$T6d/lock" \
    bash "$BIN" --arch amd64 --full --no-publish --resume-from layers --run-dir "$T6d" 2>&1)"; rc=$?
[ "$rc" != 0 ] && ok "resume+cuda-failing: a failing suite aborts the resumed build (rc=$rc)" \
    || bad "resume+cuda-failing: a failing suite did not abort a resumed build"
if awk -F'\t' '$2=="layers"{f=1} END{exit !f}' "$T6d/stages.tsv"; then
    bad "resume+cuda-failing: layers ran after a failing suite on the resumed run"
else
    ok "resume+cuda-failing: the resumed build aborted before layers (no layers row)"
fi

# --- 2d. refresh-sources must not delete the source-of-truth payload deb ----
# --sources pinned reuses the deb that already lives in assets/cix-debs/; the
# old stage ran `rm -f assets/cix-debs/ncz-singularity-desktop_*.deb` and then
# `install` from that removed path, so the medium silently lost its payload.
# Guard the safe shape (prune only superseded versions) and reject the old one.
if grep -qF "rm -f \"\$ROOT/assets/cix-debs/\"ncz-singularity-desktop_*.deb" "$BIN"; then
    bad "refresh-sources deletes the assets/cix-debs payload glob before install"
else
    ok "refresh-sources does not delete the source-of-truth payload deb"
fi
grep -qF "find \"\$ROOT/assets/cix-debs\" -maxdepth 1" "$BIN" \
    && grep -qF '! -name "$keep" -delete' "$BIN" \
    && ok "refresh-sources prunes only superseded payload debs" \
    || bad "refresh-sources does not prune superseded payload debs safely"
# The layer builder stages the same frozen deb; the same delete-then-copy
# anti-pattern there wiped the payload during the base layer and broke the
# hotfix layer.
SL="$ROOT/build/build-squashfs-layers.sh"
if grep -qF "rm -f \"\$ROOT/build/sinty-out/\"ncz-singularity-desktop_*.deb \"\$ROOT/assets/cix-debs/\"ncz-singularity-desktop_*.deb" "$SL"; then
    bad "build-squashfs-layers deletes the assets/cix-debs payload glob before install"
else
    ok "build-squashfs-layers does not delete the source-of-truth payload deb"
fi
grep -qF "find \"\$ROOT/assets/cix-debs\" -maxdepth 1" "$SL" \
    && grep -qF '! -name "$_keep" -delete' "$SL" \
    && ok "build-squashfs-layers prunes only superseded payload debs" \
    || bad "build-squashfs-layers does not prune payload debs safely"

# --- 2d. refresh-substrate runs under BOTH substrate policies ---------------
# With --substrate pinned the stage restores the pinned ISO into downloads/ and
# verifies the pin; if it were skipped, a fresh clone reaches the image stage
# with no substrate staged.
echo "== 2d. refresh-substrate runs for --substrate pinned and refresh =="
for pol in pinned refresh; do
    line="$(bash "$BIN" --arch amd64 --full --substrate "$pol" --dry-run 2>/dev/null | grep -E '^ +\[[a-z ]+\] +01 refresh-substrate')"
    case "$line" in
        *"[run ]"*) ok "plan runs refresh-substrate with --substrate $pol" ;;
        *) bad "plan does not run refresh-substrate with --substrate $pol: '$line'" ;;
    esac
done
T3="$SCRATCH/sub-pinned"
NCZ_TEST_STAGE_CMD='exit 0' \
    bash "$BIN" --arch amd64 --full --substrate pinned --no-publish --run-dir "$T3" >/dev/null 2>&1
awk -F'\t' '$2=="refresh-substrate" && $3 ~ /^PASS/{f=1} END{exit !f}' "$T3/stages.tsv" 2>/dev/null \
    && ok "stages.tsv records refresh-substrate PASS under --substrate pinned" \
    || bad "refresh-substrate did not run under --substrate pinned"

# --- 2e. the substrate pin check is never skipped by a file mode -----------
# build-image.sh and layers-preflight.sh run check-substrate-pin.sh with bash; a
# `[ -x ]` guard skipped it silently while the file was mode 0644.
echo "== 2e. substrate pin check is not mode-guarded =="
[ -x "$ROOT/build/check-substrate-pin.sh" ] \
    && ok "build/check-substrate-pin.sh is executable" \
    || bad "build/check-substrate-pin.sh is not executable"
for f in build/build-image.sh build/layers-preflight.sh; do
    if grep -q '\[ -x "$ROOT/build/check-substrate-pin.sh" \]' "$ROOT/$f"; then
        bad "$f skips check-substrate-pin.sh unless it is executable"
    else
        ok "$f does not gate check-substrate-pin.sh on the executable bit"
    fi
done
# every script the entrypoint guards with [ -x ] must actually be executable,
# otherwise the guarded step is skipped without a message
for f in build/build-image.sh build/layers-preflight.sh; do
    for g in $(grep -o '\[ -x "$ROOT/[^"]*" \]' "$ROOT/$f" | sed 's#.*"$ROOT/##; s#".*##' | sort -u); do
        [ -x "$ROOT/$g" ] && ok "$f: guarded $g is executable" || bad "$f: guarded $g is not executable (the step would be skipped)"
    done
done

# --- 2f. preflight pin-coherence gate: known failure WARNs, new one aborts --
# stage_preflight ran check-pin-coherence.sh and called bad() on ANY failure,
# so every build (both arches) aborted on the known rootfs-inputs failure.  The
# gate must WARN loudly (owner + exact fix) for a rule listed in
# manifests/pin-coherence-known-fail.tsv and still abort for every other
# failure.  The REAL preflight block (from "# -- repo pin coherence" to the
# next "# --" section) is cut out of build-image.sh and run with preflight's
# own say/bad, so the assertions hold for the code a build executes; ROOT
# points at a fixture tree whose build/check-pin-coherence.sh is a stub
# emitting the failure under test.
echo "== 2f. preflight pin-coherence gate =="
PCB="$SCRATCH/pc-block.sh"
awk '/^    # -- repo pin coherence/{p=1} p && /^    # -- required host tools/{exit} p' "$BIN" > "$PCB"
grep -q 'check-pin-coherence' "$PCB" && ok "preflight pin-coherence block located in build-image.sh" \
    || bad "preflight pin-coherence block not found in build-image.sh"
sources_gate() { grep -q '^[[:space:]]*\. "\$ROOT/build/lib/pin-coherence-gate.sh"' "$1"; }
sources_gate "$BIN" \
    && ok "build-image.sh sources build/lib/pin-coherence-gate.sh" \
    || bad "build-image.sh does not source build/lib/pin-coherence-gate.sh"
# Review 2026-11-01 (Muse item 4): the match was anchored at column 0, so an
# indented (e.g. moved into a block) but live source line read as missing.
# Indentation is accepted; a removed or commented-out line still is not.
GV="$SCRATCH/gate-variants"; mkdir -p "$GV"
gate_line='\. "\$ROOT/build/lib/pin-coherence-gate.sh"'
sed "s|^$gate_line|    . \"\$ROOT/build/lib/pin-coherence-gate.sh\"|" "$BIN" > "$GV/spaces.sh"
sed "s|^$gate_line|\t. \"\$ROOT/build/lib/pin-coherence-gate.sh\"|" "$BIN" > "$GV/tab.sh"
sed "\\|^$gate_line|d" "$BIN" > "$GV/removed.sh"
sed "s|^$gate_line|# . \"\$ROOT/build/lib/pin-coherence-gate.sh\"|" "$BIN" > "$GV/commented.sh"
for v in spaces tab; do
    { [ -s "$GV/$v.sh" ] && ! cmp -s "$BIN" "$GV/$v.sh"; } || bad "gate variant '$v' was not generated (fixture broken)"
    sources_gate "$GV/$v.sh" && ok "gate source line indented with $v is recognised" \
        || bad "gate source line indented with $v reads as missing"
done
for v in removed commented; do
    { [ -s "$GV/$v.sh" ] && ! cmp -s "$BIN" "$GV/$v.sh"; } || bad "gate variant '$v' was not generated (fixture broken)"
    sources_gate "$GV/$v.sh" && bad "a $v gate source line still reads as sourced" \
        || ok "a $v gate source line reads as missing"
done
pc_preflight() { # root arch -> prints preflight lines; rc 1 when preflight would abort
    # (the gate library comes from the real tree, as build-image.sh sources it
    # before ROOT could point anywhere else)
    local gate="$ROOT/build/lib/pin-coherence-gate.sh"
    ( ROOT="$1" ARCH="$2"; log="$SCRATCH/pc.log"; fail=0
      say() { printf '[preflight] %s\n' "$*"; }
      bad() { printf '[preflight] FAIL: %s\n' "$*"; fail=1; }
      [ -f "$gate" ] && . "$gate"
      . "$PCB"; exit "$fail" ) 2>&1
}
pc_fixture() { # name rc stub-output-lines... -> fixture root
    local d="$SCRATCH/pcroot-$1" rc="$2"; shift 2
    mkdir -p "$d/build" "$d/manifests"
    # A fixture states the known-fail ledger it needs. Copying the live one made these
    # cases depend on today's repo: when rootfs-inputs was fixed (cycle 420) and its row
    # deleted (cycle 421), three cases here started failing for the wrong reason.
    # rule<TAB>owner<TAB>fix<TAB>reason - the four columns the gate requires; a row
    # with the wrong shape is refused as malformed (that is a case of its own below).
    printf '# fixture ledger: one known failure with owner, fix and reason\nrootfs-inputs\tsomeone\trebuild it: build/stage-build-inputs.sh --arch <arch> --publish\tknown until the rows are re-derived\n' \
        > "$d/manifests/pin-coherence-known-fail.tsv"
    { echo '#!/bin/bash'; for l in "$@"; do printf 'echo %q\n' "$l"; done; echo "exit $rc"; } > "$d/build/check-pin-coherence.sh"
    printf '%s\n' "$d"
}
# (a) the real tree, real checker, real known-fail list: both arches proceed
for a in arm64 amd64; do
    pout="$(pc_preflight "$ROOT" "$a")"; prc=$?
    [ "$prc" = 0 ] && ok "real tree $a: preflight does not abort" \
        || bad "real tree $a: preflight aborts: $(grep 'FAIL' <<<"$pout" | head -3 | tr '\n' ' ')"
    # rootfs-inputs was the known failure until the four rows were re-derived from the
    # real tarballs (cycle 420) and the ledger row deleted (cycle 421). So the real tree
    # must now be clean - and the NO-WARN assertion below is the tripwire: if the rows
    # drift again, the WARN comes back and this case fails instead of staying green.
    grep -q 'pin coherence OK' <<<"$pout" \
        && ! grep -q 'WARN: .*rootfs-inputs' <<<"$pout" \
        && ok "real tree $a: pin coherence OK, no rootfs-inputs WARN (rows are bound)" \
        || bad "real tree $a: expected a clean pin coherence with no rootfs-inputs WARN: $(head -5 <<<"$pout" | tr '\n' ' ')"
done
# (b) a failure outside the known list aborts
F="$(pc_fixture new 1 '[pin-coherence] FAIL kernel-revision: manifest says r294')"
pout="$(pc_preflight "$F" arm64)"; prc=$?
[ "$prc" = 1 ] && grep -q "FAIL: .*kernel-revision" <<<"$pout" \
    && ok "unlisted rule failure (kernel-revision): preflight aborts and names it" \
    || bad "unlisted rule failure did not abort preflight (rc=$prc): $pout"
# (c) known + new together: WARN for the known one, abort for the new one
F="$(pc_fixture mixed 1 '[pin-coherence] FAIL rootfs-inputs: old snapshot' '[pin-coherence] FAIL base-pin: snapshot mismatch')"
pout="$(pc_preflight "$F" amd64)"; prc=$?
[ "$prc" = 1 ] && grep -q 'WARN: .*rootfs-inputs' <<<"$pout" && grep -q 'FAIL: .*base-pin' <<<"$pout" \
    && ! grep -q 'FAIL: .*rootfs-inputs' <<<"$pout" \
    && ok "known + unlisted failure: known one WARNs, unlisted one aborts" \
    || bad "known + unlisted failure handled wrongly (rc=$prc): $pout"
# (d) the known failure alone, from a stub: WARN, no abort (not just the real tree)
F="$(pc_fixture known 1 '[pin-coherence] FAIL rootfs-inputs: old snapshot')"
pout="$(pc_preflight "$F" arm64)"; prc=$?
[ "$prc" = 0 ] && grep -q 'WARN: .*rootfs-inputs: old snapshot' <<<"$pout" \
    && ok "known failure alone: WARN carries the checker's detail line, no abort" \
    || bad "known failure alone aborted or lost its detail (rc=$prc): $pout"
# (e) checker could not judge the tree (rc 2): abort even with only known lines
F="$(pc_fixture rc2 2 '[pin-coherence] FAIL rootfs-inputs: old snapshot')"
pout="$(pc_preflight "$F" arm64)"; prc=$?
[ "$prc" = 1 ] && ok "checker rc=2 (tree error): preflight aborts" || bad "checker rc=2 did not abort: $pout"
# (f) rc 1 without any FAIL line: abort (nothing to match against the list)
F="$(pc_fixture norule 1 'something broke')"
pout="$(pc_preflight "$F" arm64)"; prc=$?
[ "$prc" = 1 ] && ok "checker rc=1 naming no rule: preflight aborts" || bad "unnamed failure did not abort: $pout"
# (g) the known-fail list is absent: the same rootfs-inputs failure aborts
F="$(pc_fixture nolist 1 '[pin-coherence] FAIL rootfs-inputs: old snapshot')"; rm -f "$F/manifests/pin-coherence-known-fail.tsv"
pout="$(pc_preflight "$F" arm64)"; prc=$?
[ "$prc" = 1 ] && ok "no known-fail list: rootfs-inputs failure aborts" || bad "missing known-fail list did not make the failure fatal: $pout"
# (h) a malformed list row (no owner/fix) aborts rather than excusing anything
F="$(pc_fixture badlist 1 '[pin-coherence] FAIL rootfs-inputs: old snapshot')"
printf 'rootfs-inputs\n' > "$F/manifests/pin-coherence-known-fail.tsv"
pout="$(pc_preflight "$F" arm64)"; prc=$?
[ "$prc" = 1 ] && grep -q 'malformed' <<<"$pout" && ok "malformed known-fail row: preflight aborts" \
    || bad "malformed known-fail row did not abort (rc=$prc): $pout"
# (i) a passing checker: OK line, no WARN, no abort
F="$(pc_fixture pass 0 '[pin-coherence] OK all')"
pout="$(pc_preflight "$F" arm64)"; prc=$?
[ "$prc" = 0 ] && grep -q 'pin coherence OK' <<<"$pout" && ! grep -q 'WARN' <<<"$pout" \
    && ok "passing checker: OK, no WARN" || bad "passing checker mis-handled (rc=$prc): $pout"

# --- 3. fingerprint invalidation (both directions) -------------------------
echo "== 3. fingerprint invalidation =="
FIX="$SCRATCH/fix"; mkdir -p "$FIX"
mkfix() {
    mkdir -p "$FIX/post-install" "$FIX/assets/wallpaper" "$FIX/assets/singularity" \
             "$FIX/manifests" "$FIX/build/lib" "$FIX/build/iso"
    printf '#!/bin/sh\necho hi\n' > "$FIX/post-install/05-time-sync.sh"
    printf 'wall\n' > "$FIX/assets/wallpaper/w"
    printf 'samples=none\n' > "$FIX/assets/singularity/upstream-pins.tsv"
    printf 'pkg\n' > "$FIX/manifests/desktop.pkgs"
    printf 'pkg\n' > "$FIX/manifests/installer-base-amd64.pkgs"
    printf 'NCZ_BASE_CODENAME="forky"\nNCZ_BASE_MIRROR_SNAPSHOT="20261007T202437Z"\n' > "$FIX/release.conf"
    printf 'snapshot\t20261007T202437Z\nsnapshot_epoch\t1791404677\n' > "$FIX/manifests/base.pin"
}
mkfix
fp() { python3 -I "$LP" fingerprint --layer "$1" --arch amd64 --root "$FIX" --pin "$FIX/manifests/base.pin" 2>/dev/null; }
# baseline
b0=$(fp base); d0=$(fp desktop); m0=$(fp mirror); h0=$(fp hotfix)
# change a BASE input -> base + desktop + hotfix change; mirror unchanged
printf '# change\n' >> "$FIX/post-install/05-time-sync.sh"
[ "$(fp base)" != "$b0" ] && ok "base input change invalidates base" || bad "base input change did not invalidate base"
[ "$(fp desktop)" != "$d0" ] && ok "base change propagates to desktop" || bad "base change did not propagate to desktop"
[ "$(fp hotfix)" != "$h0" ] && ok "base change propagates to hotfix" || bad "base change did not propagate to hotfix"
[ "$(fp mirror)" = "$m0" ] && ok "base-only change leaves mirror unchanged" || bad "base change wrongly changed mirror"
git -C "$FIX" checkout -- . 2>/dev/null || true
# revert by regenerating fixture
mkfix
b0=$(fp base); d0=$(fp desktop); h0=$(fp hotfix); m0=$(fp mirror)
# change a DESKTOP-only input -> desktop + hotfix change; base + mirror unchanged
printf 'samples=changed\n' > "$FIX/assets/singularity/upstream-pins.tsv"
[ "$(fp desktop)" != "$d0" ] && ok "desktop input change invalidates desktop" || bad "desktop input change did not invalidate desktop"
[ "$(fp hotfix)" != "$h0" ] && ok "desktop change propagates to hotfix" || bad "desktop change did not propagate to hotfix"
[ "$(fp base)" = "$b0" ] && ok "desktop-only change leaves base unchanged" || bad "desktop change wrongly invalidated base"
[ "$(fp mirror)" = "$m0" ] && ok "desktop-only change leaves mirror unchanged" || bad "desktop change wrongly invalidated mirror"
mkfix
# change a MIRROR input -> everything changes
m0=$(fp mirror); b0=$(fp base)
printf 'extra\n' >> "$FIX/manifests/desktop.pkgs"
[ "$(fp mirror)" != "$m0" ] && ok "mirror input change invalidates mirror" || bad "mirror input change did not invalidate mirror"
[ "$(fp base)" != "$b0" ] && ok "mirror change propagates to base" || bad "mirror change did not propagate to base"
mkfix

# --- 3b. plan reuse with matching stamps on the fixture --------------------
LD="$SCRATCH/layers"; mkdir -p "$LD"
: > "$LD/base.squashfs"; : > "$LD/desktop.squashfs"; : > "$LD/desktop-hotfix.squashfs"
: > "$LD/desktop.overlay-manifest"; : > "$LD/desktop-hotfix.overlay-manifest"
python3 -I "$LP" write-stamps --arch amd64 --layers-dir "$LD" --root "$FIX" --pin "$FIX/manifests/base.pin" >/dev/null
plan_decisions() { python3 -I "$LP" plan --arch amd64 --mode "$1" --layers-dir "$LD" --root "$FIX" --pin "$FIX/manifests/base.pin" "${@:2}" 2>/dev/null \
    | python3 -c 'import json,sys;d=json.load(sys.stdin);print(d["layers"]["base"],d["layers"]["desktop"],d["layers"]["hotfix"])'; }
[ "$(plan_decisions respin)" = "reuse reuse reuse" ] && ok "respin reuses every layer when stamps match" || bad "respin did not reuse matching layers ($(plan_decisions respin))"
[ "$(plan_decisions full)" = "rebuild rebuild rebuild" ] && ok "full rebuilds despite matching stamps" || bad "full did not rebuild"
[ "$(plan_decisions rebuild-desktop)" = "reuse rebuild rebuild" ] && ok "rebuild-desktop reuses base, rebuilds desktop+hotfix" || bad "rebuild-desktop plan wrong ($(plan_decisions rebuild-desktop))"
[ "$(plan_decisions components --components screensavers)" = "reuse rebuild rebuild" ] && ok "components screensavers => desktop+hotfix" || bad "components screensavers plan wrong"
[ "$(plan_decisions components --components singularity)" = "reuse rebuild rebuild" ] && ok "components singularity => desktop+hotfix" || bad "components singularity plan wrong"
[ "$(plan_decisions components --components kernel)" = "rebuild rebuild rebuild" ] && ok "components kernel => base+dependents" || bad "components kernel plan wrong"
[ "$(plan_decisions only-image)" = "reuse reuse reuse" ] && ok "only-image reuses every layer" || bad "only-image plan wrong"
# a base input change makes respin rebuild everything, mirror included only if its inputs changed
printf '# x\n' >> "$FIX/post-install/05-time-sync.sh"
[ "$(plan_decisions respin)" = "rebuild rebuild rebuild" ] && ok "respin rebuilds after a base input change" || bad "respin did not notice base input change"

# --- 4. both-arch orchestration (fake stage command) -----------------------
echo "== 4. both-arch orchestration =="
FAKE="$SCRATCH/fake-orch.sh"
cat > "$FAKE" <<'FAKEEOF'
#!/bin/bash
arch="$1"; run_dir="$2"; log="$3"; shift 3
mkdir -p "$run_dir"
echo "fake build arch=$arch args=$*" > "$run_dir/out.txt"
echo "fake: arch=$arch OK" >> "$log"
echo "NCZ verified $arch $NCZ_VARIANT $NCZ_EXPECT_RELEASE"
sleep 0.2
if [ "$arch" = amd64 ] && [ -n "${NCZ_TEST_FAIL_AMD64:-}" ]; then exit 7; fi
exit 0
FAKEEOF
chmod +x "$FAKE"
BR="$SCRATCH/both-run"
NCZ_ORCH_CMD="bash \"$FAKE\" {arch} {run_dir} {log} {args}" \
NCZ_AMD64_HOST=fake64 NCZ_ARM64_HOST=fakeA \
    bash "$BIN" --arch both --full --no-publish --run-dir "$BR" >/dev/null 2>&1
rc=$?
[ "$rc" = 0 ] && ok "both-arch build rc=0 when both pass" || bad "both-arch rc=$rc"
[ -f "$BR/amd64/out.txt" ] && [ -f "$BR/arm64/out.txt" ] && ok "both arches produced their run dirs" || bad "missing per-arch run dirs"
grep -q 'BOTH PASS' "$BR/SUMMARY.txt" 2>/dev/null && ok "combined summary says BOTH PASS" || bad "combined summary missing BOTH PASS"
# one arch fails: the other must still run, rc must be non-zero
rm -rf "$BR"
NCZ_TEST_FAIL_AMD64=1 \
NCZ_ORCH_CMD="bash \"$FAKE\" {arch} {run_dir} {log} {args}" \
NCZ_AMD64_HOST=fake64 NCZ_ARM64_HOST=fakeA \
    bash "$BIN" --arch both --full --no-publish --run-dir "$BR" >/dev/null 2>&1
rc=$?
[ "$rc" != 0 ] && ok "both-arch rc!=0 when one arch fails (rc=$rc)" || bad "both-arch rc=0 despite a failed arch"
[ -f "$BR/arm64/out.txt" ] && ok "arm64 still completed while amd64 failed" || bad "arm64 was killed by the amd64 failure"
grep -q 'FAIL' "$BR/SUMMARY.txt" 2>/dev/null && ok "combined summary reports the failure" || bad "combined summary hid the failure"

# --- 5. preflight dry-run lines --------------------------------------------
echo "== 5. preflight dry-run =="
pf="$(bash "$BIN" --arch amd64 --full --dry-run 2>/dev/null)"
grep -q 'privilege' <<<"$pf" && ok "plan reports the privilege model" || bad "plan omits privilege model"
grep -q 'preflight' <<<"$pf" && ok "plan includes preflight" || bad "plan omits preflight"
grep -qi 'substrate' <<<"$pf" && ok "plan reports substrate policy" || bad "plan omits substrate policy"

# --- 6. Magnetar server variant (NCZ_VARIANT=server) ------------------------
echo "== 6. Magnetar server variant =="
bash "$BIN" --arch amd64 --full --dry-run >/dev/null 2>&1
NCZ_VARIANT=bogus bash "$BIN" --arch amd64 --full --dry-run >/dev/null 2>&1; rc=$?
[ "$rc" = 2 ] && ok "NCZ_VARIANT=bogus is rejected (rc=2)" || bad "NCZ_VARIANT=bogus rc=$rc"
# the helpers, extracted from the script exactly as shipped
fn() { awk -v f="$1" '$0 ~ "^"f"\\(\\) \\{" {p=1} p {print} p && /^\}/ {exit}' "$BIN"; }
MR="$SCRATCH/mroot"; mkdir -p "$MR/assets/squashfs" "$MR/build"
ln -s "$ROOT/build/iso" "$MR/build/iso"
printf 'base-layer-bytes' > "$MR/assets/squashfs/base.squashfs"
BSHA="$(sha256sum "$MR/assets/squashfs/base.squashfs" | awk '{print $1}')"
mrun() { ( eval "$(fn ncz_magnetar_prepare)"; eval "$(fn ncz_magnetar_collect)"; "$@" ) 2>&1; }
out="$(mrun bash -c 'true')"   # helpers parse
out="$( ( eval "$(fn ncz_magnetar_prepare)"; mkdir -p "$SCRATCH/pay"; : > "$SCRATCH/pay/ncz-assets-amd64.tar.gz.part"
          ncz_magnetar_prepare "$MR" amd64 "$SCRATCH/pay" || exit 1
          echo "U=$MAGNETAR_PAYLOAD_URL A=$MAGNETAR_ASSETS_URL L=$MAGNETAR_POOL_URL S=$MAGNETAR_PAYLOAD_SHA256 B=$MAGNETAR_BASE_URL"
          ls "$SCRATCH/pay" ) 2>&1)"; rc=$?
if [ "$rc" = 0 ] && grep -q "U=http://10.0.2.2/base.squashfs A=http://10.0.2.2/ncz-assets-amd64.tar.gz L=http://10.0.2.2/ncz-pool-amd64.tar.gz S=$BSHA B=http://10.0.2.2" <<<"$out"; then
    ok "default pins: the gate serve base (write-usb-image.py) + the base layer's sha256"
else bad "default pins wrong: $out"; fi
grep -q '\.part' <<<"$out" && bad "stale .part survived prepare" || ok "prepare clears stale payload files"
out="$( ( eval "$(fn ncz_magnetar_prepare)"; NCZ_PAYLOAD_BASE_URL=http://192.0.2.68:8088/p4/ ncz_magnetar_prepare "$MR" arm64 "$SCRATCH/pay2" \
          && echo "U=$MAGNETAR_PAYLOAD_URL A=$MAGNETAR_ASSETS_URL L=$MAGNETAR_POOL_URL" ) 2>&1)"
grep -q "U=http://192.0.2.68:8088/p4/base.squashfs A=http://192.0.2.68:8088/p4/ncz-assets-arm64.tar.gz L=http://192.0.2.68:8088/p4/ncz-pool-arm64.tar.gz" <<<"$out" \
    && ok "NCZ_PAYLOAD_BASE_URL is the build-time payload URL" || bad "base URL override ignored: $out"
( eval "$(fn ncz_magnetar_prepare)"; NCZ_PAYLOAD_SHA256="$(printf '0%.0s' {1..64})" ncz_magnetar_prepare "$MR" amd64 "$SCRATCH/pay3" ) >/dev/null 2>&1 \
    && bad "a NCZ_PAYLOAD_SHA256 that is not the base layer was accepted" || ok "a wrong NCZ_PAYLOAD_SHA256 is refused"
( eval "$(fn ncz_magnetar_prepare)"; NCZ_PAYLOAD_BASE_URL=ftp://x ncz_magnetar_prepare "$MR" amd64 "$SCRATCH/pay4" ) >/dev/null 2>&1 \
    && bad "a non-http base URL was accepted" || ok "a non-http(s) base URL is refused"
( eval "$(fn ncz_magnetar_prepare)"; ncz_magnetar_prepare "$SCRATCH/noroot" amd64 "$SCRATCH/pay5" ) >/dev/null 2>&1 \
    && bad "prepare without a base layer passed" || ok "prepare without a base layer fails"
# collect: the finished medium's receipt must pin exactly the bytes in the payload dir
collect_case() {  # <variant> <assets bytes> <payload url> [<pool bytes>]
    ( eval "$(fn ncz_magnetar_prepare)"; eval "$(fn ncz_magnetar_collect)"
      ncz_magnetar_prepare "$MR" amd64 "$SCRATCH/cpay" >/dev/null 2>&1 || exit 9
      printf 'bundle' > "$SCRATCH/cpay/ncz-assets-amd64.tar.gz"
      ASHA="$(sha256sum "$SCRATCH/cpay/ncz-assets-amd64.tar.gz" | awk '{print $1}')"
      [ "$2" = same ] || printf 'other' > "$SCRATCH/cpay/ncz-assets-amd64.tar.gz"
      printf 'pool' > "$SCRATCH/cpay/ncz-pool-amd64.tar.gz"
      LSHA="$(sha256sum "$SCRATCH/cpay/ncz-pool-amd64.tar.gz" | awk '{print $1}')"
      case "${4:-same}" in other) printf 'otherpool' > "$SCRATCH/cpay/ncz-pool-amd64.tar.gz" ;; missing) rm -f "$SCRATCH/cpay/ncz-pool-amd64.tar.gz" ;; esac
      python3 - "$SCRATCH/m.img.receipt.json" "$1" "$3" "$BSHA" "$ASHA" "$LSHA" <<'PY'
import json, sys
f, v, purl, bsha, asha, lsha = sys.argv[1:7]
json.dump({"variant": v, "ncz_payload": {"online_fetch": {
    "payload_name": "base.squashfs", "payload_url": purl, "payload_sha256": bsha,
    "assets_name": "ncz-assets-amd64.tar.gz", "assets_url": "http://10.0.2.2/ncz-assets-amd64.tar.gz",
    "assets_sha256": asha,
    "pool_name": "ncz-pool-amd64.tar.gz", "pool_url": "http://10.0.2.2/ncz-pool-amd64.tar.gz",
    "pool_sha256": lsha}}}, open(f, "w"))
PY
      ncz_magnetar_collect "$SCRATCH/m.img" ) 2>&1
}
out="$(collect_case server same http://10.0.2.2/base.squashfs)"; rc=$?
[ "$rc" = 0 ] && grep -q "payload pinned and present" <<<"$out" && ok "collect: a server receipt pinning the payload dir's bytes passes" \
    || bad "collect good case rc=$rc: $out"
[ -f "$SCRATCH/cpay/base.squashfs" ] && cmp -s "$SCRATCH/cpay/base.squashfs" "$MR/assets/squashfs/base.squashfs" \
    && ok "collect copies the pinned base layer next to the bundle" || bad "base layer not copied into the payload dir"
out="$(collect_case desktop same http://10.0.2.2/base.squashfs)"; rc=$?
[ "$rc" != 0 ] && grep -q "not 'server'" <<<"$out" && ok "collect: a desktop receipt fails" || bad "collect accepted a desktop receipt: $out"
out="$(collect_case server other http://10.0.2.2/base.squashfs)"; rc=$?
[ "$rc" != 0 ] && grep -q "ncz-assets-amd64.tar.gz: sha256" <<<"$out" && ok "collect: bundle bytes that differ from the pin fail" || bad "collect accepted a mismatched bundle: $out"
out="$(collect_case server same http://10.0.2.2/base.squashfs other)"; rc=$?
[ "$rc" != 0 ] && grep -q "ncz-pool-amd64.tar.gz: sha256" <<<"$out" && ok "collect: pool bytes that differ from the pin fail" || bad "collect accepted a mismatched pool: $out"
out="$(collect_case server same http://10.0.2.2/base.squashfs missing)"; rc=$?
[ "$rc" != 0 ] && grep -q "ncz-pool-amd64.tar.gz is missing" <<<"$out" && ok "collect: a missing pool fails" || bad "collect accepted a missing pool: $out"
out="$(collect_case server same http://elsewhere/base.squashfs)"; rc=$?
[ "$rc" != 0 ] && grep -q "payload_url" <<<"$out" && ok "collect: a receipt URL that is not the build's fails" || bad "collect accepted a foreign URL: $out"
# the gates are server-aware, and every other container run is unchanged
grep -q 'ncz-pool-$ARCH.tar.gz' <<<"$(fn stage_secret_scan)" && grep -q '"${#pay\[@\]}" != 6' <<<"$(fn stage_secret_scan)" \
    && ok "secret scan: the pool payload is scanned and required" || bad "secret scan does not require the pool payload"
grep -q "NCZ_GATE_SERVER_POOL=" <<<"$(fn stage_kvm_gate_server)" \
    && ok "kvm gate: the pool payload is handed to the gate" || bad "kvm gate does not serve the pool"
grep -q -- '--variant server' <<<"$(fn stage_secret_scan)" && grep -q -- '--payload' <<<"$(fn stage_secret_scan)" \
    && ok "secret scan: --variant server on the medium + --payload on the payload" || bad "secret scan is not server-aware"
grep -q -- "--variant server --server-payload" <<<"$(fn stage_provenance_gate)" \
    && ok "provenance gate: --variant server --server-payload" || bad "provenance gate is not server-aware"
grep -q 'server server-offline-negative' <<<"$(fn stage_kvm_gate_server)" && grep -q 'stage_kvm_gate_server' <<<"$(fn stage_kvm_gate)" \
    && ok "kvm gate: server media run the server sets (no desktop full gate)" || bad "kvm gate is not server-aware"
img_fn="$(fn stage_image)"
grep -q 'NCZ_CRUN_ENV=(); NCZ_CRUN_MOUNTS=(); NCZ_CRUN_HOSTENV=()' <<<"$img_fn" \
    && ok "the server container env is cleared after the image call" || bad "server container env is not cleared"
grep -q '"$NCZ_VARIANT" = server' <<<"$img_fn" && ok "server env is set only for NCZ_VARIANT=server" || bad "image stage does not gate on the variant"

# the image a stage picks up is THIS variant's: desktop and server media of one
# commit share a build dir (a respin, or --only-image after the other variant),
# and the old `ls ...-$GIT_SHA*.img | tail -1` sorted -server.img after
# -desktop.img, so a desktop run then gated and archived the server medium.
FI="$SCRATCH/find-image"; mkdir -p "$FI"
: > "$FI/ncz-os-amd64-20261107-abc1234-desktop.img"
: > "$FI/ncz-os-amd64-20261107-abc1234-server.img"
: > "$FI/ncz-os-amd64-20261107-abc1234-respin-server.img"
: > "$FI/ncz-os-arm64-20261107-abc1234-desktop.img"
fi_out="$( ( eval "$(fn ncz_find_image)"; ncz_find_image "$FI" amd64 abc1234 desktop ) 2>&1)"
[ "$fi_out" = "$FI/ncz-os-amd64-20261107-abc1234-desktop.img" ] \
    && ok "image lookup: a desktop run finds the desktop medium beside a server one" \
    || bad "image lookup (desktop) returned '$fi_out'"
fi_out="$( ( eval "$(fn ncz_find_image)"; ncz_find_image "$FI" arm64 abc1234 server ) 2>&1)"
[ -z "$fi_out" ] && ok "image lookup: no server medium for arm64 => empty, not the desktop one" \
    || bad "image lookup (arm64 server) returned '$fi_out'"
fi_out="$( ( eval "$(fn ncz_find_image)"; ncz_find_image "$FI" amd64 abc1234 server ) 2>&1)"
case "$fi_out" in "$FI"/ncz-os-amd64-20261107-abc1234*-server.img) ok "image lookup: a server run finds a server medium" ;;
    *) bad "image lookup (server) returned '$fi_out'" ;; esac
grep -q 'ncz_find_image "$BUILD" "$ARCH" "$GIT_SHA" "$NCZ_VARIANT"' <<<"$(fn stage_image)" \
    && grep -q 'ncz_find_image "$BUILD" "$ARCH" "$GIT_SHA" "$NCZ_VARIANT"' <<<"$(fn stage_kvm_gate)" \
    && grep -q 'ncz_find_image "$BUILD" "$ARCH" "$GIT_SHA" "$NCZ_VARIANT"' <<<"$(fn stage_secret_scan)" \
    && ! grep -q 'ncz-os-"$ARCH"-\*-"$GIT_SHA"\*\.img' "$BIN" \
    && ok "image, secret-scan and KVM stages look the image up by variant" \
    || bad "an image stage still globs every variant's medium"

printf '\n== build-image tests: %d passed, %d failed ==\n' "$PASS" "$FAIL"
if [ "$FAIL" = 0 ]; then exit 0; else exit 1; fi
