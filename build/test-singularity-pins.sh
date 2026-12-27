#!/bin/bash
# test-singularity-pins.sh -- offline tests for the Singularity upstream pins
# (assets/singularity/upstream-pins.tsv, build/singularity-pins.sh) and their
# wiring into build-singularity.sh, preflight-freshness-gate.sh and
# singularity-patch-reconcile.py.
#
# The regression this guards (2026-10-06): the payload build re-pinned every
# submodule to its branch head, upstream pushed libsingularity f3d0f49, and
# the respin's stage 1 died on "ncz patch does not apply". The fixture below
# reproduces that exact shape with local repositories -- a patch that applies
# to the pinned commit, and an upstream head that no longer takes it -- so
# nothing here touches the network.
#
# Run: bash build/test-singularity-pins.sh   (exit 0 = all pass)
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PINS_SH="$ROOT/build/singularity-pins.sh"
PASS=0; FAIL=0
ok()  { echo "  ok   $*"; PASS=$((PASS + 1)); }
nok() { echo "  FAIL $*"; FAIL=$((FAIL + 1)); }

[ -r "$PINS_SH" ] || { echo "FAIL: $PINS_SH is missing -- the Singularity payload has no upstream pins"; exit 1; }

T="$(mktemp -d "${TMPDIR:-/tmp}/ncz-pins-test.XXXXXX")"
trap 'rm -rf "$T"' EXIT
export GIT_CONFIG_COUNT=2 GIT_CONFIG_KEY_0=protocol.file.allow GIT_CONFIG_VALUE_0=always \
       GIT_CONFIG_KEY_1=init.defaultBranch GIT_CONFIG_VALUE_1=main
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@t GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@t
export NCZ_SINGULARITY_PIN_CACHE="$T/cache" NCZ_SINGULARITY_GIT_TIMEOUT=30
q() { "$@" >/dev/null 2>&1; }

echo "== committed pin file =="
out="$(bash "$PINS_SH" validate 2>&1)" && ok "validate: $out" || nok "validate on the committed pin file: $out"
for p in . subprojects/libsingularity subprojects/singularity-shell vetro singularity-boot-splash iride; do
    s="$(bash "$PINS_SH" sha "$p" 2>/dev/null)"
    grep -qE '^[0-9a-f]{40}$' <<<"$s" && ok "pinned: $p @ ${s:0:12}" || nok "no 40-hex pin for $p"
done

echo "== libsingularity pin matches the pinned payload =="
# The four libsingularity patches retired on 2026-11-25 are upstream only from
# b315e5f on. On 2026-12-20 the pin went back to an older commit while the queue
# stayed without them, so a rebuilt payload would have lost those fixes (the
# user theme would no longer override the built-in colors).
want="$(sed -n 's/^# payload-libsingularity: //p' "$ROOT/manifests/singularity-payload.tsv")"
have="$(bash "$PINS_SH" sha subprojects/libsingularity 2>/dev/null)"
[ -n "$want" ] && [ "$have" = "$want" ] && ok "libsingularity pin is the payload's ${want:0:12}" \
    || nok "libsingularity pin ${have:-missing} is not the payload's ${want:-(none recorded)}"

echo "== wiring (fails on a tree that still builds from branch heads) =="
B="$ROOT/build/build-singularity.sh"
grep -q 'singularity-pins.sh checkout-tree singularity-desktop' "$B" && ok "build-singularity: submodules checked out at their pins" || nok "build-singularity does not call checkout-tree"
grep -q 'singularity-pins.sh clone \. singularity-desktop' "$B" && ok "build-singularity: superproject cloned at its pin" || nok "superproject not cloned at its pin"
grep -q 'singularity-pins.sh clone vetro vetro' "$B" && ok "build-singularity: vetro pinned" || nok "vetro not pinned"
grep -q 'singularity-pins.sh clone singularity-boot-splash singularity-boot-splash' "$B" && ok "build-singularity: boot splash pinned" || nok "boot splash not pinned"
if grep -q 'singularity-pins.sh clone iride "$WORK_DIR/iride"' "$B"; then ok "build-singularity: iride pinned into the build workspace"; else nok "iride not pinned"; fi
# Ours only: the pre-existing container chdirs (the base bootstrap and the
# harness at the tail) are not under review here, so assert on what the iride
# step uses instead: a workspace-relative destination and a subshell cd.
if grep -q 'clone iride "$WORK_DIR/iride"' "$B" \
    && grep -q '( cd "$WORK_DIR/iride" && zig build' "$B"; then
    ok "build-singularity: the iride checkout and build stay in the workspace"
else
    nok "the iride checkout or build does not use the workspace directory"
