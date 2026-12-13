#!/bin/bash
# test-build-singularity-schema-strict.sh -- build/build-singularity.sh compiles
# the staged payload schemas with glib-compile-schemas --strict. Without --strict
# a deprecated or malformed key is a warning, so a schema regression can pass
# the payload build and only surface at install.
#
# Fixture proof on synthetic schema trees:
#   - a clean tree compiles with --strict and produces the compiled cache;
#   - an unknown override key fails with --strict and succeeds without it
#     (the regression --strict is meant to catch);
#   - a duplicate schema id fails with --strict.
# Static proof: the payload compile step in build-singularity.sh carries
# --strict; the non-failing post-install compile in 20-desktop.sh does not
# (it runs with `|| true` on every install).
#
# Run: bash build/test-build-singularity-schema-strict.sh
# Exit 0 = every case passed; 1 = at least one failed.
set -u
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
BUILD_SCRIPT="$ROOT/build/build-singularity.sh"
DESKTOP_HOOK="$ROOT/post-install/20-desktop.sh"
T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT
pass=0
fail=0
ok()  { pass=$((pass + 1)); echo "ok   $1"; }
bad() { fail=$((fail + 1)); echo "FAIL $1"; }

if ! command -v glib-compile-schemas >/dev/null 2>&1; then echo "SKIP: glib-compile-schemas not installed"; exit 0; fi

mkschema() { # $1 = dir
    mkdir -p "$1"
    cat > "$1/dev.payload.fixture.gschema.xml" <<'XML'
<?xml version="1.0" encoding="UTF-8"?>
<schemalist>
  <schema id="dev.payload.fixture" path="/dev/payload/fixture/">
    <key name="enabled" type="b">
      <default>true</default>
      <summary>fixture key</summary>
    </key>
  </schema>
</schemalist>
XML
}

# 1. clean fixture compiles --strict and produces the compiled cache
mkschema "$T/clean"
if glib-compile-schemas --strict "$T/clean" 2>"$T/clean.log"; then ok "clean fixture compiles --strict"; else bad "clean fixture failed --strict: $(cat "$T/clean.log")"; fi
if [ -s "$T/clean/gschemas.compiled" ]; then ok "compiled cache written"; else bad "compiled cache missing or empty"; fi

# 2. unknown override key fails --strict, but compiles without it
mkschema "$T/badkey"
printf '[dev.payload.fixture]\nunknown-key=1\n' > "$T/badkey/dev.payload.fixture.gschema.override"
if glib-compile-schemas "$T/badkey" >/dev/null 2>&1; then ok "unknown-key override compiles without --strict (warning only)"; else bad "unknown-key override unexpectedly failed without --strict"; fi
if glib-compile-schemas --strict "$T/badkey" >/dev/null 2>&1; then bad "unknown-key override did NOT fail --strict"; else ok "unknown-key override fails --strict"; fi

# 3. duplicate schema id fails --strict
mkschema "$T/dup"
cat > "$T/dup/dev.payload.fixture.duplicate.gschema.xml" <<'XML'
<?xml version="1.0" encoding="UTF-8"?>
<schemalist>
  <schema id="dev.payload.fixture" path="/dev/payload/duplicate/">
    <key name="name" type="s">
      <default>'dup'</default>
      <summary>duplicate id</summary>
    </key>
  </schema>
</schemalist>
XML
if glib-compile-schemas --strict "$T/dup" >/dev/null 2>&1; then bad "duplicate schema id did NOT fail --strict"; else ok "duplicate schema id fails --strict"; fi

# 4. the payload build compile step is strict
if grep -qF 'glib-compile-schemas --strict "$SCHEMA_DIR"' "$BUILD_SCRIPT"; then
    ok "build-singularity.sh payload compile uses --strict"
else
    bad "build-singularity.sh payload compile is missing --strict"
fi

# 5. the non-failing post-install compile in 20-desktop.sh is untouched
if grep -qF 'glib-compile-schemas "$SCHEMADIR" 2>&1 | tail -1 ||' "$DESKTOP_HOOK"; then
    ok "20-desktop.sh keeps the tolerant post-install compile"
else
    bad "20-desktop.sh tolerant compile line changed"
fi

echo "schema-strict tests: $pass passed, $fail failed"
[ "$fail" = 0 ]
