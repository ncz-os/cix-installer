#!/bin/bash
# test-greeter-vt-ordering.sh -- post-install/55-greeter.sh: the getty-wait
# helper's (ncz-greeter-wait-tty1) ordering check.
#
# The check asks `systemd-analyze verify` whether the getty@tty1 <-> greetd
# ordering can cycle. It passed a UNIT DIRECTORY as --root
# (/usr/lib/systemd/system): --root is the root of an operating-system tree
# and systemd-analyze searches <root>/etc/systemd/system and
# <root>/usr/lib/systemd/system beneath it, so the helper made it look for
# /usr/lib/systemd/system/etc/systemd/system, find nothing, and report a
# SOUND ordering as uncheckable -- the cycle warning fired on every boot.
#
# The verdict is decided from verify's DIAGNOSTIC, not its exit status: some
# systemd versions report an ordering cycle as a warning and still exit 0, and
# verify exits nonzero for a tree it cannot evaluate at all. Only systemd's two
# ordering-cycle phrases ("ordering cycle", "may cycle") count as a cycle; a
# bare "cyclic" (as in "acyclic") does not.
#
# Checks:
#   1. the helper uses the OS root (NCZ_ROOT, default /) as the verify root,
#      never a unit directory;
#   2. a clean verification is not accused of cycling;
#   3. a genuinely misordered (cyclic) tree is reported -- even when verify
#      exits 0;
#   4. an unevaluable tree, or a missing systemd-analyze, is "uncheckable", not
#      a cycle;
#   5. a bare "cyclic" mention is not read as a cycle.
# All cases drive the helper's OWN orders_cleanly through a stub
# `systemd-analyze` on $SB, so they are deterministic on any host (only the
# final smoke section needs the real tool).
set -u
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
HOOK="$SCRIPT_DIR/../post-install/55-greeter.sh"
T="$(mktemp -d "${TMPDIR:-/tmp}/test-greeter-vt-ordering.XXXXXX")"
trap 'rm -rf "$T"' EXIT
PASS=0; FAIL=0
ok() { echo "PASS: $1"; PASS=$((PASS + 1)); }
no() { echo "FAIL: $1"; FAIL=$((FAIL + 1)); }
block() {  # block <heredoc tag> -> body of `cat > ... <<'TAG'` in the hook
    awk -v t="$1" '$0 ~ "<<\x27" t "\x27$" {f=1; next} $0 == t {f=0} f' "$HOOK"
}
block WAITT > "$T/waitt"
# Fail fast: an empty extraction (a renamed/re-quoted heredoc tag) must not
# cascade into dozens of downstream checks that silently read an empty helper.
if [ ! -s "$T/waitt" ]; then
    no "55-greeter.sh has no WAITT block: nothing to check"
    echo "test-greeter-vt-ordering: $PASS passed, $FAIL failed"
    exit 1
fi
ok "55-greeter.sh writes the getty-wait helper (WAITT)"

# The ordering check lives in the helper as orders_cleanly(). Pull it out so it
# can be driven directly; a missing function is a hard failure, not a skip.
awk '/^orders_cleanly\(\) \{/{f=1} f{print} f&&/^\}/{exit}' "$T/waitt" > "$T/orders.sh"
[ -s "$T/orders.sh" ] && ok "the helper carries an orders_cleanly() check" \
    || no "the helper has no orders_cleanly() function"

# --- the root: an OS tree, never a unit directory ----------------------------
grep -q 'root=${NCZ_ROOT:-/}' "$T/waitt" \
    && ok "vt-ordering: the verify root is the OS root (NCZ_ROOT, default /)" \
    || no "vt-ordering does not use NCZ_ROOT as the verify root"
grep -q -- '--root=/usr/lib/systemd/system' "$T/waitt" \
    && no "vt-ordering still passes a unit directory as --root" \
    || ok "vt-ordering does not pass a unit directory as --root"
grep -q -- '--root="$root"' "$T/waitt" \
    && ok "vt-ordering passes the OS root to systemd-analyze" \
    || no "vt-ordering does not pass the OS root to systemd-analyze"
grep -q -- '--recursive-errors=no' "$T/waitt" \
    && ok "vt-ordering passes --recursive-errors=no (no false cycle from unrelated units)" \
    || no "vt-ordering still lets recursive errors decide the verdict"
