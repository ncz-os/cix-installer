#!/bin/bash
# A failing `apt-get install` behind post-install/apt-progress-shim must show apt's own error in the
# caller's output (70-bootloader.log was empty on both arches while apt returned 100, 2026-11-24).
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SHIM="${NCZ_APT_SHIM:-$ROOT/post-install/apt-progress-shim}"
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); echo "  PASS  $1"; }
bad() { FAIL=$((FAIL+1)); echo "  FAIL  $1"; }
T="$(mktemp -d "${TMPDIR:-$HOME}/.apt-shim.XXXXXX")"; trap 'rm -rf "$T"' EXIT
cat > "$T/fake-apt" <<'FA'
#!/bin/bash
case " $* " in *" -s "*) exit 0 ;; esac
echo "Setting up ncz-boot-install (1.1.6) ..."
echo "ncz-boot-refresh: DKMS not installed for 7.4.0-rc4-sky1-ncz: cix-gpu-kmd" >&2
echo "E: Sub-process /usr/bin/dpkg returned an error code (1)" >&2
exit "${FAKE_APT_RC:-100}"
FA
chmod +x "$T/fake-apt"
run() { NCZ_APT_GET_REAL="$T/fake-apt" NCZ_APT_LOG="$T/apt.log" FAKE_APT_RC="$1" bash "$SHIM" install -y ncz-boot-install 2>"$T/err" >"$T/out"; echo $?; }
: > "$T/apt.log"
rc="$(run 100)"
[ "$rc" = 100 ] && ok "the shim still exits with apt's rc (100)" || bad "rc changed: $rc"
grep -q "DKMS not installed for 7.4.0-rc4-sky1-ncz: cix-gpu-kmd" "$T/err" "$T/out" && ok "apt's error text reaches the caller's output" || bad "apt error text is not in the caller's output"
grep -q "failed rc=100" "$T/err" && ok "the failure line names the rc" || bad "no failure line"
: > "$T/apt.log"; rc="$(run 0)"
[ "$rc" = 0 ] && ok "success keeps rc 0" || bad "success rc: $rc"
! grep -q "failed rc" "$T/err" && ok "a successful install prints no failure dump" || bad "failure dump printed on success"
echo "apt-progress-shim tests: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
