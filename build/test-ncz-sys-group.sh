#!/usr/bin/env bash
# test-ncz-sys-group.sh -- no system group, user or service account may be named "ncz": that is the installer's default
# login name (and the name testers use). On 2026-11-24 the desktop layer shipped a system group ncz (hook 46),
# adduser refused to create the login ncz, and the first hardware install had no regular account.
# The shared group is _ncz (NCZ_SYS_GROUP); its definition is the same text in hook 46 and the agent CLI, and a
# legacy group "ncz" is migrated from, never renamed or removed.
set -u
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
H46="$ROOT/post-install/46-ncz-cli.sh"; CLI="$ROOT/assets/ncz-cli.sh"
T="$(mktemp -d "${TMPDIR:-$SCRIPT_DIR}/.test-sysgroup.XXXXXX")"; trap 'rm -rf "$T"' EXIT
PASS=0; FAIL=0
ok() { echo "PASS: $1"; PASS=$((PASS + 1)); }
no() { echo "FAIL: $1"; FAIL=$((FAIL + 1)); }
grab() { awk '/^# The system group for files shared with the agents/{f=1} f{print} /^}$/{if(f){exit}}' "$1"; }
grab "$H46" > "$T/h46.txt"; grab "$CLI" > "$T/cli.txt"
[ -s "$T/h46.txt" ] && ok "hook 46 defines NCZ_SYS_GROUP and ncz_sys_group_ensure" || no "hook 46 lacks the group definition"
cmp -s "$T/h46.txt" "$T/cli.txt" && ok "hook 46 and assets/ncz-cli.sh carry the identical definition" || no "the two definitions differ"
grep -q '^NCZ_SYS_GROUP=_ncz$' "$T/h46.txt" && ok "the shared group is _ncz" || no "NCZ_SYS_GROUP is not _ncz"

# no literal use of a group/user named ncz remains anywhere a hook, package script or helper could create or use it
bad="$(grep -rnIE '(groupadd|addgroup|useradd|adduser)([[:space:]]+-[A-Za-z-]+)*[[:space:]]+ncz([[:space:]]|$)|(chgrp|chown)[[:space:]]+([^[:space:]]*[[:space:]]+)?[^[:space:]]*:?ncz[[:space:]]|install[^|;&]*[[:space:]]-g[[:space:]]+ncz([[:space:]]|$)|Group=ncz([[:space:]]|$)|SupplementaryGroups=[^[:space:]]*\bncz\b|usermod[^|;&]*[[:space:]]ncz([[:space:]]|$)|gpasswd[^|;&]*[[:space:]]ncz([[:space:]]|$)' \
        "$ROOT/post-install" "$ROOT/packaging" "$ROOT/assets/ncz-cli.sh" "$ROOT/assets/ncz-compat-paths.sh" "$ROOT/assets/agent-stack" 2>/dev/null \
        | grep -vE '^[^:]+:[0-9]+:[[:space:]]*#|legacy\.sha256|nczuser|nczos')"
[ -z "$bad" ] && ok "nothing creates or uses a group/user literally named ncz" || { no "a hook still uses ncz as a group or user name:"; printf '%s\n' "$bad" | sed 's/^/    /'; }

# behaviour: with a legacy group ncz present, root-owned files move to _ncz, user-owned files stay, the legacy group stays
mkdir -p "$T/bin" "$T/etc/ncz" "$T/var/lib/ncz"
: > "$T/etc/ncz/agent-env"; : > "$T/etc/ncz/user-file"
cat > "$T/bin/getent" <<'STUB'
#!/bin/sh
[ "$1" = group ] || exit 2
case "$2" in ncz) echo "ncz:x:1000:" ;; _ncz) [ -e "$FAKE_STATE/_ncz.made" ] && echo "_ncz:x:987:" ;; *) exit 2 ;; esac
[ "$2" = _ncz ] && [ ! -e "$FAKE_STATE/_ncz.made" ] && exit 2
exit 0
STUB
cat > "$T/bin/groupadd" <<'STUB'
#!/bin/sh
echo "groupadd $*" >> "$FAKE_STATE/log"; : > "$FAKE_STATE/_ncz.made"
STUB
cat > "$T/bin/find" <<'STUB'
#!/bin/sh
echo "find $*" >> "$FAKE_STATE/log"
STUB
cat > "$T/bin/chgrp" <<'STUB'
#!/bin/sh
echo "chgrp $*" >> "$FAKE_STATE/log"
STUB
chmod +x "$T/bin/"*
export FAKE_STATE="$T"; : > "$T/log"
( PATH="$T/bin:$PATH"; export NCZ_SYS_GROUP_DIRS="$T/etc/ncz $T/var/lib/ncz"; . "$T/h46.txt"; ncz_sys_group_ensure ) >/dev/null 2>&1
grep -q '^groupadd -r _ncz$' "$T/log" && ok "ensure creates the system group _ncz" || { no "groupadd -r _ncz not called"; cat "$T/log"; }
grep -q "find $T/etc/ncz -xdev -group ncz -user root -exec chgrp _ncz" "$T/log" && grep -q "find $T/var/lib/ncz" "$T/log" \
    && ok "legacy root-owned files in group ncz are moved to _ncz (root-owned only)" || no "migration find missing"
grep -q 'groupadd.*[^_]ncz$\|groupdel\|groupmod' "$T/log" && no "the legacy group was touched" || ok "the legacy group ncz is never created, renamed or removed"
echo "test-ncz-sys-group: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