fi
if grep -q 'zig build -Doptimize=ReleaseSafe -Dcpu=baseline --prefix /usr' "$B"; then ok "build-singularity: iride built with zig at the baseline CPU"; else nok "iride zig build (baseline CPU) missing"; fi
if grep -q 'xvfb-run -a' "$B"; then ok "build-singularity: compile/install run under xvfb-run (iride needs a display)"; else nok "no xvfb-run for iride rendering"; fi
if grep -q 'libsingularity:iride=enabled' "$B" && grep -q 'singularity-shell:iride=enabled' "$B" && grep -q 'singularity-themes:iride=enabled' "$B"; then
    ok "build-singularity: iride meson options enabled for lib/shell/themes"
else
    nok "iride meson options missing"
fi
# singularity-shell dropped its iride option (pin da25158); meson refuses an
# unknown subproject option, so the shell flag must be gated on the option.
if grep -qF 'grep -qw iride subprojects/singularity-shell/meson_options.txt' "$B" \
   && grep -qF '${SHELL_IRIDE_OPT:+"$SHELL_IRIDE_OPT"}' "$B"; then
    ok "build-singularity: the shell iride flag is passed only when the pinned shell defines it"
else
    nok "the shell iride flag is passed unconditionally (meson: unknown option)"
fi
# No single named icon: the staged-vs-sources count below is the fail-closed gate.
if grep -q 'singularity-account-secure-mail.iride' "$B"; then nok "a hard-coded icon name is asserted (the themes rename icons)"; else ok "build-singularity: no hard-coded staged icon name"; fi
# The staged-icon count is held against the build tree's iride/ .iride sources
# (one file per icon; 248 source dirs at singularity-themes 3fa9d2e8), not
# against a magic 100, and both counts are printed.
if grep -qF '_iride_themes_root=subprojects/singularity-themes/iride' "$B" \
   && grep -qF '_iride_src_count="$(_iride_count_or_die "$_iride_themes_root" themes sources)"' "$B" \
   && grep -qF '_iride_staged_count="$(_iride_count_or_die "$STAGE_PREFIX" stage)"' "$B" \
   && grep -qF 'iride: iride/ .iride sources: $_iride_src_count ($_iride_themes_root), .iride files staged: $_iride_staged_count ($STAGE_PREFIX)' "$B" \
   && grep -qF '[ "$_iride_staged_count" -ge "$_iride_src_count" ]' "$B"; then
    ok "build-singularity: staged .iride count is held against the iride/ sources (both printed)"
else
    nok "counted .iride gate (staged vs iride/ sources, both counts printed) missing"
fi
if grep -qF 'find "$1" -name "*.iride" -type f -printf' "$B"; then
    ok "build-singularity: the iride/ source count does not assume a directory depth"
else
    nok "the iride/ source count is depth-bound or missing"
fi
# Sources are iride/<context>/<name> entries (what tools/iride-icons.py scans),
# not .iride files: the pinned themes ship none, and a file count read 0.
if grep -qF '_cis_listing="$(find "$1" -mindepth 2 -maxdepth 2 -printf "x\n" 2>/dev/null)" || return 1' "$B" \
   && grep -qF '_iride_themes_srcs="$(_iride_count_or_die subprojects/singularity-themes/iride themes sources)"' "$B"; then
    ok "build-singularity: iride sources are counted as iride/<context>/<name> entries"
else
    nok "the iride source count does not match the themes tool layout"
fi
# The counter must never turn a failed walk into "0 sources" or leave its
# result as anything but one plain decimal for the -lt/-ge comparisons.
if grep -qF '_cif_listing="$(find "$1" -name "*.iride" -type f -printf "x\n" 2>/dev/null)" || return 1' "$B" \
   && grep -qF '""|*[!0-9]*) echo "ERROR: .iride count for $1 ($2) is not a number' "$B"; then
    ok "build-singularity: a broken .iride walk fails closed and the count is checked numeric"
else
    nok "the .iride counter can read a failed walk as zero or a non-number"
fi
# xvfb/xauth are what makes the iride build able to render; name them before
# the build rather than failing inside zig.
if grep -qF 'for _tool in xvfb-run Xvfb xauth; do' "$B"; then
    ok "build-singularity: xvfb-run/Xvfb/xauth are required before building iride"
else
    nok "the iride build does not check for its headless X tools"
fi
# AVX-512 gate: the opmask brace form must survive the shell, and shared
# objects (not always executable) must be candidates, not only +x files.
_sel="$(sed -n '/^# AVX-512 gate/,/^fi$/p' "$B")"
if grep -qF 'grep -Eo "$_avx512_re" | wc -l' <<<"$_sel" \
   && grep -qF "_avx512_re=\"%zmm[0-9]+|[{]%k[1-7][}]\"" <<<"$_sel"; then
    ok "build-singularity: AVX-512 pattern matches zmm and {k\$n} opmask registers"
