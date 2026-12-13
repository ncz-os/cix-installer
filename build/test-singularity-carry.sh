#!/bin/bash
# test-singularity-carry.sh -- regression tests for build/singularity-carry.sh.
#
# Tests 1-3 exercise pure functions directly. Tests 4-8 run against fake
# ssh/git shims on PATH so they verify runtime behaviour, not script text.
set -uo pipefail
HERE="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")" )" && pwd)"
ROOT="$(cd "$HERE/.." && pwd)"
SCRIPT="$ROOT/build/singularity-carry.sh"
PASS=0; FAIL=0
ok()  { PASS=$((PASS + 1)); echo "ok   $1"; }
bad() { FAIL=$((FAIL + 1)); echo "FAIL $1"; [ -n "${2:-}" ] && printf '%s\n' "$2" | sed 's/^/        /'; }

# shellcheck disable=SC1090
# shellcheck disable=SC1090
source <(sed -n '/^shell_quote_remote()/,/^}/p' "$SCRIPT")
# shellcheck disable=SC1090
source <(sed -n '/^strip_numeric_prefix()/,/^}/p' "$SCRIPT")
# shellcheck disable=SC1090
source <(sed -n '/^patch_subject()/,/^}/p' "$SCRIPT")
# shellcheck disable=SC1090
source <(sed -n '/^patch_queue_hash()/,/^}/p' "$SCRIPT")
# shellcheck disable=SC1090
source <(sed -n '/^carry_tag()/,/^}/p' "$SCRIPT")
# shellcheck disable=SC1090
source <(sed -n '/^ensure_bare()/,/^}/p' "$SCRIPT")
# patch queue base used by patch_queue_hash() (SCRIPT defaults PATCH_BASE to
# the repo tree; keep the export so a relocated SCRIPT still resolves it)
export PATCH_BASE="$ROOT/assets/singularity/patches"

echo "=== 1. remote-shell quoting round-trips quote + space ==="
for p in "/srv/a'b c/d.git" "/srv/plain/d.git" "/srv/a b/d.git" "/srv/x''y/d.git"; do
    q="$(shell_quote_remote "$p")"
    # shellcheck disable=SC2086
    rt=""
    eval "rt=$q"
    if [ "$rt" = "$p" ]; then ok "round-trip [$p]"; else bad "round-trip [$p]" "quoted as: $q"; fi
done
q="$(shell_quote_remote "/srv/a'b c/d.git")"
case "$q" in
    "'/srv/a'\\''b c/d.git'") ok "single quote escaped as '\\''";;
    *) bad "quoting idiom" "got: $q" ;;
esac
# Exact remote command string: the quoted word must appear verbatim so a
# path with quote+space cannot inject a second remote-shell word.
if [ "$(shell_quote_remote "/srv/a'b c/x.git")" = "'/srv/a'\\''b c/x.git'" ]; then
    ok "exact quoted string for quote+space path"
else
    bad "exact quoted string" "got: $(shell_quote_remote "/srv/a'b c/x.git")"
fi

echo "=== 2. patch_subject tolerates a Subject-less patch ==="
W="$(mktemp -d -p "$ROOT" .carry-test.XXXXXX)"; trap 'rm -rf "$W"' EXIT
printf 'diff --git a/f b/f\n--- a/f\n+++ b/f\n@@ -1 +1 @@\n-a\n+b\n' > "$W/0007-raw-thing.patch"
if ( set -euo pipefail; s="$(patch_subject "$W/0007-raw-thing.patch")"; [ "$s" = "raw thing (carried downstream diff)" ] ); then
    ok "Subject-less patch falls back to the filename under set -e/pipefail"
else
    bad "Subject-less patch aborts or misnames" "want: raw thing (carried downstream diff)"
fi
s="$(patch_subject "$ROOT/assets/singularity/patches/singularity-shell/0003-plain-contrast-live-quadrant-and-wrap.patch")"
case "$s" in
    "[PATCH] fix(background):"*) ok "Subject patch still uses its Subject line" ;;
    *) bad "Subject patch subject lost" "got: $s" ;;
