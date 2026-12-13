#!/bin/bash
# test-ncz-compat-paths.sh -- proves the NCZ legacy-path backward-compat
# contract (docs/NCLAWZERO-RENAME.md, class B):
#
#   1. fresh install:  /etc/ncz and /var/lib/ncz are real directories and
#      /etc/nclawzero + /var/lib/nclawzero are symlinks to them
#   2. upgrade:        a REAL legacy directory is migrated into the real dir
#      (every file survives, subdirectories merge flat, never nested)
#   3. no overwrite:   an existing file in the real dir is NOT clobbered by
#      an older copy from the legacy dir
#   4. idempotence:    a second run changes nothing
#   5. repair:         a wrong-target or broken legacy symlink is replaced
#      WITHOUT merging the wrong target's contents into the real dir
#   6. no data loss:   nested subdirs absent from the destination survive;
#      conflicting entries are preserved, never silently deleted
#   7. symlinks:       dangling symlinks and symlink sources are preserved
#   8. wiring:         `ncz compat-paths` is dispatched by /usr/local/bin/ncz
#      (post-install/46-ncz-cli.sh main), not only by the agent helper
#   9. parity:         all three copies of the migration functions agree
#  10. fallback:       the non-realpath relative-symlink fallback resolves
#      correctly (component-wise, not character-wise)
#  12. unit hygiene:   a stale pre-rename REAL nclawzero-load-agent-images.service
#      is REPLACED by the canonical loader + unit + alias symlink (quadlets
#      with Requires= keep working); disable is called with a unit NAME
#  13. attributes:     migrated dirs/files keep mode and uid:gid (stat before
#      and after; non-root and root runners)
#  13b. existing-dest: EXISTING destination dirs (subdirs and top dir) are
#      merged into but NEVER re-attributed — mode and uid:gid untouched
#
# The functions are tested by EXTRACTING the embedded copy from
# post-install/46-ncz-cli.sh (the same code that runs on installed systems)
# and running it against sandbox directories under $T, so the real /etc and
# /var/lib are never touched.
#
# Run: bash build/test-ncz-compat-paths.sh
# Exit 0 = all cases passed; 1 = at least one failed; 2 = source file missing.
set -uo pipefail

HERE="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
ROOT="$(cd "$HERE/.." && pwd)"
HOOK="$ROOT/post-install/46-ncz-cli.sh"
ASSET="$ROOT/assets/ncz-compat-paths.sh"
CLI_ASSET="$ROOT/assets/ncz-cli.sh"

PASS=0; FAIL=0
ok()  { PASS=$((PASS + 1)); echo "PASS  $1"; }
bad() { FAIL=$((FAIL + 1)); echo "FAIL  $1"; [ -n "${2:-}" ] && printf '%s\n' "$2" | sed 's/^/      /'; }
check() { local name="$1"; shift; if "$@"; then ok "$name"; else bad "$name"; fi; }

for f in "$HOOK" "$ASSET" "$CLI_ASSET"; do
    [ -f "$f" ] || { echo "FAIL  $f is missing"; exit 2; }
done

# Sandbox lives on local disk, never a tmpfs.
T="$(mktemp -d "${TMPDIR:-/var/tmp}/ncz-compat-test.XXXXXX")"
cleanup() { rm -rf "$T"; }
trap cleanup EXIT

# ---------------------------------------------------------------------------
# Extract the compat functions from the installer hook into a sourceable
# file (no side effects: the hook body itself is never executed). The block
# runs from `ncz_compat_merge() {` up to (not including) the NCZ_SYS_GROUP block
# that precedes `if ncz_compat_paths;`, so sourcing it defines functions
# only.
# ---------------------------------------------------------------------------
extract_funcs() { # $1 = source file, $2 = dest
    local start end
    start="$(grep -n '^ncz_compat_merge() {' "$1" | head -1 | cut -d: -f1)"
    end="$(awk -v s="$start" 'NR > s && /^# The system group for files shared with the agents/ {print NR; exit}' "$1")"
    if [ -z "$end" ]; then
        # assets/ncz-cli.sh has no installer body; the function block ends
        # right before cmd_compat_paths().
        end="$(grep -n '^cmd_compat_paths() {' "$1" | head -1 | cut -d: -f1)"
    fi
    if [ -z "$end" ]; then
        # Installed-CLI heredoc: the compat block is followed by the CLI's
        # readonly constants.
        end="$(grep -n '^readonly NCZ_VERSION=' "$1" | head -1 | cut -d: -f1)"
    fi
    if [ -z "$end" ]; then
        # Contract copy / extracted heredoc: functions run to end of file.
        end=$(( $(wc -l < "$1") + 1 ))
    fi
    [ -n "$start" ] && [ -n "$end" ] || return 1
    sed -n "${start},$((end - 1))p" "$1" > "$2"
}

FUNC_FILE="$T/funcs.sh"
extract_funcs "$HOOK" "$FUNC_FILE" || { echo "FAIL  cannot locate compat functions in $HOOK"; exit 2; }
chmod 644 "$FUNC_FILE"
# Sanity: all three functions must be present in the extracted block.
grep -q '^ncz_compat_merge() {' "$FUNC_FILE" \
    && grep -q '^ncz_migrate_compat_dir() {' "$FUNC_FILE" \
    && grep -q '^ncz_compat_paths() {' "$FUNC_FILE" \
    || { echo "FAIL  extracted block is incomplete"; exit 2; }

# ---------------------------------------------------------------------------
# run_compat <newdir> <oldpath> — run the extracted functions against sandbox
# paths (the functions take explicit arguments, so no shim is needed).
# ---------------------------------------------------------------------------
run_compat() {
    local newdir="$1" oldpath="$2"
    bash -c "set -euo pipefail; . '$FUNC_FILE'; ncz_migrate_compat_dir '$newdir' '$oldpath'"
}