else
    nok "the AVX-512 pattern is missing or mangled"
fi
if grep -qF -- '-perm -u+x -o -name "*.so" -o -name "*.so.*"' <<<"$_sel"; then
    ok "build-singularity: AVX-512 scan covers non-executable shared objects"
else
    nok "the AVX-512 scan skips shared objects that are not executable"
fi
if grep -qF 'command -v zig >/dev/null' "$B"; then
    ok "build-singularity: zig is checked before the iride build"
else
    nok "the iride build runs without a zig presence check"
fi
# Inside the single-quoted BUILD_SCRIPT the quotes are spliced ('"'"'), so the
# raw text carries the splice; test-build-singularity-script-quoting.sh checks
# that the container receives the plain option('iride' pattern.
if grep -qF "grep -qF \"option('\"'\"'iride'\"'\"'\" subprojects/singularity-themes/meson_options.txt" "$B"; then
    ok "build-singularity: themes iride option is required, not assumed"
else
    nok "themes iride option is not required before -Diride=enabled"
fi
if grep -q 'libiride.so' "$B"; then ok "build-singularity: libiride staged into the payload lib"; else nok "libiride not staged"; fi
if grep -q 'zmm' "$B"; then ok "build-singularity: amd64 AVX-512 (zmm) objdump gate"; else nok "AVX-512 zmm gate missing"; fi
grep -q 'SINGULARITY_SOURCE_DIR:-}" \] && \[ "\$NCZ_SINGULARITY_TRACK_HEAD" = 1 \]' "$B" \
    && ok "build-singularity: branch-head re-pin only under NCZ_SINGULARITY_TRACK_HEAD=1" || nok "branch-head re-pin is still the default"
grep -q 'singularity-opt.tgz.sources' "$B" && ok "build-singularity: writes the upstream provenance sidecar" || nok "no provenance sidecar"
G="$ROOT/build/preflight-freshness-gate.sh"
grep -q 'singularity-pins.sh" check-patches' "$G" && ok "preflight [2]: patches checked against the pins" || nok "preflight [2] does not check the pins"
grep -q 'against real current upstream default branch' "$G" && nok "preflight [2] still applies patches to the upstream default branch" || ok "preflight [2]: no default-branch apply left"
grep -q 'def pin_contains' "$ROOT/build/singularity-patch-reconcile.py" && ok "reconcile: retires a merged patch only once the pin contains the merge" || nok "reconcile can retire a patch the pinned build still needs"

echo "== build-singularity.sh refuses before any container =="
# Stub container engines: if a regression let the script reach "docker run",
# the stub fails at once instead of starting a real payload build.
mkdir -p "$T/bin"
for ce in docker podman; do printf '#!/bin/sh\necho "STUB $0 $*" >&2\nexit 97\n' > "$T/bin/$ce"; chmod +x "$T/bin/$ce"; done
out="$(PATH="$T/bin:$PATH" OUT="$T/sinty-out" NCZ_SINGULARITY_PINS="$T/absent.tsv" bash "$B" 2>&1)"; rc=$?
[ "$rc" != 0 ] && grep -q 'pin file not found' <<<"$out" \
    && ok "missing pin file -> exit $rc: $(grep -m1 'pin file not found' <<<"$out")" || nok "missing pin file not refused (rc=$rc): $out"
out="$(PATH="$T/bin:$PATH" OUT="$T/sinty-out" SINGULARITY_REF=master bash "$B" 2>&1)"; rc=$?
[ "$rc" != 0 ] && grep -q 'not honoured in a pinned build' <<<"$out" \
    && ok "SINGULARITY_REF in a pinned build -> refused" || nok "SINGULARITY_REF silently honoured (rc=$rc)"

