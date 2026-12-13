#!/bin/bash
# Checks that post-install/22-locale-gen.sh makes the greetd PAM session read
# /etc/default/locale (the desktop session had no LANG, so btop would not start),
# that a second run adds nothing, and that a missing greetd file is not an error.
set -u
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
HOOK="$ROOT/post-install/22-locale-gen.sh"
fail=0
ok()  { echo "ok   $*"; }
bad() { echo "FAIL $*"; fail=1; }

# Extract only the greetd block so the test does not need locale-gen or root.
blk=$(awk '/^PAM_GREETD=/{p=1} p{print} /^fi$/ && p{exit}' "$HOOK")
[ -n "$blk" ] || { bad "greetd block not found in $HOOK"; exit 1; }

T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
printf '#%%PAM-1.0\n@include common-auth\n@include common-account\n@include common-session\n' > "$T/greetd"
run() { NCZ_PAM_GREETD="$1" bash -c "$blk"; }

run "$T/greetd" >/dev/null
grep -q '^session[[:space:]]\+required[[:space:]]\+pam_env.so readenv=1 envfile=/etc/default/locale$' "$T/greetd" \
    && ok "greetd reads /etc/default/locale" || bad "line not added"
run "$T/greetd" >/dev/null
n=$(grep -c 'envfile=/etc/default/locale' "$T/greetd")
[ "$n" = 1 ] && ok "second run adds nothing" || bad "line duplicated ($n)"
run "$T/missing" >/dev/null && ok "missing greetd file is not an error" || bad "missing file errored"
exit $fail
