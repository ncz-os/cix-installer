#!/bin/bash
# build-image.sh -- THE single entrypoint for a repeatable, deterministic
# NCZ-OS install-image build.
#
#   build/build-image.sh --arch amd64|arm64|both [SCOPE] [OPTIONS]
#   make release-image ARCH=amd64 RELEASE_IMAGE_ARGS="--full"
#
# It runs the WHOLE pipeline in a fixed order, one stage per function, with a
# per-stage log under a run directory.  Every step the r202 reports did by hand
# (sudo password FIFO, /dev/kvm gid, kernel-staging bind mount, substrate
# pre-staging, stale-layer forcing, scratch exclusions, singularity prebuilt
# pin) is either automated here or a checked precondition with an actionable
# error.
#
# STAGES (fixed order; design rule 2026-10-10: provenance comes BEFORE the
# long stages -- a bad input must fail in minutes, not after hours of layers)
#   00 preflight          host, disk, tmpfs, tools, privilege, pins, substrate age
#   10 refresh-substrate  refresh/verify the pinned substrate (pin file)
#   20 stage-inputs       stage the checksum-pinned gitignored build inputs
#   25 provenance-predict PROVENANCE over the STAGED INPUTS (M1): debs, rootfs
#                         tarballs and the substrate ISO's pool + initrd udebs,
#                         with the SAME verifier stage 50/80 use.  Runs before
#                         the 13-minute mirror, so a bad input fails in minutes.
#   30 refresh-sources    resolve+freeze the singularity payload sources, build its deb
#   40 offline-mirror     build the offline apt closure (stage 0)
#   50 provenance-inputs  PROVENANCE + two-line kernel contract on the INPUTS
#   55 static-gates       MANDATORY static gate suites (cuda gates on amd64,
#                         greeter console-fallback on every arch); abort the
#                         build before any layer or image work
#   60 layers             build the squashfs layers (stage 1)
#   70 image              assemble the raw GPT image + receipt (stage 2)
#   75 provenance-gate    forky provenance over the finished image
#   80 secret-scan        scan EVERY shipped byte for credentials (MANDATORY)
#
# provenance-gate runs BEFORE secret-scan (BUILD-STABILITY M11): the gate is
# cheap (48 s vs 409 s on amd64 in A2) and nothing in it reads the secret-scan's
# output, so a provenance-doomed image fails before paying for the credential
# scan.  Both stages stay mandatory.
#   85 sbom-gate          SPDX inventory + fixable package review
#   90 kvm-gate           install + boot the image in KVM + installer UI check
#   95 receipt            write the run metadata (NOT hashed) + gate summary
#   99 archive            copy to the image archive ONLY if every gate PASSed
#
# SCOPE (choose ONE; default --full)
#   --full                 substrate refresh + every layer + image + all gates
#   --respin,--quick-respin  reuse every layer whose input fingerprint is unchanged
#   --rebuild-base         base layer + everything above it + image
#   --rebuild-desktop      desktop layer (+ singularity payload) + hotfix + image
#   --rebuild-hotfix       hotfix layer + image
#   --components LIST      rebuild the minimum layers for the named components
#   --only-image           re-assemble the image from the cached layers
#
# OPTIONS
#   --no-publish           build + gates, never copy to the image archive
#   --gates kvm,provenance run only these gates (REQUIRES --no-publish)
#   --substrate refresh|pinned   substrate policy (refresh default for --full)
#   --resume-from STAGE    start at STAGE (skips earlier stages EXCEPT the
#                          mandatory static-gates, which re-runs first when the
#                          resume point is at or after it).  secret-scan and
#                          the KVM/provenance gates sit at/after the image
#                          stage, so a resume point at/after them (the
#                          --image PATH use case) cannot skip a mandatory
#                          stage that still guards the artifact this run
#                          produces.
#   --run-dir DIR          run directory (logs + run metadata + tmp scratch)
#   --image PATH           an already-built image (for --resume-from kvm-gate+)
#   --host H               run on host H (remote over ssh when H is not local)
#   --container TAG        override the ncz-imagebuild container image tag
#   --jobs N               make job parallelism (never changes artifact bytes)
#   --keep-work            keep build scratch/work dirs instead of cleaning them
#   --clean                remove this run's scratch at the end (logs kept)
#   --offline              block all network; fail if anything needs to fetch
#   --dry-run              print the plan (stages + per-layer reuse) and exit
#   -h | --help            this help
#
# EXIT CODES
#   0  all requested stages passed
#   2  usage error (bad/duplicate/conflicting flags)
#   3  preflight precondition failed (actionable message printed)
#   4  determinism/pin error (base.pin stale, SDE underivable)
#   1  a build/gate stage failed (see the stage log)
#
# WHAT IT NEVER DOES: tag, ship-image, flash/reboot, reap, or touch a live
# repo/R2/Buildkite.  Those are operator-only.
# It refuses to copy a failing image to the archive: the archive stage is gated on
# the KVM + provenance gates having PASSed in this run.
set -uo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
# shellcheck source=/dev/null
. "$ROOT/build/lib/reproducible.sh"
# shellcheck source=/dev/null
. "$ROOT/build/lib/priv.sh"
# shellcheck source=/dev/null
. "$ROOT/build/lib/ncz-container.sh"
. "$ROOT/build/lib/ncz-site.sh"
. "$ROOT/build/lib/pin-coherence-gate.sh"
. "$ROOT/build/lib/kernel-lines.sh"
LAYERPLAN_PY="$ROOT/build/lib/layerplan.py"

# ---------------------------------------------------------------------------
# argparse
# ---------------------------------------------------------------------------
ARCH="" RESUME_FROM="" RUN_DIR="" DRY_RUN=0 OFFLINE=0 PREFLIGHT_ONLY=0
USE_CONTAINER="${NCZ_BUILD_CONTAINER:-1}"
IMAGE_ARG=""
KERNEL_FROM_MANIFESTS=0   # 1 = --kernel-from-manifests (committed pins, never a retired one)
SCOPE=""              # full|respin|rebuild-base|rebuild-desktop|rebuild-hotfix|components|only-image
COMPONENTS=""         # comma list (scope=components)
GATES=""              # comma list; empty => all
NO_PUBLISH=0
SUBSTRATE=""          # refresh|pinned
SOURCES=""            # latest|pinned (singularity payload source pins)
HOST_OVERRIDE=""
JOBS=""
KEEP_WORK=0
CLEAN=0
CONTAINER_TAG=""
LAYERS_CHECK_ONLY=""  # standalone: run the per-layer post-checks on existing layers
FORWARD=()            # child args (everything except --arch/--run-dir)

set_scope() {
    local want="$1"
    if [ -n "$SCOPE" ] && [ "$SCOPE" != "$want" ]; then
        echo "build-image.sh: scope '$SCOPE' and '$want' are mutually exclusive; choose ONE scope" >&2
        exit 2
    fi
    SCOPE="$want"
}

usage() {
    local rc="${1:-0}" out=1
    [ "$rc" != 0 ] && out=2
    cat >&$out <<'USAGE'
build-image.sh -- the single entrypoint for a repeatable, deterministic NCZ-OS install-image build.

  build/build-image.sh --arch amd64|arm64|both [SCOPE] [OPTIONS]
  make release-image ARCH=amd64 RELEASE_IMAGE_ARGS="--full"

STAGES (fixed order; provenance runs on the INPUTS before layers, and again on
the finished image BEFORE the KVM gate -- never waste hours on a doomed build)
  preflight  refresh-substrate  stage-inputs  provenance-predict  refresh-sources
  offline-mirror  provenance-inputs  static-gates  layers  image
  provenance-gate  secret-scan  sbom-gate  kvm-gate  receipt  archive

  provenance-gate runs BEFORE secret-scan (BUILD-STABILITY M11): the
  provenance gate is cheap and does not read the credential scan's output,
  so a provenance-doomed image fails in seconds instead of after a full
  409 s credential scan.  Both stages still run on every image.

  static-gates is MANDATORY and is NOT selectable via --gates: it runs the
  static gate suites -- the AMD64 NVIDIA CUDA design gates
  (build/test-amd64-cuda-gates.sh, amd64 only) and the greeter
  console-fallback gates (build/test-greeter-console-fallback.sh, both
  arches) -- on the pinned tree BEFORE any layer or image work, so a broken
  NVIDIA path or greeter fallback can never reach the image.  It also
  RE-RUNS when a build resumes at or after it (--resume-from layers ...
  archive): a resume point at/after the stage re-runs the suites first, so
  no run that can still produce an image skips them.

  secret-scan is NOT optional and is NOT selectable via --gates: it runs on
  every image, immediately after 'provenance-gate' and before the KVM gate.
  It fails closed -- with no hash list ($NCZ_SECRET_HASHES_FILE, else
  ~/.config/ncz/secret-hashes-file naming it, else
  ~/.config/ncz/secret-hashes.json; never a path inside the repository) the
  build fails.  NCZ_SECRET_SCAN=skip is the ONE explicit opt-out for a build
  host without a hash list: the stage records SKIP, the gate summary is not
  all_required_passed, and the archive stage refuses the image.

SCOPE (choose ONE; default --full)
  --full                    substrate refresh + every layer + image + all gates
  --respin | --quick-respin reuse every layer whose input fingerprint is unchanged
  --rebuild-base            base layer + everything above it + image
  --rebuild-desktop         desktop layer (+ singularity payload) + hotfix + image
  --rebuild-hotfix          hotfix layer + image
  --components LIST         rebuild the minimum layers for the named components
  --only-image              re-assemble the image from the cached layers

OPTIONS
  --arch amd64|arm64|both   REQUIRED. 'both' builds the two arches in parallel on
                            their hosts (NCZ_AMD64_HOST, NCZ_ARM64_HOST)
  --no-publish              build + gates, never copy to the image archive
  --preflight-only          run every gate that needs no build, with these exact flags, then stop:
                            stage 00 preflight, stage static-gates, and the image rule's lints
                            (lint-platform.sh, check-no-ubuntu.sh, tools/check-release-links.sh).
                            rc 0 = the build would get past them; 3 = it would not
  --kernel-from-manifests   build with the committed kernel pins instead of the
                            kernel-ci registry's current kernel (still refuses a
                            kernel the registry lists as retired)
  --gates kvm,provenance,sbom run only these selectable gates (REQUIRES --no-publish)
  --substrate refresh|pinned  substrate policy (refresh is the --full default)
  --sources latest|pinned   singularity payload source pins: 'latest' resolves
                            the current upstream heads of every singularity
                            subproject (+ the labwc SceneFX/wlroots wraps) and
                            freezes them in the receipt; 'pinned' reproduces the
                            committed pins.  latest is the --full / --rebuild-
                            desktop default
  --resume-from STAGE       start at STAGE (earlier stages are skipped,
                            EXCEPT the mandatory static-gates stage, which
                            re-runs first whenever STAGE is at or after it)
  --run-dir DIR             run directory (logs, run metadata, tmp scratch)
  --image PATH              an already-built image (kvm-gate+ resume)
  --host H                  assert this host (or dispatch to it over ssh)
  --container TAG           override the ncz-imagebuild container tag
  --jobs N                  make job parallelism (never changes artifact bytes)
  --keep-work               keep build scratch instead of cleaning it
  --clean                   remove this run's scratch at the end (logs kept)
  --offline                 block all network; fail if anything must fetch
  --dry-run                 print the plan (stages + per-layer reuse) and exit
  --layers-check-only DIR   run the per-layer post-checks (build/check-layers.sh)
                            against EXISTING layers (a dir of *.squashfs or one
                            layer) and exit; prove the checks without a rebuild
  -h | --help               this help

WHICH FLAG DO I USE?
  new substrate / weekly build      --full
  one package changed               --components <name>
  desktop / singularity bump        --rebuild-desktop
  base change                       --rebuild-base
  both arches                       --arch both
  re-assemble from cached layers    --only-image
  local build, no copy to the archive   --no-publish

COMPONENTS
  kernel, base-assets, apt-policy, post-install, base, desktop, desktop-mirror,
  singularity, screensavers, wallpapers, plugins, installer-initrd, preseed, image

EXIT CODES
  0 all requested stages passed; 2 usage error; 3 preflight failed;
  4 pin/determinism error; 1 a build/gate stage failed.

WHAT IT NEVER DOES: tag, ship-image, flash/reboot, reap, or touch a live
repo/R2/Buildkite.  Those are operator-only.
It refuses to copy a failing image to the archive: the archive stage is gated on
the KVM + provenance gates having PASSed in this run.
USAGE
    exit "$rc"
}

while [ $# -gt 0 ]; do
    case "$1" in
        --arch) ARCH="${2:?--arch needs amd64|arm64|both}"; shift 2 ;;
        --run-dir) RUN_DIR="${2:?--run-dir needs a path}"; shift 2 ;;
        --full) set_scope full; FORWARD+=("$1"); shift ;;
        --respin|--quick-respin) set_scope respin; FORWARD+=("--respin"); shift ;;
        --rebuild-base) set_scope rebuild-base; FORWARD+=("$1"); shift ;;
        --rebuild-desktop) set_scope rebuild-desktop; FORWARD+=("$1"); shift ;;
        --rebuild-hotfix) set_scope rebuild-hotfix; FORWARD+=("$1"); shift ;;
        --only-image) set_scope only-image; FORWARD+=("$1"); shift ;;
        --components) COMPONENTS="${2:?--components needs a comma list}"; set_scope components; FORWARD+=("--components" "$2"); shift 2 ;;
        --gates) GATES="${2:?--gates needs a comma list}"; FORWARD+=("--gates" "$2"); shift 2 ;;
        --no-publish) NO_PUBLISH=1; FORWARD+=("--no-publish"); shift ;;
        --publish) NO_PUBLISH=0; shift ;;
        --substrate) SUBSTRATE="${2:?--substrate needs refresh|pinned}"; FORWARD+=("--substrate" "$2"); shift 2 ;;
        --sources) SOURCES="${2:?--sources needs latest|pinned}"; FORWARD+=("--sources" "$2"); shift 2 ;;
        --resume-from) RESUME_FROM="${2:?--resume-from needs a stage}"; FORWARD+=("--resume-from" "$2"); shift 2 ;;
        --image) IMAGE_ARG="${2:?--image needs a path}"; FORWARD+=("--image" "$2"); shift 2 ;;
        --host) HOST_OVERRIDE="${2:?--host needs a host}"; shift 2 ;;
        --rehearse) exec bash "$(dirname "$0")/rehearse.sh" ;;   # M6: static gates only, writes nothing
        --container) CONTAINER_TAG="${2:?--container needs a tag}"; FORWARD+=("--container" "$2"); shift 2 ;;
        --jobs) JOBS="${2:?--jobs needs N}"; FORWARD+=("--jobs" "$2"); shift 2 ;;
        --keep-work) KEEP_WORK=1; FORWARD+=("--keep-work"); shift ;;
        --clean) CLEAN=1; FORWARD+=("--clean"); shift ;;
        --dry-run) DRY_RUN=1; shift ;;
        --preflight-only) PREFLIGHT_ONLY=1; FORWARD+=("--preflight-only"); shift ;;
        --layers-check-only) LAYERS_CHECK_ONLY="${2:?--layers-check-only needs a dir or layer path}"; shift 2 ;;
        --offline) OFFLINE=1; FORWARD+=("--offline"); shift ;;
        --no-container) USE_CONTAINER=0; FORWARD+=("--no-container"); shift ;;
        --no-archive) FORWARD+=("--no-archive"); shift ;;
        --keep-going) FORWARD+=("--keep-going"); shift ;;
        --kernel-from-manifests) KERNEL_FROM_MANIFESTS=1; shift ;;
        -h|--help) usage 0 ;;
        --) shift; break ;;
        *) echo "build-image.sh: unknown argument: $1" >&2; usage 2 ;;
    esac
done

# ---------------------------------------------------------------------------
# validation (actionable, before any host work)
# ---------------------------------------------------------------------------
die2() { echo "build-image.sh: $*" >&2; exit 2; }
case "$ARCH" in
    amd64|arm64|both) ;;
    "") die2 "--arch amd64|arm64|both is required" ;;
    *)  die2 "bad --arch '$ARCH' (expected amd64|arm64|both)" ;;
esac

# ---------------------------------------------------------------------------
# --layers-check-only DIR : run the per-layer post-checks (build/check-layers.sh)
# against EXISTING layers (a dir of *.squashfs, or a single layer), then exit.
# DESIGN RULE 2026-10-10: this is how the checks are proven on the r202
# layers without rebuilding anything.
# ---------------------------------------------------------------------------
if [ -n "$LAYERS_CHECK_ONLY" ]; then
    [ "$ARCH" = both ] && die2 "--layers-check-only needs a single --arch (amd64|arm64)"
    _lc_targets=()
    if [ -d "$LAYERS_CHECK_ONLY" ]; then
        while IFS= read -r _f; do _lc_targets+=("$_f"); done \
            < <(find "$LAYERS_CHECK_ONLY" -maxdepth 1 -name '*.squashfs' | sort)
        [ "${#_lc_targets[@]}" -gt 0 ] || die2 "no *.squashfs found in $LAYERS_CHECK_ONLY"
    elif [ -e "$LAYERS_CHECK_ONLY" ]; then
        _lc_targets=("$LAYERS_CHECK_ONLY")
    else
        die2 "path not found: $LAYERS_CHECK_ONLY"
    fi
    _lc_rc=0
    for _l in "${_lc_targets[@]}"; do
        bash "$ROOT/build/check-layers.sh" "$_l" --arch "$ARCH" \
            --stage layers-check-only \
            ${RUN_DIR:+--run-dir "$RUN_DIR"} || _lc_rc=1
    done
    echo "[layers-check-only] arch=$ARCH targets=${#_lc_targets[@]} rc=$_lc_rc"
    exit "$_lc_rc"
fi

: "${SCOPE:=full}"
NCZ_VARIANT="${NCZ_VARIANT:-desktop}"
case "$NCZ_VARIANT" in
    desktop|server) ;;
    converged)
        # A release prefix is an operator input. The two architectures publish
        # different bytes under identical layer names, including base.squashfs.
        if [ "$ARCH" = both ]; then
            NCZ_CONVERGED_BASE_URL_AMD64="$(python3 -I "$ROOT/build/converged-manifest.py" check-prefix "${NCZ_CONVERGED_BASE_URL_AMD64:-}")" || exit 2
            NCZ_CONVERGED_BASE_URL_ARM64="$(python3 -I "$ROOT/build/converged-manifest.py" check-prefix "${NCZ_CONVERGED_BASE_URL_ARM64:-}")" || exit 2
            [ "$NCZ_CONVERGED_BASE_URL_AMD64" != "$NCZ_CONVERGED_BASE_URL_ARM64" ] || die2 "use distinct published payload prefixes for amd64 and arm64"
        else
            NCZ_DESKTOP_PAYLOAD_BASE_URL="$(python3 -I "$ROOT/build/converged-manifest.py" check-prefix "${NCZ_DESKTOP_PAYLOAD_BASE_URL:-}")" || exit 2
            export NCZ_DESKTOP_PAYLOAD_BASE_URL
        fi
        export NCZ_DESKTOP_PAYLOAD=online
        NO_PUBLISH=1
        ;;
    *) die2 "NCZ_VARIANT must be desktop, server or converged, got '$NCZ_VARIANT'" ;;
esac
case "$SCOPE" in
    respin) SCOPE=respin ;;
esac
case "$SUBSTRATE" in
    "") [ "$SCOPE" = full ] && SUBSTRATE=refresh || SUBSTRATE=pinned ;;
    refresh|pinned) ;;
    *) die2 "bad --substrate '$SUBSTRATE' (expected refresh|pinned)" ;;
esac
# Singularity payload source pins: 'latest' resolves the current upstream heads
# of every singularity subproject (+ the labwc compositor wraps) and freezes them
# in the receipt; 'pinned' uses assets/singularity/upstream-pins.tsv unchanged.
case "$SOURCES" in
    "") case "$SCOPE" in
            full|rebuild-desktop) SOURCES=latest ;;
            *) SOURCES=pinned ;;
        esac ;;
    latest|pinned) ;;
    *) die2 "bad --sources '$SOURCES' (expected latest|pinned)" ;;
esac
if [ -n "$GATES" ]; then
    [ "$NO_PUBLISH" = 1 ] || die2 "--gates may only be used together with --no-publish (a build that skips a gate can never be published)"
    for g in ${GATES//,/ }; do
        case "$g" in
            kvm|provenance|sbom) ;;
            ui) die2 "'ui' is a sub-check of the kvm gate; select 'kvm' (it runs the installer-UI check)" ;;
            *) die2 "unknown gate '$g' (known: kvm,provenance,sbom)" ;;
        esac
    done
fi
if [ -n "$JOBS" ] && ! [[ "$JOBS" =~ ^[1-9][0-9]*$ ]]; then die2 "--jobs needs a positive integer"; fi
if [ "$ARCH" = both ] && [ -n "$HOST_OVERRIDE" ]; then
    die2 "--host is per-arch; with --arch both set NCZ_AMD64_HOST / NCZ_ARM64_HOST instead"
