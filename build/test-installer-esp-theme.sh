#!/bin/bash
# test-installer-esp-theme.sh -- the INSTALLER ESP carries the Cygnus rEFInd
# theme, and NCZ_REFIND_THEME=0 restores the previous unbranded output.
#
# MINOR-004 (2026-10-17): assets/refind/cygnus/ was complete but
# build/iso/build-refind-esp.py never referenced it, so the installer ESP
# booted stock rEFInd while the installed system got the theme from
# ncz-boot-refresh. The ESP builder now stages
# themes/cygnus/ into both SelfDir candidates (EFI/BOOT + EFI/REFIND, the
# same places refind.conf and icons/ go) and appends the tracked snippet's
# `include themes/cygnus/theme.conf`, on both arches, behind
# NCZ_REFIND_THEME (default 1 for this release).
#
# The behaviour itself is asserted by build/iso/tests/test_refind_esp_theme.py
# (both arches, both settings, theme files + config lines present only when
# enabled, off == byte-identical to the pre-theme tree). This wrapper runs it
# and additionally pins the wiring points that a future refactor could
# silently drop -- the environment switch, the default, and the tracked
# assets it stages.
#
# Usage: build/test-installer-esp-theme.sh
set -uo pipefail
HERE="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
ROOT="$(cd "$HERE/.." && pwd)"

ESP="$ROOT/build/iso/build-refind-esp.py"
THEME="$ROOT/assets/refind/cygnus"
PYTEST="$ROOT/build/iso/tests/test_refind_esp_theme.py"

PASS=0; FAIL=0
ok()  { echo "  PASS  $1"; PASS=$((PASS + 1)); }
nok() { echo "  FAIL  $1"; FAIL=$((FAIL + 1)); }

echo "=== 1. ESP tree built both ways, both arches (test_refind_esp_theme.py) ==="
if ! command -v python3 >/dev/null 2>&1; then
    echo "  SKIP  python3 not available"
else
    if ( cd "$ROOT" && python3 "$PYTEST" > /dev/null 2>&1 ); then
        ok "theme files + include line present only when NCZ_REFIND_THEME=1"
    else
        nok "test_refind_esp_theme.py failed:"; ( cd "$ROOT" && python3 "$PYTEST" 2>&1 | tail -30 | sed 's/^/        /' )
    fi
fi

echo "=== 2. wiring: env switch, default, staged assets ==="
if grep -q 'os.environ.get("NCZ_REFIND_THEME", "1")' "$ESP"; then
    ok "build-refind-esp.py reads NCZ_REFIND_THEME with a default of 1"
else
    nok "build-refind-esp.py no longer defaults NCZ_REFIND_THEME to 1"
fi

if grep -q 'theme_include=theme_include_block(theme)' "$ESP"; then
    ok "every refind.conf template is formatted with the theme include"
else
    nok "a refind.conf template lost its theme_include placeholder"
fi

if grep -q 'for dest in (boot_dir / THEME_ESP_DIR, refind_dir / THEME_ESP_DIR)' "$ESP"; then
    ok "the theme is staged next to BOTH SelfDir candidates (EFI/BOOT + EFI/REFIND)"
else
    nok "the theme is not staged into both SelfDir candidates"
fi

if grep -q 'NCZ_REFIND_THEME' "$ROOT/docs/REFIND-THEME.md" \
   && grep -q 'build/iso/build-refind-esp.py' "$ROOT/docs/REFIND-THEME.md"; then
    ok "docs/REFIND-THEME.md documents the ESP wiring"
else
    nok "docs/REFIND-THEME.md does not mention the installer ESP wiring"
fi

# The assets the ESP stages must all still exist in the tree, or the enabled
# build fails closed (FileNotFoundError) and every installer build breaks.
for f in theme.conf background-1920x1080.png selection_big.png \
         selection_small.png os_ncz.png refind.conf.snippet; do
    [ -s "$THEME/$f" ] && ok "theme asset present: $f" || nok "theme asset missing/empty: $f"
done

# The approved design: fillscreen, never noscale, never a pinned resolution.
grep -qx 'banner_scale fillscreen' "$THEME/theme.conf" \
    && ok "theme.conf keeps banner_scale fillscreen" \
    || nok "theme.conf lost banner_scale fillscreen"
grep -q 'banner_scale noscale' "$THEME/theme.conf" \
    && nok "theme.conf reintroduced noscale (O6N crop)" \
    || ok "theme.conf has no noscale"
