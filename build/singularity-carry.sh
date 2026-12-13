#!/usr/bin/env bash
# build/singularity-carry.sh — rebuild the public carry branches for the
# Singularity Desktop downstream patch queues.
#
# For each repository that has a patch directory under
# assets/singularity/patches/, this script:
#   1. clones the upstream repository,
#   2. checks out the pinned commit from assets/singularity/upstream-pins.tsv
#      (a missing pin row is a hard error),
#   3. applies the patches in filename order with `git am --3way`
#      (preserving each patch's author and message),
#   4. pushes the result to branch `ncz/carry` in the carry remote and tags
#      it `ncz-carry-<pin12>`.
#
# The carry remote is configured through the environment so this file carries
# no host-specific details:
#   SINGULARITY_CARRY_REMOTE  base URL of the carry area, e.g.
#                             ssh://user@host/path/singularity-carry
#                             (no trailing slash). Required.
#
# USAGE:
#   ./build/singularity-carry.sh            # rebuild every repo and push
#   ./build/singularity-carry.sh --check     # rebuild in scratch and compare
#                                           # tree hashes with ncz/carry
#                                           # (exit 1 on drift, pushes nothing)
#   SINGULARITY_CARRY_REMOTE=... ./build/singularity-carry.sh <repo> ...
#                                           # only the named repos
#
# Scratch directories live under the job workspace (not /tmp) and are removed on exit.
# A patch that does not apply is a hard error naming the patch and the pin.
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PINS_FILE="$REPO_ROOT/assets/singularity/upstream-pins.tsv"
PATCH_BASE="$REPO_ROOT/assets/singularity/patches"
UPSTREAM_BASE_URL="${SINGULARITY_UPSTREAM_BASE:-https://github.com/singularityos-lab}"

ALL_REPOS="singularity-shell libsingularity singularity-greeter singularity-loginui singularity-boot-splash singularity-plugins singularity-session singularity-leafs singularity-nearby singularity-write"

CHECK=0
ARGS=()
for arg in "$@"; do
    case "$arg" in
        --check) CHECK=1 ;;
        --help|-h)
            sed -n '2,/^$/p' "$0" | sed 's/^# \{0,1\}//'
            exit 0
            ;;
        *) ARGS+=("$arg") ;;
    esac
done

if [ "${#ARGS[@]}" -gt 0 ]; then
    REPOS="${ARGS[*]}"
else
    REPOS="$ALL_REPOS"
fi

if [ "$CHECK" -eq 0 ] && [ -z "${SINGULARITY_CARRY_REMOTE:-}" ]; then
    echo "ERROR: SINGULARITY_CARRY_REMOTE is not set (base URL of the carry area)." >&2
    echo "Refusing to push without an explicit destination." >&2
    exit 2
fi
CARRY_REMOTE_BASE="${SINGULARITY_CARRY_REMOTE:-}"

SCRATCH_PARENT="${SINGULARITY_CARRY_SCRATCH_PARENT:-$REPO_ROOT}"
mkdir -p "$SCRATCH_PARENT"
SCRATCH="$(mktemp -d -p "$SCRATCH_PARENT" .singularity-carry-scratch.XXXXXX)"
cleanup_scratch() {
    rm -rf "$SCRATCH"
}
trap 'cleanup_scratch' EXIT
# INT/TERM must exit with the signal status after cleanup: a bare
# 'trap ... INT TERM' handler that only removes SCRATCH would swallow
# the interruption and report success.
trap 'cleanup_scratch; trap - EXIT INT; exit 130' INT
trap 'cleanup_scratch; trap - EXIT TERM; exit 143' TERM

# Print the pinned sha for a repo name. The pins file keys standalone repos
# by bare name ("singularity-boot-splash") and superproject submodules by
# "subprojects/<name>"; prefer the subprojects row when both exist.
pin_for_repo() {
    local repo="$1" sha
    sha="$(awk -F'\t' -v p="subprojects/$repo" '$1 == p {print $4}' "$PINS_FILE" | head -n 1)"
    if [ -z "$sha" ]; then
        sha="$(awk -F'\t' -v p="$repo" '$1 == p {print $4}' "$PINS_FILE" | head -n 1)"
    fi
    if [ -z "$sha" ]; then
        echo "ERROR: no pin row for '$repo' in assets/singularity/upstream-pins.tsv." >&2
        exit 1
    fi
    printf '%s' "$sha"
}