fi
if [ "$SCOPE" = components ]; then
    [ -n "$COMPONENTS" ] || die2 "--components needs a non-empty list (kernel,singularity,screensavers,wallpapers,installer-initrd,preseed,post-install,apt-policy,plugins,...)"
    for c in ${COMPONENTS//,/ }; do
        python3 -I "$LAYERPLAN_PY" components "$c" >/dev/null 2>&1 || die2 "unknown component '$c'"
    done
fi

# ---------------------------------------------------------------------------
# generic helpers
# ---------------------------------------------------------------------------
ncz_log()  { printf '[%s] %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$*"; }
ncz_info() { ncz_log "INFO  $*"; }
ncz_warn() { ncz_log "WARN  $*" >&2; }
ncz_err()  { ncz_log "ERROR $*" >&2; }

# ---------------------------------------------------------------------------
# Ownership audit (BUILD-STABILITY M10, class C6)
# ---------------------------------------------------------------------------
# T item 6, 2026-10-29: "root-owned files in the clone after the containerised
# build stages made rm/cleanup fail until sudo chown -R".  The container stages
# run their builds as root inside a podman mount of the clone, so anything they
# create under $ROOT/$RUN_DIR is owned by uid 0 and the build user can no longer
# clean up.  build/lib/priv.sh has the chown-back half (ncz_trap_chown_back);
# this is the audit half: after EVERY stage -- container or not -- the run dir
# and the clone are scanned for uid-0 files, and any finding fails the stage
# with up to 20 paths named.  A failing stage is far cheaper than a 36G run dir
# nobody can delete.
#
# The scan is bounded: -xdev keeps it on one filesystem (the clone may sit on a
# huge pool), and the mounts below are read-only views of, or build inputs for,
# the run -- root-owned by construction and owned by someone else's package.
#
# The prune names are RELATIVE TO THE ROOT BEING SCANNED and are resolved per
# root ($ROOT/.git, $RUN_DIR/.git, ...).  Two things that are easy to get wrong
# here, both caught by build/test-container-ownership-audit.sh section 6:
#   * -path matches the exact string find prints, so the paths must be built
#     from the root with no "./" or "//" segment -- "$ROOT/./.git" never
#     matches anything and silently prunes nothing;
#   * find rejects an empty \( \) group ("invalid expression"), so the prune
#     clause is only emitted when the list is non-empty.
# Pruning is a convenience (skip .git and the pre-staged substrate); the rule
# enforced is still "no uid-0 file", so a wrong prune costs time, never a
# missed finding -- which is why the scan below re-checks ownership itself.
NCZ_AUDIT_PRUNE=(.git downloads manifests assets sbom)
ncz_audit_stage_ownership() {
    local name="$1" log="$2"
    # Strip trailing slashes up front (see the prune loop below) so the overlap
    # test compares like with like.
    local r
    local -a cand=()
    for r in "$RUN_DIR" "$ROOT"; do
        [ -n "$r" ] && [ -d "$r" ] || continue
        while [ "${#r}" -gt 1 ] && [ "${r%/}" != "$r" ]; do r="${r%/}"; done
        cand+=("$r")
    done
    # Drop a root that IS another root, or sits inside it: scanning both would
    # walk the same tree twice, list every finding twice and inflate the count
    # in the message the operator reads ("2 root-owned files" for one file).
    # The default RUN_DIR is outside the clone, but --run-dir is free to point
    # it at or under the clone, so this cannot be assumed.
    local -a roots=()
    local c o dup
    for c in ${cand[@]+"${cand[@]}"}; do
        dup=0
        for o in ${roots[@]+"${roots[@]}"}; do
            [ "$c" = "$o" ] && { dup=1; break; }
            case "$c/" in "$o"/*) dup=1; break ;; esac
        done
        [ "$dup" = 1 ] || roots+=("$c")
    done
    [ "${#roots[@]}" -gt 0 ] || return 0
    # Foreign-uids knob: the shipped rule is "no uid 0 file", but a normal user
    # cannot create one, so the regression test points this at its OWN uid to
    # exercise the identical report/fail path.  Empty (the default) means only
    # uid 0 is foreign.
    local -a fuid=(-uid 0)
    local extra="${NCZ_OWNERSHIP_FOREIGN_UIDS:-}"
    if [ -n "$extra" ]; then
        # Accept both "1000 1001" and "1000,1001": the obvious way to write a
        # list of uids is commas, and `for u in "$extra"` would pass
        # "1000,1001" straight to find as one bogus -uid value, which just
        # matches nothing -- the audit would silently check one uid fewer than
        # the operator asked for.  Commas become spaces first.
        local u
        for u in ${extra//,/ }; do
            case "$u" in
                ''|*[!0-9]*) printf '[%s] WARN: ignoring non-numeric uid %q in NCZ_OWNERSHIP_FOREIGN_UIDS\n' \
                                 "$name" "$u" >&2; continue ;;
            esac
            fuid+=(-o -uid "$u")
        done
    fi
    # Paths are collected NUL-separated end to end.  A filename may legally
    # contain a newline; with -print/line-splitting such a name arrives as two
    # pieces, so the count over-reports and the chown below is aimed at paths
    # that do not exist.  -print0 + IFS= read -d '' keeps one path == one entry
    # no matter what bytes the name holds.  (Spaces alone were always fine.)
    local -a found=()
    local root p
    for root in "${roots[@]}"; do
        # Roots arrive already stripped of trailing slashes above: find -path
        # matches the exact string find prints, and find echoes the root back
        # in the form it was given, so "/x/y/" would print "/x/y//.git" and
        # every pattern below would miss.
        # Build the prune clause as its own array so an empty NCZ_AUDIT_PRUNE
        # emits NO -prune at all rather than `\( \) -prune -o` (a find syntax
        # error).  Each name is resolved against THIS root.
        local -a clause=()
        local -a prune=()
        for p in "${NCZ_AUDIT_PRUNE[@]}"; do
            [ -n "$p" ] || continue
            prune+=(-path "$root/$p" -o)
        done
        if [ "${#prune[@]}" -gt 0 ]; then
            unset 'prune[${#prune[@]}-1]'   # drop the trailing -o
            clause=(\( "${prune[@]}" \) -prune -o)
        fi
        # Cap PER ROOT, not on the combined list: a single cap would let a run
        # dir with 20+ findings push everything under the clone out of the
        # report, which is exactly the root the operator cares about for
        # cleanup.  20 each keeps the message readable and still names a
        # problem in BOTH places when both have one.
        local -a hit=()
        local f
        while IFS= read -r -d '' f; do
            hit+=("$f")
        done < <(find "$root" -xdev ${clause[@]+"${clause[@]}"} \
                     -type f \( "${fuid[@]}" \) -print0 2>/dev/null | head -z -n 20)
        # head -z (coreutils) caps on NULs; if this find/head lacks it the
        # substitution above still terminates, and the cap is re-applied here.
        [ "${#hit[@]}" -gt 20 ] && hit=("${hit[@]:0:20}")
        found+=(${hit[@]+"${hit[@]}"})
    done
    [ "${#found[@]}" -gt 0 ] || return 0
    local n="${#found[@]}"
    # Human-readable rendering of the findings, one path per line.  A path
    # containing a newline would render across lines here; that only affects
    # the message, never the count or the chown, which use the array.
    local out; out="$(printf '%s\n' "${found[@]}")"
    # Written to the stage log as well as the console: run_stage() has already
    # closed its tee by the time the audit runs, so relying on that tee would
    # leave the finding off the log the operator actually reads for a failure.
    local msg
    msg="$(printf '[%s] FAIL: %s root-owned file(s) left under the run dir or the clone\n' "$name" "$n"
           printf '  %s\n' "$out"
           printf '[%s] FAIL: chown them back (sudo chown -R %s: %s) -- normally ncz_container_run/ncz_sudo_bash hand them back on exit; a survivor means a stage bypassed the trap\n' \
               "$name" "$(id -un)" "$RUN_DIR")"
    printf '%s\n' "$msg"
    # Appended to the stage log and, if that path is unusable, to the console
    # only -- never silently dropped.  run_stage() creates $LOGS up front
    # (line ~586) so this normally just works; the fallback exists because a
    # finding that reaches no log at all is worse than a noisy one.
    if [ -n "$log" ]; then
        printf '%s\n' "$msg" >> "$log" 2>/dev/null || \
            printf '[%s] WARN: could not append the finding to %s\n' "$name" "$log" >&2
    fi
    # Chown back whatever the scan named, when this process can.  A survivor
    # usually means a stage bypassed the exit trap, so the file is handed back
    # BEFORE the stage is failed: the operator gets the finding AND a run dir
    # they can delete.  The build user cannot chown a root-owned file, so this
    # goes through the same privilege model (ncz_sudo) the container stages use;
    # when we ARE root it is a plain chown.  Failure to hand back never changes
    # the verdict -- the finding stands either way.
    local target; target="$(ncz_chown_target 2>/dev/null || true)"
    if [ -n "$target" ]; then
        # Straight from the NUL-parsed array: no re-splitting, so a path with
        # a newline or a space is chowned exactly as found.
        ncz_sudo chown "$target" "${found[@]}" >> "$log" 2>&1 || \
            printf '[%s] WARN: could not chown %d file(s) back to %s\n' "$name" "${#found[@]}" "$target" >&2
    fi
    return 1
}

# ---------------------------------------------------------------------------
# --arch both : parallel orchestration on the two hosts
# ---------------------------------------------------------------------------
# Each arch runs in its own child process (own run dir + log) so one failing
# arch cannot kill the other mid-write.  The combined exit code is non-zero if
# EITHER arch failed.  NCZ_ORCH_CMD (a template with {arch} {host} {run_dir}
# {log} {args}) overrides the transport; the default is ssh to the arch host.
run_arch_remote() {
    local arch="$1" host="$2" base_run="$3" log="$4"; shift 4
    local run_dir="$base_run/$arch"
    mkdir -p "$base_run"
    local remote_env=""
    if [ "$NCZ_VARIANT" = converged ]; then
        case "$arch" in
            amd64) export NCZ_DESKTOP_PAYLOAD_BASE_URL="$NCZ_CONVERGED_BASE_URL_AMD64" ;;
            arm64) export NCZ_DESKTOP_PAYLOAD_BASE_URL="$NCZ_CONVERGED_BASE_URL_ARM64" ;;
        esac
        printf -v remote_env 'NCZ_VARIANT=converged NCZ_DESKTOP_PAYLOAD_BASE_URL=%q ' "$NCZ_DESKTOP_PAYLOAD_BASE_URL"
    fi
    local var
    for var in NCZ_VARIANT NCZ_DESKTOP_PAYLOAD NCZ_DESKTOP_PAYLOAD_BASE_URL NCZ_SERVER_PAYLOAD NCZ_PAYLOAD_BASE_URL NCZ_EXPECT_RELEASE; do
        [ -n "${!var:-}" ] || continue
        export "$var"
        printf -v remote_env '%s%s=%q ' "$remote_env" "$var" "${!var}"
    done
    : >"$log" || return 1
    if [ -n "${NCZ_ORCH_CMD:-}" ]; then
        local cmd="$NCZ_ORCH_CMD"
        cmd="${cmd//\{arch\}/$arch}"; cmd="${cmd//\{host\}/$host}"
        cmd="${cmd//\{run_dir\}/$run_dir}"; cmd="${cmd//\{log\}/$log}"
        cmd="${cmd//\{args\}/$*}"
        ( eval "$cmd" ) >>"$log" 2>&1 || return $?
    else
        local remote_root="${NCZ_REMOTE_ROOT:-$ROOT}"
        local child="--arch $arch --run-dir '$run_dir' $*"
        ssh -o BatchMode=yes -o ConnectTimeout=10 "$host" \
            "cd '$remote_root' && ${remote_env}bash build/build-image.sh $child" >>"$log" 2>&1 || return $?
    fi
    grep -Fxq "NCZ verified $arch $NCZ_VARIANT $NCZ_EXPECT_RELEASE" "$log"
}

run_both() {
    local suffix=""
    [ "$NCZ_VARIANT" = converged ] && suffix=-converged
    local base_run="${RUN_DIR:-$HOME/Projects/ncz-build-runs/both-$(date -u +%Y%m%d)$suffix}"
    # Hosts are [user@]host ssh targets: NCZ_AMD64_HOST / NCZ_ARM64_HOST or
    # ~/.config/ncz/{amd64,arm64}-build-host (build/lib/ncz-site.sh).
    local h64 hA
    h64="$(ncz_site_value NCZ_AMD64_HOST amd64-build-host)"
    hA="$(ncz_site_value NCZ_ARM64_HOST arm64-build-host)"
    if [ -z "$h64" ] || [ -z "$hA" ]; then
        ncz_err "--arch both needs the two build hosts: set NCZ_AMD64_HOST and NCZ_ARM64_HOST ([user@]host) or ~/.config/ncz/amd64-build-host and arm64-build-host"
        return 2
    fi
    mkdir -p "$base_run"
    ncz_info "both-arch build: amd64@$h64  arm64@$hA  run=$base_run"
    local p64 pA rc64 rcA commit pin
    ncz_repro_init "$ROOT" || return 4
    commit=$(git -C "$ROOT" rev-parse HEAD) || return 4
    pin=$(ncz_pin_digest) || return 4
    export NCZ_EXPECT_RELEASE="$commit/$pin"
    run_arch_remote amd64 "$h64" "$base_run" "$base_run/amd64.log" "$@" & p64=$!
    run_arch_remote arm64 "$hA" "$base_run" "$base_run/arm64.log" "$@" & pA=$!
    wait "$p64"; rc64=$?
    wait "$pA"; rcA=$?
    {
        echo "== both-arch build summary =="
        echo "  amd64@$h64 : rc=$rc64  log=$base_run/amd64.log"
        echo "  arm64@$hA : rc=$rcA  log=$base_run/arm64.log"
        if [ "$rc64" = 0 ] && [ "$rcA" = 0 ]; then echo "  RESULT: BOTH PASS"; else echo "  RESULT: FAIL (amd64=$rc64 arm64=$rcA)"; fi
    } | tee "$base_run/SUMMARY.txt" || return 1
    [ "$rc64" = 0 ] && [ "$rcA" = 0 ] && return 0
    return 1
}

if [ "$ARCH" = both ]; then
    if [ "$DRY_RUN" = 1 ]; then
        echo "NCZ-OS image build plan (both arches, parallel)"
        _h="$(ncz_site_value NCZ_AMD64_HOST amd64-build-host)"; echo "  amd64 host  ${_h:-<unset: NCZ_AMD64_HOST>}"
        _h="$(ncz_site_value NCZ_ARM64_HOST arm64-build-host)"; echo "  arm64 host  ${_h:-<unset: NCZ_ARM64_HOST>}"
        echo "  scope       $SCOPE${COMPONENTS:+ ($COMPONENTS)}"
        echo "  substrate   $SUBSTRATE"
        echo "  gates       ${GATES:-kvm,provenance}"
        echo "  publish     $([ "$NO_PUBLISH" = 1 ] && echo no || echo 'yes (only if gates PASS)')"
        echo "  (each arch prints its own per-stage plan on its host)"
        exit 0
    fi
    run_both "${FORWARD[@]}"; exit $?
fi

# ---------------------------------------------------------------------------
# Kernel staging resolution (handles per-host mount spellings)
# ---------------------------------------------------------------------------
# assets/kernel/mainline is a build-local link (untracked) to the staged Sky1
# kernel release named in assets/kernel/mainline.release, generated by
# build/link-kernel-mainline.sh under this host's kernel-staging pool
# (NCZ_YOCTO_SHARED_DIR/kernel-staging).  A link left by an older tree that
# uses another host's mount spelling is still resolved through the pool
# alternate (the bind mount in preflight).
#
# ncz_kernel_staging_dir prints the pool root that assets/kernel/mainline points
# into (empty when the link is absent).  It is used by ncz_container_run (the
# container bind of that root) and by the preflight visibility check; the
# KERNEL-LINES two-line resolution below no longer reads assets/kernel/mainline
# for version data, but the pool root is still needed for the bind mount and
# for the arm64 offline-mirror path.
ncz_kernel_staging_dir() {
    local target
    target="$(readlink "$ROOT/assets/kernel/mainline" 2>/dev/null || true)"
    [ -n "$target" ] && dirname "$target"
}

# ---------------------------------------------------------------------------
# Stages
# ---------------------------------------------------------------------------
STAGES=(preflight refresh-substrate stage-inputs provenance-predict \
        refresh-sources offline-mirror \
        provenance-inputs static-gates layers image provenance-gate secret-scan sbom-gate \
        kvm-gate receipt archive)
stage_index() {
    local want="$1" i=0 s
    for s in "${STAGES[@]}"; do [ "$s" = "$want" ] && { echo "$i"; return 0; }; i=$((i+1)); done
    return 1
}

# ---------------------------------------------------------------------------
# Paths / pins
# ---------------------------------------------------------------------------
DOWNLOADS="$ROOT/downloads"
BUILD="$ROOT/build"
UPSTREAM_ISO="debian-testing-${ARCH}-netinst.iso"

ncz_repro_init "$ROOT" || exit 4
ncz_repro_env || exit 4
export NCZ_REPRO_ARCH="$ARCH"

GIT_SHA="$(git -C "$ROOT" rev-parse --short HEAD 2>/dev/null || true)"
GIT_FULL="$(git -C "$ROOT" rev-parse HEAD 2>/dev/null || true)"
if [ -z "$GIT_SHA" ]; then
    echo "build-image.sh: cannot read the git HEAD SHA (dubious ownership? detached?)" >&2
    exit 4
fi
PIN_DIGEST="$(ncz_pin_digest)" || exit 4
if [ -n "${NCZ_EXPECT_RELEASE:-}" ] && [ "$GIT_FULL/$PIN_DIGEST" != "$NCZ_EXPECT_RELEASE" ]; then
    ncz_err "checkout or base pin differs from the two-host release"
    exit 4
fi
SUBSTRATE_SHA="$(make -C "$ROOT" --no-print-directory -s print-substrate-sha ARCH="$ARCH" | tr -d '[:space:]')"
if [ -z "$SUBSTRATE_SHA" ]; then
    echo "build-image.sh: no substrate pin for $ARCH (make print-substrate-sha empty)" >&2
    exit 4
fi
BUILD_DATE="$(date -u +%Y%m%d)"
run_suffix=""
[ "$NCZ_VARIANT" = converged ] && run_suffix="-converged"
: "${RUN_DIR:=$HOME/Projects/ncz-build-runs/${ARCH}-${BUILD_DATE}-${GIT_SHA}${run_suffix}}"
RUN_DIR="$(cd "$RUN_DIR" 2>/dev/null && pwd || { mkdir -p "$RUN_DIR" && cd "$RUN_DIR" && pwd; })"
# Hand privileged output back to the invoking user.  ncz_container_run() and
# ncz_sudo_bash() both install an EXIT trap from these; the trap fires at the end
# of each stage's subshell, which is what the per-stage ownership check reads.
export NCZ_CHOWN_BACK="${NCZ_CHOWN_BACK:-$(id -u):$(id -g)}"
export NCZ_CHOWN_BACK_PATHS="$ROOT:$RUN_DIR"
# One-kernel policy (docs/ONE-KERNEL.md): the same default the Makefile sets
# (NCZ_ONE_KERNEL ?= 1), so both entrypoints write the same /cdrom pool.  The
# provenance input gate's substrate exemption (release.conf
# NCZ_ONE_KERNEL_SUBSTRATE_UDEBS=exempt) is sound only because the writer
# removes those udebs; the finished-image gate re-checks the medium without it.
NCZ_ONE_KERNEL="${NCZ_ONE_KERNEL:-1}"; export NCZ_ONE_KERNEL
LOGS="$RUN_DIR/logs"
mkdir -p "$LOGS" "$RUN_DIR/tmp"
# Magnetar payload (base.squashfs + the asset bundle) the server medium pins:
# kept in the run dir for the secret scan, provenance and the KVM gate's
# local payload server; never uploaded by this script.
MAGNETAR_DIR="$RUN_DIR/payload"
# All scratch lives on the run dir's disk, never a tmpfs (policy).
export TMPDIR="$RUN_DIR/tmp"

# Host-level build lock (design rule 2026-10-10: layers-preflight checks
# "no other build holding the lock").  One build per build-runs dir; a stale lock
# (dead pid) is reclaimed; a live holder aborts this run before any work.
# NCZ_BUILD_LOCK is honored as-is: build/test-build-image.sh points it at a
# lock inside the test's scratch dir so two test runs never contend on the
# real build-runs lock (and a stale lock in the tree cannot abort a test).
NCZ_BUILD_LOCK="${NCZ_BUILD_LOCK:-$(dirname "$RUN_DIR")/.ncz-build.lock}"
export NCZ_BUILD_LOCK NCZ_BUILD_LOCK_OWNER="$$"
if [ "$DRY_RUN" != 1 ]; then
    # The checkout contains shared staging paths even with separate run roots.
    # NFS exclusive locks need a writable descriptor. Leave this inode in
    # place across builds so every contender locks the same file.
    exec {checkout_lock}<>"$ROOT/.ncz-checkout.lock" || exit 3
    flock -n "$checkout_lock" || { ncz_err "checkout is busy"; exit 3; }
    # Atomic acquisition via noclobber (O_EXCL): the redirect fails if the file
    # already exists, so two concurrent builds cannot both win (code review
    # 2026-10-10: the previous check-then-write was racy).
    _ncz_lock_acquire() { ( set -o noclobber; printf '%s\n' "$$" > "$NCZ_BUILD_LOCK" ) 2>/dev/null; }
    if ! _ncz_lock_acquire; then
        _lock_holder="$(tr -dc '0-9' <"$NCZ_BUILD_LOCK" 2>/dev/null | head -c 12)"
        if [ -n "$_lock_holder" ] && [ "$_lock_holder" != "$$" ] && kill -0 "$_lock_holder" 2>/dev/null; then
            echo "build-image.sh: another build (pid $_lock_holder) holds $NCZ_BUILD_LOCK" >&2
            echo "build-image.sh: refusing to run two builds on one host (layers/image/kvm all contend)" >&2
            exit 3
        fi
        # Stale (dead holder): drop it and retry atomically.
        rm -f "$NCZ_BUILD_LOCK" 2>/dev/null || true
        if ! _ncz_lock_acquire; then
            echo "build-image.sh: lost the race for $NCZ_BUILD_LOCK (another build started)" >&2
            exit 3
        fi
    fi
    # Remove only the host PID file. Unlock the checkout even if a helper outlives us.
    trap 'rm -f "$NCZ_BUILD_LOCK" 2>/dev/null || true; flock -u "$checkout_lock"' EXIT
fi

# Build-container lifecycle (2026-12-21 orphan incident: a dead build left a
# random-named imagebuild container burning a core for days). NCZ_BUILD_PID is
# the owner recorded on every container label (subshell stage bodies inherit
# it); the state file lets the MAIN shell stop the live container when the
# signal hits it instead of the stage subshell. The reaper runs after the
# lock is held (a concurrent build under a DIFFERENT lock file is still
# protected by the reaper's live-owner check: it only stops containers whose
# owner pid is gone or whose run dir is gone).
if [ "$DRY_RUN" != 1 ]; then
    export NCZ_BUILD_PID="$$"
    export NCZ_CONTAINER_STATE_FILE="$RUN_DIR/.ncz-active-container"
    ncz_container_arm_main_cleanup
    ncz_container_reap_stale ncz_sudo podman
fi

RUN_PIN="$RUN_DIR/run.pin"
# NCZ_KL_STRICT is inherited from the caller and exported so that
# build/stage-amd64-kernel.sh (run in stage-inputs) sees the same mode; the
# build-image default is 0, so an unset NCZ_KL_STRICT never tightens a child
# script that was invoked with its own stricter default.
NCZ_KL_STRICT="${NCZ_KL_STRICT:-0}"; export NCZ_KL_STRICT
if [ "$NCZ_KL_STRICT" = 1 ]; then ncz_kl_validate --strict || exit 4; else ncz_kl_validate || exit 4; fi
if [ "$KERNEL_FROM_MANIFESTS" = 1 ]; then echo "build-image.sh: kernel source is the committed KERNEL-LINES contract"; fi
# KERNEL-LINES is the single source of both kernel lines. build-image.sh runs
# under `set -uo pipefail` (no -e), so every ncz_kl_* assignment must check its
# return code explicitly: a lookup failure must abort with exit 4, never
# proceed with an empty NCZ_KVER_*.
NCZ_KVER_STABLE="$(ncz_kl_kver stable "$ARCH")" || { echo "build-image.sh: KERNEL-LINES: ncz_kl_kver stable $ARCH failed" >&2; exit 4; }
NCZ_KVER_NEXT="$(ncz_kl_kver next "$ARCH")" || { echo "build-image.sh: KERNEL-LINES: ncz_kl_kver next $ARCH failed" >&2; exit 4; }
kernel_profile="$NCZ_VARIANT"
[ "$kernel_profile" = converged ] && kernel_profile=desktop
NCZ_KVER_DEFAULT="$(ncz_kl_default_kver "$kernel_profile" "$ARCH")" || { echo "build-image.sh: KERNEL-LINES: ncz_kl_default_kver $kernel_profile $ARCH failed" >&2; exit 4; }
NCZ_KVER_INSTALLER="$(ncz_kl_installer_kver "$ARCH")" || { echo "build-image.sh: KERNEL-LINES: ncz_kl_installer_kver $ARCH failed" >&2; exit 4; }
NCZ_KVER_RECOVERY="$(ncz_kl_recovery_kver "$ARCH")" || { echo "build-image.sh: KERNEL-LINES: ncz_kl_recovery_kver $ARCH failed" >&2; exit 4; }
for _k in "$NCZ_KVER_STABLE" "$NCZ_KVER_NEXT" "$NCZ_KVER_DEFAULT" "$NCZ_KVER_INSTALLER" "$NCZ_KVER_RECOVERY"; do
    [ -n "$_k" ] || { echo "build-image.sh: KERNEL-LINES resolved an empty KVER (stable='$NCZ_KVER_STABLE' next='$NCZ_KVER_NEXT' default='$NCZ_KVER_DEFAULT' installer='$NCZ_KVER_INSTALLER' recovery='$NCZ_KVER_RECOVERY')" >&2; exit 4; }
done
export NCZ_KVER_STABLE NCZ_KVER_NEXT NCZ_KVER_DEFAULT NCZ_KVER_INSTALLER NCZ_KVER_RECOVERY
KVER="$NCZ_KVER_DEFAULT"
echo "build-image.sh: kernels stable=$NCZ_KVER_STABLE next=$NCZ_KVER_NEXT default=$NCZ_KVER_DEFAULT installer=$NCZ_KVER_INSTALLER recovery=$NCZ_KVER_RECOVERY"
ncz_pin_arch_file "$RUN_PIN.new" "$ARCH" "$SUBSTRATE_SHA" "" "$KVER" "" || exit 4
if [ -e "$RUN_PIN" ]; then
    if ! cmp -s "$RUN_PIN" "$RUN_PIN.new"; then
        rm -f "$RUN_PIN.new"
        ncz_err "run pin mismatch in $RUN_PIN, select a fresh --run-dir"
        exit 4
    fi
    rm -f "$RUN_PIN.new"
else
    mv "$RUN_PIN.new" "$RUN_PIN" || exit 4
fi
run_evidence() {
    python3 -I "$ROOT/build/run-evidence.py" "$1" "$RUN_DIR" "${@:2}"
}
# arm64 only: generate the build-local assets/kernel/mainline link before
# anything reads it (the amd64 two-line contract lives in KERNEL-LINES and is
# staged by build/stage-amd64-kernel.sh; arm64 keeps its single-kernel Sky1
# offline-mirror path until P3b). MAINLINE_LINK_RC is still consumed by the
# preflight visibility check below.
MAINLINE_LINK_MSG=""; MAINLINE_LINK_RC=0
if [ "$ARCH" = arm64 ]; then
    # both line links (stable + mainline), each verified against the KERNEL-LINES pin: a fresh clone has neither
    MAINLINE_LINK_MSG="$(bash "$ROOT/build/link-sky1-kernels.sh" --root "$ROOT" 2>&1)"; MAINLINE_LINK_RC=$?
else
    MAINLINE_LINK_MSG="not used: amd64 stages both lines via build/stage-amd64-kernel.sh (KERNEL-LINES)"
fi

export SOURCE_DATE_EPOCH
export NCZ_IMAGEBUILD_TAG="${CONTAINER_TAG:-${NCZ_IMAGEBUILD_TAG:-localhost/ncz-imagebuild:trixie}}"
export NCZ_TARGET_ARCH="$ARCH"

# ---------------------------------------------------------------------------
# Layer plan (fingerprints + reuse/rebuild decisions)
# ---------------------------------------------------------------------------
LAYERS_DIR="${NCZ_LAYERS_DIR:-$ROOT/assets/squashfs}"
plan_json() {
    local comps="${COMPONENTS:-}"
    python3 -I "$LAYERPLAN_PY" plan --arch "$ARCH" --mode "$SCOPE" \
        --components "$comps" --layers-dir "$LAYERS_DIR" \
        --root "$ROOT" --pin "$NCZ_PIN_FILE"
}
PLAN_JSON="$(plan_json)" || { echo "build-image.sh: layer plan failed" >&2; exit 4; }
plan_get() { printf '%s' "$PLAN_JSON" | python3 -c "import json,sys; d=json.load(sys.stdin); print(d$1)"; }
LAYER_DECISION() { plan_get "['layers']['$1']"; }
LAYER_FP() { plan_get "['fingerprints']['$1']"; }
# env contract with build-squashfs-layers.sh: "base=rebuild,desktop=reuse,..."
NCZ_LAYER_PLAN="mirror=$(LAYER_DECISION mirror),base=$(LAYER_DECISION base),desktop=$(LAYER_DECISION desktop),hotfix=$(LAYER_DECISION hotfix)"
export NCZ_LAYER_PLAN
export NCZ_LAYERS_DIR="$LAYERS_DIR"
export NCZ_JOBS="${JOBS:-}"

# ---------------------------------------------------------------------------
# Logging
# ---------------------------------------------------------------------------
STAGE_TIMES="$RUN_DIR/stages.tsv"
: > "$STAGE_TIMES"

# ---------------------------------------------------------------------------
# Container helper
# ---------------------------------------------------------------------------
# NG-NC-03: the host /dev must not leak into package-installing container
# stages.  Package postinsts run systemd-tmpfiles `z /dev/kvm ...` with the
# CONTAINER's group table (container kvm gid 994 vs host 992), re-owning the
# HOST's /dev/kvm (root:crontab / root:systemd-resolve) and breaking the next
# preflight.  Only stages that need real devices (kvm-gate, anything running
# qemu or loop devices -- the image stage loop-mounts via losetup in
# build/iso/write-usb-image.py) get the host /dev bind; package/layer stages
# (offline-mirror) use the runtime's private /dev.
# BEGIN_NCZ_CONTAINER_MOUNTS
# ncz_container_dev_bind_for_stage prints the host /dev source path ("/dev")
# ONLY for stages that need real devices; it prints nothing otherwise, so an
# unknown or future stage defaults to the safe side (private /dev).
# ncz_container_mounts_for_stage prints the full container bind list, one
# "src:dst" pair per line, for a stage name -- no container is started, so
# build/test-build-image-dev-bind.sh calls it directly and asserts the set.
ncz_container_dev_bind_for_stage() {
    case "${1:-}" in
        kvm-gate|image) printf '/dev' ;;
    esac
    return 0
}
ncz_container_mounts_for_stage() {
    local stage="${1:-}" dev
    printf '%s\n' "$ROOT:/work/cix-installer"
    # Command substitution strips trailing newlines, but strip ALL whitespace
    # anyway so a future edit of the gate above can never smuggle a newline
    # into a `-v src:dst` pair (podman would reject the mount).
    dev="$(ncz_container_dev_bind_for_stage "$stage")"
    dev="${dev//[[:space:]]/}"
    [ -n "$dev" ] && printf '%s\n' "$dev:/dev"
    return 0
}
# END_NCZ_CONTAINER_MOUNTS
# Run a make target (or shell line) inside the pinned ncz-imagebuild container.
# Rootful podman; the substrate is pre-staged into downloads/ so the container
# does not need the host SUBSTRATE_CACHE_DIRS (r202 workaround #4).
ncz_container_run() {
    # M11: this helper used to `tee -a "$log"` as well, and run_stage pipes the stage's
    # stdout through the same log - so every line of a container-run command appeared
    # twice and log line numbers meant nothing. The only caller-side job here is to run
    # the command; run_stage is the single writer of the stage log.
    local line="$1"
    if [ "$USE_CONTAINER" != "1" ]; then
        # No container on this path; drop any stale tracking (e.g. a stage
        # that failed before untracking -- the build aborts anyway, but a
        # stale state file must never name a container for the main shell).
        ncz_container_untrack
        ( cd "$ROOT" && for kv in "${NCZ_CRUN_HOSTENV[@]}"; do export "${kv?}"; done
          bash -lc "$line" ) 2>&1
        return "${PIPESTATUS[0]}"
    fi
    # M10: the container's make targets run as root inside a bind mount of the
    # clone, so everything they create under it is uid 0 on the host.  Hand the
    # clone (and the run dir the build writes into) back to the invoking user on
    # EVERY exit path.  NCZ_CHOWN_BACK is exported into the container too, so
    # the in-container helpers see the same target.  Cleanup only: a gate
    # verdict is never altered (lib/priv.sh's trap restores $?).
    local invoker; invoker="$(id -u):$(id -g)"
    # NCZ_CHOWN_BACK must be EXPORTED, not just local: ncz_trap_chown_back()
    # takes directories, derives the target itself from NCZ_CHOWN_BACK (see
    # lib/priv.sh ncz_chown_back) and runs from an EXIT trap in THIS shell, so
    # a local would not be in scope there.  The container additionally gets the
    # value explicitly via -e below; that is the same value, read from the
    # variable this line sets, so the two cannot disagree.
    export NCZ_CHOWN_BACK="${NCZ_CHOWN_BACK:-$invoker}"
    ncz_trap_chown_back "$ROOT" "$RUN_DIR"
    # Deterministic name + ownership labels + parent-side trap (2026-12-21:
    # random-named containers outlived their builds for days). Tracked AFTER
    # the chown-back install so the EXIT chain order is fixed: container
    # cleanup first, then the chown. NCZ_CRUN_STAGE names the stage (callers
    # set it); an empty name gets the generic ceiling, same as the /dev gate.
    local stage="${NCZ_CRUN_STAGE:-run}"
    local cname; cname="$(ncz_container_name "$ARCH" "$stage")"
    local -a clabels=()
    ncz_container_label_args clabels "$ARCH" "$stage" "$RUN_DIR"
    ncz_container_preclean ncz_sudo podman -- "$cname" || {
        local preclean_rc=$?
        ncz_container_untrack
        return "$preclean_rc"
    }
    # Publish the name before running Podman so parent cleanup covers startup.
    ncz_container_track ncz_sudo podman -- "$cname"
    local -a tprefix=()
    ncz_container_timeout_prefix tprefix "$(ncz_container_stage_timeout "$stage")"
    local ks; ks="$(ncz_kernel_staging_dir || true)"
    # NG-NC-03: the bind set comes from the single builder above.  The stage
    # name arrives in NCZ_CRUN_STAGE (callers set it); an empty name gets the
    # safe default (private /dev).  Extra -v pairs are appended below.
    local pair
    local -a mounts=()
    while IFS= read -r pair; do
        [ -n "$pair" ] && mounts+=(-v "$pair")
    done < <(ncz_container_mounts_for_stage "${NCZ_CRUN_STAGE:-}")
    [ -n "$ks" ] && [ -d "$(dirname "$ks")" ] && mounts+=(-v "$(dirname "$ks")":"$(dirname "$ks")")
    local ysd; ysd="$(ncz_site_value NCZ_YOCTO_SHARED_DIR yocto-shared-dir)"
    [ -n "$ysd" ] && [ -d "$ysd" ] && mounts+=(-v "$ysd":"$ysd")
    # Extra env/mounts for ONE call (the server image stage); empty otherwise,
    # so every other container run is unchanged.
    [ "${#NCZ_CRUN_MOUNTS[@]}" -gt 0 ] && mounts+=("${NCZ_CRUN_MOUNTS[@]}")
    local -a renv=(
        -e NCZ_TARGET_ARCH="$ARCH" -e HOME=/root
        -e SOURCE_DATE_EPOCH="$SOURCE_DATE_EPOCH" -e LC_ALL=C -e LANG=C -e TZ=UTC
        -e NCZ_OFFLINE="${NCZ_OFFLINE:-0}"
        -e NCZ_REPRO_ARCH="$ARCH"
        -e NCZ_PIN_FILE=/work/cix-installer/manifests/base.pin
        # 2026-10-28: a release build freezes its substrate, so the pinned
        # substrate legitimately ages past the default 8-day window while both
        # arches are still being rebuilt on the SAME snapshot. The freshness
        # gate must still run (and still fail on a drifted release.conf), so the
        # limit is forwarded rather than disabled: the caller raises it
        # deliberately for the frozen pin.
        -e NCZ_SUBSTRATE_MAX_AGE_DAYS="${NCZ_SUBSTRATE_MAX_AGE_DAYS:-8}"
        # 2026-10-29: how a server medium obtains its payload. 'medium' makes it
        # self-contained (no URLs). Without this forward the writer inside the
        # container never sees the caller's choice, falls back to 'online' and
        # pins the gate alias -- which the no-LAN-URL rule then refuses, so the
        # build fails with FATAL instead of shipping a medium that installs
        # nowhere (exactly the amd64 test host failure this rule exists to prevent).
        -e NCZ_SERVER_PAYLOAD="${NCZ_SERVER_PAYLOAD:-online}"
        # How a DESKTOP medium obtains its root layers. 'medium' (the default)
        # is byte-identical to every self-contained desktop build before this
        # line existed; 'online' pins the published layers in
        # ncz-fetch-payload.manifest instead. Without this forward the writer
        # inside the container never sees the caller's choice and silently
        # falls back to the default mode.
        -e NCZ_DESKTOP_PAYLOAD="${NCZ_DESKTOP_PAYLOAD:-medium}"
        -e NCZ_DESKTOP_PAYLOAD_BASE_URL="${NCZ_DESKTOP_PAYLOAD_BASE_URL:-}"
        -e NCZ_BASE_URL="${NCZ_BASE_URL:-}"
        -e NCZ_DESKTOP_URL="${NCZ_DESKTOP_URL:-}"
        -e NCZ_DESKTOP_MANIFEST_URL="${NCZ_DESKTOP_MANIFEST_URL:-}"
        -e NCZ_DESKTOP_HOTFIX_URL="${NCZ_DESKTOP_HOTFIX_URL:-}"
        -e NCZ_DESKTOP_HOTFIX_MANIFEST_URL="${NCZ_DESKTOP_HOTFIX_MANIFEST_URL:-}"
        # M10: the in-container helpers chown their own output back to this uid,
        # which is the invoking (host) user -- not uid 0 inside the container.
        -e NCZ_CHOWN_BACK="${NCZ_CHOWN_BACK:-}"
    )
    local kv
    while IFS= read -r kv; do renv+=(-e "$kv"); done < <(ncz_repro_env_assignments "$ARCH")
    [ "${#NCZ_CRUN_ENV[@]}" -gt 0 ] && renv+=("${NCZ_CRUN_ENV[@]}")
    # The privilege wrapper runs timeout and its Podman child as the same user.
    # Stop the container after the CLI returns, including on a timeout.
    local rc=0
    ncz_sudo "${tprefix[@]}" podman run --rm --name "$cname" "${clabels[@]}" \
        --privileged --net=host "${mounts[@]}" \
        -w /work/cix-installer "${renv[@]}" \
        "$NCZ_IMAGEBUILD_TAG" \
        bash -lc "git config --global --add safe.directory '*'; $line" 2>&1 || rc=$?
    ncz_container_stop_tracked
    if [ "$rc" = 124 ] && [ "${#tprefix[@]}" -gt 0 ]; then
        printf '[%s] ERROR: container run exited 124 with a %ss ceiling (NCZ_CRUN_TIMEOUT)\n' \
            "$stage" "${tprefix[-1]}" >&2
    fi
    return "$rc"
}

# ---------------------------------------------------------------------------
# Stage runner
# ---------------------------------------------------------------------------
RUN_FROM="$(stage_index "${RESUME_FROM:-preflight}")" || {
    echo "build-image.sh: unknown --resume-from stage '${RESUME_FROM}'" >&2; exit 2
}
# The mandatory static gate suites must run on EVERY run that can still reach
# the layers stage, even one resumed at or after the stage itself: a resume
# re-runs static-gates first so the tree cannot advance to layer/image work
# with a broken CUDA or greeter fallback path.  (secret-scan is the only other
# always-run stage and it sits AFTER the image, so --resume-from can never
# skip it on a run that still assembles an image.)

# SKIP / RUN / RE-RUN: a stage before the resume point is skipped, the
# mandatory static-gates stage is re-run when the resume point is at or after
# it, and every other stage runs.
stage_skip_state() {
    local idx; idx="$(stage_index "$1")"
    # static-gates re-runs when the resume point is at or AFTER it, i.e.
    # resume index >= static-gates index.  idx is the stage's own index.
    if [ "$1" = static-gates ] && [ "$RUN_FROM" -ge "$idx" ]; then
        echo "rerun"
    elif [ "$idx" -lt "$RUN_FROM" ]; then
        echo "skip"
    else
        echo "run"
    fi
}

should_skip() { [ "$(stage_skip_state "$1")" = skip ]; }

run_stage() {
    local name="$1" fn="$2"
    local idx; idx="$(stage_index "$name")"
    local log; log="$(printf '%s/%02d-%s.log' "$LOGS" "$idx" "$name")"
    case "$(stage_skip_state "$name")" in
        skip)
            ncz_log "SKIP  [$name] (before --resume-from ${RESUME_FROM})"
            # A skipped stage never runs, so it leaves NO row in stages.tsv:
            # "no <stage> row" is the assertion a test makes when it proves
            # the build aborted before <stage> (see build/test-build-image.sh
            # sections 2c/2c3 -- a stage that merely returned early still
            # left its row and would mask a bypass).
            return 0 ;;
        rerun)
            ncz_log "RERUN [$name] (mandatory suite re-run before --resume-from ${RESUME_FROM})" ;;
    esac
    local evidence=""
    case "$name" in
        image)
            rm -f "$RUN_DIR"/{provenance,secret-scan,sbom-gate,kvm-gate}.result || return 1
            evidence=seal ;;
        provenance-gate|secret-scan|sbom-gate|kvm-gate)
            evidence=${name%provenance-gate}
            [ -n "$evidence" ] || evidence=provenance
            rm -f "$RUN_DIR/$evidence.result" || return 1 ;;
    esac
    local t0; t0="$(date -u +%s)"
    # A stage log is a RESULT, not a history.  The stage body is piped through
    # `tee -a`, so a re-run in the same --run-dir used to append to the previous
    # attempt: reading that file gives a mixture of two runs, and in cycle 489 it
    # produced a wrong conclusion before a fresh run dir settled it.  Truncate at
    # stage start so the file always describes THIS attempt; the run-level log the
    # caller redirects keeps the narration, and stages.tsv keeps every attempt's
    # verdict.
    : > "$log" || return 1
    ncz_log "BEGIN [$name] log=$log"
    local rc=0 log_rc=0
    if [ -n "${NCZ_TEST_STAGE_CMD:-}" ]; then
        # Test-only hook (build/test-build-image.sh): run a fake stage command so
        # the stage ORDER and the abort-on-failure behaviour can be asserted
        # without a real build.  ${stage} expands to the stage name.
        local line="${NCZ_TEST_STAGE_CMD//\{stage\}/$name}"
        ( set -o pipefail; eval "$line" ) 2>&1 | tee -a "$log"; rc="${PIPESTATUS[0]}" log_rc="${PIPESTATUS[1]}"
    else
        # Test-only hook (build/test-build-image.sh): record a named stage
        # without executing its body -- used by the passing-suites run in
        # section 2c3, where the REAL stage_static_gates must run (with the
        # NCZ_TEST_SUITES_DIR stubs) but nothing at or past the layers stage
        # should.  NCZ_TEST_STAGE_SKIP is a comma-separated allowlist; a
        # stage body is skipped only when it is named AND the stage comes
        # AFTER static-gates, so this hook can never disable the mandatory
        # suite stage (or any stage before it).  Unlike NCZ_TEST_STAGE_CMD
        # the skipped stage still records a normal PASS row, so "the build
        # reached layers" stays an honest assertion about stage order.
        if [ -n "${NCZ_TEST_STAGE_SKIP:-}" ] && [[ ",${NCZ_TEST_STAGE_SKIP}," = *",${name},"* ]]; then
            case "$name" in
                layers|image|secret-scan|provenance-gate|sbom-gate|kvm-gate|receipt|archive)
                    echo "[$name] test skip (NCZ_TEST_STAGE_SKIP) -- body not executed" | tee -a "$log"
                    rc=$? ;;
                *) ( set -o pipefail; "$fn" "$log" ) 2>&1 | tee -a "$log"; rc="${PIPESTATUS[0]}" log_rc="${PIPESTATUS[1]}" ;;
            esac
        else
            ( set -o pipefail; "$fn" "$log" ) 2>&1 | tee -a "$log"; rc="${PIPESTATUS[0]}" log_rc="${PIPESTATUS[1]}"
        fi
    fi
    if [ "$rc" = 0 ]; then rc=$log_rc; fi
    if [ "$rc" = 0 ] && [ -n "$evidence" ] && [ -z "${NCZ_TEST_STAGE_CMD:-}${NCZ_TEST_STAGE_SKIP:-}" ]; then
        run_evidence "$evidence" || rc=1
    fi
    # M10: every stage that RAN -- container or not -- is audited for uid-0
    # files, before its verdict is recorded.  This runs whatever the stage's own
    # rc was: the cleanup problem exists just as much when a stage fails
    # half-way through, and a failed container stage is exactly when root-owned
    # leftovers are most likely.  A finding fails an otherwise-clean stage; when
    # the stage ALREADY failed its own rc is kept, because that code is the
    # diagnostic (stages.tsv and "[name] FAILED rc=N" both report it) and
    # flattening a 7 to a 1 would point the operator at the audit instead of
    # the real fault.  The finding is still printed and logged either way.
    if ! ncz_audit_stage_ownership "$name" "$log"; then
        [ "$rc" = 0 ] && rc=1
    fi
    local t1; t1="$(date -u +%s)"
    printf '%02d\t%s\t%s\t%s\n' "$idx" "$name" \
        "$([ "$rc" = 0 ] && echo PASS || echo "FAIL:$rc")" "$((t1 - t0))" >> "$STAGE_TIMES"
    if [ "$rc" != 0 ]; then
        ncz_err "[$name] FAILED rc=$rc (log: $log)"
        return "$rc"
    fi
    ncz_log "OK    [$name] ($((t1 - t0))s)"
    return 0
}

# ---------------------------------------------------------------------------
# Stage 00 -- preflight
# ---------------------------------------------------------------------------
stage_preflight() {
    local log="$1"
    local fail=0
    say() { printf '[preflight] %s\n' "$*"; }
    bad() { printf '[preflight] FAIL: %s\n' "$*" >&2; fail=1; }

    say "arch=$ARCH host=$(hostname -s) git=$GIT_SHA sde=$SOURCE_DATE_EPOCH mode=$SCOPE"
    say "run-dir=$RUN_DIR pin-digest=$PIN_DIGEST"

    # -- host override -----------------------------------------------------
    if [ -n "$HOST_OVERRIDE" ] && [ "$HOST_OVERRIDE" != "$(hostname -s)" ] \
       && [ "$HOST_OVERRIDE" != "$(hostname)" ]; then
        bad "--host $HOST_OVERRIDE is not this host ($(hostname -s)); run build-image.sh ON the target host (or use --arch both)"
    fi

    # -- privilege model ---------------------------------------------------
    local model; model="$(ncz_priv_model || true)"
    case "$model" in
        root|sudo-nopasswd) say "privilege: $model" ;;
        sudo-stdin) say "privilege: sudo-stdin (from $NCZ_SUDO_PASS_FILE, stdin only)" ;;
        *) bad "no usable privilege model (need root or sudo; see build/lib/priv.sh)" ;;
    esac
    printf '%s\n' "$model" > "$RUN_DIR/priv.model"

    # -- scratch must not be on tmpfs --------------------------------------
    local fstype
    fstype="$(findmnt -no FSTYPE -T "$RUN_DIR" 2>/dev/null || stat -f -c %T "$RUN_DIR" 2>/dev/null || echo unknown)"
    case "$fstype" in
        tmpfs|ramfs) bad "run dir $RUN_DIR is on $fstype; put --run-dir on a real disk (never build on tmpfs)" ;;
        *) say "run dir fs=$fstype (TMPDIR=$TMPDIR)" ;;
    esac

    # -- M5 builder-host readiness gate ------------------------------------
    # docs/BUILD-STABILITY.md M5 "Where": host-ready.sh runs FIRST, and any
    # FAIL aborts stage 00 before a stage body runs.  It is the single
    # implementation of the host checks (dirty tree, staging pool, substrate
    # cache, build inputs, tools, disk, tmpfs, sudo model, stdout, container
    # image), so this stage does not duplicate them.  A build that passes
    # --resume-from past preflight never reaches this function, and a
    # --dry-run returns before the stages run.
    if [ -f "$ROOT/build/host-ready.sh" ]; then
        local hr_gates="" hr_rc=0 hr_out=""
        # An empty GATES means "all gates", so the kvm gate (and /dev/kvm) is
        # required; otherwise forward the explicit list.
        hr_gates="${GATES:-kvm,provenance}"
        local hr_args=(--arch "$ARCH" --root "$ROOT" --run-dir "$RUN_DIR" --gates "$hr_gates")
        [ "$NO_PUBLISH" = 1 ] && hr_args+=(--no-publish)
        [ "$USE_CONTAINER" = 1 ] || hr_args+=(--no-container)
        hr_out="$(bash "$ROOT/build/host-ready.sh" "${hr_args[@]}" 2>&1)"; hr_rc=$?
        # M11: the same reason as ncz_container_run - run_stage appends the stage's stdout
        printf '%s\n' "$hr_out"
        if [ "$hr_rc" = 0 ]; then
            say "host-ready: the builder host satisfies this commit"
        else
            local hr_first
            hr_first="$(printf '%s\n' "$hr_out" | sed -n 's/^\[host-ready\] FAIL [^ ]*  *//p' | head -3 | tr '\n' ';' | sed -e 's/;$//' -e 's/;/; /g')"
            bad "host-ready: this host is not ready for arch=$ARCH (build/host-ready.sh rc=$hr_rc); ${hr_first:-see the [host-ready] FAIL lines above} -- fix them and rerun the build (host state needs no new commit, so --resume-from preflight reruns this gate)"
        fi
    else
        bad "build/host-ready.sh is missing; the M5 builder-host readiness gate cannot run"
    fi

    # -- git cleanliness ---------------------------------------------------
    if [ -n "$(git -C "$ROOT" status --porcelain 2>/dev/null)" ]; then
        say "WARN: git tree is not clean; the artifact will record git=$GIT_FULL"
    fi

    # -- pin + substrate freshness ----------------------------------------
    # Two committed pins: manifests/base.pin (substrate/snapshot provenance,
    # check-substrate-pin.sh) and manifests/determinism.pin (local input-ledger
    # aggregate, gen-base-pin.sh --check).
    if [ -f "$ROOT/build/check-substrate-pin.sh" ]; then
        if bash "$ROOT/build/check-substrate-pin.sh" "$ARCH" >>"$log" 2>&1; then
            say "substrate pin OK (check-substrate-pin.sh)"
        else
            # docs/BUILD-STABILITY.md M2: a stale pin BLOCKS the build; it is
            # never repaired in place.  `--substrate refresh` used to refresh
            # manifests/base.pin for one arch right here, inside the clone (R1:
            # a builder left a modified base.pin and one arch re-pinned).  A
            # re-pin is a reviewed commit (build/repin.sh), so this fails closed
            # for BOTH policies and names the fix.
            bad "pin stale: run build/repin.sh and commit (a re-pin is a reviewed commit moving both arches; the build never rewrites manifests/base.pin -- upgrade with --substrate refresh is disabled for tracked files)"
        fi
    else
        bad "build/check-substrate-pin.sh is missing; the substrate pin cannot be verified"
    fi
    if ! bash "$ROOT/build/gen-base-pin.sh" --check >>"$log" 2>&1; then
        bad "manifests/determinism.pin is stale; run build/gen-base-pin.sh and commit it"
    else
        say "determinism.pin OK (base digest $PIN_DIGEST)"
    fi
    say "run pin: $RUN_PIN"

    # -- repo pin coherence (docs/BUILD-STABILITY.md M3 + M7) --------------
    # Offline: the committed pins must agree with each other before any host
    # work.  Includes the Sky1 kernel packaging revision (mainline.release /
    # mainline.deb-revision vs kernel-manifest.json vs ncz-packages.tsv), so an
    # arm64 build refuses to produce +rNNN debs the manifest does not pin.
    # A rule listed in manifests/pin-coherence-known-fail.tsv WARNs loudly
    # (owner + exact fix) and does not abort; any other failure aborts
    # (build/lib/pin-coherence-gate.sh).
    local pc_line
    while IFS= read -r pc_line; do
        case "$pc_line" in
            "FAIL: "*) bad "${pc_line#FAIL: }" ;;
            "WARN: "*) say "WARN: ${pc_line#WARN: }" ;;
            "OK: "*)   say "${pc_line#OK: }" ;;
        esac
    done < <(ncz_pin_coherence_gate "$ROOT/build/check-pin-coherence.sh" "$ROOT" "$ARCH" \
                 "$ROOT/manifests/pin-coherence-known-fail.tsv" 2>>"$log")

    # -- required host tools ----------------------------------------------
    local tools="git make python3 mksquashfs mkfs.ext4 sgdisk tar sha256sum zstd unsquashfs"
    [ "$USE_CONTAINER" = "1" ] && tools="$tools podman"
    [ "$USE_CONTAINER" = "1" ] || tools="$tools rsync mformat"
    local t missing=""
    for t in $tools; do command -v "$t" >/dev/null 2>&1 || missing="$missing $t"; done
    if [ -n "$missing" ]; then bad "missing host tools:$missing"; else say "host tools OK"; fi

    # -- container image ---------------------------------------------------
    if [ "$USE_CONTAINER" = "1" ]; then
        if ncz_sudo podman image exists "$NCZ_IMAGEBUILD_TAG" 2>/dev/null; then
            say "container image present: $NCZ_IMAGEBUILD_TAG"
        else
            bad "container image $NCZ_IMAGEBUILD_TAG not found; build it from build/containers/Containerfile.ncz-imagebuild and 'podman save | sudo podman load', or pass --no-container"
        fi
    fi

    # -- kernel staging visible -------------------------------------------
    if [ "$MAINLINE_LINK_RC" = 0 ]; then
        say "kernel mainline link: $MAINLINE_LINK_MSG"
    elif [ "$ARCH" = arm64 ]; then
        bad "kernel mainline link: $MAINLINE_LINK_MSG"
    else
        say "kernel mainline link (Sky1 only, not needed for amd64): $MAINLINE_LINK_MSG"
    fi
    local ks; ks="$(ncz_kernel_staging_dir || true)"
    if [ -n "$ks" ] && [ ! -e "$ks" ]; then
        local alt; alt="$(ncz_kernel_pool_alt "$ks")"
        if [ -n "$alt" ] && [ -e "$alt" ]; then
            local rootspell; rootspell="$(dirname "$ks")"
            say "kernel staging $ks missing; bind-mounting $(dirname "$alt") -> $rootspell (automated r202 workaround #3)"
            ncz_sudo mkdir -p "$rootspell" >>"$log"
            if ncz_sudo mountpoint -q "$rootspell" 2>/dev/null || ncz_sudo mount --bind "$(dirname "$alt")" "$rootspell" >>"$log" 2>&1; then
                say "bind mount OK: $rootspell"
            else
                bad "could not make $ks visible (bind mount failed); mount the kernel-staging pool or fix assets/kernel/mainline"
            fi
        else
            bad "kernel staging $ks not visible and no alternate pool found (assets/kernel/mainline)"
        fi
    elif [ -n "$ks" ]; then
        say "kernel staging visible: $ks"
    fi
    if [ -n "$KVER" ]; then say "kernel KVER=$KVER"; else bad "could not resolve the kernel KVER (assets/kernel/...)"; fi

    # -- substrate pre-staged ---------------------------------------------
    if [ -f "$DOWNLOADS/$UPSTREAM_ISO" ] && \
       [ "$(sha256sum "$DOWNLOADS/$UPSTREAM_ISO" | awk '{print $1}')" = "$SUBSTRATE_SHA" ]; then
        say "substrate pre-staged and pinned: $UPSTREAM_ISO ($SUBSTRATE_SHA)"
    else
        if [ "$OFFLINE" = "1" ]; then
            bad -- "--offline but the pinned substrate is not pre-staged in downloads/"
        else
            say "substrate not staged yet; the refresh-substrate stage will fetch it"
        fi
    fi

    # -- layer plan --------------------------------------------------------
    say "layer plan: $NCZ_LAYER_PLAN"
    for lyr in base desktop hotfix; do say "  $lyr fingerprint $(LAYER_FP "$lyr" | cut -c1-16)"; done

    # -- disk space --------------------------------------------------------
    local need_mb=$((20 * 1024))
    local avail_mb
    avail_mb="$(df -Pm "$RUN_DIR" 2>/dev/null | awk 'NR==2{print $4}')"
    if [ -n "$avail_mb" ] && [ "$avail_mb" -lt "$need_mb" ]; then
        bad "only ${avail_mb}MiB free at $RUN_DIR (need ~${need_mb}MiB)"
    else
        say "disk free at run dir: ${avail_mb:-?}MiB"
    fi

    # -- reaper check (policy) --------------------------------------------
    if [ -x "$ROOT/build/reap-images.sh" ]; then
        say "reaper: build/reap-images.sh present (policy: last validated image per arch + candidate only)"
    fi

    # -- /dev/kvm (warn only; the gate may use it as root) -----------------
    if [ -e /dev/kvm ]; then
        if [ -r /dev/kvm ] && [ -w /dev/kvm ]; then say "/dev/kvm readable"; else say "WARN: /dev/kvm not directly rw; the KVM gate will run as root"; fi
    else
        if [ -n "$(ncz_site_value NCZ_GATE_QEMU_ACCEL gate-qemu-accel)" ]; then
            say "/dev/kvm absent; the KVM gate uses the declared QEMU launcher ($(ncz_site_value NCZ_GATE_QEMU_ACCEL gate-qemu-accel))"
        else
            say "WARN: /dev/kvm absent; the KVM gate will fall back to TCG (slow)"
        fi
    fi

    if [ "$fail" != 0 ]; then
        ncz_err "preflight failed; fix the FAIL lines above"
        return 3
    fi
    return 0
}