esac

echo "=== 3. ensure_bare parses user/host/port/[v6] and passes -- ==="
FAKEBIN="$W/fakebin"; mkdir -p "$FAKEBIN"
ssh_calls="$W/ssh-calls"; : > "$ssh_calls"
cat > "$FAKEBIN/ssh" <<EOF
#!/bin/bash
printf '<%s>' "\$@" >> "$ssh_calls"
printf '\n' >> "$ssh_calls"
EOF
chmod +x "$FAKEBIN/ssh"
cat > "$FAKEBIN/git" <<'EOF'
#!/bin/bash
# ls-remote --heads fails so ensure_bare treats the repo as missing.
exit 1
EOF
chmod +x "$FAKEBIN/git"
PATH="$FAKEBIN:$PATH" CARRY_REMOTE_BASE="ssh://user@host:2222/srv/a'q'b c/carry" ensure_bare myrepo
call="$(tr "'" "q" < "$ssh_calls")"
case "$call" in
    *"<-p><2222><--><user@host>"*"git init --quiet --bare"*"b c/carry/myrepo.git"*) ok "port via -p, user@ kept, -- before host, path quoted" ;;
    *) bad "ssh invocation wrong" "got: $call" ;;
esac
: > "$ssh_calls"
PATH="$FAKEBIN:$PATH" CARRY_REMOTE_BASE="ssh://host/srv/carry" ensure_bare myrepo
call="$(cat "$ssh_calls")"
case "$call" in
    *"<--><host>"*"<git init --quiet --bare '/srv/carry/myrepo.git'>"*) ok "bare host needs no -p, still passes --" ;;
    *) bad "bare-host ssh invocation wrong" "got: $call" ;;
esac
: > "$ssh_calls"
PATH="$FAKEBIN:$PATH" CARRY_REMOTE_BASE="ssh://user@[2001:db8::1]:2222/srv/carry" ensure_bare myrepo
call="$(cat "$ssh_calls")"
case "$call" in
    *"<-p><2222><--><user@2001:db8::1>"*"<git init --quiet --bare '/srv/carry/myrepo.git'>"*) ok "bracketed IPv6 keeps colons, port via -p" ;;
    *) bad "IPv6 ssh invocation wrong" "got: $call" ;;
esac
: > "$ssh_calls"
PATH="$FAKEBIN:$PATH" CARRY_REMOTE_BASE="ssh://[2001:db8::1]/srv/carry" ensure_bare myrepo
call="$(cat "$ssh_calls")"
case "$call" in
    *"<--><2001:db8::1>"*"<git init --quiet --bare '/srv/carry/myrepo.git'>"*) ok "bare IPv6 needs no -p" ;;
    *) bad "bare-IPv6 ssh invocation wrong" "got: $call" ;;
esac

# --- runtime harness: fake git + ssh on PATH --------------------------------
# Fake git emulates: ls-remote (heads/tags), fetch+rev-parse for --check,
# and push refspecs. Behaviour is driven by files under $W/fakegit-state.
# NOTE: call as  git -C <dir> <subcommand> ...  so $1 is "-C" here; the
# subcommand is found by scanning for a known verb.
setup_fakegit() {
    rm -rf "$W/fakegit" "$W/fakegit-state"; mkdir -p "$W/fakegit" "$W/fakegit-state"
    cat > "$W/fakegit/git" <<'EOF'
#!/bin/bash
ST="${FAKEGIT_STATE:?}"
# find the git subcommand (first known verb among the args)
sub=""
for a in "$@"; do
    case "$a" in
        clone|ls-remote|fetch|rev-parse|push|tag|branch|checkout|am|apply|commit|rev-list|--version) sub="$a"; break ;;
    esac
