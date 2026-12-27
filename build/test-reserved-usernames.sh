#!/usr/bin/env bash
# test-reserved-usernames.sh -- the installer's default login name must never collide with a user or group that
# the image creates, and every user/group a hook or helper creates must be on the chooser's reserved list.
# 2026-11-24: the default "ncz" collided with the system group ncz that hook 46 creates in the desktop layer,
# adduser refused, and the first hardware install had no regular account.
set -u
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
CH="$ROOT/preseed/user-chooser.sh"
PASS=0; FAIL=0
ok() { echo "PASS: $1"; PASS=$((PASS + 1)); }
no() { echo "FAIL: $1"; FAIL=$((FAIL + 1)); }
snippet="$(awk '/^RESERVED_USERNAMES=/{f=1} f{print} /^DEFAULT_USERNAME=/{exit}' "$CH")"
[ -n "$snippet" ] || { no "no RESERVED_USERNAMES in user-chooser.sh"; exit 1; }
RES="$(sh -c "$snippet"'; printf "%s" "$RESERVED_USERNAMES"')"
DEF="$(sh -c "$snippet"'; printf "%s" "$DEFAULT_USERNAME"')"
reserved() { case " $RES " in *" $1 "*) return 0 ;; esac; return 1; }

[ -n "$DEF" ] && ! reserved "$DEF" && ok "the default username '$DEF' is not reserved" || no "default username '$DEF' is empty or reserved"
reserved ncz && ok "ncz (the system group) is reserved" || no "ncz is not reserved"

# every name a hook, package script or helper creates with groupadd/addgroup/useradd/adduser
found=""
while IFS= read -r line; do
    last="${line##* }"; last="${last//\"/}"; last="${last//\'/}"
    case "$last" in ''|\$*|-*) continue ;; esac
    found="$found $last"
done < <(grep -rhE '(^|[;&|[:space:]])(groupadd|addgroup|useradd|adduser)[[:space:]]' \
            "$ROOT/post-install" "$ROOT/packaging" "$ROOT/assets/ncz-cli.sh" 2>/dev/null \
         | grep -vE '^[[:space:]]*#' \
         | awk '{ s = 0; last = ""
                  for (i = 1; i <= NF; i++) {
                      if ($i ~ /^(groupadd|addgroup|useradd|adduser)$/) { s = 1; last = ""; continue }
                      if (s && ($i ~ /^(2>|\|\||&&|;|\|)/ || $i ~ /;$/)) { s = 0 }
                      if (s) last = $i }
                  if (last != "") print "x " last }')
n=0
for name in $found; do
    n=$((n + 1))
    case "$name" in
        # The pinned T2 package and service use this literal group.
        ncz-t2-fancontrol) reserved "$name" && ok "the T2 service group is reserved" || no "the T2 service group is available as a login name" ;;
        _*) ok "created name '$name' is a system-account name (leading underscore: adduser's NAME_REGEX can never produce it)" ;;
        *) no "a hook creates '$name': system users/groups must start with an underscore so they can never collide with a login name" ;;
    esac
    [ "$name" != "$DEF" ] && ok "'$name' is not the default username" || no "a hook creates the default username '$DEF'"
done
# creators that take the name from a variable: the shared definition must be an underscore name
grep -q '^NCZ_SYS_GROUP=_[a-z]' "$ROOT/post-install/46-ncz-cli.sh" && ok "hook 46 creates its group from NCZ_SYS_GROUP=_ncz" || no "hook 46 does not define an underscore NCZ_SYS_GROUP"
echo "note: $n literal creator name(s) scanned"
echo "test-reserved-usernames: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