# ---------------------------------------------------------------------------
# Stage 10 -- refresh substrate
# ---------------------------------------------------------------------------
stage_refresh_substrate() {
    local log="$1"
    # A fresh clone has an empty downloads/, and the image container mounts only
    # the clone (/work/cix-installer) -- never the host SUBSTRATE_CACHE_DIRS -- so
    # the pinned substrate MUST be materialized here on the host before the image
    # stage (r203/amd64 RC5 finding A: with --substrate pinned this stage verified
    # the pin and returned WITHOUT restoring the ISO, and 07 image failed 12 s in
    # with "[download] SUBSTRATE ROTATED ... pinned ISO not found").  This runs for
    # every --substrate policy; build/stage-substrate.sh copies the pinned ISO from
    # the substrate cache and sha256-verifies it against base.pin, and FAILS rather
    # than floating to whatever Debian serves today.
    if [ ! -f "$DOWNLOADS/$UPSTREAM_ISO" ] || \
       [ "$(sha256sum "$DOWNLOADS/$UPSTREAM_ISO" 2>/dev/null | awk '{print $1}')" != "$SUBSTRATE_SHA" ]; then
        if [ "$OFFLINE" = "1" ]; then
            echo "[refresh-substrate] FAIL: --offline and the pinned substrate is not staged in downloads/" >&2
            return 3
        fi
        if [ -x "$ROOT/build/stage-substrate.sh" ]; then
            echo "[refresh-substrate] pinned substrate not staged; restoring from the substrate cache (build/stage-substrate.sh --arch $ARCH)"
            ( cd "$ROOT" && bash build/stage-substrate.sh --arch "$ARCH" )
            local rcs="${PIPESTATUS[0]}"
            [ "$rcs" = 0 ] || return "$rcs"
        fi
    fi
    if [ "$SUBSTRATE" = pinned ]; then
        echo "[refresh-substrate] pinned policy: verifying the substrate pin (no fetch)"
        if [ ! -f "$ROOT/build/check-substrate-pin.sh" ]; then
            echo "[refresh-substrate] FAIL: build/check-substrate-pin.sh is missing" >&2
            return 1
        fi
        bash "$ROOT/build/check-substrate-pin.sh" "$ARCH"
        return "${PIPESTATUS[0]}"
    fi
    # --substrate refresh does NOT refresh the committed pin (docs/BUILD-STABILITY.md
    # M2): refresh-substrate.sh rewrites manifests/base.pin, release.conf,
    # forky-snapshot.tsv and determinism.pin INSIDE the clone, for one arch, so a
    # builder silently left a half re-pin behind (R1, C1/C7).  The pin is already
    # verified by preflight (which fails closed when it is stale); a stale pin is
    # fixed by committing a re-pin (build/repin.sh), never by the build.  The
    # pinned substrate ISO itself is still restored from the cache above.
    #
    # M11: this body must not append to the stage log itself -- run_stage()
    # pipes the whole function through the stage log, which is the only writer.
    if ! bash "$ROOT/build/check-substrate-pin.sh" "$ARCH" >>"$log" 2>&1; then
        echo "[refresh-substrate] FAIL: pin stale: run build/repin.sh and commit" \
            "(--substrate refresh does not rewrite pinned files: the re-pin is a commit to review)" \
            >&2
        [ "$SUBSTRATE" = refresh ] && return 3
        return 1
    fi
    # Stage 10 ends here: the substrate ISO was restored above (sha256-checked
    # against the pin) and the committed pin was verified.  The stage never
    # fetches -- a stale pin is fixed by a committed re-pin (build/repin.sh),
    # never by the build -- so there is no "refresh" body after this point.
    echo "[refresh-substrate] pin fresh: the committed substrate verifies; nothing to refresh"
    return 0
}