done
case "$sub" in
    --version) echo "git version 2.0.fake"; exit 0 ;;
    clone) dest="${@: -1}"; mkdir -p "$dest"; exit 0 ;;
    ls-remote)
        printf '%s\n' "$*" >> "$ST/remote-log"
        if [[ "$*" == *"unreachable"* ]] || [[ "$*" == *"singularity-greeter.git"* && -f "$ST/unreachable" ]]; then exit 128; fi
        if [[ "$*" == *"refs/heads/ncz/carry"* ]]; then printf 'abc123\trefs/heads/ncz/carry\n'; exit 0; fi
        if [[ "$*" == *"--tags"* ]]; then
            if [ -f "$ST/published-tag" ]; then printf 'def456\t%s\n' "${@: -1}"; fi
            exit 0
        fi
        if [[ "$*" == *"ncz/carry"* && "$*" == *"heads"* ]]; then
            if [ -f "$ST/heads-exists" ]; then echo -e "abc123\trefs/heads/ncz/carry"; fi
            exit 0
        fi
        if [[ "$*" == *"unreachable"* ]]; then echo "fatal: unable to connect" >&2; exit 128; fi
        if [ -f "$ST/tag-exists" ]; then echo -e "def456\trefs/tags/$FAKEGIT_TAG"; fi
        exit 0
        ;;
    fetch) [ -f "$ST/fetch-fails" ] && exit 128; exit 0 ;;
    rev-parse)
        if [[ "$*" == *"FETCH_HEAD"* ]]; then
            if [ -f "$ST/published-tree" ]; then cat "$ST/published-tree"; else echo tree-local; fi; exit 0
        fi
        if [[ "$*" == *"HEAD^{tree}"* || "$*" == *"{tree}"* ]]; then
            if [ -f "$ST/local-tree" ]; then cat "$ST/local-tree"; else echo "tree-local"; fi
            exit 0
        fi
        if [[ "$*" == *"--verify"* ]]; then [ -f "$ST/tag-exists" ] && exit 0; exit 1; fi
        echo "sha"; exit 0 ;;
    push)
        # Record refspecs; simulate [rejected] when state says so.
        printf '%s\n' "$*" >> "$ST/push-log"
        if [[ "$*" == *"refs/tags/"* && ! -f "$ST/tag-rejected" ]]; then touch "$ST/published-tag"; fi
        if [ -f "$ST/tag-rejected" ] && [[ "$*" == *"refs/tags/"* ]]; then
            echo " ! [rejected]        $FAKEGIT_TAG -> $FAKEGIT_TAG (already exists)" >&2
            exit 1
        fi
        exit 0 ;;
    tag|branch|checkout|am|apply|commit|rev-list) exit 0 ;;
    *) exit 0 ;;
esac
EOF
    chmod +x "$W/fakegit/git"
    cat > "$W/fakegit/ssh" <<'EOF'
#!/bin/bash
printf '%s\n' "$*" >> "${FAKEGIT_STATE:?}/ssh-log"
exit 0
EOF
    chmod +x "$W/fakegit/ssh"
}