grep -q 'getty@tty1.service greetd.service' "$T/waitt" \
    && ok "vt-ordering verifies getty@tty1.service and greetd.service by name" \
    || no "vt-ordering does not name both units"

# --- the classification: what the helper does with verify's answer ----------
SB="$T/bin"; mkdir -p "$SB"
cat > "$SB/systemd-analyze" <<'ANY'
#!/bin/sh
printf '%s\n' "$*" >> "${VT_ARGS:?}"
[ -s "${VT_ANALYZE_OUT:-/dev/null}" ] && cat "$VT_ANALYZE_OUT"
exit "$(cat "${VT_ANALYZE_RC:-/dev/null}" 2>/dev/null || echo 0)"
ANY
chmod +x "$SB/systemd-analyze"
: > "$T/args"; : > "$T/diag"; : > "$T/rc"

# run_check <exit-status> [diagnostic...] -> the helper's orders_cleanly verdict
# (0 clean / 1 cycle / 2 uncheckable). It is run in a subshell that defines the
# same `root` the helper uses, with the stub systemd-analyze on PATH.
run_check() {
    printf '%s\n' "$1" > "$T/rc"; shift
    if [ "$#" -gt 0 ]; then printf '%s\n' "$@" > "$T/diag"; else : > "$T/diag"; fi
    : > "$T/args"
    ( root="$FIXTURE_ROOT"; . "$T/orders.sh"
      PATH="$SB:/usr/bin:/bin" VT_ARGS="$T/args" VT_ANALYZE_OUT="$T/diag" \
          VT_ANALYZE_RC="$T/rc" orders_cleanly getty@tty1.service greetd.service )
    return $?
}
FIXTURE_ROOT="$T/osroot"; mkdir -p "$FIXTURE_ROOT"
# The helper's own root guard treats $root as an OS tree only when it holds at
# least one unit directory (`$root/etc/systemd/system` or
# `$root/usr/lib/systemd/system`). Give the stub-driven tree its root-level
# unit dir so the guard passes and the stub's classify path is reached; this
# is also the shape of the end-to-end trees built by mk_tree below.
mkdir -p "$FIXTURE_ROOT/usr/lib/systemd/system"

# 1. clean: verify succeeds and names no cycle.
run_check 0; rc=$?
[ "$rc" = 0 ] && ok "a clean verification passes the ordering check" \
    || no "a clean verification did not pass (verdict $rc)"
grep -q -- '--recursive-errors=no' "$T/args" \
    && ok "the check passes --recursive-errors=no to verify" \
    || no "the check does not pass --recursive-errors=no: $(cat "$T/args")"
grep -q -- 'getty@tty1.service greetd.service' "$T/args" \
    && ok "the check verifies both units by name" \
    || no "the check does not name both units: $(cat "$T/args")"
# exact-token equality on the recorded argv: it must be EXACTLY the OS root,
# never a unit directory and never a mere prefix match.
if awk -v want="--root=$FIXTURE_ROOT" '{ for (i = 1; i <= NF; i++) if ($i == want) found = 1 } END { exit !found }' "$T/args"; then
    ok "the check passes the OS root ($FIXTURE_ROOT), not a unit directory"
else
    no "the check does not pass exactly --root=$FIXTURE_ROOT: $(cat "$T/args")"
fi
awk '{ for (i = 1; i <= NF; i++) if ($i ~ /^--root=.*systemd\/system/) hit = 1 } END { exit !hit }' "$T/args" \
    && no "the check points --root at a systemd unit directory: $(cat "$T/args")" \
    || ok "the check never points --root at a systemd unit directory"

# 2. a real cycle: verify names it (and here also fails).
run_check 1 \
    'Found ordering cycle on greetd.service/start/verify' \
    'greetd.service: Job getty@tty1.service/start deleted to break ordering cycle'; rc=$?
[ "$rc" = 1 ] && ok "a cyclic ordering is reported (verdict 1)" \
    || no "a cyclic ordering was not reported (verdict $rc)"

# 3. the fragile case: verify names the cycle but EXITS 0. Only the diagnostic
# can catch this, and it must.
run_check 0 'Found ordering cycle on greetd.service/start'; rc=$?
[ "$rc" = 1 ] && ok "a cycle is caught even when verify exits 0 (verdict from the output)" \
    || no "a zero-exit cycle was not caught (verdict $rc)"