# ---------------------------------------------------------------------------
# Stage 20 -- stage inputs
# ---------------------------------------------------------------------------
stage_stage_inputs() {
    local log="$1"
    ( cd "$ROOT" && bash build/stage-build-inputs.sh --arch "$ARCH" )
    local rc="${PIPESTATUS[0]}"
    [ "$rc" = 0 ] || return "$rc"
    ncz_stage_sky1_kernels() {
        # P3b hook: the arm64 offline mirror (build/build-vendor-mirror.sh)
        # publishes every .deb in $KERNEL_DEBS (default build/kernel-debs) into
        # the vendor pool, and post-install/10-our-kernel.sh installs BOTH
        # versioned Sky1 image/header pairs from it. The pairs are local build
        # artifacts (build/build-kernel-debs.sh / make kernel-debs); there is no
        # network fetch at this stage. Verify both pairs against the KERNEL-LINES
        # PKG_* pins and the package ledger, and FAIL CLOSED when any is absent
        # or drifted: the old stub returned 0 unconditionally, so a pool missing
        # a line silently shipped a single-kernel image (the amd64 side already
        # refuses an unstaged pool in build/stage-amd64-kernel.sh).
        local line kind kver pkgver pool manifest deb want got
        pool="${KERNEL_DEBS:-$ROOT/build/kernel-debs}"
        manifest="${NCZ_SKY1_MANIFEST:-$ROOT/manifests/ncz-packages.tsv}"
        [ -r "$manifest" ] || { echo "[stage-inputs] ERROR: Sky1 package ledger $manifest is missing; cannot verify the kernel pairs" >&2; return 1; }
        # A fresh clone has no build/kernel-debs: take the reviewed debs from the sky1-kernel-stage pool by
        # name and ledger sha (they cannot be rebuilt reproducibly). Whatever is already staged and matches is kept.
        NCZ_SKY1_MANIFEST="$manifest" bash "$ROOT/build/stage-sky1-kernel-debs.sh" --root "$ROOT" --out "$pool" \
            || { echo "[stage-inputs] ERROR: the reviewed Sky1 kernel debs could not be staged from the sky1-kernel-stage pool" >&2; return 1; }
        for line in stable next; do
            kver="$(ncz_kl_kver "$line" arm64)" || { echo "[stage-inputs] ERROR: KERNEL-LINES: cannot read KVER for $line/arm64" >&2; return 1; }
            pkgver="$(ncz_kl_pkg "$line" arm64)" || { echo "[stage-inputs] ERROR: KERNEL-LINES: cannot read PKG for $line/arm64" >&2; return 1; }
            if [ "$pkgver" = PENDING ]; then
                echo "[stage-inputs] ERROR: PKG_${line}_arm64 is PENDING (no real package pinned yet); cannot stage the Sky1 $line pair" >&2
                return 1
            fi
            for kind in linux-image linux-headers; do
                deb="$pool/${kind}-${kver}_${pkgver}_arm64.deb"
                if [ ! -f "$deb" ]; then
                    echo "[stage-inputs] ERROR: pinned Sky1 $line deb missing: $deb" >&2
                    echo "               build it first: make kernel-debs ARCH=arm64 (build/build-kernel-debs.sh); the offline mirror publishes $pool" >&2
                    return 1
                fi
                # Ledger rows are keyed by (name, version, arch); identical
                # duplicate rows collapse, conflicting hashes fail closed
                # (same contract as build/stage-amd64-kernel.sh).
                want="$(awk -F '\t' -v p="${kind}-${kver}" -v v="$pkgver" '$1==p && $2==v && $3=="arm64" {h[$4]=1} END {for (s in h) print s}' "$manifest")"
                got="$(sha256sum "$deb" | cut -d' ' -f1)"
                case "$want" in
                    *$'\n'*) echo "[stage-inputs] ERROR: conflicting ledger sha256s for ${kind}-${kver} $pkgver arm64; refusing to stage" >&2; return 1 ;;
                esac
                if [ -z "$want" ] || [ "$got" != "$want" ]; then
                    echo "[stage-inputs] ERROR: sha256 mismatch for $(basename "$deb"): got $got expected ${want:-<missing ledger row>}" >&2
                    return 1
                fi
            done
        done
        echo "[stage-inputs] Sky1 kernel pairs verified in $pool (stable + next, image + headers; KERNEL-LINES + ledger pinned)"
        return 0
    }
    # amd64 kernel lines: both stable (the installer/recovery kernel) and next
    # (the desktop default) are staged from the shared kernel-staging pool by
    # build/stage-amd64-kernel.sh into assets/kernel/amd64-stable/ and
    # assets/kernel/amd64-next/ (pins: the KVER/PKGVERSION sidecars written by
    # that script, driven by KERNEL-LINES). The pipeline never ran it, so a
    # fresh clone aborted at the image stage with "set KERNEL_DEB to the amd64
    # installer kernel package" (r203 failure #2). arm64 builds its Sky1 kernel
    # during offline-mirror, so this is amd64-only.
    ncz_stage_arch_kernels() {
        if [ "$ARCH" = amd64 ]; then
            ( cd "$ROOT" && bash build/stage-amd64-kernel.sh all )
        elif [ "$ARCH" = arm64 ]; then
            # Sky1 payload ownership is P3b; invoke its hook before later stages.
            ncz_stage_sky1_kernels
        fi
    }
    ncz_stage_arch_kernels
    rc=$?
    [ "$rc" = 0 ] || return "$rc"
    # arm64: materialize the pinned sky1-firmware + cix-debs groups from the two
    # tarballs stage-build-inputs just fetched (they are gitignored and were not
    # pinned before; r203 failure #3).
    if [ "$ARCH" = arm64 ] && [ -x "$ROOT/build/stage-arm64-assets.sh" ]; then
        ( cd "$ROOT" && bash build/stage-arm64-assets.sh )
        rc="${PIPESTATUS[0]}"
        [ "$rc" = 0 ] || return "$rc"
    fi
    # Singularity screensaver settings plugin: pinned in
    # post-install/lib/ncz-screensavers-plugin.lock and staged from the store's
    # ncz-screensavers-debs pool. The pipeline never ran
    # stage-screensaver-plugin.sh, so make image's check-ssplugin-abi would fail
    # on a fresh clone -- the same hand-staging gap as the engine deb (r203
    # failure #1). Idempotent + sha256-verified against the lock.
    if [ -x "$ROOT/build/stage-screensaver-plugin.sh" ]; then
        ( cd "$ROOT" && bash build/stage-screensaver-plugin.sh "$ARCH" )
        rc="${PIPESTATUS[0]}"
        [ "$rc" = 0 ] || return "$rc"
    fi
    # rc is 0 here (every guard above returned on failure), but return it rather
    # than a literal so a future step cannot silently report success.
    return "$rc"
}

# ---------------------------------------------------------------------------
# Stage 40 -- offline mirror
# ---------------------------------------------------------------------------
stage_offline_mirror() {
    local log="$1"
    NCZ_CRUN_STAGE=offline-mirror ncz_container_run "make offline-mirror ARCH=$ARCH BUILD_SHA=$GIT_SHA" || return $?
    # Record the mirror fingerprint so a later --respin can reuse it when its
    # inputs (release.conf + the pinned snapshot + the package manifests) are
    # unchanged.
    mkdir -p "$LAYERS_DIR"
    python3 -I "$LAYERPLAN_PY" fingerprint --layer mirror --arch "$ARCH" \
        --root "$ROOT" --pin "$NCZ_PIN_FILE" > "$LAYERS_DIR/mirror.build-fingerprint" 2>/dev/null || true
    return 0
}

