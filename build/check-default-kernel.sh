#!/usr/bin/env bash
# check-default-kernel.sh -- MATRIX gate: FAIL unless the default kernel proven
# for a built image is the KERNEL-LINES default of the image's FLAVOUR, the
# installer/recovery kernel is the stable line, and the compatibility view
# (assets/kernel/default-kernel.json) matches the contract's desktop default.
#
# Two-line policy (operator 2026-11-20/21, rescinds the one-kernel rules):
#   Desktop default = next line + "Stable" extra entry = stable line.
#   Server  default = stable line + "Edge" extra entry = next line.
#   Installer and recovery/rescue kernel = stable line on EVERY image.
# The ONLY source of versions/defaults is assets/kernel/KERNEL-LINES, read
# through build/lib/kernel-lines.sh -- this gate never restates a KVER.
#
# Flavour: --flavour wins, else NCZ_VARIANT / BUILD_VARIANT (the build-image
# server switch), else desktop (the boot-tool fallback when /etc/ncz/flavour
# is absent on the installed system).
#
# Evidence checked (all real, from the run-dir / tree):
#   1. contract consistency + default-kernel.json view == desktop default
#   2. tree pins: the flavour default-line manifest identity, the amd64 stable
#      pointer, the arm64 staged release (contract line or lifecycle PREVIOUS)
#   3. installer/recovery pin files = the stable line (independent of flavour)
#   4. every "Linux version <kver>" boot line in the run-dir logs must be one
#      of the TWO contract lines (default boot, extra entry, rescue/recovery)
#   5. the installer-kernel record must prove the STABLE line (kver form, or
#      vmlinuz sha256 form against the stable-line manifest)
#
# PENDING (a line whose build is not staged yet): --strict (build mode) fails
# closed; non-strict passes with a clear WARN per pending item.
set -u
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
ARCH=""
RUN_DIR=""
FLAVOUR=""
STRICT=0
while [ $# -gt 0 ]; do
    case "$1" in
        --arch) ARCH="$2"; shift 2 ;;
        --run-dir) RUN_DIR="$2"; shift 2 ;;
        --flavour) FLAVOUR="$2"; shift 2 ;;
        --strict) STRICT=1; shift ;;
        --self-test) SELF_TEST=1; shift ;;
        *) echo "usage: $0 --arch <amd64|arm64> [--run-dir DIR] [--flavour desktop|server] [--strict] | --self-test" >&2; exit 2 ;;
    esac
done
[ -n "${SELF_TEST:-}" ] && exec bash "$ROOT/build/test-default-kernel-gate.sh"
case "$ARCH" in
    amd64|x86_64) ARCH=amd64 ;;
    arm64|aarch64) ARCH=arm64 ;;
    *) echo "check-default-kernel: FAIL: --arch <amd64|arm64> required" >&2; exit 2 ;;
esac
if [ -z "$FLAVOUR" ]; then
    case "${NCZ_VARIANT:-${BUILD_VARIANT:-desktop}}" in
        server) FLAVOUR=server ;;
        *) FLAVOUR=desktop ;;
    esac
fi
case "$FLAVOUR" in desktop|server) ;; *)
    echo "check-default-kernel: FAIL: --flavour '$FLAVOUR' is not desktop|server" >&2; exit 2 ;;
esac

FAILS=0
note() { echo "check-default-kernel: $*"; }
fail() { echo "check-default-kernel: FAIL: $*"; FAILS=$((FAILS+1)); }
warn() { echo "check-default-kernel: WARN: $*" >&2; }
pending() {
    if [ "$STRICT" = 1 ]; then
        fail "$* (PENDING fails closed in strict/build mode)"
    else
        warn "$*"
    fi
}

# --- the contract is the only source of versions and flavour defaults -------
KL_LIB="$ROOT/build/lib/kernel-lines.sh"
KL_FILE="$ROOT/assets/kernel/KERNEL-LINES"
if [ ! -r "$KL_LIB" ] || [ ! -s "$KL_FILE" ]; then
    echo "check-default-kernel: FAIL: KERNEL-LINES contract or accessor lib missing" >&2
    exit 1
fi
export NCZ_KERNEL_LINES_FILE="$KL_FILE"
# shellcheck source=build/lib/kernel-lines.sh
. "$KL_LIB"
if ! ncz_kl_validate >/dev/null 2>&1; then
    echo "check-default-kernel: FAIL: KERNEL-LINES fails ncz_kl_validate" >&2
    exit 1