echo "== fixture: upstream repositories =="
U="$T/up"; mkdir -p "$U"
mkrepo() { git init -q "$U/$1" && printf '%s\n' "${@:2}" > "$U/$1/file.txt" && git -C "$U/$1" add -A && git -C "$U/$1" commit -qm init; }
mkrepo lib "a {" "  color: red;" "}" "b {" "  color: blue;" "}"
mkrepo loginui "splash 16%" "bar 220"
mkrepo vetro "vetro"
mkrepo shell "shell"
mkrepo iride "iride"
LIB1="$(git -C "$U/lib" rev-parse HEAD)"
LOG1="$(git -C "$U/loginui" rev-parse HEAD)"
git init -q "$U/boot-splash" && echo bs > "$U/boot-splash/f" && git -C "$U/boot-splash" add -A
q git -C "$U/boot-splash" submodule add "file://$U/loginui" subprojects/singularity-loginui
git -C "$U/boot-splash" commit -qm init
git init -q "$U/sd" && echo sd > "$U/sd/f" && git -C "$U/sd" add -A
q git -C "$U/sd" submodule add -b main "file://$U/lib" subprojects/lib
q git -C "$U/sd" submodule add -b main "file://$U/shell" subprojects/shell
q git -C "$U/sd" submodule add "file://$U/loginui" subprojects/singularity-loginui
git -C "$U/sd" commit -qm init
SD1="$(git -C "$U/sd" rev-parse HEAD)"
SH1="$(git -C "$U/shell" rev-parse HEAD)"
BS1="$(git -C "$U/boot-splash" rev-parse HEAD)"
VE1="$(git -C "$U/vetro" rev-parse HEAD)"
IR1="$(git -C "$U/iride" rev-parse HEAD)"
# Upstream moves on AFTER the pin: the f3d0f49 shape -- the lines our patch
# touches are rewritten on the branch head.
sed -i.bak 's/color: red;/color: var(--accent);/' "$U/lib/file.txt" && rm -f "$U/lib/file.txt.bak"
git -C "$U/lib" commit -qam "upstream feature drop"
LIB2="$(git -C "$U/lib" rev-parse HEAD)"

P="$T/patches"; mkdir -p "$P/lib" "$P/singularity-loginui"
( cd "$T" && rm -rf w && git clone -q "$U/lib" w && git -C w checkout -q "$LIB1" \
  && sed -i.bak 's/color: red;/color: red;\n  border: 1px solid;/' w/file.txt && rm -f w/file.txt.bak \
  && git -C w diff > "$P/lib/0001-outline.patch" && rm -rf w )
( cd "$T" && rm -rf w && git clone -q "$U/loginui" w \
  && sed -i.bak 's/splash 16%/splash fit/' w/file.txt && rm -f w/file.txt.bak \
  && git -C w diff > "$P/singularity-loginui/0001-fit.patch" && rm -rf w )
[ -s "$P/lib/0001-outline.patch" ] && [ -s "$P/singularity-loginui/0001-fit.patch" ] || { echo "fixture patch generation failed"; exit 1; }

writepins() {  # writepins <lib-sha> [extra rows...]
    {
        echo "# fixture"
        printf '.\tfile://%s\tmain\t%s\n' "$U/sd" "$SD1"
        printf 'subprojects/lib\tfile://%s\tmain\t%s\n' "$U/lib" "$1"
        printf 'subprojects/shell\tfile://%s\tmain\t%s\n' "$U/shell" "$SH1"
        printf 'subprojects/singularity-loginui\tfile://%s\t-\t%s\n' "$U/loginui" "$LOG1"
        printf 'vetro\tfile://%s\tmain\t%s\n' "$U/vetro" "$VE1"
        printf 'singularity-boot-splash\tfile://%s\tmain\t%s\n' "$U/boot-splash" "$BS1"
        printf 'iride\tfile://%s\tmain\t%s\n' "$U/iride" "$IR1"
        shift; for r in "$@"; do printf '%s\n' "$r"; done
    } > "$T/pins.tsv"
}
export NCZ_SINGULARITY_PINS="$T/pins.tsv" NCZ_SINGULARITY_PATCHES="$P"
pins() { bash "$PINS_SH" "$@"; }

echo "== check-patches =="
writepins "$LIB1"
out="$(pins check-patches 2>&1)"; rc=$?
[ "$rc" = 0 ] && ok "patches apply to the pinned commit although upstream head moved (rc=0)" || nok "pinned check failed (rc=$rc): $out"
grep -q 'OK: singularity-loginui(boot-splash@' <<<"$out" && ok "loginui queue also checked against the boot splash's bundled copy" || nok "boot splash loginui copy not checked: $out"
( cd "$T" && rm -rf h && git clone -q "$U/lib" h && ! git -C h apply --check "$P/lib/0001-outline.patch" 2>/dev/null ) \
    && ok "control: the same patch does NOT apply to the upstream head (the old build's input)" || nok "fixture does not reproduce the drift"
writepins "$LIB2"
out="$(pins check-patches 2>&1)"; rc=$?
[ "$rc" = 1 ] && grep -q 'FAIL: lib/0001-outline.patch does NOT apply' <<<"$out" \
    && ok "pin moved onto the drifted head -> rc=1, patch named" || nok "drifted pin not caught (rc=$rc): $out"
writepins 0123456789abcdef0123456789abcdef01234567
out="$(pins check-patches 2>&1)"; rc=$?
[ "$rc" = 1 ] && grep -q 'does not exist' <<<"$out" && ok "nonexistent pinned commit -> rc=1" || nok "nonexistent pin not caught (rc=$rc): $out"