# ---------------------------------------------------------------------------
# Stage 45 -- provenance-inputs (PROVENANCE GATE ON THE INPUTS, fail fast)
# ---------------------------------------------------------------------------
# DESIGN RULE 2026-10-10: "Why does provenance come after KVM, that is
# backwards, it should occur before build starts."  Verify every package that
# WILL enter the image, from the INPUTS, BEFORE the hours-long layers/image work
# (and long before the KVM gate).  Anything the later image scan could find that
# comes from the inputs is caught here, with an actionable list.
stage_provenance_inputs() {
    local log="$1"
    local fail=0
    say() { printf '[provenance-inputs] %s\n' "$*"; }
    bad() { printf '[provenance-inputs] FAIL: %s\n' "$*" >&2; fail=1; }

    local idx="$RUN_DIR/prov-input-index"
    mkdir -p "$idx"
    local mirror="$ROOT/build/forky-mirror"
    # The freshly-built singularity payload deb is a build-timestamped NCZ
    # package: it is authorized by the run receipt refresh-sources wrote (the
    # same shape as a finished-image <img>.receipt.json ncz_timestamped_debs),
    # never by a static ledger.
    local receipt="$RUN_DIR/singularity-sources/payload-receipt.json"
    local -a fetch=(); [ "$OFFLINE" = 1 ] || fetch=(--fetch-index)

    # 1. the offline mirror bytes vs the pinned signed snapshot + the ledgers
    if [ -d "$mirror/dists" ]; then
        local -a mrec=()
        [ -f "$receipt" ] && mrec=(--receipt "$receipt")
        if ( cd "$ROOT" && bash build/check-forky-provenance.sh \
                 --verify-mirror "$mirror" --index-dir "$idx" "${mrec[@]}" "${fetch[@]}" ) >>"$log" 2>&1; then
            say "offline mirror verifies against the pinned snapshot + ledgers: $mirror"
        else
            bad "offline mirror $mirror has a package with an unreviewed origin (see the log)"
        fi
    else
        bad "offline mirror missing: $mirror/dists (the offline-mirror stage did not run)"
    fi

    # 2. every staged local/vendor deb directory
    local -a dargs=()
    local d
    for d in "$ROOT/assets/cix-debs" "$ROOT/assets/vendor-debs" "$ROOT/assets/ncz-debs" \
             "$ROOT/downloads/vendor-debs"; do
        [ -d "$d" ] || continue
        # test each glob separately: `ls "$d"/*.deb "$d"/*.udeb` fails when
        # either is empty, which would skip a dir that has only .deb
        ls "$d"/*.deb >/dev/null 2>&1 || ls "$d"/*.udeb >/dev/null 2>&1 || continue
        dargs+=(--debs "$d")
    done
    if [ "${#dargs[@]}" -gt 0 ]; then
        local -a rargs=()
        [ -f "$receipt" ] && rargs=(--receipt "$receipt")
        if ( cd "$ROOT" && bash build/check-forky-provenance.sh "${dargs[@]}" "${rargs[@]}" \
                 --index-dir "$idx" "${fetch[@]}" ) >>"$log" 2>&1; then
            say "staged deb dirs verify against the ledger/receipt (${#dargs[@]} dir(s))"
        else
            bad "a staged .deb has an unreviewed origin (see the log)"
        fi
    else
        bad "no staged .deb directory found (refresh-sources/offline-mirror did not stage inputs)"
    fi

    # 3. Two NCZ kernel lines must be resolvable for this arch. The separate
    #    no-Debian-kernel guard below still excludes distribution kernels.
    if [ -x "$ROOT/build/verify-no-debian-kernel.sh" ] && [ -d "$mirror/pool" ]; then
        if bash "$ROOT/build/verify-no-debian-kernel.sh" --root "$mirror/pool" \
                 --arch "$ARCH" --quiet >>"$log" 2>&1; then
            say "one-kernel input rule: no Debian kernel in the offline pool"
        else
            bad "a Debian kernel/modules package is present in the offline pool (one-kernel policy)"
        fi
    fi
    local stable next
    stable="$(ncz_kl_kver stable "$ARCH")"; next="$(ncz_kl_kver next "$ARCH")"
    if [ -n "$stable" ] && [ -n "$next" ]; then
        say "two-kernel input contract: stable=$stable next=$next; installer=$NCZ_KVER_INSTALLER recovery=$NCZ_KVER_RECOVERY"
    else
        bad "could not resolve both kernel lines for $ARCH"
    fi

    # 4. SceneFX static shader gate on the staged payload deb (the O6N black
    #    screen must be caught before the payload ever reaches a KVM/layers run)
    local deb; deb="$(ls -1 "$ROOT/assets/cix-debs/ncz-singularity-desktop_"*_"$ARCH".deb 2>/dev/null | sort -V | tail -1)"
    if [ -n "$deb" ]; then
        if ! command -v dpkg-deb >/dev/null 2>&1; then
            bad "dpkg-deb is required to inspect the payload deb ($deb)"
        else
            local xdir; xdir="$(mktemp -d "$RUN_DIR/tmp/prov-shader.XXXXXX")"
            if dpkg-deb -x "$deb" "$xdir" 2>/dev/null && [ -f "$xdir/opt/singularity/bin/labwc" ]; then
                if bash "$ROOT/build/check-singularity-shaders.sh" "$xdir/opt/singularity/bin/labwc" >>"$log" 2>&1; then
                    say "SceneFX static shader gate PASS on $(basename "$deb")"
                else
                    bad "SceneFX static shader gate FAILED on $(basename "$deb") (quoted #error -> O6N black screen)"
                fi
            else
                bad "could not extract the payload deb for the shader gate: $deb"
            fi
            rm -rf "$xdir"
        fi
    else
        bad "no ncz-singularity-desktop_${ARCH}.deb staged in assets/cix-debs/"
    fi

    # 5. pin freshness: base.pin (substrate/snapshot + coverage) and determinism.pin
    if bash "$ROOT/build/check-substrate-pin.sh" "$ARCH" >>"$log" 2>&1; then
        say "substrate pin fresh + snapshot coverage OK (check-substrate-pin.sh)"
    else
        bad "substrate pin stale or coverage < required (run build/refresh-substrate.sh)"
    fi
    if bash "$ROOT/build/gen-base-pin.sh" --check >>"$log" 2>&1; then
        say "determinism.pin fresh"
    else
        bad "manifests/determinism.pin is stale; run build/gen-base-pin.sh and commit it"
    fi

    if [ "$fail" != 0 ]; then
        ncz_err "[provenance-inputs] FAILED -- an input has an unreviewed origin (see the FAIL lines). Fix the input (ledger entry / rebuild) BEFORE the layers stage."
        return 1
    fi
    { printf 'gate=provenance-inputs\nresult=PASS\narch=%s\nat=%s\n' "$ARCH" "$(date -u +%s)"; } \
        > "$RUN_DIR/provenance-inputs.result"
    say "every input verified -- safe to run the layers/image stages"
    return 0
}

# ---------------------------------------------------------------------------
# Stage 25 -- provenance-predict (M1: the early predictive gate)
# Everything stages 50/80 will authorize, checked against the INPUTS alone:
# staged debs, prebuilt rootfs tarballs and the pinned substrate ISO's /cdrom
# pool + initrd udebs, with the SAME verifier helpers.  Runs BEFORE the
# 13-minute offline-mirror and before refresh-sources, so a bad input fails in
# minutes instead of after hours of layers.
# ---------------------------------------------------------------------------
stage_provenance_predict() {
    local log="$1"
    # M11: this body must not append to the stage log itself -- run_stage()
    # already pipes the whole function into it, and a second writer doubled
    # every line in A2.
    say() { printf '[provenance-predict] %s\n' "$*"; }

    local idx="$RUN_DIR/prov-predict-index"
    mkdir -p "$idx"
    local mirror="$ROOT/build/forky-mirror"
    # The offline mirror is built by a LATER stage, so it cannot be verified
    # here on a cold tree; reuse the last one when it is present and reuse is
    # the plan (the same decision offline-mirror itself makes).
    if [ -d "$mirror/dists" ] && [ "$(LAYER_DECISION mirror)" = reuse ]; then
        say "offline mirror present and reused: $mirror (verified in stage 50)"
    else
        say "offline mirror not built yet (stage 40); not part of this gate"
    fi

    local -a args=(--arch "$ARCH" --work "$RUN_DIR/prov-predict")
    # The pinned substrate ISO is scanned when it is already staged; a missing
    # one is stage 10's failure to report, not a provenance finding.
    local iso="$ROOT/downloads/$UPSTREAM_ISO"
    if [ -f "$iso" ]; then
        args+=(--substrate-iso "$iso")
    else
        args+=(--no-substrate)
    fi
    # --index-dir alone is not enough on a COLD run dir: the directory is per-run
    # and empty, so every input fails closed with "no valid signed InRelease for
    # snapshot suite forky" and the first build in a fresh run dir can never get
    # past this stage (measured, cycle 480).  Fetch the signed InRelease too --
    # stage 50 already does, it is a few tens of KB, and "predict before spending
    # hours" is the whole point of this gate.
    [ "$OFFLINE" = 1 ] || args+=(--index-dir "$idx" --fetch-index)
    # The build-timestamped payload deb is authorized by a reviewed RECORD, never
    # by skipping it.  This stage runs before refresh-sources writes the run
    # receipt, yet assets/cix-debs is gitignored: a clone that already ran
    # refresh-sources (a CI re-run) still holds the pinned payload deb here.
    # Measured on an arm64 build host 2026-11-07 (arm64 re-run): that deb, sha256 equal to the
    # pin, failed "not recorded in the image receipt".  Read the reviewed pin row
    # (exact name+version+arch+sha256), plus this run's receipt on a resume.
    if [ -f "$ROOT/manifests/singularity-payload.tsv" ]; then
        args+=(--payload-pin "$ROOT/manifests/singularity-payload.tsv")
    fi
    local preceipt="$RUN_DIR/singularity-sources/payload-receipt.json"
    [ -f "$preceipt" ] && args+=(--receipt "$preceipt")

    if ( cd "$ROOT" && bash build/check-inputs-provenance.sh "${args[@]}" ) >>"$log" 2>&1; then
        say "every input verifies -- safe to spend the mirror and layer time"
    else
        ncz_err "[provenance-predict] FAILED -- an input has an unreviewed origin (see the FAIL lines). Fix the input BEFORE the mirror/layers stages."
        return 1
    fi
    { printf 'gate=provenance-predict\nresult=PASS\narch=%s\nat=%s\n' "$ARCH" "$(date -u +%s)"; } \
        > "$RUN_DIR/provenance-predict.result"
    return 0
}

# ---------------------------------------------------------------------------
# Stage 30 -- refresh sources (singularity payload pins + deb)
# (runs BEFORE offline-mirror: the payload deb is consumed by
#  vendor-mirror -> sinty-out-sync -> verify-local-package-versions)
# ---------------------------------------------------------------------------
# DESIGN RULE 2026-10-10: "I want latest singularity, latest build sources."
# Resolve the current upstream heads for the Singularity desktop payload (every
# subproject + the labwc SceneFX/wlroots compositor wraps), freeze them in the
# run receipt, build the payload deb from them, and hand the deb to the layers
# stage.  --sources pinned reproduces the committed pins instead.
stage_refresh_sources() {
    local log="$1"
    local sdir="$RUN_DIR/singularity-sources"
    mkdir -p "$sdir"

    # 1. resolve + freeze the source pins (never silent).
    local rs=(--sources "$SOURCES" --output "$sdir" --arch "$ARCH")
    [ "$OFFLINE" = 1 ] && rs+=(--offline)
    ( cd "$ROOT" && TMPDIR="$RUN_DIR/tmp" bash build/refresh-singularity-sources.sh "${rs[@]}" )
    local rc="${PIPESTATUS[0]}"
    if [ "$rc" != 0 ]; then
        echo "[refresh-sources] FAIL: source resolution failed (rc=$rc)" >&2
        return "$rc"
    fi
    local up="$sdir/upstream-pins.tsv"
    [ -s "$up" ] || { echo "[refresh-sources] FAIL: no upstream-pins.tsv produced" >&2; return 1; }
    export NCZ_SINGULARITY_PINS="$up"

    # 2. build the payload deb -- or, for --sources pinned with a committed
    #    prebuilt deb present, reuse it (reproduces the committed build).
    local deb="" sha="" sdir_out="$sdir/out"
    mkdir -p "$sdir_out"
    local pins_sha marker="$sdir_out/.built-pins.sha256"
    pins_sha="$(sha256sum "$up" | awk '{print $1}')"
    if [ "$SOURCES" = pinned ]; then
        if [ -f "$ROOT/manifests/singularity-payload.tsv" ] && \
           awk -F'\t' -v a="$ARCH" '!/^#/ && $1==a {f=1} END{exit !f}' "$ROOT/manifests/singularity-payload.tsv"; then
            # Reproduce the committed pin exactly: stage the pinned deb into
            # assets/cix-debs/ (sha256-verified against the pin). A rebuild from
            # source carries a new timestamped version, so it is never used here.
            local so=(--arch "$ARCH")
            [ "$OFFLINE" = 1 ] && so+=(--offline)
            ( cd "$ROOT" && bash build/stage-singularity-payload.sh "${so[@]}" )
            rc="${PIPESTATUS[0]}"
            if [ "$rc" != 0 ]; then
                echo "[refresh-sources] FAIL: the pinned payload deb could not be staged (rc=$rc); --sources pinned does not rebuild it from source" >&2
                return "$rc"
            fi
            deb="$(bash "$ROOT/build/stage-singularity-payload.sh" --arch "$ARCH" --print-path)"
        else
            deb="$(ls -1 "$ROOT/assets/cix-debs/ncz-singularity-desktop_"*_"$ARCH".deb 2>/dev/null | sort -V | tail -1)"
        fi
    fi
    if [ -n "$deb" ] && [ -f "$deb" ]; then
        echo "[refresh-sources] pinned: using committed prebuilt $(basename "$deb")"
    elif [ -s "$marker" ] && [ "$(cat "$marker")" = "$pins_sha" ] && \
         [ -n "$(ls -1 "$sdir_out"/ncz-singularity-desktop_*_"$ARCH".deb 2>/dev/null)" ]; then
        # idempotent reuse: a deb already built from THESE exact resolved pins
        # (lets a `--resume-from refresh-sources` / retry avoid a full rebuild).
        deb="$(ls -1 "$sdir_out"/ncz-singularity-desktop_*_"$ARCH".deb 2>/dev/null | sort -V | tail -1)"
        echo "[refresh-sources] reusing the deb built from these exact pins: $(basename "$deb")"
    else
        echo "[refresh-sources] building ncz-singularity-desktop ($ARCH) from $SOURCES sources"
        ( cd "$ROOT" && TMPDIR="$RUN_DIR/tmp" NCZ_SINGULARITY_PINS="$up" NCZ_SINGULARITY_TRACK_HEAD=0 \
            OUT="$sdir_out" SINGULARITY_IMAGE="debian:${NCZ_BASE_CODENAME:-forky}" \
            bash build/build-singularity.sh )
        rc="${PIPESTATUS[0]}"
        if [ "$rc" != 0 ]; then
            echo "[refresh-sources] FAIL: payload build failed (rc=$rc) from $SOURCES sources." >&2
            echo "[refresh-sources]   NOT falling back to stale pins. Re-run with --sources pinned to reproduce the committed pins, or fix the upstream break." >&2
            return "$rc"
        fi
        local tgz="$sdir_out/singularity-opt.tgz"
        [ -s "$tgz" ] || { echo "[refresh-sources] FAIL: build-singularity.sh produced no tarball" >&2; return 1; }
        deb="$( ( cd "$ROOT" && NCZ_SINGULARITY_ARCH="$ARCH" OUT="$sdir_out" bash build/build-singularity-deb.sh "$tgz" ) 2>&1 | sed -n 's/^Final \.deb: //p' | tail -1 )"
        if [ -z "$deb" ] || [ ! -s "$deb" ]; then
            echo "[refresh-sources] FAIL: build-singularity-deb.sh produced no usable deb" >&2
            return 1
        fi
        printf '%s\n' "$pins_sha" > "$marker"
    fi
    sha="$(sha256sum "$deb" | awk '{print $1}')"

    # 3. static SceneFX shader gate on the deb's labwc (the payload build also
    #    gates it in-container; this re-checks the exact artifact we will ship).
    local xdir lw; xdir="$(mktemp -d "$RUN_DIR/tmp/shader.XXXXXX")"
    if dpkg-deb -x "$deb" "$xdir" 2>/dev/null; then
        lw="$xdir/opt/singularity/bin/labwc"
        if [ -f "$lw" ]; then
            bash "$ROOT/build/check-singularity-shaders.sh" "$lw"
            rc="${PIPESTATUS[0]}"
            rm -rf "$xdir"
            [ "$rc" = 0 ] || { echo "[refresh-sources] FAIL: static shader gate rejected the payload labwc" >&2; return "$rc"; }
        else
            rm -rf "$xdir"
        fi
    else
        rm -rf "$xdir"
        echo "[refresh-sources] WARN: could not extract $deb for the static shader gate" >&2
    fi

    # 4. hand the frozen deb to the layers stage AND stage it into
    #    assets/cix-debs/ so the offline-mirror stage (vendor-mirror ->
    #    sinty-out-sync -> verify-local-package-versions) finds it.
    export NCZ_SINGULARITY_PREBUILT_DEB="$deb"
    export NCZ_SINGULARITY_PREBUILT_SHA256="$sha"
    # Keep exactly this deb in assets/cix-debs/ (the offline-mirror stage reads
    # it).  Do NOT `rm -f` the glob and then `install` from the removed path:
    # with --sources pinned the source-of-truth deb ALREADY lives in
    # assets/cix-debs/, so the old shape deleted it and copied nothing,
    # leaving the medium with no payload (caught by the r203 re-run).  Prune
    # only SUPERSEDED versions, and copy only when the chosen deb is elsewhere.
    local keep; keep="$(basename "$deb")"
    find "$ROOT/assets/cix-debs" -maxdepth 1 \
        -name 'ncz-singularity-desktop_*.deb' ! -name "$keep" -delete 2>/dev/null || true
    if [ ! -f "$ROOT/assets/cix-debs/$keep" ]; then
        install -m 0644 "$deb" "$ROOT/assets/cix-debs/"
    fi
    # Persist as shell assignments so the layers stage can pick them up on a
    # --resume-from layers run (which skips this stage).  The receipt reads the
    # same file (key=value).
    {
        printf 'NCZ_SINGULARITY_PREBUILT_DEB=%s\n' "$deb"
        printf 'NCZ_SINGULARITY_PREBUILT_SHA256=%s\n' "$sha"
        printf 'NCZ_SINGULARITY_PINS=%s\n' "$up"
        printf 'NCZ_SINGULARITY_SOURCES=%s\n' "$SOURCES"
    } > "$sdir/result.env"
    # Pre-build provenance receipt: pins the build-timestamped payload deb so the
    # provenance-inputs stage can authorize it (identical shape to a finished
    # image's <img>.receipt.json ncz_timestamped_debs).
    local receipt="$sdir/payload-receipt.json"
    python3 -I - "$receipt" "$deb" "$sha" "$ARCH" <<'PYEOF'
import json, os, sys
out, deb, sha, arch = sys.argv[1:5]
base = os.path.basename(deb)
stem = base[:-4] if base.endswith(".deb") else base
try:
    name_ver, _farch = stem.rsplit("_", 1)
    name, ver = name_ver.split("_", 1)
except ValueError:
    print("refresh-sources: cannot parse the payload deb name %r" % base, file=sys.stderr)
    sys.exit(1)
rec = {"schema": "ncz-payload-receipt/v1",
       "ncz_timestamped_debs": [{"name": name, "version": ver, "arch": arch, "sha256": sha}]}
with open(out, "w") as fh:
    json.dump(rec, fh, indent=2, sort_keys=True)
    fh.write("\n")
print("[refresh-sources] wrote payload receipt %s (%s %s %s)" % (out, name, ver, arch))
PYEOF
    echo "[refresh-sources] payload deb: $(basename "$deb") sha256=$sha (sources=$SOURCES)"
    return 0
}

# ---------------------------------------------------------------------------
# Stage 55 -- static gates (MANDATORY, runs on the pinned tree BEFORE layers)
# The static gate suites assert the NVIDIA CUDA path (amd64) and the greeter
# console-fallback (both arches) directly from the tree: they are the same
# suites `make test` runs, but a release image must not be able to skip them.
# A failure here aborts the build before any layer or image byte is produced.
# No skip path: no scope, gate selection, env var or resume point turns this
# stage off.  stage_skip_state() gives it a dedicated "rerun" state: when a
# build resumes at or after static-gates, the stage re-runs BEFORE the resume
# point instead of being recorded SKIP, so a --resume-from layers run cannot
# advance to layer or image work without the suites passing first.
# (The greeter suite asserts the CUDA chooser never offers cuda on arm64, so
#  arm64 gets that negative coverage without the amd64-only CUDA suite.)
#
# TEST-ONLY HOOK: NCZ_TEST_SUITES_DIR (build/test-build-image.sh only) points
# the stage at a directory holding REPLACEMENT scripts named
# test-amd64-cuda-gates.sh / test-greeter-console-fallback.sh.  It lets the
# test suite fail one of the REAL suites (as the stage itself sees it: the
# same loop, the same rc capture, the same FAIL line) without replacing the
# whole stage body (NCZ_TEST_STAGE_CMD).  It is read in this stage only, so
# an operator setting it has no other effect on the build.  When unset or
# pointing at a dir that does not hold a given suite, the real suite runs.
# ---------------------------------------------------------------------------
stage_static_gates() {
    local log="$1"
    local fail=0
    say() { printf '[static-gates] %s\n' "$*"; }
    bad() { printf '[static-gates] FAIL: %s\n' "$*" >&2; fail=1; }

    # Test-only suite replacement (see above): a replacement is used only when
    # the dir AND the named replacement exist, so a partial dir still falls
    # back to the real suite for anything it does not cover.
    _sg_suite() {
        local s="$1"
        if [ -n "${NCZ_TEST_SUITES_DIR:-}" ] && [ -f "${NCZ_TEST_SUITES_DIR}/$(basename "$s")" ]; then
            printf '%s\n' "${NCZ_TEST_SUITES_DIR}/$(basename "$s")"
        else
            printf '%s\n' "$s"
        fi
    }

    local -a suites=()
    [ "$ARCH" = amd64 ] && suites+=("$(_sg_suite "$ROOT/build/test-amd64-cuda-gates.sh")")
    [ "$ARCH" = amd64 ] && suites+=("$(_sg_suite "$ROOT/build/test-t2-dkms-for-kernels.sh")")
    # 2026-10-28 MS-R1 NPU release blocker: neither suite below was wired into
    # any stage, so nothing enforced NPU SSDT delivery and two images shipped
    # with "only 0 of 3 NPU cores usable". They run on arm64 only (the NPU is
    # Sky1 hardware) and they are cheap: iasl + cpio, no root, no hardware.
    #
    # npu-ssdt-gate.sh runs with --regen: assets/npu/ is a gitignored blob dir,
    # so a fresh clone legitimately has the committed .asl and no .cpio. The
    # gate regenerates from the .asl and then validates the result -- which is
    # the property we care about (a build host that CANNOT produce it fails
    # here, before the layers stage).
    [ "$ARCH" = arm64 ] && suites+=("$(_sg_suite "$ROOT/build/test-npu-ssdt-delivery.sh")")
    [ "$ARCH" = arm64 ] && suites+=("$(_sg_suite "$ROOT/build/npu-ssdt-gate.sh") --regen")
    # HARD RULE (operator, 2026-10-29): no image may carry a LAN URL. Cheap,
    # and it fails the build rather than shipping a medium that only installs
    # inside the build rack.
    suites+=("$(_sg_suite "$ROOT/build/test-no-lan-urls.sh")")
    # M9 step 2 (NG-NC-02): the installer image fetches its d-i index and
    # debootstrap-udeb from the pinned snapshot, never live forky. Greps
    # only, no root, no network (fixture mirror over file:// + stubbed curl).
    suites+=("$(_sg_suite "$ROOT/build/test-installer-image-network-pin.sh")")
    suites+=("$(_sg_suite "$ROOT/build/test-greeter-console-fallback.sh")")
    # Server console burn-in protection (operator 2026-11-08). Wired in
    # 2026-11-09: the arm64 rEFInd generator appended consoleblank=300 to the
    # amd64 script's STABLE_* variable names -- a silent no-op, so the
    # installed server menu carried no consoleblank and only the kvm gate
    # caught it after a full install. This suite asserts the append lands in
    # the option strings each generator emits; it is greps only, no root.
    suites+=("$(_sg_suite "$ROOT/build/test-console-blank.sh")")

    local s
    for s in "${suites[@]}"; do
        # An entry may carry arguments ("<path> --regen"); split them so the
        # loop can still report a missing file by path.
        local suite_path="${s%% *}" suite_args=""
        case "$s" in
            *" "*) suite_args="${s#* }" ;;
        esac
        if [ ! -f "$suite_path" ]; then
            bad "gate suite missing: $suite_path"
            continue
        fi
        # A replaced suite (NCZ_TEST_SUITES_DIR) is logged by its own name so
        # the log still says which gate suite failed; a real suite runs from
        # the pinned tree root, a replacement from its own dir (its fixtures
        # are self-contained).
        local label runfrom
        label="$(basename "$suite_path")"
        if [ -n "${NCZ_TEST_SUITES_DIR:-}" ] && [ "$(dirname "$suite_path")" != "$(dirname "$ROOT/build")" ]; then
            runfrom="$(dirname "$suite_path")"
        else
            runfrom="$ROOT"
        fi
        say "running $label${suite_args:+ $suite_args}"
        # The suites exit with their failure count (0 = pass); capture it so a
        # FAIL line names the suite even for an rc > 255.
        # shellcheck disable=SC2086  # suite_args is a deliberate word split
        if ! ( cd "$runfrom" && bash "$suite_path" $suite_args ) >>"$log" 2>&1; then
            bad "$label FAILED (see the stage log above); tail:"
            tail -15 "$log" 2>/dev/null | sed 's/^/[static-gates] /' >&2
        fi
    done

    if [ "$fail" != 0 ]; then
        ncz_err "[static-gates] FAILED -- a static gate suite failed; fix the code it checks BEFORE the layers stage (no image is produced)."
        return 1
    fi
    say "all static gate suites PASS (${#suites[@]} suite(s))"
    return 0
}

# ---------------------------------------------------------------------------
# Stage 50 -- layers
# ---------------------------------------------------------------------------
stage_layers() {
    local log="$1"
    # The layer build regenerates the forky base rootfs in a container and
    # requires TMPDIR to be BENEATH the repo root (build-base-rootfs.sh) so the
    # scratch dir can be bind-mounted into the container.  The run-dir TMPDIR
    # (outside the tree) is fine for every other stage; override it here.
    # A recreated run directory must not inherit its predecessor's layers.
    # Keep the run ID on resume, but require a fresh comparison this invocation.
    local run_key ltmp attempt
    attempt=$(cat /proc/sys/kernel/random/uuid) || return 1
    if [ ! -e "$RUN_DIR/layer-run.id" ]; then
        printf '%s\n' "$attempt" > "$RUN_DIR/layer-run.id" || return 1
    fi
    read -r run_key < "$RUN_DIR/layer-run.id" || return 1
    [[ $run_key =~ ^[0-9a-f-]{36}$ ]] || return 1
    ltmp="$ROOT/build/.ncz-tmp/$ARCH-$run_key"
    mkdir -p "$ltmp"
    # Pick up the refresh-sources outputs.  On a normal run they are already in
    # the environment; on a --resume-from layers run the exporting stage was
    # skipped, so source the persisted file (otherwise the payload would be
    # rebuilt from the committed pins instead of the resolved ones).
    if [ -f "$RUN_DIR/singularity-sources/result.env" ]; then
        # shellcheck disable=SC1091
        . "$RUN_DIR/singularity-sources/result.env"
        export NCZ_SINGULARITY_PREBUILT_DEB NCZ_SINGULARITY_PREBUILT_SHA256 NCZ_SINGULARITY_PINS
        say_layers() { printf '[layers] %s\n' "$*"; }
        say_layers "refresh-sources outputs: deb=$(basename "$NCZ_SINGULARITY_PREBUILT_DEB") sources=${NCZ_SINGULARITY_SOURCES:-?}"
    fi

    # ------------------------------------------------------------------
    # layers-preflight -- DESIGN RULE 2026-10-10: validate everything
    # BEFORE the expensive layer work; fail fast (before hours of work) with an
    # actionable list.  Runs on a --resume-from layers too (so a fix is re-checked).
    # ------------------------------------------------------------------
    if [ -n "${NCZ_SINGULARITY_PREBUILT_DEB:-}" ]; then
        say_layers "layers-preflight: frozen payload $(basename "$NCZ_SINGULARITY_PREBUILT_DEB") sha256=${NCZ_SINGULARITY_PREBUILT_SHA256:-?}"
    fi
    local -a lp=(--arch "$ARCH" --root "$ROOT" --run-dir "$RUN_DIR" --layers-dir "$LAYERS_DIR" --quarantine --lock-owner "$$")
    if [ -x "$ROOT/build/layers-preflight.sh" ]; then
        ( cd "$ROOT" && NCZ_TARGET_ARCH="$ARCH" SCOPE="$SCOPE" COMPONENTS="$COMPONENTS" \
              bash build/layers-preflight.sh "${lp[@]}" )
        local lprc="${PIPESTATUS[0]}"
        if [ "$lprc" != 0 ]; then
            ncz_err "[layers] layers-preflight FAILED (rc=$lprc); stopping before any layer work."
            ncz_err "[layers]   findings: $RUN_DIR/layer-checks.tsv (see the FAIL rows)"
            return "$lprc"
        fi
    else
        ncz_warn "[layers] build/layers-preflight.sh missing; skipping the pre-layer checks"
    fi

    # `sudo` resets the environment, so the resolved-payload vars must be
    # inlined into the command string (otherwise the layer build silently
    # rebuilds the payload from the committed pins).
    local envs="" v val
    for v in NCZ_SINGULARITY_PREBUILT_DEB NCZ_SINGULARITY_PREBUILT_SHA256 NCZ_SINGULARITY_PINS NCZ_SINGULARITY_SOURCES; do
        val="${!v:-}"
        [ -n "$val" ] && envs="$envs $v='$val'"
    done
    # Per-layer post-check hook (build-squashfs-layers.sh calls check-layers.sh
    # after each layer; env inlined because sudo resets the environment).
    local postcheck_env
    postcheck_env=" NCZ_LAYERS_CHECK=1 NCZ_LAYERS_CHECK_RUN_DIR='$RUN_DIR'"
    [ -n "${NCZ_SINGULARITY_PREBUILT_DEB:-}" ] && postcheck_env="$postcheck_env NCZ_LAYERS_CHECK_PAYLOAD='$NCZ_SINGULARITY_PREBUILT_DEB'"
    # Run the layer build through the documented privilege model (ncz_sudo_bash
    # -> one `sudo -S` with the sudo password on stdin).  The script calls bare
    # `sudo` internally (mmdebstrap/chroot/mount); as root those are no-ops, and
    # a non-interactive bare sudo would otherwise fail with "a terminal is
    # required to authenticate" on a host without passwordless sudo.
    # stage 1 drives host mount/chroot/mksquashfs (r202 workaround #1/#2: it is
    # not rootless). It must run on the host, never nested in the container
    # (arm64 report #4). The layer plan (NCZ_LAYER_PLAN) decides reuse/rebuild.
    local layers_rc=0
    ncz_sudo_bash "cd '$ROOT' && TMPDIR='$ltmp' WORK='$ltmp/work' OUT='$LAYERS_DIR' NCZ_LAYER_RUN='$run_key' NCZ_LAYER_ATTEMPT='$attempt' NCZ_TARGET_ARCH='$ARCH' NCZ_LAYER_PLAN='$NCZ_LAYER_PLAN'$postcheck_env$envs bash build/build-squashfs-layers.sh all"
    layers_rc="${PIPESTATUS[0]}"
    if [ "$layers_rc" != 0 ]; then
        return "$layers_rc"
    fi

    # ---------------------------------------------------------------
    # Per-layer post-checks (authoritative, with manifest + chain + payload).
    # The image stage must never consume a layer that fails these.
    # ---------------------------------------------------------------
    local chain="$RUN_DIR/layer-chain.tsv"; : > "$chain"
    local manf="$ROOT/manifests/desktop.pkgs"
    local prev="" l
    for l in base desktop desktop-hotfix; do
        local sq="$LAYERS_DIR/$l.squashfs"
        if [ "$NCZ_VARIANT" = converged ] && [ "$l" != desktop-hotfix ] && [ ! -s "$sq" ]; then
            ncz_err "[layers] missing required converged layer $sq"
            return 1
        fi
        [ -e "$sq" ] || { ncz_warn "[layers] post-check: $sq absent (plan may have skipped it)"; continue; }
        local -a ca=(--arch "$ARCH" --run-dir "$RUN_DIR" --stage layers-postcheck \
                     --chain "$chain" --layer "$l" --append)
        case "$l" in
            base)  [ -f "$ROOT/manifests/installer-base-${ARCH}.pkgs" ] && ca+=(--manifest "$ROOT/manifests/installer-base-${ARCH}.pkgs") ;;
            desktop)
                # Use the ARCH-SPECIFIC seed list: the generic desktop.pkgs also
                # carries the other arch's / build-only packages which must not
                # ship in this layer.
                if [ -f "$ROOT/manifests/desktop-${ARCH}.pkgs" ]; then
                    ca+=(--manifest "$ROOT/manifests/desktop-${ARCH}.pkgs")
                elif [ -f "$manf" ]; then
                    ca+=(--manifest "$manf")
                fi
                ;;
        esac
        [ -n "${NCZ_SINGULARITY_PREBUILT_DEB:-}" ] && ca+=(--payload-deb "$NCZ_SINGULARITY_PREBUILT_DEB")
        prev="$LAYERS_DIR/.previous/$l.squashfs"
        if [ -s "$prev" ] && grep -Fxq "$ARCH $run_key $attempt" "$prev.owner" 2>/dev/null; then
            ca+=(--prev "$prev")
        fi
        # overlay deltas: the layers under them (nearest first)
        case "$l" in
            desktop)        ca+=(--lower "$LAYERS_DIR/base.squashfs") ;;
            desktop-hotfix) ca+=(--lower "$LAYERS_DIR/desktop.squashfs" --lower "$LAYERS_DIR/base.squashfs") ;;
        esac
        ( cd "$ROOT" && bash build/check-layers.sh "$sq" "${ca[@]}" )
        local crc="${PIPESTATUS[0]}"
        if [ "$crc" != 0 ]; then
            ncz_err "[layers] post-check FAILED for $l; not handing a bad layer to the image stage"
            ncz_err "[layers]   findings: $RUN_DIR/layer-checks.tsv (layer=$l)"
            return "$crc"
        fi
    done
    { printf 'stage=layers-postcheck\nresult=PASS\narch=%s\nat=%s\nlayers=%s\n' \
        "$ARCH" "$(date -u +%s)" "$(tr '\n' ',' < "$chain")"; } > "$RUN_DIR/layers-postcheck.result"
    return 0
}

# ---------------------------------------------------------------------------
# Stage 70 -- image
# ---------------------------------------------------------------------------
# ---------------------------------------------------------------------------
# Magnetar (NCZ_VARIANT=server) helpers
# ---------------------------------------------------------------------------
# build-image.sh helpers for the Magnetar server variant
# (NCZ_VARIANT=server, docs/MAGNETAR-SERVER-VARIANT.md).
#
# A server medium carries neither base.squashfs nor the runtime assets: the
# installer fetches both and verifies the sha256 pins write-usb-image.py puts
# in ncz-payload/ncz-fetch-payload.manifest. So a server build needs:
#   * the pins BEFORE the image is written: the base layer's sha256 (computed
#     here from assets/squashfs/base.squashfs) and the two URLs;
#   * the exact payload bytes AFTER it, for the secret scan, the provenance
#     gate and the KVM gate's local payload server: base.squashfs (copied) and
#     the asset bundle (NCZ_ASSETS_EXPORT_DIR, exported by the writer).
#
# The payload URL is a BUILD-TIME parameter:
#   NCZ_PAYLOAD_BASE_URL   base URL for both artifacts (default: the KVM gate's
#                          own serve base from write-usb-image.py's
#                          ncz_gate_serve_payload_base_url(), e.g.
#                          http://10.0.2.2, which the gate serves from this
#                          host's loopback only)
#   NCZ_PAYLOAD_URL / NCZ_ASSETS_URL   full per-artifact URLs (override)
# A medium pinned to the gate base is a GATE medium; a release medium pins the
# published URLs, which is an operator decision (nothing here uploads).

# ncz_magnetar_prepare ROOT ARCH OUTDIR -> 0 and sets MAGNETAR_* globals.
ncz_magnetar_prepare() {
    local root="$1" arch="$2" out="$3" base_layer base
    base_layer="$root/assets/squashfs/base.squashfs"
    if [ ! -s "$base_layer" ]; then
        echo "[magnetar] FAIL: no base layer at $base_layer (the layers stage builds it)" >&2
        return 1
    fi
    MAGNETAR_DIR="$out"
    mkdir -p "$MAGNETAR_DIR" || return 1
    # stale payload from an earlier image of this run dir must never be served
    rm -f "$MAGNETAR_DIR"/base.squashfs "$MAGNETAR_DIR"/ncz-assets-*.tar.gz \
          "$MAGNETAR_DIR"/ncz-assets-*.tar.gz.sha256 "$MAGNETAR_DIR"/ncz-pool-*.tar.gz \
          "$MAGNETAR_DIR"/ncz-pool-*.tar.gz.sha256 "$MAGNETAR_DIR"/*.part
    MAGNETAR_PAYLOAD_SHA256="$(sha256sum "$base_layer" | awk '{print $1}')"
    if [ -n "${NCZ_PAYLOAD_SHA256:-}" ] && [ "$NCZ_PAYLOAD_SHA256" != "$MAGNETAR_PAYLOAD_SHA256" ]; then
        echo "[magnetar] FAIL: NCZ_PAYLOAD_SHA256=$NCZ_PAYLOAD_SHA256 is not the sha256 of $base_layer ($MAGNETAR_PAYLOAD_SHA256)" >&2
        return 1
    fi
    base="${NCZ_PAYLOAD_BASE_URL:-}"
    if [ -z "$base" ]; then
        base="$(python3 -I - "$root/build/iso/write-usb-image.py" "$arch" <<'PY'
import importlib.util, sys
spec = importlib.util.spec_from_file_location("ncz_write_usb_image", sys.argv[1])
mod = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mod)
print(mod.ncz_gate_serve_payload_base_url(sys.argv[2]))
PY
)" || { echo "[magnetar] FAIL: cannot derive the gate serve base URL" >&2; return 1; }
    fi
    base="${base%/}"
    case "$base" in
        http://*|https://*) ;;
        *) echo "[magnetar] FAIL: NCZ_PAYLOAD_BASE_URL '$base' is not an http(s) URL" >&2; return 1 ;;
    esac
    MAGNETAR_BASE_URL="$base"
    MAGNETAR_PAYLOAD_URL="${NCZ_PAYLOAD_URL:-$base/base.squashfs}"
    MAGNETAR_ASSETS_NAME="ncz-assets-$arch.tar.gz"
    MAGNETAR_ASSETS_URL="${NCZ_ASSETS_URL:-$base/$MAGNETAR_ASSETS_NAME}"
    # Option B (operator 2026-10-26): the offline apt pool is the third
    # pinned artifact, fetched like the other two.
    MAGNETAR_POOL_NAME="ncz-pool-$arch.tar.gz"
    MAGNETAR_POOL_URL="${NCZ_POOL_URL:-$base/$MAGNETAR_POOL_NAME}"
    MAGNETAR_BASE_LAYER="$base_layer"
    return 0
}

# ncz_magnetar_collect IMG -> 0 when the finished medium is a server medium
# whose receipt pins exactly the bytes now in MAGNETAR_DIR (base.squashfs is
# copied there; the bundle was exported by the writer).
ncz_magnetar_collect() {
    local img="$1" receipt="$1.receipt.json"
    [ -f "$receipt" ] || { echo "[magnetar] FAIL: no receipt $receipt" >&2; return 1; }
    cp -f "$MAGNETAR_BASE_LAYER" "$MAGNETAR_DIR/base.squashfs.part" \
        && mv -f "$MAGNETAR_DIR/base.squashfs.part" "$MAGNETAR_DIR/base.squashfs" || return 1
    python3 -I - "$receipt" "$MAGNETAR_DIR" "$MAGNETAR_PAYLOAD_URL" "$MAGNETAR_ASSETS_URL" "$MAGNETAR_POOL_URL" <<'PY'
import hashlib, json, os, sys
receipt, d, purl, aurl, lurl = sys.argv[1:6]
r = json.load(open(receipt))
def sha(p):
    h = hashlib.sha256()
    with open(p, "rb") as fh:
        for b in iter(lambda: fh.read(1 << 20), b""):
            h.update(b)
    return h.hexdigest()
bad = []
if r.get("variant") != "server":
    bad.append(f"receipt variant is {r.get('variant')!r}, not 'server'")
pl = r.get("ncz_payload") or {}
of = pl.get("online_fetch") or {}
if pl.get("server_payload") == "medium":
    # Self-contained server medium (NCZ_SERVER_PAYLOAD=medium): the payload is ON
    # the medium, so there are no URL pins to check. What must hold instead is
    # that the root filesystem really went onto the medium -- the whole point of
    # the mode, and the thing its absence would silently break.
    if "base.squashfs" not in (pl.get("staged_files") or []):
        bad.append("self-contained server medium does not stage base.squashfs")
elif not of:
    bad.append("receipt has no ncz_payload.online_fetch pins")
else:
    if of.get("payload_url") != purl:
        bad.append(f"receipt payload_url {of.get('payload_url')!r} != {purl!r}")
    if of.get("assets_url") != aurl:
        bad.append(f"receipt assets_url {of.get('assets_url')!r} != {aurl!r}")
    if of.get("pool_url") != lurl:
        bad.append(f"receipt pool_url {of.get('pool_url')!r} != {lurl!r}")
    for key, name in (("payload_sha256", of.get("payload_name", "base.squashfs")),
                      ("assets_sha256", of.get("assets_name", "")),
                      ("pool_sha256", of.get("pool_name", ""))):
        p = os.path.join(d, name)
        if not name or not os.path.isfile(p):
            bad.append(f"payload file {p} is missing")
        elif sha(p) != of.get(key):
            bad.append(f"{name}: sha256 {sha(p)} != receipt {key} {of.get(key)}")
if bad:
    for b in bad:
        print("[magnetar] FAIL:", b, file=sys.stderr)
    sys.exit(1)
if pl.get("server_payload") == "medium":
    print("[magnetar] self-contained medium: base.squashfs staged on the medium, no URL pins")
else:
    print(f"[magnetar] payload pinned and present: {of['payload_name']} {of['payload_sha256'][:16]}..., "
          f"{of['assets_name']} {of['assets_sha256'][:16]}..., {of['pool_name']} {of['pool_sha256'][:16]}...")
PY
}

# ncz_desktop_collect IMG -> 0 when the finished medium is a desktop medium
# whose receipt pins exactly the layers now in MAGNETAR_DIR (the writer
# exported them there via NCZ_ASSETS_EXPORT_DIR, like the server bundle).
ncz_desktop_collect() {
    local img="$1" receipt="$1.receipt.json"
    [ -f "$receipt" ] || { echo "[desktop-online] FAIL: no receipt $receipt" >&2; return 1; }
    python3 -I - "$receipt" "$MAGNETAR_DIR" <<'PY'
import hashlib, json, os, sys
receipt, d = sys.argv[1:3]
r = json.load(open(receipt))
def sha(p):
    h = hashlib.sha256()
    with open(p, "rb") as fh:
        for b in iter(lambda: fh.read(1 << 20), b""):
            h.update(b)
    return h.hexdigest()
bad = []
if r.get("variant") != "desktop":
    bad.append(f"receipt variant is {r.get('variant')!r}, not 'desktop'")
pl = r.get("ncz_payload") or {}
of = pl.get("online_fetch") or {}
if not of:
    bad.append("receipt has no ncz_payload.online_fetch pins")
else:
    checks = (("payload_sha256", "base.squashfs"),
              ("desktop_sha256", "desktop.squashfs"),
              ("manifest_sha256", "desktop.overlay-manifest"))
    if of.get("hotfix_name"):
        checks += (("hotfix_sha256", "desktop-hotfix.squashfs"),)
        if of.get("hotfix_manifest_name"):
            checks += (("hotfix_manifest_sha256",
                        "desktop-hotfix.overlay-manifest"),)
    for key, name in checks:
        p = os.path.join(d, name)
        if not os.path.isfile(p):
            bad.append(f"payload file {p} is missing")
        elif sha(p) != of.get(key):
            bad.append(f"{name}: sha256 {sha(p)} != receipt {key} {of.get(key)}")
    if "base.squashfs" in (pl.get("staged_files") or []):
        bad.append("online desktop medium still stages base.squashfs on the medium")
    if of.get("hotfix_name") and "desktop-hotfix.squashfs" in (pl.get("staged_files") or []):
        bad.append("online desktop medium still stages desktop-hotfix.squashfs on the medium")
if bad:
    for b in bad:
        print("[desktop-online] FAIL:", b, file=sys.stderr)
    sys.exit(1)
msg = (f"[desktop-online] layers pinned and present: "
       f"{of['payload_name']} {of['payload_sha256'][:16]}..., "
       f"{of['desktop_name']} {of['desktop_sha256'][:16]}..., "
       f"{of['manifest_name']} {of['manifest_sha256'][:16]}...")
if of.get("hotfix_name"):
    msg += (f", {of['hotfix_name']} {of['hotfix_sha256'][:16]}..."
            + (f", {of['hotfix_manifest_name']} {of['hotfix_manifest_sha256'][:16]}..."
               if of.get("hotfix_manifest_name") else ""))
else:
    msg += ", no hotfix layer (optional)"
print(msg)
PY
}

# ncz_find_image BUILD ARCH SHA VARIANT -> the newest medium of THIS variant.
# The Makefile names every medium ...-<sha>[-<mode>]-<variant>.img. Desktop and
# server media of one commit can share a build dir (a respin, or --only-image
# after the other variant), and an unscoped glob sorted -server.img after
# -desktop.img, so a desktop run scanned, gated and archived the server medium.
ncz_find_image() {
    ls -1 "$1"/ncz-os-"$2"-*-"$3"*-"$4".img 2>/dev/null | tail -1
}

NCZ_CRUN_ENV=(); NCZ_CRUN_MOUNTS=(); NCZ_CRUN_HOSTENV=()
ncz_reset_converged_results() {
    rm -f "$RUN_DIR"/{image.path,payload.result,run-metadata.json,provenance.result,secret-scan.result,sbom-gate.result,sbom-profiles.result,kvm-gate.result}
}

# A resume may name a different image or reuse a payload directory after its
# contents changed. Bind previous verdicts to the measured image and pins.
ncz_record_converged_payload() {
    local img="$1" digest
    shift
    digest="$(sha256sum "$img")" || return 1
    digest="${digest%% *}"
    if ! grep -Fxq "image_sha256=$digest" "$RUN_DIR/payload.result" 2>/dev/null; then
        ncz_reset_converged_results || return 1
    fi
    if ! python3 -I "$ROOT/build/converged-manifest.py" verify-online \
        --receipt "$img.receipt.json" --payload-dir "$MAGNETAR_DIR" --arch "$ARCH" \
        --base-url "$NCZ_DESKTOP_PAYLOAD_BASE_URL" --image-sha256 "$digest" "$@"; then
        ncz_reset_converged_results
        return 1
    fi
    printf 'variant=converged\npayload_mode=online\nimage=%s\nimage_sha256=%s\nbase_url=%s\npublished=no\n' \
        "$img" "$digest" "$NCZ_DESKTOP_PAYLOAD_BASE_URL" > "$RUN_DIR/payload.result" || return 1
    printf '%s\n' "$img" > "$RUN_DIR/image.path"
}

stage_image() {
    local layer
    for layer in base desktop hotfix; do
        if [ "$layer" = hotfix ] && [ ! -e "$LAYERS_DIR/desktop-hotfix.squashfs" ]; then continue; fi
        if [ "$NCZ_VARIANT" = server ] && [ "$layer" != base ]; then continue; fi
        python3 -I "$LAYERPLAN_PY" check --layer "$layer" --arch "$ARCH" --root "$ROOT" \
            --pin "$NCZ_PIN_FILE" --layers-dir "$LAYERS_DIR" || { echo "invalid layer stamp for $layer" >&2; return 1; }
    done
    local log="$1"
    if [ "$NCZ_VARIANT" = converged ]; then
        ncz_reset_converged_results || return 1
        NCZ_PAYLOAD_BASE_URL="$NCZ_DESKTOP_PAYLOAD_BASE_URL" ncz_magnetar_prepare "$ROOT" "$ARCH" "$MAGNETAR_DIR" >>"$log" 2>&1 || return 1
        # The hotfix is optional. Remove the last export and its sidecars so a
        # run resumed after a layer change cannot serve a superseded pair.
        rm -f "$MAGNETAR_DIR"/desktop{,-hotfix}.{squashfs,overlay-manifest}{,.sha256} || return 1
        NCZ_CRUN_HOSTENV=(NCZ_VARIANT=converged NCZ_DESKTOP_PAYLOAD=online
                          "NCZ_DESKTOP_PAYLOAD_BASE_URL=$NCZ_DESKTOP_PAYLOAD_BASE_URL")
        local assignment
        for assignment in "${NCZ_CRUN_HOSTENV[@]}"; do NCZ_CRUN_ENV+=(-e "$assignment"); done
        NCZ_CRUN_ENV+=(-e NCZ_ASSETS_EXPORT_DIR=/work/magnetar-payload)
        NCZ_CRUN_HOSTENV+=("NCZ_ASSETS_EXPORT_DIR=$MAGNETAR_DIR")
        NCZ_CRUN_MOUNTS=(-v "$MAGNETAR_DIR":/work/magnetar-payload)
    elif [ "$NCZ_VARIANT" = server ]; then
        # Magnetar: pin the payload BEFORE the medium exists (ncz_magnetar_prepare above).
        if ! ncz_magnetar_prepare "$ROOT" "$ARCH" "$MAGNETAR_DIR" >>"$log" 2>&1; then
            tail -3 "$log" >&2; return 1
        fi
        echo "[image] Magnetar server medium: payload ${MAGNETAR_PAYLOAD_URL} (sha256 ${MAGNETAR_PAYLOAD_SHA256}), assets ${MAGNETAR_ASSETS_URL}, pool ${MAGNETAR_POOL_URL}"
        local -a srv=(NCZ_VARIANT=server "NCZ_PAYLOAD_URL=$MAGNETAR_PAYLOAD_URL"
                      "NCZ_PAYLOAD_SHA256=$MAGNETAR_PAYLOAD_SHA256" "NCZ_ASSETS_URL=$MAGNETAR_ASSETS_URL"
                      "NCZ_POOL_URL=$MAGNETAR_POOL_URL")
        [ -n "${NCZ_GATE_SERVER_HOST:-}" ] && srv+=("NCZ_GATE_SERVER_HOST=$NCZ_GATE_SERVER_HOST")
        local kv
        NCZ_CRUN_ENV=(); for kv in "${srv[@]}"; do NCZ_CRUN_ENV+=(-e "$kv"); done
        NCZ_CRUN_ENV+=(-e NCZ_ASSETS_EXPORT_DIR=/work/magnetar-payload)
        NCZ_CRUN_MOUNTS=(-v "$MAGNETAR_DIR":/work/magnetar-payload)
        NCZ_CRUN_HOSTENV=("${srv[@]}" "NCZ_ASSETS_EXPORT_DIR=$MAGNETAR_DIR")
    elif [ "$NCZ_VARIANT" = desktop ] && [ "${NCZ_DESKTOP_PAYLOAD:-medium}" = online ]; then
        # Desktop online (NCZ_DESKTOP_PAYLOAD=online): the root layers leave the
        # medium and are published files pinned by URL + sha256. The writer
        # computes the pins from the staged payload node and exports the layer
        # bytes to MAGNETAR_DIR for the secret scan, the provenance gate and
        # the KVM gate. The URL is a build-time parameter (default: the KVM
        # gate's own serve base; a release wrapper pins the published https
        # host). Nothing here publishes.
        local base
        base="${NCZ_DESKTOP_PAYLOAD_BASE_URL:-$(python3 -I - "$ROOT/build/iso/write-usb-image.py" "$ARCH" <<'PY'
import importlib.util, sys
spec = importlib.util.spec_from_file_location("ncz_write_usb_image", sys.argv[1])
mod = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mod)
print(mod.ncz_gate_serve_payload_base_url(sys.argv[2]))
PY
)}" || { echo "[desktop-online] FAIL: cannot derive the gate serve base URL" >&2; return 1; }
        base="${base%/}"
        case "$base" in
            http://*|https://*) ;;
            *) echo "[desktop-online] FAIL: NCZ_DESKTOP_PAYLOAD_BASE_URL '$base' is not an http(s) URL" >&2; return 1 ;;
        esac
        local burl="${NCZ_BASE_URL:-$base/base.squashfs}"
        local durl="${NCZ_DESKTOP_URL:-$base/desktop.squashfs}"
        local murl="${NCZ_DESKTOP_MANIFEST_URL:-$base/desktop.overlay-manifest}"
        # The hotfix layer is OPTIONAL: it exists only when the build produced
        # it (assets/squashfs/desktop-hotfix.squashfs, staged into the payload
        # node by stage-ncz-payload.py). Inject its URL only when the layer is
        # actually present; never pin a missing layer.
        local hf_present=0
        [ -f "$ROOT/assets/squashfs/desktop-hotfix.squashfs" ] && hf_present=1
        local -a desp=("NCZ_DESKTOP_PAYLOAD=online" "NCZ_BASE_URL=$burl"
                       "NCZ_DESKTOP_URL=$durl" "NCZ_DESKTOP_MANIFEST_URL=$murl")
        if [ "$hf_present" = 1 ]; then
            if [ -n "${NCZ_DESKTOP_HOTFIX_URL:-}" ]; then
                local hurl="$NCZ_DESKTOP_HOTFIX_URL"
                local hfurl="${NCZ_DESKTOP_HOTFIX_MANIFEST_URL:-$base/desktop-hotfix.overlay-manifest}"
            else
                local hurl="$base/desktop-hotfix.squashfs"
                local hfurl="$base/desktop-hotfix.overlay-manifest"
            fi
            echo "[image] Desktop online medium: base ${burl}, desktop ${durl}, manifest ${murl}, hotfix ${hurl} (+ ${hfurl}) (sha256 pinned by the writer)"
            desp+=("NCZ_DESKTOP_HOTFIX_URL=$hurl"
                   "NCZ_DESKTOP_HOTFIX_MANIFEST_URL=$hfurl")
        else
            echo "[image] Desktop online medium: base ${burl}, desktop ${durl}, manifest ${murl}, no hotfix layer (sha256 pinned by the writer)"
        fi
        local kv
        NCZ_CRUN_ENV=(); for kv in "${desp[@]}"; do NCZ_CRUN_ENV+=(-e "$kv"); done
        NCZ_CRUN_ENV+=(-e NCZ_ASSETS_EXPORT_DIR=/work/magnetar-payload)
        mkdir -p "$MAGNETAR_DIR" || { echo "[desktop-online] FAIL: cannot create $MAGNETAR_DIR" >&2; return 1; }
        NCZ_CRUN_MOUNTS=(-v "$MAGNETAR_DIR":/work/magnetar-payload)
        NCZ_CRUN_HOSTENV=("${desp[@]}" "NCZ_ASSETS_EXPORT_DIR=$MAGNETAR_DIR")
    fi
    NCZ_CRUN_STAGE=image ncz_container_run "make image ARCH=$ARCH BUILD_SHA=$GIT_SHA"
    local mrc=$?
    NCZ_CRUN_ENV=(); NCZ_CRUN_MOUNTS=(); NCZ_CRUN_HOSTENV=()
    [ "$mrc" = 0 ] || return "$mrc"
    # Resolve and record the image path HERE: the provenance gate now runs BEFORE
    # kvm-gate and needs the path, so it can no longer be written by the KVM gate.
    local img="${IMAGE_ARG:-}"
    if [ -z "$img" ]; then
        img="$(ncz_find_image "$BUILD" "$ARCH" "$GIT_SHA" "$NCZ_VARIANT")"
    fi
    if [ -z "$img" ] || [ ! -f "$img" ]; then
        echo "[image] FAIL: no image found for $ARCH $GIT_SHA" >&2
        return 1
    fi
    if [ "$NCZ_VARIANT" != converged ]; then printf '%s\n' "$img" > "$RUN_DIR/image.path"; fi
    echo "[image] $img"
    if [ "$NCZ_VARIANT" = converged ]; then
        ncz_sudo find "$MAGNETAR_DIR" -xdev -exec chown -h "$(id -u):$(id -g)" {} + || return 1
        rm -f "$img.gates.json" || return 1
        ncz_record_converged_payload "$img" --base-sha256 "$MAGNETAR_PAYLOAD_SHA256" || return 1
    elif [ "$NCZ_VARIANT" = server ]; then
        # the writer ran as root in the container: hand the exported bundle back
        ncz_sudo find "$MAGNETAR_DIR" -xdev -exec chown -h "$(id -u):$(id -g)" {} + 2>/dev/null || true
        ncz_magnetar_collect "$img"
        [ "${PIPESTATUS[0]}" = 0 ] || return 1
        { printf 'variant=server\nimage=%s\npayload_url=%s\npayload_sha256=%s\nassets_url=%s\nassets_sha256=%s\npool_url=%s\npool_sha256=%s\nbase_url=%s\npublished=no\nat=%s\n' \
            "$img" "$MAGNETAR_PAYLOAD_URL" "$MAGNETAR_PAYLOAD_SHA256" "$MAGNETAR_ASSETS_URL" \
            "$(awk '{print $1}' "$MAGNETAR_DIR/$MAGNETAR_ASSETS_NAME.sha256")" "$MAGNETAR_POOL_URL" \
            "$(awk '{print $1}' "$MAGNETAR_DIR/$MAGNETAR_POOL_NAME.sha256")" "$MAGNETAR_BASE_URL" "$(date -u +%s)"; } \
            > "$RUN_DIR/payload.result"
    elif [ "$NCZ_VARIANT" = desktop ] && [ "${NCZ_DESKTOP_PAYLOAD:-medium}" = online ]; then
        ncz_sudo find "$MAGNETAR_DIR" -xdev -exec chown -h "$(id -u):$(id -g)" {} + 2>/dev/null || true
        ncz_desktop_collect "$img"
        [ "${PIPESTATUS[0]}" = 0 ] || return 1
        { printf 'variant=desktop\npayload_mode=online\nimage=%s\nbase_url=%s\npublished=no\nat=%s\n' \
            "$img" "$base" "$(date -u +%s)"; } > "$RUN_DIR/payload.result"
    fi
    return 0
}

# ---------------------------------------------------------------------------
# Stage 75 -- shipped-artifact credential scan (MANDATORY image-build gate)
# ---------------------------------------------------------------------------
# Preview2 shipped arm64 only because this scan was run BY HAND; amd64 was
# never scanned at all.  It is a stage now: it reads the finished image
# read-only, extracts every shipped byte (each squashfs layer, every
# initrd/initramfs cpio segment, the rescue rootfs tar.zst, every .deb
# data/control archive in every pool and cache on the image) and matches the
# extracted text against a salted-SHA-256 hash list plus a token-shape scan.
#
# FAIL CLOSED: no hash list, an unreadable layer or a scanner crash all fail
# the build.  The hash list is the ONLY way the hashed half can run, and the
# build host never holds a plaintext secret -- the operator generates the list
# on a trusted machine with build/make-secret-hashes.py and copies just the
# digests to ~/.config/ncz/secret-hashes.json, outside every git tree.
#
# The scanner needs unsquashfs and zstd on this host (checked in preflight).
stage_secret_scan() {
    local log="$1"
    local img; img="$(cat "$RUN_DIR/image.path" 2>/dev/null || true)"
    [ -n "$img" ] || img="${IMAGE_ARG:-}"
    if [ -z "$img" ]; then
        img="$(ncz_find_image "$BUILD" "$ARCH" "$GIT_SHA" "$NCZ_VARIANT")"
    fi
    [ -n "$img" ] && [ -f "$img" ] || { echo "[secret-scan] FAIL: no image found for $ARCH $GIT_SHA" >&2; return 1; }
    local hashf
    hashf="$(ncz_site_value NCZ_SECRET_HASHES_FILE secret-hashes-file)"
    [ -n "$hashf" ] || hashf="${XDG_CONFIG_HOME:-$HOME/.config}/ncz/secret-hashes.json"
    if [ "${NCZ_SECRET_SCAN:-}" = skip ]; then
        echo "[secret-scan] SKIPPED by NCZ_SECRET_SCAN=skip -- this image is NOT cleared" \
             "for release; the archive stage will refuse it" >&2
        printf 'gate=secret-scan\nresult=SKIP\nreason=NCZ_SECRET_SCAN=skip\nat=%s\n' \
            "$(date -u +%s)" > "$RUN_DIR/secret-scan.result"
        return 0
    fi
    # The digests are operator data: they live outside every git worktree, so
    # a review or export of the tree can never pick them up.
    local root_real hash_real
    root_real="$(realpath -m "$ROOT")"; hash_real="$(realpath -m "$hashf")"
    case "$hash_real/" in
        "$root_real"/*)
            echo "[secret-scan] FAIL: the hash list $hashf is inside the repository;" \
                 "keep it under ~/.config/ncz/ (or NCZ_SECRET_HASHES_FILE outside the tree)" >&2
            return 1 ;;
    esac
    # Say which half can run before doing any work: the operator must never
    # have to read a stack trace to learn the hash list is missing.
    if [ ! -f "$hashf" ]; then
        echo "[secret-scan] FAIL: no hash list at $hashf" >&2
        echo "[secret-scan]   run build/make-secret-hashes.py on a TRUSTED machine and copy" >&2
        echo "[secret-scan]   only the resulting digests to ~/.config/ncz/secret-hashes.json (or set" >&2
        echo "[secret-scan]   NCZ_SECRET_HASHES_FILE).  NCZ_SECRET_SCAN=skip builds an image that" >&2
        echo "[secret-scan]   is never archived or released." >&2
        return 1
    fi
    local receipt="$RUN_DIR/secret-scan.receipt.json"
    local work="$RUN_DIR/secret-scan-work"
    mkdir -p "$work"
    local extra=()
    # Tests only (build/test-shipped-secret-scan.sh drives the stage against a
    # fixture image); a real build never sets these.
    [ -n "${NCZ_SECRET_SCAN_ALLOW_DETACHED:-}" ] && extra+=(--allow-detached)
    local t0 t1
    t0="$(date -u +%s)"
    # A server medium carries no layer (--variant server checks that against its
    # receipt); its payload ships off the medium and is scanned on its own.
    [ "$NCZ_VARIANT" = server ] && extra+=(--variant server)
    [ "$NCZ_VARIANT" = converged ] && extra+=(--variant converged)
    # An online desktop medium carries no layer either; its layers are scanned
    # below as the off-medium payload (the provenance gate treats it the same).
    [ "$NCZ_VARIANT" = desktop ] && [ "${NCZ_DESKTOP_PAYLOAD:-medium}" = online ] && \
        extra+=(--variant desktop-online)
    TMPDIR="$work" python3 -I "$ROOT/build/scan-shipped-secrets.py" \
        --image "$img" --hash-file "$hashf" --receipt "$receipt" \
        --work-dir "$work" --require-hashes --jobs "${JOBS:-$(nproc)}" \
        "${extra[@]}"
    local rc="${PIPESTATUS[0]}"
    local preceipt="$RUN_DIR/secret-scan-payload.receipt.json" prc=0
    if [ "$NCZ_VARIANT" = converged ] && [ "$rc" = 0 ]; then
        # Recheck the pins on resume; scan every file from the verified list,
        # including both overlay manifests and the two server archives.
        local verified name
        local -a payload_args=()
        if verified="$(python3 -I "$ROOT/build/converged-manifest.py" verify-online \
                --receipt "$img.receipt.json" --payload-dir "$MAGNETAR_DIR" --arch "$ARCH")"; then
            while IFS= read -r name; do
                payload_args+=(--payload "$MAGNETAR_DIR/$name")
            done <<<"$verified"
            TMPDIR="$work" python3 -I "$ROOT/build/scan-shipped-secrets.py" \
                "${payload_args[@]}" --hash-file "$hashf" --receipt "$preceipt" \
                --work-dir "$work" --require-hashes --jobs "${JOBS:-$(nproc)}" || rc=$?
        else
            rc=1
        fi
    fi
    # A self-contained (medium) server medium carries its payload ON the medium
    # and the --variant server scan already covered it; there is no off-medium
    # payload dir to scan.
    if [ "$NCZ_VARIANT" = server ] && [ "$rc" = 0 ] && [ "${NCZ_SERVER_PAYLOAD:-online}" != medium ]; then
        local -a pay=()
        local pf
        for pf in "$MAGNETAR_DIR/base.squashfs" "$MAGNETAR_DIR/ncz-assets-$ARCH.tar.gz" "$MAGNETAR_DIR/ncz-pool-$ARCH.tar.gz"; do
            [ -f "$pf" ] && pay+=(--payload "$pf")
        done
        if [ "${#pay[@]}" != 6 ]; then
            echo "[secret-scan] FAIL: the Magnetar payload is incomplete in $MAGNETAR_DIR (need base.squashfs, the asset bundle and the offline apt pool; run the image stage)" >&2
            prc=1
        else
            TMPDIR="$work" python3 -I "$ROOT/build/scan-shipped-secrets.py" \
                "${pay[@]}" --hash-file "$hashf" --receipt "$preceipt" \
                --work-dir "$work" --require-hashes --jobs "${JOBS:-$(nproc)}"
            prc="${PIPESTATUS[0]}"
        fi
        [ "$prc" = 0 ] || rc=1
    fi
    # Desktop online (NCZ_DESKTOP_PAYLOAD=online): the root layers ship OFF the
    # medium, so they get the same off-medium scan as the Magnetar payload.
    # The default desktop medium carries them on the medium (already covered by
    # the --variant scan) and skips this.
    local dpay=() dpf
    if [ "$NCZ_VARIANT" = desktop ] && [ "$rc" = 0 ] && [ "${NCZ_DESKTOP_PAYLOAD:-medium}" = online ]; then
        # base/desktop/manifest are required; the hotfix pair is added
        # atomically only when the build produced both files (it is optional,
        # like on the medium). Each file contributes two array elements
        # (--payload <path>), so three files give 6 and five give 10. A
        # partial pair (one file present, the other missing) is incomplete
        # and fails.
        local dexp=6
        for dpf in "$MAGNETAR_DIR/base.squashfs" "$MAGNETAR_DIR/desktop.squashfs" "$MAGNETAR_DIR/desktop.overlay-manifest"; do
            [ -f "$dpf" ] && dpay+=(--payload "$dpf")
        done
        if [ -f "$MAGNETAR_DIR/desktop-hotfix.squashfs" ] && [ -f "$MAGNETAR_DIR/desktop-hotfix.overlay-manifest" ]; then
            dpay+=(--payload "$MAGNETAR_DIR/desktop-hotfix.squashfs"
                   --payload "$MAGNETAR_DIR/desktop-hotfix.overlay-manifest")
            dexp=10
        elif [ -f "$MAGNETAR_DIR/desktop-hotfix.squashfs" ] || [ -f "$MAGNETAR_DIR/desktop-hotfix.overlay-manifest" ]; then
            echo "[secret-scan] FAIL: the desktop online hotfix pair is partial in $MAGNETAR_DIR (need both desktop-hotfix.squashfs and desktop-hotfix.overlay-manifest, or neither; run the image stage)" >&2
            prc=1
        fi
        if [ "${#dpay[@]}" != "$dexp" ]; then
            echo "[secret-scan] FAIL: the desktop online layers are incomplete in $MAGNETAR_DIR (need base.squashfs, desktop.squashfs and desktop.overlay-manifest; plus the optional desktop-hotfix.squashfs and desktop-hotfix.overlay-manifest pair when present; run the image stage)" >&2
            prc=1
        elif [ "$prc" = 0 ]; then
            TMPDIR="$work" python3 -I "$ROOT/build/scan-shipped-secrets.py" \
                "${dpay[@]}" --hash-file "$hashf" --receipt "$preceipt" \
                --work-dir "$work" --require-hashes --jobs "${JOBS:-$(nproc)}"
            prc="${PIPESTATUS[0]}"
        fi
        [ "$prc" = 0 ] || rc=1
    fi
    t1="$(date -u +%s)"
    # Keep the work dir only when the operator asked for it: a clean run must
    # leave no extracted payload behind on the build host.
    if [ "${KEEP_WORK:-0}" != 1 ]; then
        chmod -R u+rwX "$work" 2>/dev/null || true
        rm -rf "$work" 2>/dev/null || true
    fi
    if [ "$rc" != 0 ]; then
        echo "[secret-scan] FAIL: the shipped artifact is not shippable (rc=$rc); receipt: $receipt" >&2
        return 1
    fi
    { printf 'gate=secret-scan\nresult=PASS\nimage=%s\nsha256=%s\nhash_list=%s\nelapsed_seconds=%s\nat=%s\n' \
        "$img" "$(sha256sum "$img" | awk '{print $1}')" "sha256:$(sha256sum "$hashf" | awk '{print $1}')" "$((t1 - t0))" "$(date -u +%s)"
      if [ "$NCZ_VARIANT" = converged ]; then
          printf 'variant=converged\npayload_receipt=%s\n' "$preceipt"
      elif [ "$NCZ_VARIANT" = server ]; then
          printf 'variant=server\npayload_receipt=%s\n' "$preceipt"
          for pf in "$MAGNETAR_DIR/base.squashfs" "$MAGNETAR_DIR/ncz-assets-$ARCH.tar.gz" "$MAGNETAR_DIR/ncz-pool-$ARCH.tar.gz"; do
              printf 'payload=%s sha256=%s\n' "$(basename "$pf")" "$(sha256sum "$pf" | awk '{print $1}')"
          done
      fi; } > "$RUN_DIR/secret-scan.result"
    echo "[secret-scan] PASS ($((t1 - t0))s) receipt: $receipt"
    return 0
}

# ---------------------------------------------------------------------------
# Stage 85 -- SPDX inventory and package review
# ---------------------------------------------------------------------------
stage_sbom_gate() {
    local log="$1" rc=0
    local source="$LAYERS_DIR"
    [ "$NCZ_VARIANT" = converged ] && source="$MAGNETAR_DIR"
    NCZ_RUN_DIR="$RUN_DIR" NCZ_LAYERS_DIR="$source" \
        NCZ_VARIANT="$NCZ_VARIANT" NCZ_TARGET_ARCH="$ARCH" \
        bash "$ROOT/build/sbom-gate.sh" || rc=$?
    if [ "$rc" != 0 ]; then
        printf 'gate=sbom-gate\nresult=FAIL\n' > "$RUN_DIR/sbom-gate.result"
        return "$rc"
    fi
    return 0
}

# ---------------------------------------------------------------------------
# Stage 90 -- KVM gate (includes the installer UI/screens check)
# ---------------------------------------------------------------------------
# HARD RULE (operator 2026-12-16): an online image's payload must already be
# uploaded and live at its published base URL BEFORE the KVM gate runs. The
# gate's local HTTP server would otherwise hide a missing upload: every gate
# passes, the image is released, and the install then fails at the base fetch
# (the 2026-12-07 incident). There is no override: upload the payload (secret
# scan and sbom gate have already passed by this stage), then resume with
# --resume-from kvm-gate. A self-contained server medium has no URL and is exempt.
ncz_require_payload_published() {
    local result="$RUN_DIR/payload.result" base
    [ "${NCZ_VARIANT:-}" = server ] && [ "${NCZ_SERVER_PAYLOAD:-online}" = medium ] && return 0
    [ "${NCZ_VARIANT:-}" = desktop ] && [ "${NCZ_DESKTOP_PAYLOAD:-medium}" = medium ] && return 0
    base="$(sed -n 's/^base_url=//p' "$result" 2>/dev/null | head -1)"
    if [ -z "$base" ]; then
        echo "[kvm-gate] FAIL: no base_url in $result; cannot prove the payload is published" >&2
        return 1
    fi
    if ! python3 -I "$ROOT/build/check-payload-published.py" --payload-dir "$MAGNETAR_DIR" --base-url "$base"; then
        echo "[kvm-gate] FAIL: the payload in $MAGNETAR_DIR is not live at $base." >&2
        echo "[kvm-gate] Upload it to R2 first (payload/<id>/<arch>/), then rerun with --resume-from kvm-gate." >&2
        return 1
    fi
    sed -i.bak 's/^published=.*/published=yes/' "$result" && rm -f "$result.bak"
}