# ===========================================================================
# Case 1: fresh install — directories are real, legacy paths are symlinks
# ===========================================================================
S="$T/case1"; mkdir -p "$S/etc" "$S/var/lib"
run_compat "$S/etc/ncz" "$S/etc/nclawzero"
run_compat "$S/var/lib/ncz" "$S/var/lib/nclawzero"

check "case1: /etc/ncz is a real directory" \
    bash -c "[ -d '$S/etc/ncz' ] && [ ! -L '$S/etc/ncz' ]"
check "case1: /var/lib/ncz is a real directory" \
    bash -c "[ -d '$S/var/lib/ncz' ] && [ ! -L '$S/var/lib/ncz' ]"
check "case1: /etc/nclawzero is a symlink" \
    bash -c "[ -L '$S/etc/nclawzero' ]"
check "case1: /var/lib/nclawzero is a symlink" \
    bash -c "[ -L '$S/var/lib/nclawzero' ]"
check "case1: /etc/nclawzero resolves to /etc/ncz" \
    bash -c "[ \"\$(readlink -f '$S/etc/nclawzero')\" = '$S/etc/ncz' ]"
check "case1: /var/lib/nclawzero resolves to /var/lib/ncz" \
    bash -c "[ \"\$(readlink -f '$S/var/lib/nclawzero')\" = '$S/var/lib/ncz' ]"
check "case1: symlinks are RELATIVE (no absolute target)" \
    bash -c "case \"\$(readlink '$S/etc/nclawzero')\" in /*) exit 1 ;; *) exit 0 ;; esac"

# ===========================================================================
# Case 2: upgrade — real legacy directory with NESTED subdirectories is
# migrated; nothing is lost (regression: subdirs absent from the destination
# were once skipped by the merge and then deleted by rm -rf).
# ===========================================================================
S="$T/case2"; mkdir -p "$S/etc" "$S/var/lib"
mkdir -p "$S/etc/nclawzero/sub/deeper" "$S/var/lib/nclawzero/openclaw-home"
mkdir -p "$S/var/lib/nclawzero/agent-images"
printf 'legacy-etc-file\n' > "$S/etc/nclawzero/agent-env"
printf 'legacy-nested\n' > "$S/etc/nclawzero/sub/token"
printf 'deep\n' > "$S/etc/nclawzero/sub/deeper/file"
printf 'hidden\n' > "$S/etc/nclawzero/.hidden"
printf 'state\n' > "$S/var/lib/nclawzero/openclaw-home/openclaw.json"
printf 'image\n' > "$S/var/lib/nclawzero/agent-images/zeroclaw.oci.tar"
run_compat "$S/etc/ncz" "$S/etc/nclawzero"
run_compat "$S/var/lib/ncz" "$S/var/lib/nclawzero"

check "case2: legacy dir replaced by symlink" \
    bash -c "[ -L '$S/etc/nclawzero' ]"
check "case2: migrated file present in real dir" \
    bash -c "[ -f '$S/etc/ncz/agent-env' ]"
check "case2: migrated subdirectory merged flat (not nested)" \
    bash -c "[ -f '$S/etc/ncz/sub/token' ]"
check "case2: deeply nested file survives" \
    bash -c "grep -q '^deep\$' '$S/etc/ncz/sub/deeper/file'"
check "case2: hidden file migrated" \
    bash -c "[ -f '$S/etc/ncz/.hidden' ]"
check "case2: var/lib tree migrated" \
    bash -c "[ -f '$S/var/lib/ncz/openclaw-home/openclaw.json' ]"
check "case2: second new subdir (agent-images) migrated" \
    bash -c "[ -f '$S/var/lib/ncz/agent-images/zeroclaw.oci.tar' ]"
check "case2: no nested duplicate was created" \
    bash -c "! [ -e '$S/etc/ncz/agent-env/agent-env' ]"
check "case2: legacy tree fully removed after successful merge (no backup needed)" \
    bash -c "! [ -e '$S/etc/nclawzero.pre-ncz-rename' ] && ! [ -e '$S/var/lib/nclawzero.pre-ncz-rename' ]"

# ===========================================================================
# Case 3: never overwrite an existing /etc/ncz file with an older one
# ===========================================================================
S="$T/case3"; mkdir -p "$S/etc"
mkdir -p "$S/etc/nclawzero" "$S/etc/ncz"
printf 'OLD-LEGACY-CONTENT\n' > "$S/etc/nclawzero/agent-env"
printf 'NEW-CANONICAL-CONTENT\n' > "$S/etc/ncz/agent-env"
run_compat "$S/etc/ncz" "$S/etc/nclawzero"

check "case3: existing file in new dir kept (not overwritten)" \
    bash -c "grep -q 'NEW-CANONICAL-CONTENT' '$S/etc/ncz/agent-env'"
check "case3: old legacy content is not present" \
    bash -c "! grep -q 'OLD-LEGACY-CONTENT' '$S/etc/ncz/agent-env'"
check "case3: legacy path is now a symlink" \
    bash -c "[ -L '$S/etc/nclawzero' ]"
check "case3: skipped older copy preserved (not deleted) in backup tree" \
    bash -c "grep -q 'OLD-LEGACY-CONTENT' '$S/etc/nclawzero.pre-ncz-rename/agent-env'"

