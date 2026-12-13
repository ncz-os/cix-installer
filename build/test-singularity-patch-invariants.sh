#!/bin/bash
# test-singularity-patch-invariants.sh -- asserts structural and behavioural
# invariants of the carried singularity patches.
#
# The greeter patch must keep auth_prompt as a fixed-size array written only
# by a bounded snprintf, with no length-assuming consumer, and must classify
# prompts by stripping tab/CR/LF like loginui_field_label does.
# The nearby patch must close a replaced link before overwriting the map entry
# and must guard the forget_link unset on identity.
#
# Run: bash build/test-singularity-patch-invariants.sh    Exit 0 = all pass.
set -uo pipefail
HERE="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
ROOT="$(cd "$HERE/.." && pwd)"
PATCH="$ROOT/assets/singularity/patches/singularity-greeter/0003-greeter-match-the-lock-login-card.patch"
PASS=0; FAIL=0
ok()  { PASS=$((PASS + 1)); echo "ok   $1"; }
bad() { FAIL=$((FAIL + 1)); echo "FAIL $1"; [ -n "${2:-}" ] && printf '%s\n' "$2" | sed 's/^/        /'; }

if [ ! -f "$PATCH" ]; then
    echo "FAIL greeter patch not found: $PATCH" >&2
    exit 1
fi

added="$(grep -E '^\+[^+]' "$PATCH" || true)"

# --- 0. patch structure ---
grep -qE '^diff --git ' "$PATCH" \
    && ok "patch has a diff header" \
    || bad "patch has no 'diff --git' header"

if tail -c 1 "$PATCH" | od -An -c | grep -q '\\n'; then
    ok "patch ends with a newline"
else
    bad "patch does not end with a newline"
fi

hunk_structure_check() {
    awk '
    function flush() {
        if (in_hunk) {
            if (olds != decl_old || news != decl_new)
                printf "hunk %d: declared -%d,+%d but body has -%d,+%d\n", hn, decl_old, decl_new, olds, news
        }
        in_hunk = 0
    }
    /^@@ / {
        flush()
        hn++
        in_hunk = 1; olds = 0; news = 0
        split($2, a, ","); split($3, b, ",")
        decl_old = (a[2] == "" ? 1 : a[2])
        decl_new = (b[2] == "" ? 1 : b[2])
        next
    }
    in_hunk {
        if ($0 ~ /^\+/)      news++
        else if ($0 ~ /^-/)  olds++
        else if ($0 ~ /^ /)  { olds++; news++ }
        else                 { in_hunk = 0 }
    }
    END { flush() }
    ' "$1"
}

for p in "$PATCH" "$ROOT/assets/singularity/patches/singularity-nearby/0002-fix-keep-an-open-link-when-the-peer-announces-itself.patch"; do
    [ -f "$p" ] || continue
    struct_err="$(hunk_structure_check "$p")"
    if [ -z "$struct_err" ]; then
        ok "hunk line counts match the body: $(basename "$p")"
    else
        bad "malformed hunk line counts in $(basename "$p")" "$struct_err"
    fi
done

dup="$(printf '%s\n' "$added" | sort | uniq -d | grep -vE '^\+\s*$' || true)"
if [ -z "$dup" ]; then
    ok "no duplicated added lines"
else
    bad "duplicated added lines" "$dup"
fi

# --- 1. auth_prompt fixed array ---
if printf '%s\n' "$added" | grep -qE '^\+\s*static char auth_prompt\[[0-9]+\] = "";'; then
    ok "auth_prompt is declared as a fixed-size array"
else
    bad "auth_prompt is not declared as 'static char auth_prompt[N] = \"\"'"
fi

# --- 2. single bounded write ---
writes="$(printf '%s\n' "$added" | grep -E '\bauth_prompt\b' \
          | grep -vE '^\+\s*static char auth_prompt\[|st\.auth_label = loginui_field_label' || true)"
count="$(printf '%s\n' "$writes" | grep -cE '\bsnprintf\s*\(\s*auth_prompt\s*,\s*sizeof auth_prompt\b' || true)"
other="$(printf '%s\n' "$writes" | grep -vE '\bsnprintf\s*\(\s*auth_prompt\s*,\s*sizeof auth_prompt\b' \
         | grep -vE 'auth_prompt\[0\] = ' || true)"

if [ "$count" = 1 ] && [ -z "$other" ]; then
    ok "auth_prompt is written only by snprintf(auth_prompt, sizeof auth_prompt, ...)"
else
    bad "auth_prompt write check failed" "snprintf count=$count; other: ${other:-none}"
fi

# --- 3. no unsafe consumers ---
unsafe="$(printf '%s\n' "$added" \
          | grep -E '\b(strlen|strcpy|strncpy|memcpy|memmove|strcat|strdup|asprintf|sprintf)\s*\([^)]*auth_prompt\b' || true)"
if [ -z "$unsafe" ]; then
    ok "no length- or copy-assuming call targets auth_prompt"
else
    bad "unsafe consumer of auth_prompt" "$unsafe"
fi