stage_kvm_gate() {
    local log="$1"
    local img; img="$(cat "$RUN_DIR/image.path" 2>/dev/null || true)"
    [ -n "$img" ] || img="${IMAGE_ARG:-}"
    if [ -z "$img" ]; then
        img="$(ncz_find_image "$BUILD" "$ARCH" "$GIT_SHA" "$NCZ_VARIANT")"
    fi
    [ -n "$img" ] && [ -f "$img" ] || { echo "[kvm-gate] FAIL: no image found for $ARCH $GIT_SHA (pass --image)" >&2; return 1; }
    ncz_require_payload_published || return 1
    local pyvenv="/root/ncz-pyte-venv"
    if ! [ -x "$pyvenv/bin/python" ]; then
        if [ "$OFFLINE" = "1" ]; then
            echo "[kvm-gate] WARN: --offline; cannot create the pyte venv (UI check may FAIL)"
        else
            echo "[kvm-gate] creating $pyvenv for the UI check"
            ncz_sudo python3 -m venv "$pyvenv" >>"$log" 2>&1 && \
              ncz_sudo "$pyvenv/bin/pip" install --quiet pyte >>"$log" 2>&1 || true
        fi
    fi
    local work="${KVM_INSTALL_WORKDIR:-$RUN_DIR/kvm-gate}"
    mkdir -p "$work"
    # NCZ_CHOWN_BACK is the invoking user for the chown-back trap inside the
    # gate: passed on the sudo command line (not the environment) because sudo's
    # env_reset would otherwise drop it.  It keeps the run dir deletable by the
    # build user after the gate (2026-10-11).
    local invoker; invoker="$(id -u):$(id -g)"
    if [ "$NCZ_VARIANT" = converged ]; then
        stage_kvm_gate_converged "$img" "$work" "$invoker" "${NCZ_PYTE_PYTHON:-$pyvenv/bin/python}"
        return $?
    fi
    if [ "$NCZ_VARIANT" = server ]; then
        stage_kvm_gate_server "$log" "$img" "$work" "$invoker" "$pyvenv"
        return $?
    fi
    # The gate's own output is captured once and echoed: run_stage() tees the
    # stage's stdout into the stage log, so the verdict is grepped from the
    # capture instead of re-reading the log (which run_stage writes only after
    # this function returns).
    local gate_out
    # The assignments scope the helper process; the quoted remote command gets
    # the same values explicitly because ncz_sudo_bash crosses a privilege boundary.
    # shellcheck disable=SC2097,SC2098
    gate_out="$( cd "$ROOT" && ARCH="$ARCH" TMPDIR="$RUN_DIR/tmp" \
        NCZ_PYTE_PYTHON="${NCZ_PYTE_PYTHON:-$pyvenv/bin/python}" \
        ncz_sudo_bash "ARCH=$ARCH TMPDIR='$RUN_DIR/tmp' HOME='$HOME' NCZ_CHOWN_BACK='$invoker' NCZ_PYTE_PYTHON='${NCZ_PYTE_PYTHON:-$pyvenv/bin/python}' NCZ_GATE_SERVER_ONLINE='${NCZ_GATE_SERVER_ONLINE:-}' NCZ_UI_CHECK_SECS='${NCZ_UI_CHECK_SECS:-}' NCZ_GATE_PROFILE='${NCZ_GATE_PROFILE:-}' NCZ_UI_CHECK_PROFILE='${NCZ_UI_CHECK_PROFILE:-}' bash build/kvm-install-gate-gpt.sh '$img' '$work'" 2>&1 )"
    local rc=$?
    printf '%s\n' "$gate_out"
    [ "$rc" = 0 ] || return "$rc"
    grep -q '^GATE PASS (phase 1+2):' <<<"$gate_out" &&
        grep -q '^[[:space:]]*UI CHECK PASS ' <<<"$gate_out" || return 1
    # Default-kernel gate (operator 2026-11-12 01:35Z item 3): FAIL unless the
    # boot evidence in this run proves the image default kernel is the 7.3.4
    # kernel named in assets/kernel/default-kernel.json (one source of truth).
    bash "$ROOT/build/check-default-kernel.sh" --arch "$ARCH" --run-dir "$RUN_DIR" || return $?
    # T2 DKMS gate (operator ORDER #27(2), 2026-11-14): on amd64 the gate run
    # forces post-install/56-t2-dkms.sh's build (ncz_t2_dkms_force=1 on the
    # Install entry -> preseed/late.sh exports NCZ_T2_DKMS_FORCE=1) so this
    # can assert t2gmux.ko/t2smc.ko exist for the shipped kernel. Not
    # applicable on arm64 (T2 DKMS is amd64-only).
    bash "$ROOT/build/check-t2-dkms-modules.sh" --arch "$ARCH" --run-dir "$RUN_DIR" || return $?
    # Install-option sets: the gate above answers the component dialog with
    # every option selected; these install and boot the image again with
    # options unticked (rescue partition + management container off, then
    # every option off) and once over a disk that held an older install (btrfs
    # root over old ext4 signatures), each in its own work dir. build/kvm-install-gate-matrix.sh
    # names the sets; NCZ_KVM_GATE_VARIANTS overrides the list ("all" = every set).
    local sets mrc=0
    sets="${NCZ_KVM_GATE_VARIANTS:-norescue minimal stalefs}"
    echo "[kvm-gate] install-option sets: $sets"
    local set_out
    set_out="$( cd "$ROOT" && ncz_sudo_bash "ARCH=$ARCH TMPDIR='$RUN_DIR/tmp' HOME='$HOME' NCZ_CHOWN_BACK='$invoker' NCZ_KVM_GATE_VARIANTS='$sets' NCZ_UI_CHECK_SECS='${NCZ_UI_CHECK_SECS:-}' bash build/kvm-install-gate-matrix.sh '$img' '$work-options'" 2>&1 )"
    mrc=$?
    printf '%s\n' "$set_out"
    if [ "$mrc" != 0 ] || ! grep -q '^MATRIX PASS' <<<"$set_out"; then
        echo "[kvm-gate] FAIL: an install-option set failed (see $work-options/matrix.tsv)" >&2
        return 1
    fi
    local digest
    digest=$(sha256sum "$img") || return 1
    { printf 'gate=kvm\nresult=PASS\nui=PASS\noptions=%s\nimage=%s\nsha256=%s\nat=%s\n' \
        "$(echo "$sets" | tr ' ' ',')" "$img" "${digest%% *}" "$(date -u +%s)"; } > "$RUN_DIR/kvm-gate.result"
}