fi
EXPECT="$(ncz_kl_default_kver "$FLAVOUR" "$ARCH")" || exit 1
EXTRA="$(ncz_kl_extra_kver "$FLAVOUR" "$ARCH")" || exit 1
STABLE="$(ncz_kl_kver stable "$ARCH")" || exit 1
INSTALLER="$(ncz_kl_installer_kver "$ARCH")" || exit 1
DEFAULT_LINE="$(ncz_kl_default_line "$FLAVOUR")" || exit 1
note "flavour=$FLAVOUR arch=$ARCH default=$EXPECT (line $DEFAULT_LINE), extra entry=$EXTRA, installer/recovery=$INSTALLER"

# --- 1. compatibility view == the contract's desktop default ----------------
DK="$ROOT/assets/kernel/default-kernel.json"
if [ ! -s "$DK" ]; then
    fail "$DK missing (compatibility view of the KERNEL-LINES desktop default)"
elif ! python3 -c 'import json,sys;json.load(open(sys.argv[1]))' "$DK" >/dev/null 2>&1; then
    fail "$DK is not valid JSON"
else
    for a in amd64 arm64; do
        want="$(ncz_kl_default_kver desktop "$a")"
        got="$(python3 -c 'import json,sys;d=json.load(open(sys.argv[1]));v=d.get(sys.argv[2]);print(v.get("kver","") if isinstance(v,dict) else "")' "$DK" "$a" 2>/dev/null || true)"
        [ "$got" = "$want" ] || fail "default-kernel.json $a.kver '$got' != KERNEL-LINES desktop default '$want' (the view is checked, never a second source)"
    done
fi

# --- 2. the flavour default-line manifest: identity + hashes ----------------
# amd64: stable -> amd64-stable-manifest.json, next -> amd64-next-manifest.json
# arm64: next -> sky1-manifest.json, stable -> sky1-stable-manifest.json
if [ "$ARCH" = amd64 ]; then
    MANIFEST="$ROOT/assets/kernel/amd64-${DEFAULT_LINE}-manifest.json"
    EMPTY_KEY=artifacts
else
    if [ "$DEFAULT_LINE" = next ]; then
        MANIFEST="$ROOT/assets/kernel/sky1-manifest.json"
    else
        MANIFEST="$ROOT/assets/kernel/sky1-stable-manifest.json"
    fi
    EMPTY_KEY=debs
fi
EXPECT_VMLINUZ=""
STABLE_VMLINUZ=""
manifest_sha() { # <file> -> identity.vmlinuz_sha256 or empty
    python3 -c 'import json,sys;d=json.load(open(sys.argv[1]));print((d.get("identity") or {}).get("vmlinuz_sha256",""))' "$1" 2>/dev/null || true
}
manifest_pending() { # <file>: absent, declared pending, or no artifacts
    [ -s "$1" ] || return 0
    python3 -c '
import json,sys
d=json.load(open(sys.argv[1]))
v=d.get(sys.argv[2]) or {}
sys.exit(0 if (d.get("artifacts_status")=="pending" or not v) else 1)' "$1" "$EMPTY_KEY" >/dev/null 2>&1
}
if manifest_pending "$MANIFEST"; then
    pending "default-line ($DEFAULT_LINE) manifest ${MANIFEST#"$ROOT"/} has no staged build yet"
else
    if ! python3 -c 'import json,sys;json.load(open(sys.argv[1]))' "$MANIFEST" >/dev/null 2>&1; then
        fail "$MANIFEST is not valid JSON"
    else
        EXPECT_VMLINUZ="$(manifest_sha "$MANIFEST")"
        MAN_KVER="$(python3 -c 'import json,sys;print((json.load(open(sys.argv[1])).get("identity") or {}).get("kernel_release",""))' "$MANIFEST" 2>/dev/null || true)"
        [ -n "$MAN_KVER" ] || fail "manifest $MANIFEST has no identity.kernel_release"
        [ "$MAN_KVER" = "$EXPECT" ] || fail "manifest kernel_release '$MAN_KVER' != the $FLAVOUR default '$EXPECT' (wrong default for the flavour)"
        [ -n "$EXPECT_VMLINUZ" ] || fail "manifest $MANIFEST has no identity.vmlinuz_sha256 (hashes are never invented)"
    fi
fi
# The stable-line manifest supplies the installer/recovery vmlinuz identity.
if [ "$ARCH" = amd64 ]; then
    STABLE_MANIFEST="$ROOT/assets/kernel/amd64-stable-manifest.json"
else
    STABLE_MANIFEST="$ROOT/assets/kernel/sky1-stable-manifest.json"
    [ "$DEFAULT_LINE" = stable ] && STABLE_MANIFEST="$MANIFEST"