# Strip a leading numeric queue prefix ("0001-") from a patch basename.
strip_numeric_prefix() {
    printf '%s' "$1" | sed 's/^[0-9][0-9]*-//'
}

patch_subject() {
    local s
    # A raw diff patch has no Subject line: grep exits 1, which would abort
    # the script under set -e/pipefail. Tolerate it and fall back to the
    # filename-derived subject.
    s="$(grep -m 1 '^Subject: ' "$1" | sed 's/^Subject: //' || true)"
    if [ -z "$s" ]; then
        local pname stripped
        pname="$(basename "$1" .patch)"
        stripped="$(strip_numeric_prefix "$pname")"
        s="$(printf '%s' "$stripped" | tr '-' ' ') (carried downstream diff)"
    fi
    printf '%s' "$s"
}

# Build one repo in $SCRATCH/$repo and leave HEAD at the carry tip.
build_repo() {
    local repo="$1" pin="$2"
    local dir="$SCRATCH/$repo"
    local patchdir="$PATCH_BASE/$repo"
    echo "=== $repo (pin $pin)"
    if [ ! -d "$patchdir" ]; then
        echo "ERROR: patch directory $patchdir is missing." >&2
        exit 1
    fi
    git clone --quiet "$UPSTREAM_BASE_URL/$repo.git" "$dir"
    (
        cd "$dir"
        git checkout --quiet "$pin"
        git checkout --quiet -b ncz-carry-work
        # Filename order (byte collation), as the build consumes them.
        # Most patches are git mbox files and go through `git am --3way`,
        # preserving author and message. A few are raw diffs (no From line);
        # those go through `git apply --3way` and are committed with a subject
        # derived from the filename.
        while IFS= read -r patch; do
            if head -n 1 "$patch" | grep >/dev/null '^From '; then
                if ! git am --3way --quiet "$patch"; then
                    echo "ERROR: patch $(basename "$patch") does not apply to pin $pin in $repo." >&2
                    git am --abort >/dev/null 2>&1 || true
                    exit 1
                fi
            else
                pname="$(basename "$patch" .patch)"
                psubject="$(strip_numeric_prefix "$pname" | tr '-' ' ')"
                if ! git apply --3way --index "$patch"; then
                    echo "ERROR: patch $(basename "$patch") does not apply to pin $pin in $repo." >&2
                    git checkout --quiet -- . 2>/dev/null || true
                    exit 1
                fi
                git commit --quiet -m "$psubject

Carried downstream diff ($pname.patch); see the patch file for details." || {
                    echo "ERROR: could not commit $(basename "$patch") on pin $pin in $repo." >&2
                    exit 1
                }
            fi
        done < <(find "$patchdir" -maxdepth 1 -name '*.patch' | LC_ALL=C sort)
    )
}

report_repo() {
    local repo="$1" pin="$2"
    local dir="$SCRATCH/$repo"
    local patchdir="$PATCH_BASE/$repo"
    local count
    count="$(git -C "$dir" rev-list --count "$pin..HEAD")"
    echo "repo: $repo"
    echo "pin: $pin"
    echo "commits: $count"
    echo "patches:"
    while IFS= read -r patch; do
        echo "  $(basename "$patch"): $(patch_subject "$patch")"
    done < <(find "$patchdir" -maxdepth 1 -name '*.patch' | LC_ALL=C sort)
}

# Quote one word for the remote POSIX shell: wrap in single quotes, escaping
# any embedded single quote as '\''. printf %q is wrong here: it quotes for
# the LOCAL shell, whose backslash escapes the remote shell would take
# literally. The pattern and replacement are held in variables (not inline
# literals) so the quoting survives re-editing; test with a path containing
# a single quote and a space, asserting the exact remote command string.
shell_quote_remote() {
    local s="$1"
    local sq="'"
    local esc="'\\''"
    printf "'%s'" "${s//$sq/$esc}"
}

