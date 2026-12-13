#!/bin/bash
# test-pam-systemd-user.sh -- the /etc/pam.d/systemd-user link and the first-boot proof of it.
#
# Debian's libpam logs "PAM (systemd-user) /usr/lib/pam.d is not supported" at every user-manager
# start while systemd's vendor file is the only copy (2026-11-30, NCZ-OS on Debian testing).
# post-install/lib/pam-systemd-user.sh links it into /etc/pam.d; the guest's first-boot report
# counts the message and the KVM gate requires 0. This test covers both directions:
#   - the link function on fixture roots (created, idempotent, never replaces an admin file,
#     nothing without the vendor file),
#   - hook 58 really calls it, the report script emits the count, and the gate snippet accepts 0
#     and fails closed on a non-zero or missing count (run against fixtures with a stub fail()).
set -u
HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/.." && pwd)"
LIB="$ROOT/post-install/lib/pam-systemd-user.sh"
HOOK="$ROOT/post-install/58-boot-hygiene.sh"
REPORT="$ROOT/packaging/ncz-boot-fixes/root/usr/lib/ncz/ncz-firstboot-report"
GATE="$ROOT/build/kvm-install-gate-gpt.sh"
T="$(mktemp -d "${TMPDIR:-/tmp}/pam-systemd-user.XXXXXX")" || exit 2
trap 'rm -rf "$T"' EXIT
pass=0; fail=0
ok()  { echo "  PASS  $1"; pass=$((pass + 1)); }
bad() { echo "  FAIL  $1"; fail=$((fail + 1)); }

[ -r "$LIB" ] || { bad "post-install/lib/pam-systemd-user.sh missing"; echo "--- $pass passed, $fail failed"; exit 1; }
# shellcheck source=/dev/null
. "$LIB"

mkroot() { mkdir -p "$1/usr/lib/pam.d" "$1/etc/pam.d"; echo "session optional pam_permit.so" > "$1/usr/lib/pam.d/systemd-user"; }

# 1. vendor file only -> link created, absolute target, resolves inside the root
R1="$T/r1"; mkroot "$R1"
ncz_link_systemd_user_pam "$R1"; rc=$?
[ "$rc" = 0 ] && [ -L "$R1/etc/pam.d/systemd-user" ] && ok "vendor-only root: /etc/pam.d/systemd-user is created as a symlink" || bad "no symlink created (rc=$rc)"
[ "$(readlink "$R1/etc/pam.d/systemd-user")" = /usr/lib/pam.d/systemd-user ] \
    && ok "the link target is /usr/lib/pam.d/systemd-user (follows the package, no stale copy)" || bad "wrong link target: $(readlink "$R1/etc/pam.d/systemd-user")"
[ "$(cat "$R1/usr/lib/pam.d/systemd-user")" = "session optional pam_permit.so" ] \
    && ok "the vendor file is untouched" || bad "vendor file changed"

# 2. idempotent
ncz_link_systemd_user_pam "$R1"; rc=$?
[ "$rc" = 0 ] && [ -L "$R1/etc/pam.d/systemd-user" ] && ok "second run is a clean no-op" || bad "second run failed or removed the link (rc=$rc)"

# 3. an admin file is never replaced
R2="$T/r2"; mkroot "$R2"; echo "# admin override" > "$R2/etc/pam.d/systemd-user"
ncz_link_systemd_user_pam "$R2"
[ ! -L "$R2/etc/pam.d/systemd-user" ] && [ "$(cat "$R2/etc/pam.d/systemd-user")" = "# admin override" ] \
    && ok "an existing admin file is left alone" || bad "an admin file was replaced"

# 4. a dangling link (earlier run, vendor file later removed) is not replaced either
R3="$T/r3"; mkroot "$R3"; ln -s /nonexistent "$R3/etc/pam.d/systemd-user"
ncz_link_systemd_user_pam "$R3"
[ "$(readlink "$R3/etc/pam.d/systemd-user")" = /nonexistent ] && ok "an existing (even dangling) link is left alone" || bad "an existing link was replaced"

# 5. no vendor file -> nothing created, success
R4="$T/r4"; mkdir -p "$R4/etc/pam.d"
ncz_link_systemd_user_pam "$R4"; rc=$?
[ "$rc" = 0 ] && [ ! -e "$R4/etc/pam.d/systemd-user" ] && [ ! -L "$R4/etc/pam.d/systemd-user" ] \
    && ok "no vendor file: nothing is created and the call succeeds" || bad "created something without a vendor file (rc=$rc)"

# 6. /etc/pam.d absent entirely (minimal root) -> directory made, link created
R5="$T/r5"; mkdir -p "$R5/usr/lib/pam.d"; echo x > "$R5/usr/lib/pam.d/systemd-user"
ncz_link_systemd_user_pam "$R5"
[ -L "$R5/etc/pam.d/systemd-user" ] && ok "missing /etc/pam.d is created" || bad "no link when /etc/pam.d was missing"

# 7. the hook calls it
grep -q 'lib/pam-systemd-user.sh' "$HOOK" && grep -q 'ncz_link_systemd_user_pam ""' "$HOOK" \
    && ok "58-boot-hygiene.sh sources the library and links the service on the running system" || bad "hook 58 does not call ncz_link_systemd_user_pam"

# 8. the report script emits the count from the same message the link removes
grep -q "^# pam-vendor-dir-warnings\|# pam-vendor-dir-warnings=" "$REPORT" && grep -q "usr/lib/pam.d is not supported" "$REPORT" \
    && ok "the first-boot report counts libpam's 'usr/lib/pam.d is not supported' lines" || bad "the first-boot report does not emit pam-vendor-dir-warnings"
sh -n "$REPORT" && ok "the report script still parses" || bad "report script syntax error"

# 9. the gate snippet: 0 passes, non-zero and missing fail closed
SNIP="$T/snippet.sh"
awk '/# >>> pam-vendor-dir-warnings/{f=1;next} /# <<< pam-vendor-dir-warnings/{f=0} f' "$GATE" > "$SNIP"
[ -s "$SNIP" ] && ok "the gate carries the pam-vendor-dir-warnings check" || bad "gate snippet markers not found"
gate_case() {  # $1 = report content -> prints OK/FAIL line from the snippet
    local FBR="$T/fbr"; printf '%s' "$1" > "$FBR"
    (
        fail() { echo "FAILED: $*"; }
        # shellcheck source=/dev/null
        . "$SNIP"
    )
}
out="$(gate_case $'# default-target=graphical.target\n# pam-vendor-dir-warnings=0\n# end\n')"
case "$out" in *"no 'usr/lib/pam.d is not supported'"*) ok "gate accepts a report with 0 warnings" ;; *) bad "gate did not accept 0: $out" ;; esac
out="$(gate_case $'# pam-vendor-dir-warnings=2\n')"
case "$out" in FAILED:*"2 time(s)"*) ok "gate fails closed on 2 warnings (link missing)" ;; *) bad "gate did not fail on 2 warnings: $out" ;; esac
out="$(gate_case $'# default-target=graphical.target\n# end\n')"
case "$out" in FAILED:*"no pam-vendor-dir-warnings count"*) ok "gate fails closed when the report has no count (stale package)" ;; *) bad "gate did not fail on a missing count: $out" ;; esac

echo "--- $pass passed, $fail failed"
[ "$fail" = 0 ]