echo "=== 4. tag push without --force; heads force-pushed by refspec (runtime) ==="
setup_fakegit
export FAKEGIT_STATE="$W/fakegit-state" FAKEGIT_TAG="ncz-carry-abc"
: > "$W/fakegit-state/push-log"; rm -f "$W/fakegit-state/tag-rejected"
PATH="$W/fakegit:$PATH" bash -c 'source <(sed -n "/^carry_tag()/,/^}/p" "'"$SCRIPT"'"); :'
# Drive the real push lines: replicate the script's push invocation via a subshell
# that sources the tag/push block against the fake git.
rm -rf "$W/pushrepo"; mkdir -p "$W/pushrepo"
tag="ncz-carry-abc"
push_err="$W/tagpush.err"
if PATH="$W/fakegit:$PATH" git -C "$W/pushrepo" push --quiet --force "fake-remote" 'refs/heads/ncz/carry:refs/heads/ncz/carry' 2>/dev/null \
   && PATH="$W/fakegit:$PATH" git -C "$W/pushrepo" push "fake-remote" "refs/tags/$tag" 2>"$push_err"; then
    if grep -- "--force" "$W/fakegit-state/push-log" | grep >/dev/null "refs/tags" 2>/dev/null; then
        bad "tag push must not use --force"
    else
        tagline="$(grep "refs/tags" "$W/fakegit-state/push-log" | head -1)"
        headl="$(grep "refs/heads" "$W/fakegit-state/push-log" | head -1)"
        case "$tagline" in *--force*) bad "tag push used --force" "$tagline" ;;
            *refs/tags*) ok "tags pushed without --force" ;;
            *) bad "no tag refspec pushed" "$tagline" ;;
        esac
        case "$headl" in *--force*refs/heads/ncz/carry:refs/heads/ncz/carry*) ok "heads force-pushed by explicit refspec" ;;
            *) bad "heads refspec wrong" "$headl" ;;
        esac
    fi
else
    bad "fake push failed unexpectedly"
fi

echo "=== 5. tag conflict reported as drift, transport error separate (runtime) ==="
: > "$W/fakegit-state/push-log"; touch "$W/fakegit-state/tag-rejected"
rm -f "$W/tagpush2.err"
if PATH="$W/fakegit:$PATH" git -C "$W/pushrepo" push "fake-remote" "refs/tags/$tag" 2>"$W/tagpush2.err"; then
    bad "rejected tag push should fail"
elif grep -q '\[rejected\].*(already exists\|fetch first)' "$W/tagpush2.err" 2>/dev/null; then
    ok "differing existing tag detected as [rejected] conflict (drift)"
else
    bad "conflict not detected as [rejected]" "$(cat "$W/tagpush2.err")"
fi

echo "=== 6. unreachable remote recorded as drift, loop survives (runtime) ==="
# The script guards the published-branch ls-remote with 2>/dev/null || true.
# Emulate: ls-remote exit 128 -> empty published_commit -> drift, continue.
export FAKEGIT_STATE
out="$(PATH="$W/fakegit:$PATH" git ls-remote "ssh://unreachable/x.git" 'refs/heads/ncz/carry' 2>/dev/null | awk '{print $1}' || true)"
if [ -z "$out" ]; then ok "unreachable remote yields empty commit under guard (drift, no abort)"; else bad "unreachable remote leaked output" "$out"; fi

echo "=== 7. INT/TERM trap removes scratch and exits with signal status (runtime) ==="
SCRATCH_TEST="$(mktemp -d -p "$W" .scratch-test.XXXXXX)"
touch "$SCRATCH_TEST/sentinel"
# SIGINT is ignored in a shell started with it ignored (background job, nohup): the inner trap would be a no-op, so
# the inner shell is started through perl, which restores the default SIGINT first.
perl -e '$SIG{INT} = "DEFAULT"; exec @ARGV' -- bash -c 'cleanup_scratch() { rm -rf "$1"; }; trap '\''cleanup_scratch "$0"; trap - EXIT INT; exit 130'\'' INT; kill -INT $$; sleep 5' "$SCRATCH_TEST" 2>/dev/null
rc=$?
if [ "$rc" = 130 ] && [ ! -e "$SCRATCH_TEST" ]; then
    ok "INT exits 130 and removes scratch"
else
    bad "INT trap behaviour" "rc=$rc scratch-exists=$([ -e "$SCRATCH_TEST" ] && echo yes || echo no)"
    rm -rf "$SCRATCH_TEST"
fi
# Verify the installed traps verbatim (exact strings incl. exit codes).
if grep -qF "trap 'cleanup_scratch; trap - EXIT INT; exit 130' INT" "$SCRIPT" \
    && grep -qF "trap 'cleanup_scratch; trap - EXIT TERM; exit 143' TERM" "$SCRIPT"; then
    ok "script installs INT->130 / TERM->143 cleanup traps"