# Each profile gets the standard gate evidence layout under its own run
# directory. Both boots start with the same image and payload bytes.
# shellcheck disable=SC2329 # called from the dynamically dispatched KVM stage
stage_kvm_gate_converged() {
    local img="$1" work="$2" invoker="$3" python="$4" profile run log digest components fs
    printf 'gate=kvm\nvariant=converged\nresult=FAIL\n' > "$RUN_DIR/kvm-gate.result"
    for fs in ext4 btrfs; do
      for profile in desktop server; do
        run="$work/$fs/$profile"
        mkdir -p "$run/logs" || return 1
        log="$run/logs/kvm-install.log"
        components=rescue-partition
        [ "$profile" != desktop ] || components=desktop,mgmt-container,rescue-partition
        ncz_sudo_bash 'exec "$@"' gate env "ARCH=$ARCH" "TMPDIR=$RUN_DIR/tmp" "HOME=$HOME" \
            "NCZ_CHOWN_BACK=$invoker" "NCZ_PYTE_PYTHON=$python" "NCZ_GATE_PROFILE=$profile" \
            "NCZ_UI_CHECK_PROFILE=$profile" "NCZ_GATE_PROFILE_PAYLOAD=$MAGNETAR_DIR" \
            "DISK_GB=${DISK_GB:-64}" "NCZ_GATE_COMPONENTS=$components" "NCZ_GATE_FS=$fs" NCZ_GATE_UI_CHECK=1 NCZ_SKIP_UI_CHECK=0 \
            "NCZ_UI_CHECK_SECS=${NCZ_UI_CHECK_SECS:-}" \
            bash "$ROOT/build/kvm-install-gate-gpt.sh" "$img" "$run/kvm-gate" > "$log" 2>&1 || {
            cat "$log"; return 1
        }
        cat "$log"
        grep -q '^GATE PASS ' "$log" && grep -q 'UI CHECK PASS' "$log" || return 1
        bash "$ROOT/build/check-default-kernel.sh" --arch "$ARCH" --flavour "$profile" --run-dir "$run" || return 1
        bash "$ROOT/build/check-t2-dkms-modules.sh" --arch "$ARCH" --run-dir "$run" || return 1
      done
    done
    # Reinstall over the ext4 desktop system installed above, on NVMe. An empty
    # target disk cannot show an erase that fails on a used one.
    run="$work/reinstall/desktop"
    mkdir -p "$run/logs" || return 1
    log="$run/logs/kvm-install.log"
    ncz_sudo_bash 'exec "$@"' gate env "ARCH=$ARCH" "TMPDIR=$RUN_DIR/tmp" "HOME=$HOME" \
        "NCZ_CHOWN_BACK=$invoker" "NCZ_PYTE_PYTHON=$python" NCZ_GATE_PROFILE=desktop \
        NCZ_UI_CHECK_PROFILE=desktop "NCZ_GATE_PROFILE_PAYLOAD=$MAGNETAR_DIR" \
        NCZ_GATE_COMPONENTS=desktop,mgmt-container,rescue-partition NCZ_GATE_FS=btrfs \
        "NCZ_GATE_REINSTALL_FROM=$work/ext4/desktop/kvm-gate/target.qcow2" NCZ_GATE_UI_CHECK=0 \
        bash "$ROOT/build/kvm-install-gate-gpt.sh" "$img" "$run/kvm-gate" > "$log" 2>&1 || {
        cat "$log"; return 1
    }
    cat "$log"
    grep -q '^GATE PASS ' "$log" && grep -q '^  reinstall: old ESP, rescue and root cleared' "$log" || return 1
    digest="$(sha256sum "$img")" || return 1
    printf 'gate=kvm\nresult=PASS\nreinstall=PASS\nvariant=converged\nprofiles=desktop,server\nfilesystems=ext4,btrfs\ndesktop=PASS\nserver=PASS\nui=PASS\nimage=%s\nsha256=%s\nat=%s\n' \
        "$img" "${digest%% *}" "$(date -u +%s)" > "$RUN_DIR/kvm-gate.result"
}

# Magnetar server medium: it carries no desktop payload, so the desktop full
# gate and the desktop option sets cannot install it. The server sets do: the
# gate reads the pins back off the medium, serves base.squashfs + the asset
# bundle from MAGNETAR_DIR on its own local HTTP server (stopped by PID on
# exit), installs and boots; the negative set proves a stopped server fails
# loud and bounded with nothing installed. The server set also runs the
# installer UI check in its server mode (a Magnetar Server medium names its
# edition and shows no component dialog), so it needs the pyte interpreter
# ($5, the venv provisioned above) on the sudo line like the desktop gate:
# sudo's env_reset drops anything that is not on it.
stage_kvm_gate_server() {
    local log="$1" img="$2" work="$3" invoker="$4" pyvenv="${5:-/root/ncz-pyte-venv}" sets mrc
    local medium=0 assets="" pool=""
    [ "${NCZ_SERVER_PAYLOAD:-online}" = medium ] && medium=1
    if [ "$medium" = 1 ]; then
        # Self-contained medium: the installer reads the payload from the
        # medium itself, so the gate boots it with no HTTP payload server and
        # the static server-medium set (the matrix's online set list does not
        # apply here).
        sets=server-medium
        if [ ! -f "$MAGNETAR_DIR/base.squashfs" ]; then
            echo "[kvm-gate] FAIL: base.squashfs missing in $MAGNETAR_DIR (run the image stage)" >&2
            return 1
        fi
    else
        sets="${NCZ_KVM_GATE_SERVER_SETS:-server server-offline-negative}"
        for required in server server-offline-negative; do
            printf '%s\n' "$sets" | tr '[:space:]' '\n' | grep -Fx "$required" >/dev/null || {
                echo "[kvm-gate] FAIL: missing required server set $required" >&2
                return 1
            }
        done
        assets="$MAGNETAR_DIR/ncz-assets-$ARCH.tar.gz"; pool="$MAGNETAR_DIR/ncz-pool-$ARCH.tar.gz"
        if [ ! -f "$MAGNETAR_DIR/base.squashfs" ] || [ ! -f "$assets" ] || [ ! -f "$pool" ]; then
            echo "[kvm-gate] FAIL: Magnetar payload missing in $MAGNETAR_DIR (run the image stage)" >&2
            return 1
        fi
    fi
    echo "[kvm-gate] Magnetar server sets: $sets (payload from $MAGNETAR_DIR)"
    local set_out
    set_out="$( cd "$ROOT" && ncz_sudo_bash "ARCH=$ARCH TMPDIR='$RUN_DIR/tmp' HOME='$HOME' NCZ_CHOWN_BACK='$invoker' NCZ_PYTE_PYTHON='${NCZ_PYTE_PYTHON:-$pyvenv/bin/python}' NCZ_KVM_GATE_VARIANTS='$sets' NCZ_GATE_SERVER_PAYLOAD='$MAGNETAR_DIR/base.squashfs' NCZ_GATE_SERVER_ASSETS='$assets' NCZ_GATE_SERVER_POOL='$pool' NCZ_GATE_SERVER_ONLINE='${NCZ_GATE_SERVER_ONLINE:-}' NCZ_UI_CHECK_SECS='${NCZ_UI_CHECK_SECS:-}' bash build/kvm-install-gate-matrix.sh '$img' '$work-options'" 2>&1 )"
    mrc=$?
    printf '%s\n' "$set_out"
    if [ "$mrc" != 0 ] || ! grep -q '^MATRIX PASS' <<<"$set_out"; then
        echo "[kvm-gate] FAIL: a Magnetar server set failed (see $work-options/matrix.tsv)" >&2
        return 1
    fi
    local digest
    digest=$(sha256sum "$img") || return 1
    { printf 'gate=kvm\nresult=PASS\nvariant=server\nui=PASS\noptions=%s\nimage=%s\nsha256=%s\nat=%s\n' \
        "$(echo "$sets" | tr ' ' ',')" "$img" "${digest%% *}" "$(date -u +%s)"; } > "$RUN_DIR/kvm-gate.result"
}