# ===========================================================================
# Case 4: idempotence — second run changes nothing
# ===========================================================================
S="$T/case4"; mkdir -p "$S/etc" "$S/var/lib"
run_compat "$S/etc/ncz" "$S/etc/nclawzero"
run_compat "$S/var/lib/ncz" "$S/var/lib/nclawzero"
printf 'stable-content\n' > "$S/etc/ncz/agent-env"
before="$(find "$S/etc/ncz" "$S/var/lib/ncz" -printf '%p %s %T@\n' 2>/dev/null | sort)"
before_links="$(readlink "$S/etc/nclawzero" 2>/dev/null)|$(readlink "$S/var/lib/nclawzero" 2>/dev/null)"
run_compat "$S/etc/ncz" "$S/etc/nclawzero"
run_compat "$S/var/lib/ncz" "$S/var/lib/nclawzero"
after="$(find "$S/etc/ncz" "$S/var/lib/ncz" -printf '%p %s %T@\n' 2>/dev/null | sort)"
after_links="$(readlink "$S/etc/nclawzero" 2>/dev/null)|$(readlink "$S/var/lib/nclawzero" 2>/dev/null)"

check "case4: second run is a no-op (tree unchanged)" \
    bash -c "[ \"\$1\" = \"\$2\" ]" _ "$before" "$after"
check "case4: symlinks unchanged after second run" \
    bash -c "[ \"\$1\" = \"\$2\" ]" _ "$before_links" "$after_links"
check "case4: file content stable across runs" \
    bash -c "grep -q 'stable-content' '$S/etc/ncz/agent-env'"

# ===========================================================================
# Case 5: repair — wrong-target and broken symlinks are fixed, and the wrong
# target's contents are NOT merged into the real dir (regression: [ -d ]
# follows symlinks, so a wrong-target dir symlink once entered the merge).
# ===========================================================================
S="$T/case5"; mkdir -p "$S/etc" "$S/var/lib"
mkdir -p "$S/etc/wrong-target" "$S/etc/ncz"
printf 'unrelated-secret\n' > "$S/etc/wrong-target/leak.txt"
ln -s "$S/etc/wrong-target" "$S/etc/nclawzero"
mkdir -p "$S/var/lib/ncz"
ln -s "$S/var/lib/nonexistent" "$S/var/lib/nclawzero"
run_compat "$S/etc/ncz" "$S/etc/nclawzero"
run_compat "$S/var/lib/ncz" "$S/var/lib/nclawzero"

check "case5: wrong-target symlink repaired to /etc/ncz" \
    bash -c "[ \"\$(readlink -f '$S/etc/nclawzero')\" = '$S/etc/ncz' ]"
check "case5: broken symlink repaired to /var/lib/ncz" \
    bash -c "[ \"\$(readlink -f '$S/var/lib/nclawzero')\" = '$S/var/lib/ncz' ]"
check "case5: wrong target's contents NOT merged into real dir" \
    bash -c "! [ -e '$S/etc/ncz/leak.txt' ]"
check "case5: wrong target directory itself untouched" \
    bash -c "[ -f '$S/etc/wrong-target/leak.txt' ]"

# ===========================================================================
# Case 5b: conflict — legacy subdir maps to an existing FILE in the new dir.
# The file must survive, the migration must report success, and the legacy
# data that could not be merged must be PRESERVED (never silently deleted).
# ===========================================================================
S="$T/case5b"; mkdir -p "$S/etc"
mkdir -p "$S/etc/nclawzero/conf" "$S/etc/ncz"
printf 'nested\n' > "$S/etc/nclawzero/conf/data"
printf 'file-not-dir\n' > "$S/etc/ncz/conf"
if run_compat "$S/etc/ncz" "$S/etc/nclawzero"; then rc5b=0; else rc5b=$?; fi

check "case5b: migration returns success despite conflict (actual exit status)" \
    bash -c "[ '$rc5b' = 0 ]"
check "case5b: existing file in new dir preserved (not replaced by dir)" \
    bash -c "[ -f '$S/etc/ncz/conf' ] && grep -q 'file-not-dir' '$S/etc/ncz/conf'"
check "case5b: legacy path is now a symlink" \
    bash -c "[ -L '$S/etc/nclawzero' ]"
check "case5b: unmergeable legacy data NOT lost (preserved in backup tree)" \
    bash -c "grep -q '^nested\$' '$S/etc/nclawzero.pre-ncz-rename/conf/data'"

# ===========================================================================
# Case 5c: conflict — legacy subdir maps to an existing SYMLINK in the new dir
# ===========================================================================
S="$T/case5c"; mkdir -p "$S/etc" "$S/etc/target"
mkdir -p "$S/etc/nclawzero/conf" "$S/etc/ncz"
printf 'nested\n' > "$S/etc/nclawzero/conf/data"
ln -s "$S/etc/target" "$S/etc/ncz/conf"
run_compat "$S/etc/ncz" "$S/etc/nclawzero"

check "case5c: existing symlink in new dir preserved" \
    bash -c "[ -L '$S/etc/ncz/conf' ]"
check "case5c: legacy path is now a symlink" \
    bash -c "[ -L '$S/etc/nclawzero' ]"
check "case5c: unmergeable legacy data preserved in backup tree" \
    bash -c "grep -q '^nested\$' '$S/etc/nclawzero.pre-ncz-rename/conf/data'"

# ===========================================================================
# Case 5d: nested directories present in BOTH trees are merged (not skipped)
# ===========================================================================
S="$T/case5d"; mkdir -p "$S/etc"
mkdir -p "$S/etc/nclawzero/shared" "$S/etc/ncz/shared"
printf 'legacy-only\n' > "$S/etc/nclawzero/shared/old.cfg"
printf 'new-only\n'    > "$S/etc/ncz/shared/new.cfg"
printf 'same-name\n'   > "$S/etc/nclawzero/shared/same.cfg"
printf 'new-version\n' > "$S/etc/ncz/shared/same.cfg"
run_compat "$S/etc/ncz" "$S/etc/nclawzero"

check "case5d: nested dir merged — legacy-only file copied" \
    bash -c "[ -f '$S/etc/ncz/shared/old.cfg' ] && grep -q 'legacy-only' '$S/etc/ncz/shared/old.cfg'"
check "case5d: nested dir merged — existing file in new tree NOT overwritten" \
    bash -c "grep -q 'new-version' '$S/etc/ncz/shared/same.cfg'"