echo "== offline =="
writepins "$LIB1"
q pins fetch-cache && ok "fetch-cache mirrored every pinned repo" || nok "fetch-cache failed"
mv "$U" "$T/up.away"
out="$(pins check-patches 2>&1)"; rc=$?
[ "$rc" = 0 ] && ok "check-patches works offline from the pin cache" || nok "offline check failed (rc=$rc): $out"
rm -rf "$T/cache"
out="$(pins check-patches 2>&1)"; rc=$?
[ "$rc" = 2 ] && grep -q 'WARN: cannot verify' <<<"$out" && ok "offline and uncached -> rc=2 (WARN, not a false OK)" || nok "uncached offline not reported (rc=$rc): $out"
mv "$T/up.away" "$U"

echo "== clone from the pin cache (URL unreachable: the ssh-less container) =="
# Regression 2026-11-13: the fork-sync pin edit points the '.' row at the
# fork's ssh:// URL, and build-singularity clones it INSIDE the build
# container, which carries no ssh credentials. fetch-cache runs on the host;
# a clone must then serve the pinned bytes from the local mirror even with
# the upstream URL unreachable.
writepins "$LIB1"
W="$T/work"; mkdir -p "$W"
q pins fetch-cache || nok "fetch-cache failed (needed for the cache-clone probe)"
mv "$U" "$T/up.away"
rm -rf "$W"; mkdir -p "$W"
( cd "$W" && pins clone vetro v >/dev/null 2>&1 ) \
    && ok "clone succeeds from the pin cache with the URL unreachable" \
    || nok "clone does not fall back to the pin cache (ssh-less container breaks)"
[ "$(git -C "$W/v" rev-parse HEAD 2>/dev/null)" = "$VE1" ] \
    && ok "cache-served clone is checked out at the pinned commit" || nok "cache-served clone is not at the pin"
mv "$T/up.away" "$U"

echo "== checkout-tree / clone =="
writepins "$LIB1"
W="$T/work"; mkdir -p "$W"
( cd "$W" && pins clone . sd >/dev/null 2>&1 && pins checkout-tree sd >/dev/null 2>&1 ) && ok "superproject cloned and tree checked out at pins" || nok "pinned checkout failed"
[ "$(git -C "$W/sd/subprojects/lib" rev-parse HEAD 2>/dev/null)" = "$LIB1" ] && ok "submodule at its pin, not its branch head" || nok "submodule not at pin"

# Regression 2026-11-13 14:20Z (Track A run 6): a wedged submodule checkout
# (a .git gitfile whose gitdir died with the re-cloned superproject) passes
# the -e .git test but cannot resolve HEAD -> "fatal: cannot change to ..." ->
# "is not at its pin after checkout". checkout-tree must self-heal: clear the
# wedge and materialise the submodule at the pin again.
rm -rf "$W/sd/subprojects/lib/.git"
printf 'gitdir: %s\n' "$T/nowhere-gone" > "$W/sd/subprojects/lib/.git"
out="$(cd "$W" && pins checkout-tree sd 2>&1)"; rc=$?
[ "$rc" = 0 ] && ok "wedged submodule checkout (dead gitdir gitfile) is self-healed" \
    || nok "wedged submodule checkout hard-dies (the 14:20Z Track A failure): $out"
[ "$(git -C "$W/sd/subprojects/lib" rev-parse HEAD 2>/dev/null)" = "$LIB1" ] \
    && ok "self-healed submodule is back at its pin" || nok "self-healed submodule is not at the pin"
out="$(pins provenance "$W/sd" 2>&1)"
grep -qx "subprojects/lib $LIB1" <<<"$out" && ok "provenance records the pinned commit" || nok "provenance wrong: $out"
( cd "$W" && pins clone singularity-boot-splash bs >/dev/null 2>&1 ) && [ -f "$W/bs/subprojects/singularity-loginui/file.txt" ] \
    && ok "boot splash cloned at its pin with its bundled loginui" || nok "boot splash pinned clone failed"
if ( cd "$W" && pins clone iride ir >/dev/null 2>&1 ) && [ "$(git -C "$W/ir" rev-parse HEAD 2>/dev/null)" = "$IR1" ]; then
    ok "iride cloned at its pinned commit (standalone repo)"
else
    nok "iride pinned clone failed"