# Create the bare repo at the carry remote if it does not exist yet.
ensure_bare() {
    local repo="$1"
    local remote="$CARRY_REMOTE_BASE/$repo.git"
    if git ls-remote --heads "$remote" >/dev/null 2>&1; then
        return 0
    fi
    local rest authority user hostport host port repopath ssh_target remote_path quoted_path ssh_port_args rest_port colon_tail
    case "$CARRY_REMOTE_BASE" in
        ssh://*)
            rest="${CARRY_REMOTE_BASE#ssh://}"
            authority="${rest%%/*}"
            # authority is [user@](host|ipv4|ipv6)[:port]. Bracketed IPv6
            # ([::1], [2001:db8::1]:2222) keeps its colons inside the
            # brackets; a bare trailing :port is split off only when there
            # is exactly one colon. userinfo stays in the ssh target, the
            # port (if any) goes through -p, and the path part never enters
            # the ssh target.
            if [[ "$authority" == *"@"* ]]; then
                user="${authority%%@*}@"
                hostport="${authority#*@}"
            else
                user=""
                hostport="$authority"
            fi
            port=""
            if [[ "$hostport" == "["* ]]; then
                # Bracketed IPv6: [v6] or [v6]:port.
                host="${hostport%%]*}"
                host="${host#[}"
                rest_port="${hostport#*]}"
                if [[ "$rest_port" == ":"* ]]; then
                    port="${rest_port#:}"
                fi
            else
                # Count colons: exactly one means host:port.
                colon_tail="${hostport#*:}"
                if [[ "$hostport" == *":"* && "$colon_tail" != *":"* ]]; then
                    host="${hostport%:*}"
                    port="${hostport##*:}"
                else
                    host="$hostport"
                fi
            fi
            repopath="/${rest#*/}"
            remote_path="$repopath/$repo.git"
            quoted_path="$(shell_quote_remote "$remote_path")"
            ssh_target="${user}${host}"
            ssh_port_args=()
            if [ -n "$port" ]; then
                ssh_port_args=(-p "$port")
            fi
            # shellcheck disable=SC2029
            ssh "${ssh_port_args[@]}" -- "$ssh_target" "git init --quiet --bare $quoted_path"
            ;;
        *)
            echo "ERROR: carry remote $remote is not reachable and only ssh:// remotes can be auto-created." >&2
            exit 1
            ;;
    esac
}

# Hash of the patch queue feeding one repo: every *.patch filename plus
# content, in build (byte-collation) order. Two rebuilds from the same pin
# and the same queue hash to the same tag; a queue change mints a new tag
# instead of fighting the old one.
patch_queue_hash() {
    local repo="$1"
    local patchdir="$PATCH_BASE/$repo"
    ( cd "$patchdir"
      find . -maxdepth 1 -name '*.patch' -print0 | LC_ALL=C sort -z |
          xargs -0 -r sha256sum | sha256sum | awk '{print substr($1, 1, 12)}'
    )
}

# Name the publish tag from the pin plus the queue hash so a re-run with
# unchanged pins AND an unchanged queue re-pushes the same tag idempotently
# (fast-forward/no-op), while a changed queue mints a distinct tag. Before
# publishing a tag of the same name, compare trees: if the existing
# tag already points at an equal tree, skip the tag push entirely.
carry_tag() {
    local pin="$1" qhash="$2"
    printf 'ncz-carry-%s-%s' "${pin:0:12}" "$qhash"
}