check "case5d: nested dir merged — pre-existing file kept" \
    bash -c "[ -f '$S/etc/ncz/shared/new.cfg' ]"
check "case5d: legacy path is now a symlink" \
    bash -c "[ -L '$S/etc/nclawzero' ]"

# ===========================================================================
# Case 5e: conflict backup is idempotent — a second run neither disturbs the
# backup nor the symlink, and a FRESH conflict on the SAME legacy path never
# overwrites an old backup: the .pre-ncz-rename.$n collision loop must pick
# .1, then .2 (regression: the test once used a differently named legacy dir,
# so the collision loop was never exercised).
# ===========================================================================
S="$T/case5e"; mkdir -p "$S/etc"
mkdir -p "$S/etc/nclawzero/conf" "$S/etc/ncz"
printf 'first-generation\n' > "$S/etc/nclawzero/conf/data"
printf 'file-not-dir\n' > "$S/etc/ncz/conf"
run_compat "$S/etc/ncz" "$S/etc/nclawzero"
backup_before="$(find "$S/etc/nclawzero.pre-ncz-rename" -printf '%p %s\n' | sort)"
run_compat "$S/etc/ncz" "$S/etc/nclawzero"
backup_after="$(find "$S/etc/nclawzero.pre-ncz-rename" -printf '%p %s\n' | sort)"
check "case5e: second run leaves backup untouched" \
    bash -c "[ \"\$1\" = \"\$2\" ]" _ "$backup_before" "$backup_after"
# Recreate a REAL legacy dir at the SAME path (it is a symlink now): the
# fresh conflict must land in .pre-ncz-rename.1, not clobber the first backup.
rm -f "$S/etc/nclawzero"
mkdir -p "$S/etc/nclawzero/conf"
printf 'second-generation\n' > "$S/etc/nclawzero/conf/data"
run_compat "$S/etc/ncz" "$S/etc/nclawzero"
check "case5e: collision loop picks .pre-ncz-rename.1 (old backup intact)" \
    bash -c "grep -q 'first-generation' '$S/etc/nclawzero.pre-ncz-rename/conf/data' && grep -q 'second-generation' '$S/etc/nclawzero.pre-ncz-rename.1/conf/data'"
# A third conflict must advance the counter to .2.
rm -f "$S/etc/nclawzero"
mkdir -p "$S/etc/nclawzero/conf"
printf 'third-generation\n' > "$S/etc/nclawzero/conf/data"
run_compat "$S/etc/ncz" "$S/etc/nclawzero"
check "case5e: collision loop advances to .pre-ncz-rename.2" \
    bash -c "grep -q 'third-generation' '$S/etc/nclawzero.pre-ncz-rename.2/conf/data' && grep -q 'first-generation' '$S/etc/nclawzero.pre-ncz-rename/conf/data' && grep -q 'second-generation' '$S/etc/nclawzero.pre-ncz-rename.1/conf/data'"

# ===========================================================================
# Case 8: symlinks inside the legacy tree — dangling links and symlink
# sources are preserved as symlinks (regression: [ -e ] alone dropped
# dangling links before the cp -P branch could run).
# ===========================================================================
S="$T/case8"; mkdir -p "$S/etc" "$S/elsewhere"
mkdir -p "$S/etc/nclawzero"
printf 'real-file\n' > "$S/elsewhere/real"
ln -s "$S/elsewhere/real" "$S/etc/nclawzero/good-link"
ln -s "$S/elsewhere/missing" "$S/etc/nclawzero/dangling"
ln -s "$S/elsewhere" "$S/etc/nclawzero/dir-link"
run_compat "$S/etc/ncz" "$S/etc/nclawzero"

check "case8: dangling symlink preserved as symlink" \
    bash -c "[ -L '$S/etc/ncz/dangling' ] && [ \"\$(readlink '$S/etc/ncz/dangling')\" = '$S/elsewhere/missing' ]"
check "case8: valid symlink source preserved as symlink (not dereferenced)" \
    bash -c "[ -L '$S/etc/ncz/good-link' ] && [ \"\$(readlink '$S/etc/ncz/good-link')\" = '$S/elsewhere/real' ]"
check "case8: directory symlink preserved as symlink (not merged)" \
    bash -c "[ -L '$S/etc/ncz/dir-link' ] && [ \"\$(readlink '$S/etc/ncz/dir-link')\" = '$S/elsewhere' ]"
check "case8: legacy path is now a symlink" \
    bash -c "[ -L '$S/etc/nclawzero' ]"

# ===========================================================================
# Case 9: `ncz compat-paths` is wired in the INSTALLED CLI (/usr/local/bin/ncz
# comes from post-install/46-ncz-cli.sh main()), not only in the agent helper.
# Functional dispatch test with a stubbed migration + root shim — the real
# /etc and /var/lib are never touched.
# ===========================================================================
check "case9: hook main() has a compat-paths case arm" \
    bash -c "sed -n '/^main() {/,/^}/p' '$HOOK' | grep -q 'compat-paths)'"
check "case9: hook documents compat-paths in help" \
    bash -c "sed -n '/^ncz_help() {/,/^}/p' '$HOOK' | grep -q 'compat-paths'"

MAIN_FILE="$T/main.sh"
sed -n '/^main() {/,/^}/p' "$HOOK" > "$MAIN_FILE"
SHIM="$T/shim"; mkdir -p "$SHIM"
printf '#!/bin/bash\nif [ "${1:-}" = -u ]; then echo 0; else exec /usr/bin/id "$@"; fi\n' > "$SHIM/id"
chmod 755 "$SHIM/id"
MARKER="$T/compat-called"
if PATH="$SHIM:$PATH" bash -c "
    set -uo pipefail
    . '$FUNC_FILE'
    ncz_compat_paths() { touch '$MARKER'; return 0; }
    . '$MAIN_FILE'
    main compat-paths