# --- 4. 64 KiB input gate ---
src="${SINGULARITY_GREETER_SRC:-}"
if [ -n "$src" ] && [ -f "$src/src/greeter_main.c" ]; then
    if grep -qE 'len == 0 \|\| len > 65536' "$src/src/greeter_main.c"; then
        ok "greetd_handle rejects messages larger than 64 KiB"
    else
        bad "len > 65536 gate missing from greetd_handle"
    fi

    balanced="$(awk '
        { line = $0
          gsub(/\/\*([^*]|\*+[^*\/])*\*\//, "", line)
          sub(/\/\/.*/, "", line)
          gsub(/\\"/, "", line)
          gsub(/"[^"]*"/, "\"\"", line)
          gsub(/'"'"'[^'"'"']*'"'"'/, "'"'"''"'"'", line)
          ob += gsub(/\{/, "{", line); cb += gsub(/\}/, "}", line)
          op += gsub(/\(/, "(", line); cp += gsub(/\)/, ")", line)
        }
        END {
          if (ob != cb) printf "braces %d/%d ", ob, cb
          if (op != cp) printf "parens %d/%d ", op, cp
        }' "$src/src/greeter_main.c")"
    if [ -z "$balanced" ]; then
        ok "patched greeter_main.c is structurally complete"
    else
        bad "patched greeter_main.c is unbalanced" "$balanced"
    fi

    for probe in 'static char auth_prompt\[' \
                 'loginui_field_label\(label_buf, sizeof label_buf, auth_prompt' \
                 'snprintf\(auth_prompt, sizeof auth_prompt' \
                 "auth_prompt\[0\] = '\\\\0';"; do
        if grep -qE "$probe" "$src/src/greeter_main.c"; then
            ok "patched tree contains expected fragment"
        else
            bad "patched tree missing fragment: $probe"
        fi
    done

    if grep -qE '\bis_plain_credential_prompt\b' "$src/src/greeter_main.c"; then
        bad "old is_plain_credential_prompt still present"
    else
        ok "no call sites left for old is_plain_credential_prompt"
    fi
else
    echo "skip greeter source not checked out (set SINGULARITY_GREETER_SRC)"
fi

# --- 5. is_credential_prompt bounds and token compare ---
if grep -qE '^\+\s*static bool is_credential_prompt\(const char \*m\)' "$PATCH"; then
    ok "is_credential_prompt is defined"
else
    bad "is_credential_prompt not defined"
fi
if grep -qE 'n < sizeof buf - 1' "$PATCH"; then
    ok "is_credential_prompt bounds local buffer"
else
    bad "is_credential_prompt buffer bound missing"
fi
if grep -qE 'g_strcmp0\(buf, "password"\) == 0' "$PATCH"; then
    ok "is_credential_prompt compares whole token"
else
    bad "is_credential_prompt token compare changed"
fi
if ! grep -qE '^\+.*\b(strncmp|g_str_has_prefix)\s*\(\s*buf\b' "$PATCH"; then
    ok "is_credential_prompt does not prefix-match"
else
    bad "is_credential_prompt prefix-matches"
fi

# --- 6. whitespace normalization ---
if grep -qF "+        if (*c == '\\t' || *c == '\\n' || *c == '\\r') continue;" "$PATCH"; then
    ok "is_credential_prompt strips tab/CR/LF"
else
    bad "is_credential_prompt does not strip tab/CR/LF"
fi
if grep -qE "(^ |^\+).*if \(\*c == ':' \|\| \*c == ' '\) continue;" "$PATCH"; then
    ok "is_credential_prompt strips ':' and ' '"
else
    bad "':' / ' ' stripping missing"
fi

# --- 7. nearby patch invariants ---
NEARBY="$ROOT/assets/singularity/patches/singularity-nearby/0002-fix-keep-an-open-link-when-the-peer-announces-itself.patch"
if [ -f "$NEARBY" ]; then
    if grep -qE '^\+.*private void forget_link\(Link link\)' "$NEARBY"; then
        ok "forget_link defined"
    else
        bad "forget_link not defined"
    fi
    if grep -qE '^\+.*if \(links\[link\.device_id\] == link\) links\.unset\(link\.device_id\);' "$NEARBY"; then
        ok "forget_link guards unset on identity"
    else
        bad "forget_link identity guard missing"
    fi
    if grep -qE '^\+.*link\.closed\.disconnect\(forget_link\);' "$NEARBY"; then
        ok "forget_link disconnects itself"
    else
        bad "forget_link does not disconnect"
    fi
    if grep -qE '^\+.*var previous = links\[device_id\];' "$NEARBY" \
       && grep -qE '^\+.*if \(previous != null && previous != link\) previous\.close\(\);' "$NEARBY"; then
        ok "replaced link closed before map overwrite"
    else
        bad "replaced link not closed before overwrite"
    fi
    order="$(awk '
        /^\+.*previous\.close\(\);/ { c = NR }
        /^\+.*links\[device_id\] = link;/ { a = NR }
        END { if (c && a && c < a) print "ok"; else print "bad" }' "$NEARBY")"
    if [ "$order" = "ok" ]; then
        ok "previous.close() runs before links[device_id] = link"
    else
        bad "previous.close() order incorrect"
    fi
else
    echo "skip nearby patch not present"
fi

echo "test-singularity-patch-invariants: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
