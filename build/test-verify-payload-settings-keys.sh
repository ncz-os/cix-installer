#!/bin/bash
# test-verify-payload-settings-keys.sh -- the payload verifier's settings-schema
# check must fail closed.
#
# build/verify-singularity-payload.sh check 6 fails the payload gate when the
# installed desktop schema is missing the settings-page-usage key (the settings
# quick-jump tile ids) or the animated-icons key (the Animated Icons switch).
# This test extracts that check's function and asserts it passes only when both
# keys are present as <key name=...> elements and fails when either is absent,
# the schema is empty, the XML does not parse, or the names appear only in a
# comment, on a non-key element, or under a different schema id (the raw-XML
# grep this check used before was satisfied by all of those).
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/.." && pwd)
SRC="$ROOT/build/verify-singularity-payload.sh"
[ -f "$SRC" ] || { echo "FAIL: $SRC missing" >&2; exit 1; }

# Pull just the function definition out of the verifier so sourcing it does not
# run the whole payload gate.
fn=$(awk '/^check_settings_schema_keys\(\) \{/{f=1} f{print} f&&/^\}/{exit}' "$SRC")
[ -n "$fn" ] || { echo "FAIL: check_settings_schema_keys not found in $SRC" >&2; exit 1; }
eval "$fn"

good='<schema id="dev.sinty.desktop"><key name="settings-page-usage" type="a{si}"/><key name="animated-icons" type="b"/></schema>'
no_anim='<schema id="dev.sinty.desktop"><key name="settings-page-usage" type="a{si}"/></schema>'
no_usage='<schema id="dev.sinty.desktop"><key name="animated-icons" type="b"/></schema>'
# the payload's real shape: a schemalist wrapping the schema
good_list='<schemalist><schema id="dev.sinty.desktop"><key name="settings-page-usage" type="a{si}"/><key name="animated-icons" type="b"/></schema></schemalist>'
# both names present, but only inside a comment -- no key is declared
comment_only='<schema id="dev.sinty.desktop"><!-- <key name="settings-page-usage" type="a{si}"/><key name="animated-icons" type="b"/> --></schema>'
# both names present, but on non-key elements -- no key is declared
non_key='<schema id="dev.sinty.desktop" name="animated-icons"><enum name="settings-page-usage"/><flags name="animated-icons"/></schema>'
# a well-formed but empty schema -- no key is declared
empty_schema='<schema id="dev.sinty.desktop"></schema>'
# key elements without a name attribute -- no key is declared
unnamed_keys='<schema id="dev.sinty.desktop"><key type="a{si}"/><key type="b"/></schema>'
# truncated XML -- must fail closed, not pass on a partial read
malformed='<schema id="dev.sinty.desktop"><key name="settings-page-usage" type="a{si}"/>'
# both keys declared, but under a DIFFERENT schema id -- they do not back
# dev.sinty.desktop's settings
wrong_schema='<schemalist><schema id="org.other.desktop"><key name="settings-page-usage" type="a{si}"/><key name="animated-icons" type="b"/></schema></schemalist>'
# the right schema beside an unrelated one -> still passes
good_mixed='<schemalist><schema id="org.other.desktop"><key name="unrelated" type="b"/></schema><schema id="dev.sinty.desktop"><key name="settings-page-usage" type="a{si}"/><key name="animated-icons" type="b"/></schema></schemalist>'

pass=0; fail=0
chk() { if "$@"; then pass=$((pass+1)); else fail=$((fail+1)); echo "FAIL: $*" >&2; fi; }

# both keys present -> success
if check_settings_schema_keys "$good" >/dev/null; then pass=$((pass+1)); else fail=$((fail+1)); echo "FAIL: both keys should pass" >&2; fi
# missing animated-icons -> failure
if check_settings_schema_keys "$no_anim" >/dev/null; then fail=$((fail+1)); echo "FAIL: missing animated-icons should fail" >&2; else pass=$((pass+1)); fi
# missing settings-page-usage -> failure
if check_settings_schema_keys "$no_usage" >/dev/null; then fail=$((fail+1)); echo "FAIL: missing settings-page-usage should fail" >&2; else pass=$((pass+1)); fi
# empty schema (no XML in payload) -> failure (fail closed)
if check_settings_schema_keys "" >/dev/null; then fail=$((fail+1)); echo "FAIL: empty schema should fail closed" >&2; else pass=$((pass+1)); fi
# schemalist-wrapped schema (the payload's real shape) -> success
if check_settings_schema_keys "$good_list" >/dev/null; then pass=$((pass+1)); else fail=$((fail+1)); echo "FAIL: schemalist-wrapped keys should pass" >&2; fi
# both names only in a comment -> failure (a comment declares no key)
if check_settings_schema_keys "$comment_only" >/dev/null; then fail=$((fail+1)); echo "FAIL: keys only in a comment should fail" >&2; else pass=$((pass+1)); fi
# both names on non-key elements -> failure (an attribute elsewhere is no key)
if check_settings_schema_keys "$non_key" >/dev/null; then fail=$((fail+1)); echo "FAIL: keys on non-key elements should fail" >&2; else pass=$((pass+1)); fi
# well-formed but empty schema -> failure
if check_settings_schema_keys "$empty_schema" >/dev/null; then fail=$((fail+1)); echo "FAIL: an empty <schema> should fail" >&2; else pass=$((pass+1)); fi
# key elements without a name -> failure
if check_settings_schema_keys "$unnamed_keys" >/dev/null; then fail=$((fail+1)); echo "FAIL: unnamed <key> elements should fail" >&2; else pass=$((pass+1)); fi
# malformed XML -> failure (fail closed on a parse error)
if check_settings_schema_keys "$malformed" >/dev/null; then fail=$((fail+1)); echo "FAIL: malformed XML should fail closed" >&2; else pass=$((pass+1)); fi
# both keys under a different schema id -> failure (they back another schema)
if check_settings_schema_keys "$wrong_schema" >/dev/null; then fail=$((fail+1)); echo "FAIL: keys under a different schema id should fail" >&2; else pass=$((pass+1)); fi
# the dev.sinty.desktop schema beside an unrelated one -> success
if check_settings_schema_keys "$good_mixed" >/dev/null; then pass=$((pass+1)); else fail=$((fail+1)); echo "FAIL: keys in dev.sinty.desktop beside another schema should pass" >&2; fi

if [ "$fail" != 0 ]; then
    echo "FAIL: test-verify-payload-settings-keys ($fail failed, $pass passed)" >&2
    exit 1
fi
echo "PASS: test-verify-payload-settings-keys ($pass checks)"
