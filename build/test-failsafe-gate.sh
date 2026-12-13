#!/usr/bin/env bash
# test-failsafe-gate.sh -- the break-glass recovery console (post-install/37-failsafe-access.sh) must accept
# its passphrase. 2026-11-24 on real hardware the documented default 'failsafe' was answered
# 'denied.' on every host: the recovery shell verified with the static busybox's `cryptpw`, an applet
# Debian's busybox-static 1.38 no longer has (it is `mkpasswd` now), so the candidate hash was always empty.
# Runs the REAL verifier text out of the hook against a real static busybox. Exits 77 (skip) without one.
set -u
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
HOOK="$SCRIPT_DIR/../post-install/37-failsafe-access.sh"
BB_SRC="${NCZ_TEST_BUSYBOX:-$(command -v busybox 2>/dev/null)}"
[ -n "$BB_SRC" ] && [ -x "$BB_SRC" ] || { echo "test-failsafe-gate: SKIP (no busybox)"; exit 77; }
if ldd "$BB_SRC" >/dev/null 2>&1; then echo "test-failsafe-gate: SKIP ($BB_SRC is not static)"; exit 77; fi
HAVE=""
for a in mkpasswd cryptpw; do "$BB_SRC" --list 2>/dev/null | grep -qx "$a" && HAVE="$HAVE $a"; done
[ -n "$HAVE" ] || { echo "test-failsafe-gate: SKIP (busybox has neither mkpasswd nor cryptpw)"; exit 77; }
T="$(mktemp -d "${TMPDIR:-$SCRIPT_DIR}/.test-failsafe.XXXXXX")"
trap 'rm -rf "$T"' EXIT
PASS=0; FAIL=0
ok() { echo "PASS: $1"; PASS=$((PASS + 1)); }
no() { echo "FAIL: $1"; FAIL=$((FAIL + 1)); }

FS_ROOT="$T/fs"; FS_BIN="$FS_ROOT/bin"; FS_SBIN="$FS_ROOT/sbin"; FS_ETC="$FS_ROOT/etc"
mkdir -p "$FS_BIN" "$FS_SBIN" "$FS_ETC"
cp "$BB_SRC" "$FS_BIN/busybox"; chmod 0755 "$FS_BIN/busybox"
BB="$FS_BIN/busybox"
# the verifier, exactly as the hook generates it
awk '/^cat > "\$FS_SBIN\/recovery-verify" <<VERIFY$/{f=1} f{print} /^VERIFY$/{exit}' "$HOOK" > "$T/gen.sh"
[ -s "$T/gen.sh" ] && ok "verifier generator extracted from the hook" || { no "no recovery-verify generator in 37-failsafe-access.sh"; exit 1; }
. "$T/gen.sh" 2>/dev/null || true
eval "$(cat "$T/gen.sh")"
chmod 0755 "$FS_SBIN/recovery-verify"
verify() { printf '%s\n' "$1" | "$FS_SBIN/recovery-verify"; }

hash_with() {   # <maker> -> prints a $6$ hash for 'failsafe' made by that tool
    case "$1" in
        busybox-mkpasswd) "$BB" mkpasswd -m sha512 failsafe 2>/dev/null ;;
        busybox-cryptpw) "$BB" cryptpw -m sha512 failsafe 2>/dev/null ;;
        openssl) command -v openssl >/dev/null 2>&1 && openssl passwd -6 failsafe 2>/dev/null ;;
    esac
}
for maker in busybox-mkpasswd busybox-cryptpw openssl; do
    h="$(hash_with "$maker" | tr -d '\r\n')"
    case "$h" in '$6$'*) : ;; *) echo "note: $maker unavailable, skipped"; continue ;; esac
    rm -f "$FS_ETC/recovery.secret"; printf '%s\n' "$h" > "$FS_ETC/recovery.hash"
    verify failsafe && ok "hash made by $maker: the right passphrase is accepted" || no "hash made by $maker: the right passphrase was DENIED"
    verify wrongpass && no "hash made by $maker: a wrong passphrase was accepted" || ok "hash made by $maker: a wrong passphrase is rejected"
    verify "" && no "hash made by $maker: an empty passphrase was accepted" || ok "hash made by $maker: an empty passphrase is rejected"
done

# a corrupt or saltless hash must deny, never grant
printf '%s\n' '$6$' > "$FS_ETC/recovery.hash"
verify failsafe && no "saltless hash granted access" || ok "a saltless hash denies"
: > "$FS_ETC/recovery.hash"
verify failsafe && no "empty hash file granted access" || ok "an empty hash file denies"

# plaintext fallback gate
rm -f "$FS_ETC/recovery.hash"; printf '%s' 'sekrit-phrase' > "$FS_ETC/recovery.secret"
verify sekrit-phrase && ok "plaintext gate accepts its passphrase" || no "plaintext gate denied its passphrase"
verify other && no "plaintext gate accepted a wrong passphrase" || ok "plaintext gate rejects a wrong passphrase"
rm -f "$FS_ETC/recovery.secret"
verify anything && no "no gate files: access granted" || ok "no gate files denies"

# regression: the verifier the hook used to ship, run on a busybox without cryptpw, always denied
if ! "$BB" --list | grep -qx cryptpw; then
    old_cand="$("$BB" cryptpw -m sha512 failsafe cSbwbLW52umbvbPg 2>/dev/null)"
    [ -z "$old_cand" ] && ok "regression proof: this busybox has no cryptpw, so the old verifier produced an empty candidate" || no "regression proof broken"
fi
# the hook must not verify through cryptpw alone again, and must self-test the gate it installs
grep -q 'for applet in mkpasswd cryptpw' "$HOOK" && ok "verifier tries mkpasswd and cryptpw" || no "verifier does not try mkpasswd"
grep -q 'auth gate self-test' "$HOOK" && ok "the install self-tests the gate with the real passphrase" || no "no install-time self-test"

echo "test-failsafe-gate: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