# 3a. the other systemd phrasing: "may cycle".
run_check 0 'greetd.service: Job getty@tty1.service/start may cycle'; rc=$?
[ "$rc" = 1 ] && ok "a 'may cycle' diagnostic is reported as a cycle" \
    || no "a 'may cycle' diagnostic was not reported (verdict $rc)"

# 3b. the classifier must NOT over-match the bare word "cyclic" (acyclic).
run_check 0 'getty@tty1.service: tree verified acyclic (/usr/lib/systemd/system/acyclic)'; rc=$?
[ "$rc" = 0 ] && ok "a bare 'cyclic' in unrelated output is not a cycle (verdict 0)" \
    || no "a mention of 'cyclic' was read as a cycle (verdict $rc)"
# ...and a NONZERO exit whose text only contains "cyclic" is uncheckable, not a
# cycle.
run_check 1 'greetd.service: cyclic option path /etc/keep-cyclic not found'; rc=$?
[ "$rc" = 2 ] && ok "a nonzero exit mentioning only 'cyclic' is uncheckable (verdict 2)" \
    || no "a bare 'cyclic' on a nonzero exit was read wrong (verdict $rc)"

# 4. uncheckable: verify could not evaluate the tree and says nothing about
# ordering. That is not a cycle.
run_check 1 'getty@tty1.service: Command /sbin/nonexistent is not executable: No such file or directory'; rc=$?
[ "$rc" = 2 ] && ok "an unevaluable tree is uncheckable, not a cycle (verdict 2)" \
    || no "an unevaluable tree was misclassified (verdict $rc)"

# 5. no systemd-analyze at all is the same "uncheckable", not a cycle.
mv "$SB/systemd-analyze" "$T/systemd-analyze.saved"
run_check 0; rc=$?
[ "$rc" = 2 ] && ok "a missing systemd-analyze is uncheckable (verdict 2)" \
    || no "a missing systemd-analyze was misclassified (verdict $rc)"
mv "$T/systemd-analyze.saved" "$SB/systemd-analyze"

# --- the warnings the helper logs for each verdict --------------------------
# The helper logs "ordering may cycle" for 1 and "could not be checked" for 2,
# and stays silent for 0. Drive the full helper's ordering block through a
# logger stub that records what was said.
cat > "$SB/logger" <<'LOGSTUB'
#!/bin/sh
echo "$*" >> "${VT_LOG:?}"
exit 0
LOGSTUB
chmod +x "$SB/logger"
run_logger_section() {
    # Extract just the orders_cleanly call + the case that logs, so the
    # classification is what is under test (not the bounded stop below it).
    awk '/^orders_cleanly\(\) \{/{f=1} f&&/^}/&&!done{done=1} done' "$T/waitt" \
        | awk '/orders_cleanly getty@tty1.service greetd.service/{f=1} f' \
        | awk '/^# Inactive covers/{exit} {print}' > "$T/warn.sh"
    : > "$T/log"
    # The functions the warn block needs are defined above it in the helper;
    # prepend orders_cleanly() so the extracted call works.
    { cat "$T/orders.sh"; echo "root=\${NCZ_ROOT:-/}"; cat "$T/warn.sh"; } > "$T/warn.full.sh"
    VT_LOG="$T/log" PATH="$SB:/usr/bin:/bin" VT_ARGS="$T/args" \
        VT_ANALYZE_OUT="$T/diag" VT_ANALYZE_RC="$T/rc" \
        NCZ_ROOT="$FIXTURE_ROOT" /bin/sh "$T/warn.full.sh"
}
run_check 0 'Found ordering cycle on greetd.service/start' >/dev/null 2>&1
run_logger_section >/dev/null 2>&1
grep -q 'ordering may cycle' "$T/log" \
    && ok "a cycle verdict logs the ordering-cycle warning" \
    || no "a cycle verdict logged no warning: $(cat "$T/log")"
run_check 1 'getty@tty1.service: Command /sbin/absent is not executable' >/dev/null 2>&1
run_logger_section >/dev/null 2>&1
grep -q 'could not be checked' "$T/log" \
    && ok "an uncheckable verdict logs the 'could not be checked' warning" \
    || no "an uncheckable verdict logged no warning: $(cat "$T/log")"