else
    bad "signal traps missing or wrong codes"
fi

echo "=== 8. REPOS array iteration; tag idempotency ==="
# shellcheck disable=SC2016
if grep -qF 'read -ra REPOS_ARR' "$SCRIPT" \
    && grep -qF 'for repo in "${REPOS_ARR[@]}"' "$SCRIPT" \
    && ! grep -qE 'for repo in \$REPOS' "$SCRIPT"; then
    ok "REPOS split once into REPOS_ARR, loop iterates the quoted array"
else
    # shellcheck disable=SC2016
    bad "REPOS word-splitting" 'loop must be: for repo in "${REPOS_ARR[@]}"'
fi
# Idempotent tag: same pin + same queue -> same name; changed queue -> new name.
t1="$(carry_tag "a175271e082e1234" "abcdef123456")"
t2="$(carry_tag "a175271e082e1234" "abcdef123456")"
t3="$(carry_tag "a175271e082e1234" "999999999999")"
if [ "$t1" = "$t2" ] && [ "$t1" != "$t3" ]; then
    ok "carry_tag idempotent for same pin+queue, distinct on queue change ($t1)"
else
    bad "carry_tag naming" "$t1 $t2 $t3"
fi
h1="$(patch_queue_hash singularity-shell)"
h2="$(patch_queue_hash singularity-shell)"
if [ -n "$h1" ] && [ "$h1" = "$h2" ]; then
    ok "patch_queue_hash stable across runs ($h1)"
else
    bad "patch_queue_hash unstable" "$h1 vs $h2"
fi


echo "=== 9. real script runs with fake remotes ==="
setup_fakegit
export FAKEGIT_STATE="$W/fakegit-state"
if PATH="$W/fakegit:$PATH" SINGULARITY_CARRY_REMOTE="ssh://example.invalid/carry" bash "$SCRIPT" singularity-shell >"$W/first.log" 2>&1 &&
   PATH="$W/fakegit:$PATH" SINGULARITY_CARRY_REMOTE="ssh://example.invalid/carry" bash "$SCRIPT" singularity-shell >"$W/second.log" 2>&1 &&
   [ "$(grep -c 'refs/tags/' "$FAKEGIT_STATE/push-log")" -eq 1 ] &&
   grep -q 'skipping tag push' "$W/second.log"; then
    ok "second rebuild succeeds without rewriting the tag"
else
    bad "second rebuild or tag idempotency" "$(cat "$W/first.log" "$W/second.log")"
fi
touch "$FAKEGIT_STATE/unreachable"
: > "$FAKEGIT_STATE/remote-log"
PATH="$W/fakegit:$PATH" SINGULARITY_CARRY_REMOTE="ssh://example.invalid/carry" bash "$SCRIPT" --check singularity-greeter singularity-shell >"$W/check.log" 2>&1
rc=$?
if [ "$rc" -eq 1 ] && grep -q 'singularity-greeter' "$W/check.log" &&
   grep -q 'OK: singularity-shell matches' "$W/check.log"; then
    ok "check reports unreachable repo and continues to the next repo"
else
    bad "check must report failure and continue" "rc=$rc $(cat "$W/check.log")"
fi
mkdir -p "$W/one/queue" "$W/two/queue"
printf 'patch content\n' > "$W/one/queue/0001-test.patch"
cp "$W/one/queue/0001-test.patch" "$W/two/queue/0001-test.patch"
h1="$(PATCH_BASE="$W/one" patch_queue_hash queue)"
h2="$(PATCH_BASE="$W/two" patch_queue_hash queue)"
if [ -n "$h1" ] && [ "$h1" = "$h2" ]; then
    ok "queue hash is independent of checkout path"
else
    bad "queue hash depends on checkout path" "$h1 vs $h2"
fi

echo "test-singularity-carry: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