FAILED=0
declare -a REPOS_ARR
# Split the space-separated repo list into an array once, then iterate the
# array quoted (an unquoted expansion would word-split and glob-split on
# every iteration).
read -ra REPOS_ARR <<< "$REPOS"
for repo in "${REPOS_ARR[@]}"; do
    pin="$(pin_for_repo "$repo")"
    build_repo "$repo" "$pin"
    if [ "$CHECK" -eq 1 ]; then
        if [ -z "$CARRY_REMOTE_BASE" ]; then
            echo "ERROR: --check needs SINGULARITY_CARRY_REMOTE to find the published branch." >&2
            exit 2
        fi
        remote="$CARRY_REMOTE_BASE/$repo.git"
        # The published branch may not exist (recorded as drift) and the
        # remote may be unreachable (exit 128: record as drift naming the
        # repo, do not abort the whole run). Guard both ls-remote calls so
        # set -e/pipefail cannot kill the loop.
        published_commit="$(git ls-remote "$remote" 'refs/heads/ncz/carry' 2>/dev/null | awk '{print $1}' || true)"
        if [ -z "$published_commit" ]; then
            echo "DRIFT: $repo has no published ncz/carry branch." >&2
            FAILED=1
            continue
        fi
        if ! git -C "$SCRATCH/$repo" fetch --quiet "$remote" ncz/carry 2>"$SCRATCH/$repo/fetch.err"; then
            echo "ERROR: $repo cannot fetch published ncz/carry from $remote; refusing to compare." >&2
            cat "$SCRATCH/$repo/fetch.err" >&2 || true
            FAILED=1
            continue
        fi
        if ! published_tree="$(git -C "$SCRATCH/$repo" rev-parse 'FETCH_HEAD^{tree}')"; then
            echo "ERROR: $repo cannot resolve published ncz/carry to a tree hash; refusing to compare." >&2
            FAILED=1
            continue
        fi
        rm -f "$SCRATCH/$repo/fetch.err"
        local_tree="$(git -C "$SCRATCH/$repo" rev-parse 'HEAD^{tree}')"
        if [ "$published_tree" != "$local_tree" ]; then
            echo "DRIFT: $repo rebuilt tree $local_tree != published $published_tree." >&2
            FAILED=1
        else
            echo "OK: $repo matches published ncz/carry."
        fi
    else
        ensure_bare "$repo"
        remote="$CARRY_REMOTE_BASE/$repo.git"
        git -C "$SCRATCH/$repo" branch --force ncz/carry >/dev/null
        # The branch is rebuilt every run, so it is force-pushed. Tags are
        # history: a rebuild mints new commit hashes, so an existing tag for
        # this pin would be rewritten by --force, silently moving a published
        # ref other checkouts may already trust. Push tags without --force:
        # a differing existing tag of the same name is a real conflict, so
        # fail loudly and report it as drift instead of overwriting it.
        git -C "$SCRATCH/$repo" push --quiet --force "$remote" 'refs/heads/ncz/carry:refs/heads/ncz/carry'
        # Tag name carries pin + queue hash: a re-run with unchanged pins
        # and an unchanged queue resolves to the same tag name. If that tag
        # already exists and points at an equal tree, skip the tag push
        # (idempotent no-op); a genuinely different tree under the same
        # name is drift and fails loudly instead of being overwritten.
        # A changed queue mints a distinct tag, so real rebuilds never
        # collide with the old tag.
        qhash="$(patch_queue_hash "$repo")"
        tag="$(carry_tag "$pin" "$qhash")"
        new_tree="$(git -C "$SCRATCH/$repo" rev-parse 'HEAD^{tree}')"
        if ! remote_tag="$(git ls-remote --tags "$remote" "refs/tags/$tag")"; then
            echo "ERROR: $repo cannot check published tag $tag." >&2
            FAILED=1
            continue
        fi
        if [ -n "$remote_tag" ]; then
            if ! git -C "$SCRATCH/$repo" fetch --quiet "$remote" "refs/tags/$tag"; then
                echo "ERROR: $repo cannot fetch published tag $tag." >&2
                FAILED=1
                continue
            fi
            if ! old_tree="$(git -C "$SCRATCH/$repo" rev-parse 'FETCH_HEAD^{tree}')"; then
                echo "ERROR: $repo cannot resolve published tag $tag to a tree." >&2
                FAILED=1
                continue
            fi
            if [ "$old_tree" = "$new_tree" ]; then
                echo "OK: $repo tag $tag already points at an equal tree; skipping tag push."
            else
                echo "DRIFT: $repo already publishes tag $tag with a different tree." >&2
                FAILED=1
            fi
            report_repo "$repo" "$pin"
            continue
        fi
        git -C "$SCRATCH/$repo" tag "$tag" ncz/carry
        # Capture stderr so a transport/auth failure is not misreported as
        # a tag conflict: only "[rejected] (already exists)" /
        # "[rejected] (fetch first)" means the published tag points
        # elsewhere (drift). Anything else is an infrastructure error.
        push_err="$SCRATCH/$repo/tagpush.err"
        if git -C "$SCRATCH/$repo" push "$remote" "refs/tags/$tag" 2>"$push_err"; then
            rm -f "$push_err"
        elif grep -q '\[rejected\].*(already exists\|fetch first)' "$push_err" 2>/dev/null; then
            echo "DRIFT: $repo already publishes tag $tag pointing elsewhere; refusing to overwrite it." >&2
            rm -f "$push_err"
            FAILED=1
            report_repo "$repo" "$pin"
            continue
        else
            echo "ERROR: $repo tag push for $tag failed for a non-conflict reason; not overwriting anything." >&2
            cat "$push_err" >&2 || true
            rm -f "$push_err"
            FAILED=1
            report_repo "$repo" "$pin"
            continue
        fi
        report_repo "$repo" "$pin"
    fi
done

if [ "$FAILED" -ne 0 ]; then
    if [ "$CHECK" -eq 1 ]; then
        echo "CHECK FAILED: one or more carry branches drifted." >&2
    else
        echo "FAILED: one or more carry repos drifted (published tag conflict); refusing to overwrite published tags." >&2
    fi
    exit 1
fi
echo "done."