" > "$T/dispatch.out" 2>&1; then d9=0; else d9=$?; fi
check "case9: main compat-paths dispatches to the migration (exit 0)" \
    bash -c "[ '$d9' = 0 ] && [ -f '$MARKER' ]"
# Non-root must be told to use sudo, and the migration must NOT run.
# Use a non-root id SHIM (like the root shim above) so this check is
# deterministic whether the test script itself runs as root (CI containers)
# or as an unprivileged user — the real `id -u` would return 0 under root
# and make this case fail spuriously.
rm -f "$MARKER"
NSHIM="$T/nshim"; mkdir -p "$NSHIM"
printf '#!/bin/bash\nif [ "${1:-}" = -u ]; then echo 1000; else exec /usr/bin/id "$@"; fi\n' > "$NSHIM/id"
chmod 755 "$NSHIM/id"
if PATH="$NSHIM:$PATH" bash -c "
    set -uo pipefail
    . '$FUNC_FILE'
    ncz_compat_paths() { touch '$MARKER'; return 0; }
    . '$MAIN_FILE'
    main compat-paths
" > "$T/dispatch-nonroot.out" 2>&1; then d9n=0; else d9n=$?; fi
check "case9: non-root compat-paths refuses with sudo hint and does not migrate" \
    bash -c "[ '$d9n' != 0 ] && ! [ -f '$MARKER' ] && grep -q 'sudo ncz compat-paths' '$T/dispatch-nonroot.out'"
# Unknown subcommands still fail (dispatch not broken).
if bash -c "
    set -uo pipefail
    . '$FUNC_FILE'
    . '$MAIN_FILE'
    main no-such-subcommand
" > "$T/dispatch-bogus.out" 2>&1; then d9b=0; else d9b=$?; fi
check "case9: unknown subcommand still rejected" \
    bash -c "[ '$d9b' != 0 ] && grep -q 'unknown subcommand' '$T/dispatch-bogus.out'"

# ===========================================================================
# Case 10: the three copies of the migration functions are byte-identical
# (assets/ncz-compat-paths.sh is the contract copy; the hook embed and the
# agent-helper copy must not drift).
# ===========================================================================
F_HOOK="$T/f-hook.sh"; F_ASSET="$T/f-asset.sh"; F_CLI="$T/f-cli.sh"
extract_funcs "$HOOK" "$F_HOOK"
extract_funcs "$ASSET" "$F_ASSET"
extract_funcs "$CLI_ASSET" "$F_CLI"
# Normalize: strip comment-only lines and blank lines so prose differences
# do not mask logic drift, then compare the code itself. The normalizer is
# a real executable (a shell function would not be visible inside bash -c,
# which would silently compare two empty streams).
NORM="$T/norm.sh"
printf '#!/bin/bash\ngrep -v "^[[:space:]]*#" "$1" | grep -v "^[[:space:]]*$"\n' > "$NORM"
chmod 755 "$NORM"
check "case10: hook embed == contract copy (code)" \
    bash -c "diff <('$NORM' '$F_HOOK') <('$NORM' '$F_ASSET') > /dev/null"
check "case10: agent helper == contract copy (code)" \
    bash -c "diff <('$NORM' '$F_CLI') <('$NORM' '$F_ASSET') > /dev/null"
# The INSTALLED CLI is the heredoc inside the hook; its embedded copy must
# match the contract too (otherwise `ncz compat-paths` runs different code
# than the installer).
HEREDOC="$T/heredoc.sh"
sed -n "/<<'NCZ'$/,/^NCZ$/p" "$HOOK" | sed '1d;$d' > "$HEREDOC"
F_HD="$T/f-heredoc.sh"
extract_funcs "$HEREDOC" "$F_HD"
check "case10: installed-CLI heredoc embed == contract copy (code)" \
    bash -c "diff <('$NORM' '$F_HD') <('$NORM' '$F_ASSET') > /dev/null"
# The loader-install function is shared between the installer hook and the
# agent helper (agent_bootstrap calls it); the two copies must not drift.
L_HOOK="$T/l-hook.sh"; L_CLI="$T/l-cli.sh"
sed -n '/^ncz_install_agent_loader() {/,/^}/p' "$HOOK" > "$L_HOOK"
sed -n '/^ncz_install_agent_loader() {/,/^}/p' "$CLI_ASSET" > "$L_CLI"
check "case10: loader function present in hook and agent helper" \
    bash -c "[ -s '$L_HOOK' ] && [ -s '$L_CLI' ]"
check "case10: hook loader function == agent helper loader function (code)" \
    bash -c "diff <('$NORM' '$L_HOOK') <('$NORM' '$L_CLI') > /dev/null"
check "case10: agent_bootstrap calls the shared loader function" \
    bash -c "sed -n '/^agent_bootstrap() {/,/^}/p' '$CLI_ASSET' | grep -q 'ncz_install_agent_loader'"

# ===========================================================================
# Case 11: portable relative-symlink fallback (no realpath --relative-to).
# A failing realpath shim forces the fallback; the link must still resolve.
# Regression: the character-wise common-prefix strip built ../z for
# /etc/ncz + /etc/nclawzero (common prefix 'etc/nc'), resolving to /z.
# ===========================================================================
RSHIM="$T/rshim"; mkdir -p "$RSHIM"
printf '#!/bin/bash\nexit 1\n' > "$RSHIM/realpath"
chmod 755 "$RSHIM/realpath"
run_compat_norealpath() {
    local newdir="$1" oldpath="$2"
    PATH="$RSHIM:$PATH" bash -c "set -euo pipefail; . '$FUNC_FILE'; ncz_migrate_compat_dir '$newdir' '$oldpath'"
}
S="$T/case11"; mkdir -p "$S/etc" "$S/var/lib"
run_compat_norealpath "$S/etc/ncz" "$S/etc/nclawzero"
run_compat_norealpath "$S/var/lib/ncz" "$S/var/lib/nclawzero"
check "case11: fallback symlink /etc/nclawzero resolves to /etc/ncz" \
    bash -c "[ -L '$S/etc/nclawzero' ] && [ \"\$(readlink -f '$S/etc/nclawzero')\" = '$S/etc/ncz' ]"