fi
# Upstream adds a submodule; the pin file is not updated.
git init -q "$U/newsub" && echo n > "$U/newsub/f" && git -C "$U/newsub" add -A && git -C "$U/newsub" commit -qm init
q git -C "$U/sd" submodule add -b main "file://$U/newsub" subprojects/singularity-accounts
git -C "$U/sd" commit -qm "add accounts"
SD2="$(git -C "$U/sd" rev-parse HEAD)"
sed "s/$SD1/$SD2/" "$T/pins.tsv" > "$T/pins2.tsv"
rm -rf "$W"; mkdir -p "$W"
out="$(cd "$W" && NCZ_SINGULARITY_PINS="$T/pins2.tsv" bash "$PINS_SH" clone . sd >/dev/null 2>&1 && NCZ_SINGULARITY_PINS="$T/pins2.tsv" bash "$PINS_SH" checkout-tree sd 2>&1)"; rc=$?
[ "$rc" != 0 ] && grep -q "upstream pin missing: 'subprojects/singularity-accounts'" <<<"$out" \
    && ok "unpinned new submodule -> build fails naming it" || nok "unpinned submodule not refused (rc=$rc): $out"
writepins "$LIB1" "$(printf 'subprojects/gone\tfile:///nowhere\tmain\t%s' "$LIB1")"
rm -rf "$W"; mkdir -p "$W"
out="$(cd "$W" && pins clone . sd >/dev/null 2>&1 && pins checkout-tree sd 2>&1)"; rc=$?
[ "$rc" != 0 ] && grep -q "pins 'subprojects/gone' but" <<<"$out" && ok "stale pin row -> refused" || nok "stale pin not refused (rc=$rc): $out"
writepins "$LIB1"
sed -i.bak "s/\t-\t$LOG1/\t-\t$LIB1/" "$T/pins.tsv" && rm -f "$T/pins.tsv.bak"
rm -rf "$W"; mkdir -p "$W"
out="$(cd "$W" && pins clone . sd >/dev/null 2>&1 && pins checkout-tree sd 2>&1)"; rc=$?
[ "$rc" != 0 ] && grep -q 'gitlink' <<<"$out" && ok "branchless pin disagreeing with the superproject gitlink -> refused" || nok "gitlink mismatch not refused (rc=$rc): $out"

echo "== duplicate-basename pin rows (Singularity HEAD lists vetro twice) =="
# Regression 2026-11-13 (INBOX lane A 05:5xZ): the refreshed pin file froze
# TWO rows with the same url+sha under different paths (subprojects/vetro and
# vetro); both clone to the same basename dest and the second cmd_clone died
# on "clone destination already exists", failing the payload build. An
# already-present dest at the same url-normalised origin and pinned commit is
# reusable; anything else must still die.
writepins "$LIB1" "$(printf 'subprojects/vetro\tfile://%s/\tmain\t%s' "$U/vetro" "$VE1")"
rm -rf "$W"; mkdir -p "$W"
( cd "$W" && pins clone vetro v >/dev/null 2>&1 && pins clone subprojects/vetro v >/dev/null 2>&1 ) \
    && ok "duplicate basename at the same url+sha -> second clone reuses the dest" \
    || nok "duplicate-basename pin rows are not idempotent (2026-11-13 payload build failure)"
[ "$(git -C "$W/v" rev-parse HEAD 2>/dev/null)" = "$VE1" ] \
    && ok "reused dest is checked out at the pinned commit" || nok "reused dest is not at the pin"
out="$(cd "$W" && pins clone singularity-boot-splash v 2>&1)"; rc=$?
[ "$rc" != 0 ] && grep -q 'clone destination' <<<"$out" \
    && ok "different repository at the same dest -> still refused" || nok "different repo at an occupied dest not refused (rc=$rc): $out"
writepins "$LIB1"

# Each validate case starts from a freshly written pins file (writepins
# truncates, so the fixture is in a known state), and a "row missing" case is
# set up with a positive assertion on a variant file rather than by stripping
# the primary one.
echo "== validate =="
writepins "$LIB1"
out="$(pins validate 2>&1)"; rc=$?
[ "$rc" = 0 ] && ok "the complete fixture set validates (iride row included)" \
    || nok "the complete fixture set does not validate (rc=$rc): $out"
mkdir -p "$P/orphan" && echo x > "$P/orphan/0001-x.patch"
out="$(pins validate 2>&1)"; rc=$?
[ "$rc" != 0 ] && grep -q "patches exist for 'orphan'" <<<"$out" && ok "patch queue without a pin -> refused" || nok "unpinned patch queue accepted (rc=$rc): $out"
rm -rf "$P/orphan"
pins_without() {  # pins_without <name> <variant-file>
    grep -v "^$1	" "$T/pins.tsv" > "$2"
    [ "$(wc -l < "$2")" -eq "$(( $(wc -l < "$T/pins.tsv") - 1 ))" ]
}
pins_without vetro "$T/p3" && out="$(NCZ_SINGULARITY_PINS="$T/p3" pins validate 2>&1)"; rc=$?
[ "$rc" != 0 ] && grep -q "no upstream pin for 'vetro'" <<<"$out" && ok "missing vetro pin -> refused" || nok "missing vetro pin accepted (rc=$rc): $out"
pins_without iride "$T/p3i" && out="$(NCZ_SINGULARITY_PINS="$T/p3i" pins validate 2>&1)"; rc=$?
[ "$rc" != 0 ] && grep -q "no upstream pin for 'iride'" <<<"$out" \
    && ok "missing iride pin -> refused" || nok "missing iride pin accepted (rc=$rc): $out"