# ---------------------------------------------------------------------------
# Stage 80 -- provenance gate (includes the one-kernel rule)
# ---------------------------------------------------------------------------
stage_provenance_gate() {
    local log="$1"
    local img; img="$(cat "$RUN_DIR/image.path" 2>/dev/null || true)"
    [ -n "$img" ] || img="${IMAGE_ARG:-}"
    [ -n "$img" ] && [ -f "$img" ] || { echo "[provenance-gate] FAIL: no image path" >&2; return 1; }
    local work="$RUN_DIR/prov-work" idx="$RUN_DIR/prov-index"
    mkdir -p "$work" "$idx"
    # Run as root: the --image scan extracts partitions with `debugfs rdump`,
    # which needs root to chown the dumped tree; as a normal user it fails
    # ("Operation not permitted while changing ownership"), the /dists index is
    # never extracted, and every /cdrom pool deb then looks like an orphan
    # (a false 1000+ failure).  Same documented privilege model as the KVM gate.
    # NCZ_CHOWN_BACK hands prov-work/ + prov-index/ back to the invoking user on
    # the script's exit trap, so the run dir stays deletable (2026-10-11).
    local invoker; invoker="$(id -u):$(id -g)"
    # Server medium: the provenance scan also covers the payload it pins
    # (base.squashfs, the asset bundle), checked against the receipt's pins.
    local srvargs=""
    case "$NCZ_VARIANT" in
        converged)
            printf -v srvargs '%s %q' '--variant converged --server-payload' "$MAGNETAR_DIR"
            ;;
        server)
            srvargs="--variant server --server-payload '$MAGNETAR_DIR'"
            ;;
        desktop)
            # Desktop online: the medium carries no squashfs layer, so scan it
            # like the server medium -- pins from the receipt, layers from the
            # exported MAGNETAR_DIR.
            [ "${NCZ_DESKTOP_PAYLOAD:-medium}" = online ] && \
                srvargs="--variant server --server-payload '$MAGNETAR_DIR'"
            ;;
    esac
    local rc log_rc
    ncz_sudo_bash "cd '$ROOT' && NCZ_CHOWN_BACK='$invoker' bash build/check-forky-provenance.sh --image '$img' \
        --work '$work' --index-dir '$idx' --fetch-index $srvargs" | tee "$work/inventory.log"
    rc="${PIPESTATUS[0]}" log_rc="${PIPESTATUS[1]}"
    if [ "$rc" = 0 ]; then rc=$log_rc; fi
    if [ "$rc" = 0 ]; then
        grep -Fxq "NCZ kernel inventory PASS $ARCH" "$work/inventory.log" || return 1
        {
            printf 'gate=provenance\nresult=PASS\none_kernel=PASS\nimage=%s\nat=%s\n' "$img" "$(date -u +%s)" || return 1
            case "$NCZ_VARIANT" in
                server) printf 'variant=server\npayload_dir=%s\n' "$MAGNETAR_DIR" ;;
                converged) printf 'variant=converged\npayload_mode=online\npayload_dir=%s\n' "$MAGNETAR_DIR" ;;
                desktop) if [ "${NCZ_DESKTOP_PAYLOAD:-medium}" = online ]; then
                    printf 'variant=desktop\npayload_mode=online\npayload_dir=%s\n' "$MAGNETAR_DIR"
                fi ;;
            esac
        } > "$RUN_DIR/provenance.result" || return 1
    fi
    return "$rc"
}

# ---------------------------------------------------------------------------
# Stage 80 -- receipt (NOT part of any hashed artifact)
# ---------------------------------------------------------------------------
stage_receipt() {
    local log="$1"
    local img; img="$(cat "$RUN_DIR/image.path" 2>/dev/null || true)"
    local out="$RUN_DIR/run-metadata.json"
    NCZ_RUN_META_PLAN="$PLAN_JSON" python3 -I - "$out" "$ARCH" "$GIT_FULL" "$GIT_SHA" "$PIN_DIGEST" \
        "$SOURCE_DATE_EPOCH" "$KVER" "$SUBSTRATE_SHA" "$RUN_DIR" "$ROOT" "$img" \
        "$SCOPE" "$COMPONENTS" "$GATES" "$NO_PUBLISH" "$SUBSTRATE" "$NCZ_LAYER_PLAN" "$SOURCES" "$NCZ_VARIANT" <<'PYEOF'
import json, os, socket, sys, time
(out, arch, git_full, git_sha, pin_digest, sde, kver, substrate,
 run_dir, root, img, scope, components, gates, no_publish, substrate_policy,
 layer_plan, sources_policy, variant) = sys.argv[1:20]
plan = {}
try:
    plan = json.loads(os.environ.get("NCZ_RUN_META_PLAN", "{}"))
except Exception:
    plan = {}
def gate(name, path):
    try:
        txt = open(os.path.join(run_dir, path)).read()
        return "PASS" if "result=PASS" in txt else "FAIL"
    except OSError:
        return "not-run"
# singularity payload resolution receipt (source SHAs + deb sha256)
sing = {}
try:
    with open(os.path.join(run_dir, "singularity-sources", "result.env")) as fh:
        for ln in fh:
            k, _, v = ln.strip().partition("=")
            if k:
                sing[k] = v
except OSError:
    pass
try:
    with open(os.path.join(run_dir, "singularity-sources", "source-resolution.json")) as fh:
        sr = json.load(fh)
    sing["pins_manifest_sha256"] = sr.get("pins_manifest_sha256")
    sing["n_repos"] = sr.get("n_repos")
except Exception:
    pass
required = {"kvm", "provenance", "one_kernel", "ui", "secret_scan", "sbom"}
gates_sel = [g for g in (gates or "kvm,provenance").split(",") if g]
meta = {
    "schema": "ncz-image-build-run/v1",
    "arch": arch,
    "mode": scope,
    "components": [c for c in (components or "").split(",") if c],
    "flags": {"substrate": substrate_policy, "sources": sources_policy,
              "no_publish": bool(int(no_publish)),
              "gates": gates_sel, "layer_plan": layer_plan},
    "git_commit": git_full,
    "git_sha_short": git_sha,
    "base_pin_digest": pin_digest,
    "source_date_epoch": int(sde),
    "kernel_kver": kver,
    "substrate_sha256": substrate,
    "singularity_payload": sing,
    "layers": {lyr: {"fingerprint": fp, "decision": plan.get("layers", {}).get(lyr, "?")}
               for lyr, fp in plan.get("fingerprints", {}).items()},
    "gates": {"kvm": gate("kvm", "kvm-gate.result"),
              "secret_scan": gate("secret-scan", "secret-scan.result"),
              "sbom": gate("sbom-gate", "sbom-gate.result"),
              "provenance_inputs": gate("provenance-inputs", "provenance-inputs.result"),
              "provenance": gate("provenance", "provenance.result"),
              "layers_preflight": gate("layers-preflight", "layers-preflight.result"),
              "layers_postcheck": gate("layers-postcheck", "layers-postcheck.result")},
    "required_gates": sorted(required),
    "host": socket.gethostname(),
    "finished_at": int(time.time()),
    "image": img,
    "note": "Build-time metadata ONLY. Not an input to any artifact hash; carries "
            "the wall-clock/timestamp values excluded from the deterministic "
            "artifacts (see the stage list in the header of build/build-image.sh).",
}
with open(out, "w") as fh:
    if variant == "converged":
        meta["variant"] = variant
        meta["profiles"] = ["desktop", "server"]
    json.dump(meta, fh, indent=2, sort_keys=True)
    fh.write("\n")
print("[receipt] wrote", out)
PYEOF
    local rc="${PIPESTATUS[0]}"
    # A small, non-hashed gate summary next to the image for the archive stage.
    # receipt-gates.py also carries the two rules that run inside other gates:
    # one_kernel (from provenance.result) and ui (from kvm-gate.result); the
    # summary used to omit them, so an archived image could not evidence them.
    if [ -n "$img" ] && [ -f "$ROOT/build/receipt-gates.py" ]; then
        python3 "$ROOT/build/receipt-gates.py" "$RUN_DIR" --variant "$NCZ_VARIANT" \
            > "$img.gates.json" || return 1
    fi
    return "$rc"
}

# ---------------------------------------------------------------------------
# Stage 90 -- archive (ONLY if every gate PASSed)
# ---------------------------------------------------------------------------
stage_archive() {
    local log="$1"
    if [ "$NO_PUBLISH" = 1 ]; then
        echo "[archive] skipped (--no-publish)"
        return 0
    fi
    if [ ! -f "$RUN_DIR/kvm-gate.result" ] || ! grep -q '^result=PASS' "$RUN_DIR/kvm-gate.result"; then
        echo "[archive] FAIL: refusing to copy — the KVM gate did not PASS in this run" >&2
        return 1
    fi
    if [ ! -f "$RUN_DIR/provenance.result" ] || ! grep -q '^result=PASS' "$RUN_DIR/provenance.result"; then
        echo "[archive] FAIL: refusing to copy — the provenance gate did not PASS in this run" >&2
        return 1
    fi
    if [ ! -f "$RUN_DIR/secret-scan.result" ] || ! grep -q '^result=PASS' "$RUN_DIR/secret-scan.result"; then
        echo "[archive] FAIL: refusing to copy — the shipped-artifact credential scan did not PASS in this run" >&2
        return 1
    fi
    if [ ! -f "$RUN_DIR/sbom-gate.result" ] || ! grep -q '^result=PASS' "$RUN_DIR/sbom-gate.result"; then
        echo "[archive] FAIL: refusing to copy — the SPDX review gate did not PASS in this run" >&2
        return 1
    fi
    run_evidence check || return 1
    python3 -I "$ROOT/build/receipt-gates.py" "$RUN_DIR" --variant "$NCZ_VARIANT" --require-bound || return 1
    ( cd "$ROOT" && bash build/stage-to-argonas.sh "$ARCH" "$(cat "$RUN_DIR/image.path")" "$RUN_DIR" )
    return "${PIPESTATUS[0]}"
}

# ---------------------------------------------------------------------------
# per-stage enable/disable from the scope, plan and gates
# ---------------------------------------------------------------------------
gate_selected() { [ -z "$GATES" ] && return 0; case ",$GATES," in *",$1,"*) return 0 ;; *) return 1 ;; esac; }

stage_enabled() {
    case "$1" in
        preflight) return 0 ;;
        # Always runs: with --substrate pinned it restores the pinned ISO from
        # the substrate cache into downloads/ and verifies the pin (no fetch);
        # with --substrate refresh it fetches and re-pins.
        refresh-substrate) return 0 ;;
        stage-inputs) return 0 ;;
        # Stage 25 (M1): predictive provenance over the staged inputs.  Also
        # MANDATORY -- it is the only thing standing between a bad input and
        # the 13-minute mirror plus the layer stages, and the offline-mirror
        # stage reuses a warm mirror, so nothing later would re-read them.
        provenance-predict) return 0 ;;
        offline-mirror)
            # reuse the mirror when the plan says reuse and it is present
            [ "$(LAYER_DECISION mirror)" = reuse ] && [ -d "$ROOT/build/forky-mirror" ] && return 1 || return 0 ;;
        refresh-sources)
            [ "$SCOPE" = only-image ] && return 1
            if [ "$SOURCES" = latest ]; then return 0; fi
            # pinned: only when the payload layer is actually in scope
            case "$SCOPE" in
                full|rebuild-desktop|components) return 0 ;;
                *) return 1 ;;
            esac ;;
        provenance-inputs) gate_selected provenance ;;
        # MANDATORY static gate suites: no scope, gate selection or env var can
        # switch them off (the same rule as secret-scan).
        static-gates) return 0 ;;
        layers) [ "$SCOPE" = only-image ] && return 1 || return 0 ;;
        image) return 0 ;;
        # The shipped-artifact credential gate is MANDATORY: no scope, gate
        # selection or publish flag can switch it off (see stage_secret_scan).
        secret-scan) return 0 ;;
        sbom-gate) gate_selected sbom ;;
        kvm-gate) gate_selected kvm ;;
        provenance-gate) gate_selected provenance ;;
        receipt) return 0 ;;
        archive) [ "$NO_PUBLISH" = 1 ] && return 1 || return 0 ;;
        *) return 0 ;;
    esac
}

# ---------------------------------------------------------------------------
# dry-run plan
# ---------------------------------------------------------------------------
print_plan() {
    echo "NCZ-OS image build plan"
    echo "  arch             $ARCH"
    if [ "$NCZ_VARIANT" = converged ]; then
        echo "  medium           converged (online Desktop and Server)"
        echo "  payload prefix   $NCZ_DESKTOP_PAYLOAD_BASE_URL"
    fi
    echo "  host             $(hostname -s)"
    echo "  scope            $SCOPE${COMPONENTS:+ ($COMPONENTS)}"
    echo "  git              $GIT_FULL"
    echo "  base.pin digest  $PIN_DIGEST"
    echo "  SOURCE_DATE_EPOCH $SOURCE_DATE_EPOCH ($(date -u -d "@$SOURCE_DATE_EPOCH" 2>/dev/null || date -u -r "$SOURCE_DATE_EPOCH" 2>/dev/null))"
    echo "  substrate        $SUBSTRATE_SHA (policy: $SUBSTRATE)"
    echo "  sources          $SOURCES (singularity payload pins)"
    echo "  kernel KVER      ${KVER:-<unresolved>}"
    echo "  privilege        $(ncz_priv_model || true)"
    echo "  container        $([ "$USE_CONTAINER" = 1 ] && echo "$NCZ_IMAGEBUILD_TAG" || echo disabled)"
    echo "  jobs             ${JOBS:-<unset>}"
    echo "  offline          $OFFLINE"
    echo "  run dir          $RUN_DIR"
    echo "  from stage       ${RESUME_FROM:-preflight}"
    echo "  publish          $([ "$NO_PUBLISH" = 1 ] && echo 'no (--no-publish)' || echo 'on (only if gates PASS)')"
    echo "  gates            ${GATES:-kvm,provenance}"
    echo
    echo "  layer plan (fingerprints seed every derived UUID / reuse decision):"
    local lyr
    for lyr in mirror base desktop hotfix; do
        printf '    %-8s %-8s fp=%s\n' "$lyr" "$(LAYER_DECISION "$lyr")" "$(LAYER_FP "$lyr" | cut -c1-16)"
    done
    echo
    echo "  layers checks (harden-the-layer-checks ruling 2026-10-10):"
    echo "    layers-preflight  clean-tree, frozen-deb handshake, unique inputs,"
    echo "                      resources (>=${NCZ_LAYERS_MIN_FREE_GB:-60}GB, not tmpfs), pin consistency"
    echo "    post-checks       structural, dpkg state, one-kernel, payload facts,"
    echo "                      layer-chain, member-list determinism (build/check-layers.sh)"
    echo "                      findings -> $RUN_DIR/layer-checks.tsv"
    echo
    echo "  fixed UUIDs (derived from the pin):"
    ncz_repro_env_assignments "$ARCH" | sed 's/^/    /'
    echo
    echo "  stages:"
    local i=0 s
    for s in "${STAGES[@]}"; do
        local mark="run "
        case "$(stage_skip_state "$s")" in
            skip)  mark="skip" ;;
            rerun) mark="rerun" ;;
            *)     ! stage_enabled "$s" && mark="off " ;;
        esac
        printf '    [%s] %02d %s\n' "$mark" "$i" "$s"
        i=$((i+1))
    done
    echo
    echo "  NEVER (operator-only): tag, ship-image, flash/reboot, reap, live repo/R2/Buildkite."
}

if [ "$DRY_RUN" = 1 ]; then
    print_plan
    exit 0
fi

if [ "$PREFLIGHT_ONLY" != 1 ] && [ -z "${NCZ_TEST_STAGE_CMD:-}${NCZ_TEST_STAGE_SKIP:-}" ]; then
    _mode=${NCZ_DESKTOP_PAYLOAD:-medium}
    _url=${NCZ_DESKTOP_PAYLOAD_BASE_URL:-}
    if [ "$NCZ_VARIANT" = server ]; then
        _mode=${NCZ_SERVER_PAYLOAD:-online}
        _url=${NCZ_PAYLOAD_BASE_URL:-}
    fi
    run_evidence init "$ROOT" "$ARCH" "$NCZ_VARIANT" "$_mode" "$_url" || exit 4
    if [ "$RUN_FROM" -gt "$(stage_index image)" ]; then
        run_evidence check "${IMAGE_ARG:-}" || exit 4
    fi
fi

if [ "$NCZ_VARIANT" = converged ] && [ "$PREFLIGHT_ONLY" != 1 ] && [ "$RUN_FROM" -gt "$(stage_index image)" ]; then
    resume_img="${IMAGE_ARG:-$(cat "$RUN_DIR/image.path" 2>/dev/null)}"
    [ -n "$resume_img" ] || resume_img="$(ncz_find_image "$BUILD" "$ARCH" "$GIT_SHA" converged)"
    [ -f "$resume_img" ] || { ncz_err "no converged image for resume (pass --image)"; exit 1; }
    rm -f "$resume_img.gates.json" || exit 1
    ncz_record_converged_payload "$resume_img" || exit 1
fi

# ---------------------------------------------------------------------------
# offline guard: fail fast if anything tries the network
# ---------------------------------------------------------------------------
if [ "$OFFLINE" = "1" ]; then
    export NCZ_OFFLINE=1
    export http_proxy="http://127.0.0.1:9/" https_proxy="http://127.0.0.1:9/" \
           HTTP_PROXY="http://127.0.0.1:9/" HTTPS_PROXY="http://127.0.0.1:9/" \
           no_proxy="" NO_PROXY=""
    ncz_info "--offline: network access is blocked (proxy 127.0.0.1:9)"
fi

# ---------------------------------------------------------------------------
# run
# ---------------------------------------------------------------------------
ncz_info "build-image $ARCH host=$(hostname -s) git=$GIT_SHA mode=$SCOPE run=$RUN_DIR"
rc=0
PREFLIGHT_RAN=0 STATIC_GATES_RAN=0   # never inherited from the environment
for s in "${STAGES[@]}"; do
    # --preflight-only runs only the stages that need no build (preflight, static-gates), never a build stage,
    # and refuses to call a run proven when preflight itself was off or skipped by --resume-from
    if [ "$PREFLIGHT_ONLY" = 1 ]; then
        case "$s" in
            preflight) ;;
            static-gates)
                if [ "${PREFLIGHT_RAN:-0}" != 1 ]; then
                    ncz_err "--preflight-only: stage preflight did not run (off or skipped by --resume-from); nothing was proven"
                    rc=3
                    break
                fi ;;
            *) continue ;;
        esac
    fi
    if ! stage_enabled "$s"; then
        ncz_log "OFF   [$s] (scope/gates: not requested this run)"
        printf '%02d\t%s\tOFF\t0\n' "$(stage_index "$s")" "$s" >> "$STAGE_TIMES"
        continue
    fi
    # Capture the REAL exit status.  `if ! run_stage ...; then rc=$?` would read
    # the status of the `!` negation (always 0 on failure) and mask every stage
    # failure as success.
    run_stage "$s" "stage_${s//-/_}"
    rc=$?
    if [ "$rc" != 0 ]; then
        ncz_err "build aborted at stage '$s' (rc=$rc). Resuming: $0 --arch $ARCH --resume-from $s --run-dir $RUN_DIR $*"
        break
    fi
    [ "$s" = preflight ] && [ "$(stage_skip_state preflight)" != skip ] && PREFLIGHT_RAN=1
    if [ "$PREFLIGHT_ONLY" = 1 ] && [ "$s" = preflight ] && [ "${PREFLIGHT_RAN:-0}" != 1 ]; then
        ncz_err "--preflight-only: stage preflight did not run (skipped by --resume-from); nothing was proven"
        rc=3
        break
    fi
    [ "$s" = static-gates ] && STATIC_GATES_RAN=1
done
if [ "$PREFLIGHT_ONLY" = 1 ] && [ "$rc" = 0 ]; then
    if [ "${STATIC_GATES_RAN:-0}" != 1 ]; then
        ncz_err "--preflight-only: stage static-gates did not run (off for this scope); nothing was proven"
        rc=3
    else
        # the image rule's lints (Makefile image recipe): they need no build, so a handoff proves them here
        for lint in build/lint-platform.sh build/check-no-ubuntu.sh tools/check-release-links.sh; do
            if [ -n "${NCZ_TEST_STAGE_CMD:-}" ]; then
                cmd="${NCZ_TEST_STAGE_CMD//\{stage\}/pre-image-lint}"
                (eval "$cmd") >/dev/null 2>&1 || { ncz_err "--preflight-only: $lint FAILED"; rc=3; }
            elif ! (cd "$ROOT" && bash "$ROOT/$lint") >"$LOGS/pre-image-lint-$(basename "$lint" .sh).log" 2>&1; then
                ncz_err "--preflight-only: $lint FAILED (log: $LOGS/pre-image-lint-$(basename "$lint" .sh).log)"
                tail -5 "$LOGS/pre-image-lint-$(basename "$lint" .sh).log" >&2 || true
                rc=3
            fi
        done
        [ "$rc" = 0 ] && ncz_info "--preflight-only: preflight, static-gates and the image lints passed; no build stage ran"
    fi
fi

# ---------------------------------------------------------------------------
# stage epilogue: hand root-owned container scratch back to the build user
# (the ncz_container_run/ncz_sudo_bash exit trap normally does this; a stage
# dying mid-container bypasses it and leaves undeletable root-owned files --
# four builds lost an hour each to that class on 2026-11-13). Unconditional:
# success paths can leak too.
# ---------------------------------------------------------------------------
if [ -d "$RUN_DIR" ]; then
    ncz_sudo find "$RUN_DIR" -xdev -exec chown -h "$(id -u):$(id -g)" {} + 2>/dev/null || true
fi

# ---------------------------------------------------------------------------
# scratch cleanup (policy: no build cruft left behind)
# ---------------------------------------------------------------------------
if [ "$KEEP_WORK" = 1 ]; then
    ncz_info "keeping work dirs ($RUN_DIR/tmp, kvm workdir) per --keep-work"
elif [ "$CLEAN" = 1 ] || [ "$rc" = 0 ]; then
    rm -rf "$RUN_DIR/tmp" 2>/dev/null || true
    [ -n "${KVM_INSTALL_WORKDIR:-}" ] || rm -rf "$RUN_DIR/kvm-gate" "$RUN_DIR/prov-work" 2>/dev/null || true
    # prov-index/ and prov-input-index/ are the provenance scan's scratch too;
    # once the chown-back trap has handed them to the build user they are
    # removable and must not linger (2026-10-11).
    rm -rf "$RUN_DIR/prov-index" "$RUN_DIR/prov-input-index" 2>/dev/null || true
    ncz_info "cleaned scratch under $RUN_DIR (logs + run metadata kept; --keep-work to retain)"
fi

if [ "$rc" = 0 ]; then
    if [ -n "${NCZ_EXPECT_RELEASE:-}" ]; then
        actual_commit=$(git -C "$ROOT" rev-parse HEAD) || { ncz_err "cannot identify release commit"; exit 4; }
        actual_pin=$(ncz_pin_digest) || { ncz_err "cannot identify release pin"; exit 4; }
        if [ "$actual_commit/$actual_pin" != "$NCZ_EXPECT_RELEASE" ]; then
            ncz_err "expected release $NCZ_EXPECT_RELEASE, found $actual_commit/$actual_pin"
            exit 4
        fi
        if [ "$PREFLIGHT_ONLY" != 1 ]; then
            run_evidence check || { ncz_err "artifact check failed in $RUN_DIR"; exit 4; }
            python3 -I "$ROOT/build/receipt-gates.py" "$RUN_DIR" --variant "$NCZ_VARIANT" --require-bound || {
                ncz_err "missing or failed bound gates in $RUN_DIR"
                exit 4
            }
        fi
        echo "NCZ verified $ARCH $NCZ_VARIANT $NCZ_EXPECT_RELEASE"
    fi
    ncz_info "build-image $ARCH COMPLETE (mode=$SCOPE, all requested gates PASS)"
    ncz_info "run metadata: $RUN_DIR/run-metadata.json"
    ncz_info "stage times:  $STAGE_TIMES"
else
    ncz_info "build-image $ARCH finished with failures (rc=$rc); see $LOGS"
fi
exit "$rc"