fi
if [ -s "$STABLE_MANIFEST" ]; then
    STABLE_VMLINUZ="$(manifest_sha "$STABLE_MANIFEST")"
fi

# --- 2b. tree pins -----------------------------------------------------------
if [ "$ARCH" = amd64 ]; then
    want_pkg="$(ncz_kl_pkg stable amd64 2>/dev/null || true)"
    got="$(tr -d '[:space:]' < "$ROOT/assets/kernel/amd64-stable/KVER" 2>/dev/null || true)"
    [ "$got" = "$STABLE" ] || fail "assets/kernel/amd64-stable/KVER '$got' != KERNEL-LINES stable amd64 '$STABLE'"
    if [ -n "$want_pkg" ] && [ "$want_pkg" != PENDING ]; then
        gotpkg="$(tr -d '[:space:]' < "$ROOT/assets/kernel/amd64-stable/PKGVERSION" 2>/dev/null || true)"
        [ "$gotpkg" = "$want_pkg" ] || fail "assets/kernel/amd64-stable/PKGVERSION '$gotpkg' != KERNEL-LINES '$want_pkg'"
    fi
    note "tree pins: amd64 stable pointer = $STABLE"
else
    prev="$(sed -nE 's/^PREVIOUS_arm64=([^[:space:]#]+).*/\1/p' "$ROOT/assets/kernel/KERNEL-LIFECYCLE" 2>/dev/null | head -1)"
    got="$(sed 's/#.*//' "$ROOT/assets/kernel/mainline.release" 2>/dev/null | tr -d '[:space:]')"
    relkver="$(printf '%s\n' "$got" | sed -nE 's/^r[0-9]+-(.+-sky1-ncz)-[0-9]{8}$/\1/p')"
    case "$relkver" in
        "$STABLE"|"$(ncz_kl_kver next arm64 2>/dev/null || true)")
            note "tree pins: mainline.release names contract line $relkver" ;;
        "$prev")
            [ -n "$prev" ] && pending "mainline.release still names the previous Sky1 build '$relkver'; repoint at a contract line when staged" ;;
        *)
            fail "assets/kernel/mainline.release '$got' names neither a KERNEL-LINES arm64 line nor PREVIOUS_arm64 '$prev'" ;;
    esac
fi

# --- 2c. chain the policy verifier (matrix, lifecycle, retired pins) --------
if [ -x "$ROOT/build/verify-kernel-default-policy.sh" ]; then
    _vargs=(--root "$ROOT" --arch "$ARCH")
    [ "$STRICT" = 1 ] && _vargs+=(--strict)
    if bash "$ROOT/build/verify-kernel-default-policy.sh" "${_vargs[@]}" >/dev/null 2>&1; then
        note "matrix covered: verify-kernel-default-policy.sh OK ($ARCH)"
    else
        fail "verify-kernel-default-policy.sh failed for $ARCH (matrix/lifecycle violation)"
    fi
fi

# --- 3. installer/recovery pins = stable line, independent of flavour -------
policy_get() { sed -nE "s/^$1=([^[:space:]#]+).*/\1/p" "$ROOT/assets/kernel/KERNEL-POLICY" 2>/dev/null | head -1; }
for kind in INSTALLER RECOVERY; do
    relp="$(policy_get "${kind}_KVER_FILE")"
    [ -n "$relp" ] || relp="assets/kernel/$(printf '%s' "$kind" | tr '[:upper:]' '[:lower:]')/KVER"
    # Per-arch builds: a KVER.<arch> sibling overrides the shared pin file.
    pin="$relp"
    [ -s "$ROOT/$relp.$ARCH" ] && pin="$relp.$ARCH"
    if [ ! -s "$ROOT/$pin" ]; then
        pending "$kind kernel pin $relp absent -- must pin the stable line '$STABLE'"
    else
        got="$(tr -d '[:space:]' < "$ROOT/$pin")"
        [ "$got" = "$INSTALLER" ] || fail "$kind kernel pin $pin '$got' != the stable line '$INSTALLER' (installer/recovery are stable on EVERY image, whatever the flavour default)"
    fi
done