printf 'sub projects/y\tfile:///y\tmain\t%s\n' "$LIB1" >> "$T/pins.tsv"
out="$(pins validate 2>&1)"; rc=$?
[ "$rc" != 0 ] && grep -q 'empty or contains whitespace' <<<"$out" && ok "path with whitespace -> refused" || nok "whitespace path accepted (rc=$rc)"
printf 'subprojects/x\tfile:///x\tmain\tabc123\n' >> "$T/pins.tsv"
out="$(pins validate 2>&1)"; rc=$?
[ "$rc" != 0 ] && grep -q 'not a full 40-hex commit' <<<"$out" && ok "abbreviated sha -> refused" || nok "abbreviated sha accepted (rc=$rc)"

echo "== pin cache: fix-forward for the zoder review of 2726efcb =="
# Finding 1: ensure_commit's fallback fetch walked only heads+tags and omitted
# the target sha, so a pinned commit advertised only via a forge pseudo-ref
# (GitHub refs/pull/*, GitLab refs/merge-requests/*) could not land on a
# transport that refuses want-by-sha. The gap is NOT behaviourally reachable
# on git >= 2.5x defaults (verified 2026-11-13: local paths, file:// and a
# git daemon all accept want-by-sha), so the fallback SHAPE is asserted
# white-box here and the behavioural case below guards the end-to-end
# property (a refs/pull-only pin must land) against older/restricted servers.
grep -q "fetch -q \"\$m\" '+refs/heads/\*:refs/ncz-pin/\*' '+refs/pull/\*:refs/ncz-pin/pull/\*' --tags \"\$sha\"" "$PINS_SH" \
    && ok "cache fallback walks forge pseudo-refs and retries the target sha (review finding 1)" \
    || nok "cache fallback omits pseudo-refs or the target sha (review finding 1)"
grep -q "fetch -q --tags \"\$url\" '+refs/heads/\*:refs/ncz-pin/\*' '+refs/pull/\*:refs/ncz-pin/pull/\*' \"\$sha\"" "$PINS_SH" \
    && ok "network fallback walks forge pseudo-refs and retries the target sha (review finding 1)" \
    || nok "network fallback omits pseudo-refs or the target sha (review finding 1)"
git init -q "$T/pr" && echo pr > "$T/pr/f" && git -C "$T/pr" add -A && git -C "$T/pr" commit -qm pr
PR1="$(git -C "$T/pr" rev-parse HEAD)"
git -C "$T/pr" update-ref refs/pull/1/head "$PR1"
git -C "$T/pr" checkout -q --detach "$PR1"
git -C "$T/pr" update-ref -d refs/heads/main
printf 'subprojects/pr\tfile://%s\t-\t%s\n' "$T/pr" "$PR1" > "$T/pr-pins.tsv"
rm -rf "$W"; mkdir -p "$W"
out="$(cd "$W" && NCZ_SINGULARITY_PINS="$T/pr-pins.tsv" bash "$PINS_SH" clone subprojects/pr pr 2>&1)"; rc=$?
[ "$rc" = 0 ] && [ "$(git -C "$W/pr" rev-parse HEAD 2>/dev/null)" = "$PR1" ] \
    && ok "pinned commit advertised only via refs/pull lands through the fallback" \
    || nok "refs/pull-only pinned commit not fetched (review finding 1, rc=$rc): $out"
# ...and an unreachable URL must still fail closed when nothing can serve it.
printf 'subprojects/pr\tfile://%s/absent\t-\t%s\n' "$T" "$PR1" > "$T/pr-gone.tsv"
rm -rf "$W"; mkdir -p "$W"
out="$(cd "$W" && NCZ_SINGULARITY_PINS="$T/pr-gone.tsv" bash "$PINS_SH" clone subprojects/pr pr 2>&1)"; rc=$?
[ "$rc" != 0 ] && grep -q 'pinned upstream commit' <<<"$out" \
    && ok "unservable pin still fails closed" || nok "unservable pin not refused (rc=$rc): $out"

# Finding 3: the container needs the host cache location passed explicitly,
# not derived from the tree layout (build/.singularity-pin-cache assumed).
out="$(pins cache-path)"
[ "$out" = "$T/cache" ] && ok "cache-path prints the configured pin cache ($out)" || nok "cache-path wrong: $out"