check "case11: fallback symlink /var/lib/nclawzero resolves to /var/lib/ncz" \
    bash -c "[ -L '$S/var/lib/nclawzero' ] && [ \"\$(readlink -f '$S/var/lib/nclawzero')\" = '$S/var/lib/ncz' ]"
check "case11: fallback target is relative" \
    bash -c "case \"\$(readlink '$S/etc/nclawzero')\" in /*) exit 1 ;; *) exit 0 ;; esac"
# Fallback with a real legacy dir to migrate (merge + link in one pass).
S="$T/case11b"; mkdir -p "$S/etc/nclawzero/sub"
printf 'payload\n' > "$S/etc/nclawzero/sub/data"
run_compat_norealpath "$S/etc/ncz" "$S/etc/nclawzero"
check "case11: fallback path also migrates content loss-free" \
    bash -c "grep -q '^payload\$' '$S/etc/ncz/sub/data' && [ -L '$S/etc/nclawzero' ]"

# ===========================================================================
# Case 6: integration — the installer + CLI + asset copies carry the contract
# ===========================================================================
check "case6: embedded function in post-install/46-ncz-cli.sh defines ncz_migrate_compat_dir" \
    grep -q "ncz_migrate_compat_dir() {" "$HOOK"
check "case6: embedded function in post-install/46-ncz-cli.sh defines ncz_compat_merge" \
    grep -q "ncz_compat_merge() {" "$HOOK"
check "case6: installer calls ncz_compat_paths on every install/upgrade" \
    bash -c "grep -q '^if ncz_compat_paths;' '$HOOK'"
check "case6: assets/ncz-compat-paths.sh defines the same contract functions" \
    bash -c "grep -q 'ncz_migrate_compat_dir() {' '$ASSET' && grep -q 'ncz_compat_merge() {' '$ASSET'"
check "case6: agent helper exposes compat-paths" \
    grep -q "compat-paths) cmd_compat_paths" "$CLI_ASSET"
check "case6: legacy unit alias is a symlink to the canonical unit (not a [Unit]-only stub)" \
    bash -c "grep -q 'ln -sfn ncz-load-agent-images.service' '$CLI_ASSET' && ! grep -q 'cat > /etc/systemd/system/nclawzero-load-agent-images.service' '$CLI_ASSET'"

# ===========================================================================
# Case 7: source-level — no error-masking in the embedded compat functions
# ===========================================================================
check "case7: no '|| true' masking in the embedded compat functions" \
    bash -c "! { sed -n '/^ncz_compat_merge() {/,/^}$/p;/^ncz_migrate_compat_dir() {/,/^}$/p;/^ncz_compat_paths() {/,/^}$/p' '$HOOK'; } | grep -q '|| true'"
check "case7: symlink target is verified after creation (readlink -f guard)" \
    bash -c "sed -n '/^ncz_migrate_compat_dir() {/,/^}$/p' '$HOOK' | grep -q 'readlink -f'"

# ===========================================================================
# Case 12: stale pre-rename unit cleanup — EXECUTES THE REAL BLOCK extracted
# from post-install/46-ncz-cli.sh (no inline duplicate). A stale REAL
# nclawzero-load-agent-images.service must be REPLACED by the canonical
# loader + unit + alias symlink (quadlets still carry
# Requires=nclawzero-load-agent-images.service, so removal without a
# replacement breaks them). `systemctl disable` must receive a UNIT NAME,
# not a filesystem path; the stub below rejects anything else.
# ===========================================================================
# Extract the real loader-install function + cleanup block from the hook.
CLEANUP="$T/cleanup.sh"
sed -n '/^ncz_install_agent_loader() {/,/^}/p' "$HOOK" > "$CLEANUP"
sed -n '/^STALE_LEGACY_UNIT=/,/^fi$/p' "$HOOK" >> "$CLEANUP"
grep -q '^ncz_install_agent_loader() {' "$CLEANUP" \
    && grep -q '^STALE_LEGACY_UNIT=' "$CLEANUP" \
    || { echo "FAIL  cannot extract loader/cleanup block from $HOOK"; exit 2; }