# --- 4+5. boot evidence from the run-dir -------------------------------------
if [ -n "$RUN_DIR" ]; then
    [ -d "$RUN_DIR" ] || fail "run-dir $RUN_DIR not found"
    . "$ROOT/build/lib/gate-boot-evidence.sh" || exit 1
    bad=0; seen=0
    boot="$RUN_DIR/kvm-gate/boot.log"
    if [ ! -s "$boot" ] || [ "$(ncz_boot_kernel_version "$boot")" != "$EXPECT" ]; then
        fail "missing installed default boot of $EXPECT in $boot"
    else
        seen=1
    fi
    alternate="$RUN_DIR/kvm-gate/alternate-boot.log"
    if [ -e "$alternate" ] && [ "$(ncz_boot_kernel_version "$alternate")" != "$EXTRA" ]; then
        fail "wrong alternate kernel in $alternate"
    fi
    # Same log scope as the one-kernel gate: kvm-gate serial/install/target-logs,
    # the per-option server matrix dirs, and logs/*.log (installer-kernel record).
    for log in "$RUN_DIR"/kvm-gate/serial*.log "$RUN_DIR"/kvm-gate/install.log "$RUN_DIR"/kvm-gate/target-logs/*/*.log \
               "$RUN_DIR"/kvm-gate-options/*/*.log "$RUN_DIR"/kvm-gate-options/*/target-logs/*/*.log \
               "$RUN_DIR"/logs/*.log; do
        [ -s "$log" ] || continue
        while IFS= read -r line; do
            kv="$(printf '%s\n' "$line" | sed -n 's/.*Linux version \([0-9A-Za-z._+-]*\).*/\1/p')"
            [ -n "$kv" ] || continue
            seen=$((seen+1))
            # Both lines ship on every image: the default boot, the extra
            # entry and rescue/recovery are all legitimate banners. Anything
            # else (a retired or foreign kernel) is a hard failure.
            if [ "$kv" != "$EXPECT" ] && [ "$kv" != "$EXTRA" ]; then
                fail "$(basename "$log"): booted kernel '$kv' is neither contract line ('$EXPECT' / '$EXTRA')"
                bad=1
            fi
        done < <(grep -h "Linux version " "$log" 2>/dev/null)
        while IFS= read -r line; do
            # sha forms: "...: <64hex>" (kvm-install-gate-gpt) or "(<64hex>)".
            recsha="$(printf '%s\n' "$line" | sed -n 's/.*: \([0-9a-f]\{64\}\)[[:space:]]*$/\1/p')"
            [ -n "$recsha" ] || recsha="$(printf '%s\n' "$line" | sed -n 's/.*(\([0-9a-f]\{64\}\)).*/\1/p')"
            if [ -n "$recsha" ]; then
                seen=$((seen+1))
                if [ -n "$STABLE_VMLINUZ" ]; then
                    [ "$recsha" = "$STABLE_VMLINUZ" ] || {
                        fail "$(basename "$log"): installer kernel vmlinuz sha '$recsha' != the stable-line pin '$STABLE_VMLINUZ'"
                        bad=1; }
                else
                    pending "$(basename "$log"): installer vmlinuz sha record cannot be checked -- the stable line is not staged yet"
                fi
            fi
            # kver forms: "is the pinned <KVER> build ..." (legacy) or
            # "is the pinned <label> build (<KVER>, ...)" (current gate logs).
            kv="$(printf '%s\n' "$line" | sed -n 's/.*installer kernel .* is the pinned \([0-9][0-9A-Za-z._+-]*\) build.*/\1/p')"
            if [ -z "$kv" ]; then
                kv="$(printf '%s\n' "$line" | sed -n 's/.*installer kernel .* build (\([0-9][0-9A-Za-z._+-]*\)[,)].*/\1/p')"
            fi
            # A 64-hex token is the sha record handled above, not a kver.
            case "$kv" in
                "") continue ;;
                *[!0-9a-f]*) ;;
                *) [ "${#kv}" = 64 ] && continue ;;
            esac
            seen=$((seen+1))
            if [ "$kv" != "$INSTALLER" ]; then
                fail "$(basename "$log"): installer kernel record '$kv' != the stable line '$INSTALLER' (the installer kernel is stable on every image)"
                bad=1
            fi
        done < <(grep -h "installer kernel .* is the pinned" "$log" 2>/dev/null)
    done
    if [ "$seen" = 0 ]; then
        fail "no boot evidence found in $RUN_DIR (no 'Linux version ' lines, no installer-kernel record) -- cannot prove the default kernel"
    elif [ "$bad" = 0 ]; then
        note "boot evidence clean: $seen kernel record(s) within the two-line matrix (installer = stable line)"
    fi
fi

if [ "$FAILS" = 0 ]; then
    note "OK -- $FLAVOUR default $EXPECT ($ARCH) proven against KERNEL-LINES"
    exit 0
fi
note "$FAILS finding(s)"
exit 1