# 07:0xZ preflight: fail LOUD naming the URL when the container could not
# reach it; rows the pin cache can serve need no network at all.
writepins "$LIB1"
q pins fetch-cache || nok "fetch-cache failed (needed for the reachability probe)"
mv "$U" "$T/up.away"
out="$(pins reachable 2>&1)"; rc=$?
[ "$rc" = 0 ] && grep -q 'pin cache' <<<"$out" \
    && ok "reachable: cache-served rows need no network" || nok "cache-served rows not recognised (rc=$rc): $out"
out="$(NCZ_SINGULARITY_PIN_CACHE="$T/cold-cache" pins reachable 2>&1)"; rc=$?
[ "$rc" != 0 ] && grep -q 'container cannot reach' <<<"$out" \
    && ok "reachable fails loud naming the URL" || nok "dead URL not reported loud (rc=$rc): $out"
mv "$T/up.away" "$U"

echo "== build-singularity.sh hardening (review findings 2+3 + 07:0xZ preflight) =="
grep -q 'WARN: pin cache refresh incomplete' "$B" \
    && nok "build-singularity still downgrades a pin-cache failure to a warning (review finding 2)" \
    || ok "pin-cache failure is no longer warn-only"
grep -q 'singularity-pins.sh" fetch-cache || {' "$B" \
    && ok "build-singularity hard-fails when the pin cache cannot be refreshed" || nok "no hard fail after fetch-cache"
grep -q 'singularity-pins.sh" reachable' "$B" \
    && ok "build-singularity runs the container-reachability preflight" || nok "no reachability preflight in build-singularity"
grep -q 'NCZ_SINGULARITY_PIN_CACHE=/ncz-pin-cache' "$B" \
    && ok "container pin cache is an explicit mount, not tree-relative" || nok "container cache path still derives from the tree layout (review finding 3)"
grep -q 'NCZ_SINGULARITY_PIN_CACHE=/ncz-build/.singularity-pin-cache' "$B" \
    && nok "old tree-relative cache env is still wired" || ok "tree-relative cache env removed"
echo "== abandoned partial clone + the real two-row vetro shape (lane A #11) =="
# The delivered pins list vetro TWICE -- subprojects/vetro (.../vetro.git,
# gitlink row) and vetro (.../vetro, standalone row) -- at one sha. And the
# 2026-11-13 12:55Z Track A payload build died on "existing vetro is not a
# usable git checkout": a killed earlier attempt had left a git-init'd dest
# with no HEAD. Both shapes must clone cleanly; a same-url+sha dest is
# reused (HEAD == sha, real .git), an abandoned partial is re-cloned.
printf 'subprojects/vetro\tfile://%s.git\t-\t%s\nvetro\tfile://%s\tmain\t%s\n' \
    "$U/vetro" "$VE1" "$U/vetro" "$VE1" > "$T/pins.tsv"
rm -rf "$W"; mkdir -p "$W"
( cd "$W" && pins clone vetro v >/dev/null 2>&1 && pins clone subprojects/vetro v >/dev/null 2>&1 ) \
    && ok "real two-row vetro shape (.git vs bare url) -> second clone reuses the dest" \
    || nok "real two-row vetro shape (.git vs bare url) is not idempotent"
[ "$(git -C "$W/v" rev-parse HEAD 2>/dev/null)" = "$VE1" ] \
    && ok "two-row reused dest is checked out at the pinned commit" || nok "two-row reused dest is not at the pin"
rm -rf "$W"; mkdir -p "$W"
git init -q "$W/v"
( cd "$W" && pins clone vetro v >/dev/null 2>&1 ) \
    && ok "abandoned partial clone (git-init'd, no HEAD) is re-cloned at the pin" \
    || nok "abandoned partial clone hard-dies (the 12:55Z Track A failure)"
[ "$(git -C "$W/v" rev-parse HEAD 2>/dev/null)" = "$VE1" ] \
    && ok "recovered dest is checked out at the pinned commit" || nok "recovered dest is not at the pin"
printf 'subprojects/vetro\tFILE://%s\t-\t%s\nvetro\tfile://%s\tmain\t%s\n' \
    "$U/vetro" "$VE1" "$U/vetro" "$VE1" > "$T/pins.tsv"
rm -rf "$W"; mkdir -p "$W"
( cd "$W" && pins clone vetro v >/dev/null 2>&1 && pins clone subprojects/vetro v >/dev/null 2>&1 ) \
    && ok "scheme-case url pair (FILE:// vs file://) -> same repo, dest reused" \
    || nok "scheme-case url pair treated as different repos"
[ "$(git -C "$W/v" rev-parse HEAD 2>/dev/null)" = "$VE1" ] \
    && ok "scheme-case reused dest is checked out at the pinned commit" || nok "scheme-case reused dest is not at the pin"

echo "== $PASS passed, $FAIL failed =="
[ "$FAIL" = 0 ]
