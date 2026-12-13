#!/usr/bin/env bash
# Every ncz patch queue must reach a tree, and a standalone queue must have a
# real application site.
#
# Why this exists: a queue for singularity-boot-splash was added on 2026-11-05
# while the generic loop demanded a subprojects/<name> tree for every directory
# it found. The payload build therefore failed on 2026-11-06 with "ncz patches
# exist for singularity-boot-splash but subprojects/singularity-boot-splash is
# not in this tree" -- on any arch, before a single target compiled. The loop
# now skips the queues that are applied at their own clone site, and this test
# is what keeps that list honest: a name in STANDALONE_QUEUES with no clone and
# no application site fails here instead of failing a 40-minute build.
set -uo pipefail

HERE="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
REPO="$(cd "$HERE/.." && pwd)"
BUILD="$REPO/build/build-singularity.sh"
PATCHES="$REPO/assets/singularity/patches"
PINS="$REPO/assets/singularity/upstream-pins.tsv"

pass=0
fail=0
ok()  { printf '  PASS  %s\n' "$1"; pass=$((pass + 1)); }
nok() { printf '  FAIL  %s\n' "$1"; fail=$((fail + 1)); }

[ -f "$BUILD" ] || { echo "no build-singularity.sh"; exit 1; }
[ -d "$PATCHES" ] || { echo "no patch directory"; exit 1; }

# The standalone list, read from the script itself so the two cannot drift.
if grep -q '^STANDALONE_QUEUES=' "$BUILD"; then
    ok "STANDALONE_QUEUES is defined in build-singularity.sh"
else
    nok "STANDALONE_QUEUES is defined in build-singularity.sh"
fi
standalone="$(sed -n 's/^STANDALONE_QUEUES="\(.*\)"$/\1/p' "$BUILD")"
ok "standalone list read: [${standalone:-}]"

queues=0
for dir in "$PATCHES"/*/; do
    [ -d "$dir" ] || continue
    name="$(basename "$dir")"
    queues=$((queues + 1))

    case " $standalone " in
        *" $name "*)
            # must be cloned by the pins helper and have its own patch site
            if grep -q "singularity-pins.sh clone $name " "$BUILD"; then
                ok "$name: cloned at its pinned commit"
            else
                nok "$name: listed standalone but build-singularity.sh never clones it"
            fi
            if grep -q "if \[ -d /ncz-patches/$name \]" "$BUILD"; then
                ok "$name: has its own application site"
            else
                nok "$name: listed standalone but no '/ncz-patches/$name' site applies it"
            fi
            ;;
        *)
            # otherwise it must be a pinned subproject, or the root repo itself
            if awk -F'\t' -v want="subprojects/$name" '$1==want{found=1} END{exit !found}' "$PINS"; then
                ok "$name: pinned subproject"
            elif [ "$name" = "singularity-desktop" ]; then
                ok "$name: the root repository"
            else
                nok "$name: neither a standalone queue nor a pinned subproject"
            fi
            ;;
    esac
done

[ "$queues" -gt 0 ] || nok "found at least one patch queue"

# The singularity-desktop queue is the ROOT repo's own queue: it must reach the
# build's generic patch step at the TOP level (not subprojects/), and
# check-patches must map it to the "." pin so it is verified against the pinned
# superproject. Both sites are generic (they predate this queue); these
# assertions keep them honest so the queue can never silently go inert.
echo "== singularity-desktop root-repo wiring =="
PINS_SH="$REPO/build/singularity-pins.sh"
if [ -d "$PATCHES/singularity-desktop" ]; then
    # build-singularity.sh: the generic loop applies a queue named after the
    # checkout's own basename at "." (the root-repo exception).
    if grep -q 'for _sub in /ncz-patches/\*/' "$BUILD" \
        && grep -q '\[ "$_name" = "$(basename "$PWD")" \]' "$BUILD" \
        && grep -q '_tree="\."' "$BUILD"; then
        ok "build-singularity.sh applies the root-repo queue at the top level"
    else
        nok "build-singularity.sh lacks the root-repo top-level apply site"
    fi
    # singularity-pins.sh: patch_dir_path maps singularity-desktop -> "." so
    # check-patches applies the queue to the pinned superproject commit.
    if grep -q 'singularity-desktop) echo "\."' "$PINS_SH"; then
        ok "singularity-pins.sh maps singularity-desktop to the '.' pin (check-patches covers it)"
    else
        nok "singularity-pins.sh does not map singularity-desktop to '.'"
    fi
else
    nok "singularity-desktop queue directory is missing"
fi

echo "patch-queue map: $queues queue(s) checked"
echo "test-singularity-patch-queues: $pass passed, $fail failed"
[ "$fail" = 0 ]