grep -qx 'include themes/cygnus/theme.conf' "$THEME/refind.conf.snippet" \
    && ok "refind.conf.snippet still carries the include line" \
    || nok "refind.conf.snippet lost the include line"

echo "=== 3. entry icons: every NCZ menuentry names the branded NCZ icon ==="
# Operator 2026-11-25: the menu drew the stock penguin because no NCZ
# menuentry named an `icon`. The templates now name /EFI/BOOT/themes/cygnus/
# os_ncz.png, absolute from the ESP root (the theme is staged only under
# EFI/BOOT/ while refind.conf goes to both SelfDir candidates).
if grep -q 'icon {icon}' "$ESP"; then
    ok "the installer templates carry an icon line on every entry"
else
    nok "the installer menuentry templates lost their icon line"
fi
if grep -q 'ENTRY_ICON = "/EFI/BOOT/"' "$ESP"; then
    ok "the entry icon is absolute from the ESP root, inside the theme tree"
else
    nok "ENTRY_ICON is not the ESP-root-absolute theme path"
fi
if grep -q 'icon=entry_icon()' "$ESP"; then
    ok "both arch templates are formatted with the branded entry icon"
else
    nok "a refind.conf template is formatted without the branded entry icon"
fi
if grep -q 'refind-icon-gate' "$ROOT/build/verify-installed-target.sh"; then
    ok "verify-installed-target.sh wires the refind icon gate"
else
    nok "verify-installed-target.sh does not run the refind icon gate"
fi
grep -q 'Entry icons (1.1.8)' "$ROOT/docs/ESP-REFRESH.md" \
    && ok "docs/ESP-REFRESH.md documents the entry-icon choice" \
    || nok "docs/ESP-REFRESH.md documents no entry-icon choice"

# The gate itself: a branded menu passes, a stock os_linux.png, a missing
# icon line and a file absent from the ESP each fail.
GATE="$ROOT/build/lib/refind-icon-gate.sh"
if [ -s "$GATE" ]; then
    TMPG="$(mktemp -d)"
    mkdir -p "$TMPG/ncz/a"
    printf '/EFI/BOOT/themes/cygnus/os_ncz.png\n::/EFI/BOOT/icons/os_linux.png\n' > "$TMPG/list"
    printf 'include ncz/a/menu.conf\n' > "$TMPG/refind.conf"
    gate_out() (
        set -u
        # shellcheck source=/dev/null
        . "$GATE"
        ncz_refind_icon_misses "$1" "$2"
    )
    printf 'menuentry "NCZ-OS 7.4 (Default) [A]" {\n    loader /vmlinuz\n    initrd /initrd\n    icon /EFI/BOOT/themes/cygnus/os_ncz.png\n    options "root=x"\n}\n' > "$TMPG/ncz/a/menu.conf"
    [ -z "$(gate_out "$TMPG/refind.conf" "$TMPG/list")" ] \
        && ok "gate: a branded entry passes" \
        || nok "gate: a branded entry was rejected"
    printf 'menuentry "NCZ-OS 7.4 (Default) [A]" {\n    icon /EFI/BOOT/icons/os_linux.png\n}\n' > "$TMPG/ncz/a/menu.conf"
    gate_out "$TMPG/refind.conf" "$TMPG/list" | grep -q 'stock rEFInd OS icon' \
        && ok "gate (negative): a stock os_linux.png is rejected" \
        || nok "gate (negative): a stock os_linux.png passed"
    printf 'menuentry "NCZ-OS Rescue" {\n    loader /vmlinuz\n}\n' > "$TMPG/ncz/a/menu.conf"
    gate_out "$TMPG/refind.conf" "$TMPG/list" | grep -q 'no icon line' \
        && ok "gate (negative): a menuentry without icon is rejected" \
        || nok "gate (negative): a menuentry without icon passed"
    printf 'menuentry "NCZ-OS Rescue" {\n    icon /EFI/BOOT/themes/cygnus/missing.png\n}\n' > "$TMPG/ncz/a/menu.conf"
    gate_out "$TMPG/refind.conf" "$TMPG/list" | grep -q 'is not on the ESP' \
        && ok "gate (negative): an icon file absent from the ESP is rejected" \
        || nok "gate (negative): an absent icon file passed"
    rm -rf "$TMPG"
else
    nok "build/lib/refind-icon-gate.sh is missing"
fi

if command -v python3 >/dev/null 2>&1; then
    if python3 "$ROOT/build/test-refind-icon-gate.py"; then
        ok "gate: bounded slot and filename regression tests"
    else
        nok "gate: bounded slot and filename regression tests failed"
    fi
fi

echo "test-installer-esp-theme: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
