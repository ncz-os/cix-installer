#!/bin/bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
T="$(mktemp -d "${TMPDIR:-/tmp}/profile-chooser.XXXXXX")"
trap 'rm -rf "$T"' EXIT
mkdir -p "$T/media/ncz-payload" "$T/bin"
printf 'converged\n' > "$T/media/ncz-payload/MEDIUM_VARIANT"
cat > "$T/confmodule" <<'EOF'
db_set() { printf '%s' "$2" > "$FDB/value"; }
db_settitle() { :; }
db_input() { echo "$2" >> "$FDB/inputs"; return 0; }
db_go() { [ -r "$FDB/answer" ] || return 1; cp "$FDB/answer" "$FDB/value"; }
db_get() { RET=$(cat "$FDB/value" 2>/dev/null); return 0; }
EOF
cat > "$T/bin/debconf-loadtemplate" <<'EOF'
#!/bin/sh
exit 0
EOF
chmod +x "$T/bin/debconf-loadtemplate"
run() {
  local tag=$1 medium=$2 cmd=$3 prompt=${4:-}
  mkdir -p "$T/$tag/tmp" "$T/$tag/state"
  mkdir -p "$T/$tag/db"
  printf '%s\n' "$cmd" > "$T/$tag/cmdline"
  FDB="$T/$tag/db" PATH="$T/bin:$PATH" NCZ_CONFMODULE="$T/confmodule" NCZ_TMP="$T/$tag/tmp" NCZ_PROFILE_STATE="$T/$tag/state/durable" \
    NCZ_PROFILE_FILE="$T/$tag/state/profile" NCZ_MEDIA_DIR="$medium" NCZ_CMDLINE="$T/$tag/cmdline" \
    sh "$ROOT/preseed/profile-chooser.sh" $prompt
}
assert() { "$@" || { echo "FAIL: $*" >&2; exit 1; }; }
run preset "$T/media/ncz-payload" 'ncz_profile=server'
assert grep -qx server "$T/preset/state/profile"
assert test ! -e "$T/preset/db/inputs"
run unattended "$T/media/ncz-payload" 'ncz_components=none'
assert grep -qx desktop "$T/unattended/state/profile"
assert test ! -e "$T/unattended/db/inputs"
# ncz_components=desktop is an operator component choice, not an unattended
# flag: it must not suppress the profile dialog (write_profile never ran, so
# no profile state exists and the --prompt walk must ask).
if run comp_desktop "$T/media/ncz-payload" 'ncz_components=desktop,mgmt-container' --prompt; then
  echo 'FAIL: ncz_components=desktop suppressed the prompt' >&2; exit 1
fi
assert test ! -e "$T/comp_desktop/state/profile"
assert grep -qx 'ncz/profile' "$T/comp_desktop/db/inputs"
rm -f "$T/comp_desktop/db/inputs"
if run ask "$T/media/ncz-payload" '' --prompt; then echo 'FAIL: unanswered prompt succeeded' >&2; exit 1; fi
assert grep -qx 'ncz/profile' "$T/ask/db/inputs"
assert test ! -s "$T/ask/state/profile"
printf 'desktop\n' > "$T/ask/db/answer"
run ask "$T/media/ncz-payload" '' --prompt
assert grep -qx desktop "$T/ask/state/profile"
if run invalid "$T/media/ncz-payload" 'ncz_profile=workstation'; then echo 'FAIL: invalid profile accepted' >&2; exit 1; fi
for variant in desktop server; do
  mkdir -p "$T/$variant/ncz-payload" "$T/$variant/tmp" "$T/$variant/state"
  printf '%s\n' "$variant" > "$T/$variant/ncz-payload/MEDIUM_VARIANT"
  run "legacy-$variant" "$T/$variant/ncz-payload" '' --prompt
  assert grep -qx "$variant" "$T/legacy-$variant/state/profile"
  assert test ! -e "$T/legacy-$variant/db/inputs"
done
NCZ_PROFILE_FILE="$T/preset/state/profile" bash -c '. "$1"; ncz_get_profile' _ "$ROOT/preseed/profile-state.sh" | grep -qx server
# db_input stuck at 30 with db_fset always failing: the answer-retry loop must
# hit its cap and fail loudly instead of spinning. Hard timeout guards against
# a hang; NCZ_TEST_TIMEOUT makes it longer on slow CI (default 30s; the retry
# cap is 5 attempts, so 30s is ample).
_NCZ_TIMEOUT="${NCZ_TEST_TIMEOUT:-30}"
cat > "$T/confmodule-stuck30" <<'EOF'
db_set() { printf '%s' "$2" > "$FDB/value"; }
db_settitle() { :; }
db_fset() { return 1; }
db_input() { echo "$2" >> "$FDB/inputs"; return 30; }
db_go() { [ -r "$FDB/answer" ] || return 1; cp "$FDB/answer" "$FDB/value"; }
db_get() { RET=$(cat "$FDB/value" 2>/dev/null); return 0; }
EOF
mkdir -p "$T/stuck30/tmp" "$T/stuck30/state" "$T/stuck30/db"
printf 'ncz_components=desktop,remote\n' > "$T/stuck30/cmdline"
out="$(timeout "$_NCZ_TIMEOUT" env FDB="$T/stuck30/db" PATH="$T/bin:$PATH" NCZ_CONFMODULE="$T/confmodule-stuck30" NCZ_TMP="$T/stuck30/tmp" NCZ_PROFILE_STATE="$T/stuck30/state/durable" \
  NCZ_PROFILE_FILE="$T/stuck30/state/profile" NCZ_MEDIA_DIR="$T/media/ncz-payload" NCZ_CMDLINE="$T/stuck30/cmdline" \
  sh "$ROOT/preseed/profile-chooser.sh" --prompt 2>&1)" || rc=$?
rc=${rc:-0}
[ "$rc" -ne 0 ] || { echo 'FAIL: stuck-30 loop ended with exit 0' >&2; exit 1; }
[ "$rc" -ne 124 ] || { echo 'FAIL: stuck-30 loop exceeded the hard timeout' >&2; exit 1; }
printf '%s\n' "$out" | grep -q 'FATAL' || { echo 'FAIL: stuck-30 loop missing FATAL message' >&2; exit 1; }
printf '%s\n' "$out" | grep -q 'ncz/profile' || { echo 'FAIL: stuck-30 FATAL message missing the question' >&2; exit 1; }
printf '%s\n' "$out" | grep -q 'attempts' || { echo 'FAIL: stuck-30 FATAL message missing the attempt count' >&2; exit 1; }
[ "$(wc -l < "$T/stuck30/db/inputs")" -le 5 ] || { echo 'FAIL: stuck-30 loop exceeded the retry cap' >&2; exit 1; }
echo 'profile chooser: 24 checks passed'