# Strict systemctl stub: logs every invocation; `disable` accepts exactly
# one argument and only a valid unit NAME (no slash, .service suffix);
# daemon-reload is a no-op; anything else fails. A path argument (the old
# bug) or a malformed call makes the stub exit non-zero.
STUB="$T/case12-stub"; mkdir -p "$STUB"
C12LOG="$T/case12-systemctl.log"
cat > "$STUB/systemctl" <<STUBEOF
#!/bin/bash
echo "systemctl \$*" >> "$C12LOG"
case "\${1:-}" in
    disable)
        [ \$# = 2 ] || { echo "stub: disable needs exactly one unit name" >&2; exit 1; }
        case "\$2" in
            */*)      echo "stub: refuse filesystem path: \$2" >&2; exit 1 ;;
            *.service) exit 0 ;;
            *)        echo "stub: not a .service unit name: \$2" >&2; exit 1 ;;
        esac
        ;;
    daemon-reload) exit 0 ;;
    *) echo "stub: unexpected systemctl call: \$*" >&2; exit 1 ;;
esac
STUBEOF
chmod 755 "$STUB/systemctl"

run_cleanup() { # $1 = sandbox root; runs the REAL hook block against it
    NCZ_UNIT_DIR="$1/etc/systemd/system" NCZ_SBIN_DIR="$1/usr/local/sbin" \
        PATH="$STUB:$PATH" bash -c "set -uo pipefail; . '$CLEANUP'"
}

# Scenario A: pre-rename host — stale REAL legacy unit, no canonical unit.
S="$T/case12a"; mkdir -p "$S/etc/systemd/system"
printf '[Unit]\nDescription=Stale\n[Service]\nType=oneshot\nExecStart=/usr/local/sbin/nclawzero-load-agent-images\n' \
    > "$S/etc/systemd/system/nclawzero-load-agent-images.service"
: > "$C12LOG"
if run_cleanup "$S"; then c12=0; else c12=$?; fi
check "case12: real cleanup block runs successfully (actual exit status)" \
    bash -c "[ '$c12' = 0 ]"
check "case12: stale REAL unit replaced by alias SYMLINK to canonical unit" \
    bash -c "[ -L '$S/etc/systemd/system/nclawzero-load-agent-images.service' ] && [ \"\$(readlink '$S/etc/systemd/system/nclawzero-load-agent-images.service')\" = ncz-load-agent-images.service ]"
check "case12: canonical unit ExecStart points at the INSTALLED loader script" \
    bash -c "grep -q \"^ExecStart=$S/usr/local/sbin/ncz-load-agent-images\$\" '$S/etc/systemd/system/ncz-load-agent-images.service' && [ -x '$S/usr/local/sbin/ncz-load-agent-images' ]"
check "case12: loader script reads the NEW image dir" \
    bash -c "grep -q 'IMAGE_DIR=/var/lib/ncz/agent-images' '$S/usr/local/sbin/ncz-load-agent-images'"
check "case12: disable called with a UNIT NAME (not a path)" \
    bash -c "grep -q '^systemctl disable nclawzero-load-agent-images.service\$' '$C12LOG'"
check "case12: no path-form disable invocation" \
    bash -c "! grep -q 'disable /' '$C12LOG'"
check "case12: daemon-reload issued after replacement" \
    bash -c "grep -q '^systemctl daemon-reload\$' '$C12LOG'"

# Scenario B: healthy host — alias symlink + canonical unit already present.
# The cleanup must leave them untouched and must NOT disable anything.
S="$T/case12b"; mkdir -p "$S/etc/systemd/system" "$S/usr/local/sbin"
printf '[Unit]\nDescription=Canonical\n[Service]\nType=oneshot\nExecStart=/usr/local/sbin/ncz-load-agent-images\n' \
    > "$S/etc/systemd/system/ncz-load-agent-images.service"
ln -s ncz-load-agent-images.service "$S/etc/systemd/system/nclawzero-load-agent-images.service"
printf '#!/bin/bash\n# pre-rename loader script still on disk\n' > "$S/usr/local/sbin/nclawzero-load-agent-images"
canon_before="$(cat "$S/etc/systemd/system/ncz-load-agent-images.service")"
: > "$C12LOG"
if run_cleanup "$S"; then c12b=0; else c12b=$?; fi
check "case12: healthy alias SYMLINK left intact (not treated as stale)" \
    bash -c "[ '$c12b' = 0 ] && [ -L '$S/etc/systemd/system/nclawzero-load-agent-images.service' ]"
check "case12: healthy canonical unit content untouched" \
    bash -c "[ \"\$(cat '$S/etc/systemd/system/ncz-load-agent-images.service')\" = '$canon_before' ]"
check "case12: healthy host triggers no systemctl disable" \
    bash -c "! [ -s '$C12LOG' ]"

# Scenario C: round-1 damage — an earlier rename build removed the real
# legacy unit without a replacement; the pre-rename loader script is still
# on disk. The cleanup must repair the missing canonical unit + alias.
S="$T/case12c"; mkdir -p "$S/etc/systemd/system" "$S/usr/local/sbin"
printf '#!/bin/bash\n# pre-rename loader script still on disk\n' > "$S/usr/local/sbin/nclawzero-load-agent-images"
: > "$C12LOG"
if run_cleanup "$S"; then c12c=0; else c12c=$?; fi
check "case12: missing canonical unit repaired when legacy script present" \
    bash -c "[ '$c12c' = 0 ] && [ -f '$S/etc/systemd/system/ncz-load-agent-images.service' ] && [ -L '$S/etc/systemd/system/nclawzero-load-agent-images.service' ]"

# Source guards: the hook itself must disable by NAME and install the
# replacement (never rm the stale unit without one).
check "case12: hook disables the stale unit by NAME, not by path" \
    bash -c "grep -q 'systemctl disable nclawzero-load-agent-images.service' '$HOOK' && ! grep -q 'systemctl disable \"\$STALE_LEGACY_UNIT\"' '$HOOK'"
check "case12: hook installs the replacement loader before retiring the stale unit" \
    bash -c "sed -n '/^STALE_LEGACY_UNIT=/,/^fi\$/p' '$HOOK' | grep -q 'ncz_install_agent_loader'"

# ===========================================================================
# Case 13: ownership + mode preservation — stat mode and uid:gid BEFORE and
# AFTER the migration. Regression: mkdir -p / install -d recreated migrated
# dirs root:root 0755, breaking the 1000:1000 0700 openclaw-home and widening
# restricted dirs. Runs as non-root (uid:gid stay the runner's) and as root
# (the openclaw-home tree is chowned to 1000:1000 first, proving ownership
# survives a root-run migration).
# ===========================================================================
S="$T/case13"; mkdir -p "$S/var/lib"
mkdir -p "$S/var/lib/nclawzero/openclaw-home/.config" "$S/var/lib/nclawzero/restricted"
printf 'state\n' > "$S/var/lib/nclawzero/openclaw-home/openclaw.json"
printf 'cfg\n' > "$S/var/lib/nclawzero/openclaw-home/.config/settings"
printf 'secret\n' > "$S/var/lib/nclawzero/restricted/token"
chmod 0700 "$S/var/lib/nclawzero/openclaw-home" "$S/var/lib/nclawzero/openclaw-home/.config"
chmod 0750 "$S/var/lib/nclawzero/restricted" "$S/var/lib/nclawzero"
chmod 0640 "$S/var/lib/nclawzero/openclaw-home/openclaw.json" "$S/var/lib/nclawzero/restricted/token"
if [ "$(id -u)" = 0 ]; then
    # Root runner (CI / user namespace): reproduce the real openclaw-home
    # ownership so the migration must preserve a DIFFERENT uid:gid.
    chown -R 1000:1000 "$S/var/lib/nclawzero/openclaw-home"
fi
b_home="$(stat -c '%a %u:%g' "$S/var/lib/nclawzero/openclaw-home")"
b_cfg="$(stat -c '%a %u:%g' "$S/var/lib/nclawzero/openclaw-home/.config")"
b_file="$(stat -c '%a %u:%g' "$S/var/lib/nclawzero/openclaw-home/openclaw.json")"
b_restr="$(stat -c '%a %u:%g' "$S/var/lib/nclawzero/restricted")"
b_token="$(stat -c '%a %u:%g' "$S/var/lib/nclawzero/restricted/token")"
b_top="$(stat -c '%a %u:%g' "$S/var/lib/nclawzero")"
run_compat "$S/var/lib/ncz" "$S/var/lib/nclawzero"
check "case13: openclaw-home mode+uid:gid preserved (no root:root 0755 re-own)" \
    bash -c "[ \"\$(stat -c '%a %u:%g' '$S/var/lib/ncz/openclaw-home')\" = '$b_home' ]"
check "case13: nested 0700 .config mode+uid:gid preserved" \
    bash -c "[ \"\$(stat -c '%a %u:%g' '$S/var/lib/ncz/openclaw-home/.config')\" = '$b_cfg' ]"
check "case13: 0640 state file mode+uid:gid preserved" \
    bash -c "[ \"\$(stat -c '%a %u:%g' '$S/var/lib/ncz/openclaw-home/openclaw.json')\" = '$b_file' ]"
check "case13: restricted 0750 subdir not widened" \
    bash -c "[ \"\$(stat -c '%a %u:%g' '$S/var/lib/ncz/restricted')\" = '$b_restr' ]"
check "case13: 0640 token file mode+uid:gid preserved" \
    bash -c "[ \"\$(stat -c '%a %u:%g' '$S/var/lib/ncz/restricted/token')\" = '$b_token' ]"
check "case13: fresh real dir inherits legacy top-level mode+owner" \
    bash -c "[ \"\$(stat -c '%a %u:%g' '$S/var/lib/ncz')\" = '$b_top' ]"
# ===========================================================================
# Case 13b: EXISTING destination directories are merged into but NEVER
# re-attributed — mode AND uid:gid stay exactly as they were, even when the
# legacy counterpart carries different attributes and the runner is root
# (the existing dest dirs are chowned to 1000:1000 first, so any re-own or
# mode widen from the legacy side is visible in the before/after stat).
# Covers an existing subdir (0700), a second existing subdir (0750) and the
# existing destination TOP dir (0710), plus loss-free two-way content merge.
# ===========================================================================
S="$T/case13b"; mkdir -p "$S/etc/nclawzero/kept" "$S/etc/nclawzero/secret" "$S/etc/ncz/kept" "$S/etc/ncz/secret"
printf 'legacy-only\n' > "$S/etc/nclawzero/kept/extra.cfg"
printf 'dest\n' > "$S/etc/ncz/kept/dest.cfg"
printf 'legacy-secret\n' > "$S/etc/nclawzero/secret/token"
printf 'dest-secret\n' > "$S/etc/ncz/secret/dest-token"
chmod 0700 "$S/etc/ncz/kept"
chmod 0750 "$S/etc/ncz/secret"
chmod 0710 "$S/etc/ncz"
chmod 0755 "$S/etc/nclawzero/kept" "$S/etc/nclawzero/secret"
if [ "$(id -u)" = 0 ]; then
    # Root runner (CI / user namespace): give the EXISTING destination dirs
    # a different owner than the legacy dirs so a re-own would be visible.
    chown 1000:1000 "$S/etc/ncz" "$S/etc/ncz/kept" "$S/etc/ncz/secret"
fi
b_kept="$(stat -c '%a %u:%g' "$S/etc/ncz/kept")"
b_secret="$(stat -c '%a %u:%g' "$S/etc/ncz/secret")"
b_top="$(stat -c '%a %u:%g' "$S/etc/ncz")"
run_compat "$S/etc/ncz" "$S/etc/nclawzero"
check "case13b: existing dest 0700 subdir mode+uid:gid NOT overwritten" \
    bash -c "[ \"\$(stat -c '%a %u:%g' '$S/etc/ncz/kept')\" = '$b_kept' ]"
check "case13b: existing dest 0750 subdir mode+uid:gid NOT overwritten" \
    bash -c "[ \"\$(stat -c '%a %u:%g' '$S/etc/ncz/secret')\" = '$b_secret' ]"
check "case13b: existing dest TOP dir mode+uid:gid NOT overwritten" \
    bash -c "[ \"\$(stat -c '%a %u:%g' '$S/etc/ncz')\" = '$b_top' ]"
check "case13b: two-way merge keeps legacy AND dest content (no data loss)" \
    bash -c "grep -q 'legacy-only' '$S/etc/ncz/kept/extra.cfg' && grep -q 'dest' '$S/etc/ncz/kept/dest.cfg' && grep -q 'legacy-secret' '$S/etc/ncz/secret/token' && grep -q 'dest-secret' '$S/etc/ncz/secret/dest-token'"

echo
echo "test-ncz-compat-paths: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]