run_check 0 >/dev/null 2>&1
run_logger_section >/dev/null 2>&1
{ grep -q 'may cycle' "$T/log" || grep -q 'could not be checked' "$T/log"; } \
    && no "a clean verdict logged a warning anyway: $(cat "$T/log")" \
    || ok "a clean verdict logs no warning"

# --- end-to-end against the real systemd-analyze, where it can answer ------
# Best-effort smoke only: whether a host's verify can evaluate a fixture tree is
# host-dependent, and its exit status is not a cycle contract anyway. The clean,
# cyclic and uncheckable-vs-cycle splits are pinned DETERMINISTICALLY above.
if ! command -v systemd-analyze >/dev/null 2>&1; then
    echo "NOTE: systemd-analyze is not available on this host; the real-tool smoke section is skipped"
    echo "test-greeter-vt-ordering: $PASS passed, $FAIL failed"
    [ "$FAIL" -eq 0 ]
    exit $?
fi

mk_tree() {  # mk_tree <dir> <ordered|cyclic>
    local root=$1 mode=$2
    rm -rf "$root"; mkdir -p "$root/usr/lib/systemd/system"
    {
        printf '[Unit]\nDescription=getty on tty1\nDefaultDependencies=no\nBefore=sysinit.target\n'
        [ "$mode" = cyclic ] && printf 'After=greetd.service\n'
        printf '[Service]\nType=oneshot\nExecStart=/ncz-fixture/absent-getty\n'
    } > "$root/usr/lib/systemd/system/getty@tty1.service"
    {
        printf '[Unit]\nDescription=greetd\nDefaultDependencies=no\n'
        [ "$mode" = cyclic ] && printf 'Before=getty@tty1.service\n'
        printf '[Service]\nType=oneshot\nExecStart=/ncz-fixture/absent-greetd\n'
    } > "$root/usr/lib/systemd/system/greetd.service"
}
real_check() {  # real_check <dir> -> the helper's verdict with the REAL tool
    ( root="$1"; . "$T/orders.sh" 2>/dev/null
      PATH="${T}/realpath:/usr/bin:/bin" orders_cleanly getty@tty1.service greetd.service )
}
mkdir -p "$T/realpath"
# realpath PATH: the stubs minus systemd-analyze, so the host tool answers.
for stub in systemctl fuser sleep logger; do cp "$SB/$stub" "$T/realpath/$stub" 2>/dev/null; done
command -v systemd-analyze >/dev/null 2>&1 && cp "$(command -v systemd-analyze)" "$T/realpath/" 2>/dev/null
mk_tree "$T/good" ordered
if systemd-analyze verify --man=no --recursive-errors=no --root="$T/good" \
        getty@tty1.service greetd.service 2>&1 | grep -qi 'not executable\|not found'; then
    real_check "$T/good" >/dev/null 2>&1; rc=$?
    [ "$rc" = 2 ] && ok "real systemd-analyze: an unevaluable tree is uncheckable (not a cycle)" \
        || no "real systemd-analyze: an unevaluable tree was misclassified (verdict $rc)"
    echo "  NOTE  this host's systemd-analyze cannot evaluate the fixture tree; the clean-tree"
    echo "        assertion was NOT exercised here (it is pinned above via the stub)"
else
    real_check "$T/good" >/dev/null 2>&1; rc=$?
    [ "$rc" = 0 ] && ok "real systemd-analyze: a correctly ordered tree is not accused of cycling" \
        || no "real systemd-analyze: a sound tree was reported as a possible cycle (verdict $rc)"
fi
mk_tree "$T/bad" cyclic
if systemd-analyze verify --man=no --recursive-errors=no --root="$T/bad" \
        getty@tty1.service greetd.service 2>&1 | grep -qE 'ordering cycle|may cycle'; then
    real_check "$T/bad" >/dev/null 2>&1; rc=$?
    [ "$rc" = 1 ] && ok "real systemd-analyze: a cyclic tree is flagged when the host tool reports one" \
        || no "real systemd-analyze: a cyclic tree passed the check (verdict $rc)"
else
    echo "  NOTE  this host's systemd-analyze reports no cycle for the fixture; the cyclic"
    echo "        branch was NOT exercised here (it is pinned above via the stub)"
fi

echo "test-greeter-vt-ordering: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
