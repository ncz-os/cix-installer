#!/usr/bin/env bash
# Exercise the build handoff with staged bytes and a stand-in for make image.
set -euo pipefail
repo="$(cd "$(dirname "$0")/.." && pwd)"
t="$(mktemp -d "$repo/build/.test-converged.XXXXXXXX")"
trap 'rm -rf "$t"' EXIT
wrapper="$repo/build/build-converged-online.sh"
base=https://cdn.example.org/release/amd64
plan="$("$wrapper" --arch amd64 --base-url "$base/" --run-dir "$t/plan" --plan)"
test ! -e "$t/plan"
for name in base.squashfs desktop.squashfs desktop.overlay-manifest desktop-hotfix.squashfs \
            desktop-hotfix.overlay-manifest ncz-assets-amd64.tar.gz ncz-pool-amd64.tar.gz; do
    grep -Fq "$name" <<<"$plan"
done
for url in http://cdn.example.org/x https://192.168.1.1/x https://127.0.0.1/x \
           https://builder.local/x 'https://[::1]/x' 'https://user@cdn.example.org/x' \
           'https://cdn.example.org/x?token=private'; do
    if "$wrapper" --arch amd64 --base-url "$url" --plan >/dev/null 2>&1; then
        echo "FAIL: accepted a non-release prefix" >&2; exit 1
    fi
done
echo "PASS wrapper plan, payload list and release prefix checks"

ROOT="$t/src" RUN_DIR="$t/run"
export ARCH=amd64 GIT_SHA=abc1234
BUILD="$ROOT/build" MAGNETAR_DIR="$RUN_DIR/payload"
export NCZ_VARIANT=converged NCZ_DESKTOP_PAYLOAD_BASE_URL="$base"
mkdir -p "$ROOT/assets/squashfs" "$BUILD" "$MAGNETAR_DIR"
ln -s "$repo/build/converged-manifest.py" "$BUILD/converged-manifest.py"
LAYERPLAN_PY=$t/fake-layerplan.py NCZ_PIN_FILE=$t/pin LAYERS_DIR=$ROOT/assets/squashfs
printf 'import sys\nassert sys.argv[1] == "check"\n' >"$LAYERPLAN_PY"
printf 'base' > "$ROOT/assets/squashfs/base.squashfs"
touch "$MAGNETAR_DIR/desktop-hotfix.squashfs" "$MAGNETAR_DIR/desktop-hotfix.overlay-manifest"
for f in stage_image ncz_magnetar_prepare ncz_find_image ncz_record_converged_payload ncz_reset_converged_results; do
    eval "$(awk -v f="$f" '$0 == f "() {" {p=1} p {print} p && /^}/ {exit}' "$repo/build/build-image.sh")"
done
NCZ_CRUN_ENV=() NCZ_CRUN_MOUNTS=() NCZ_CRUN_HOSTENV=()
ncz_sudo() { [ "$1" = find ] && [ "$2" = "$MAGNETAR_DIR" ]; }
ncz_container_run() {
    [ "$1" = "make image ARCH=amd64 BUILD_SHA=abc1234" ] || return 1
    [ "$NCZ_CRUN_STAGE" = image ] && [ "${NCZ_CRUN_MOUNTS[1]}" = "$MAGNETAR_DIR:/work/magnetar-payload" ] || return 1
    local kv
    for kv in NCZ_VARIANT=converged NCZ_DESKTOP_PAYLOAD=online "NCZ_DESKTOP_PAYLOAD_BASE_URL=$base"; do
        printf '%s\n' "${NCZ_CRUN_ENV[@]}" | grep -Fxq "$kv" || return 1
        printf '%s\n' "${NCZ_CRUN_HOSTENV[@]}" | grep -Fxq "$kv" || return 1
    done
    [ ! -e "$MAGNETAR_DIR/desktop-hotfix.squashfs" ] || return 1
    local img="$BUILD/ncz-os-amd64-20261129-abc1234-converged.img"
    touch "$img" "$BUILD/ncz-os-amd64-20261129-abc1234-server.img"
    python3 - "$BUILD/converged-manifest.py" "$MAGNETAR_DIR" "$img" "$base" <<'PY'
import hashlib
import json
import runpy
import sys
from pathlib import Path

script, payload, image, prefix = sys.argv[1:]
d = Path(payload)
desktop = ["desktop.squashfs", "desktop.overlay-manifest"]
server = ["ncz-assets-amd64.tar.gz", "ncz-pool-amd64.tar.gz"]
names = ["base.squashfs", *desktop, *server]
for name in names:
    (d / name).write_bytes(name.encode() if name != "base.squashfs" else b"base")
docs = d.parent / "manifests"
runpy.run_path(script)["generate"](d, docs, names[0], desktop, server,
                                   {name: f"{prefix}/{name}" for name in names})
manifests = {p: json.loads((docs / f"{p}.manifest.json").read_text()) for p in ("medium", "desktop", "server")}
Path(image + ".receipt.json").write_text(json.dumps({
    "variant": "converged", "arch": "amd64", "out_sha256": hashlib.sha256(Path(image).read_bytes()).hexdigest(),
    "ncz_payload": {"converged_manifests": manifests, "profile_set": ["desktop", "server"],
                    "desktop_payload": "online"},
}))
PY
    if [ "${TAMPER:-}" = 1 ]; then printf 'bad' >> "$MAGNETAR_DIR/ncz-pool-amd64.tar.gz"; fi
}
stage_image "$t/build.log"
grep -q '^published=no$' "$RUN_DIR/payload.result"
grep -q -- '-converged.img$' "$RUN_DIR/image.path"
image_path="$(cat "$RUN_DIR/image.path")"
printf 'gate=kvm\nresult=PASS\n' > "$RUN_DIR/kvm-gate.result"
ncz_record_converged_payload "$image_path" >/dev/null
test -e "$RUN_DIR/kvm-gate.result"
printf 'changed image' >> "$image_path"
if ncz_record_converged_payload "$image_path" >/dev/null 2>&1; then
    echo "FAIL: resume accepted an image changed since assembly" >&2; exit 1
fi
test ! -e "$RUN_DIR/kvm-gate.result"
if TAMPER=1 stage_image "$t/build.log" >/dev/null 2>&1; then
    echo "FAIL: image stage accepted changed pool bytes" >&2; exit 1
fi
test ! -e "$RUN_DIR/image.path" && test ! -e "$RUN_DIR/payload.result"
echo "PASS image stage selected the converged artifact, verified both exports and refused a changed pool"

# Drive the KVM orchestration with tiny gate processes, including failures
# after the Desktop run and a zero-exit gate with missing UI evidence.
eval "$(awk '/^stage_kvm_gate_converged\(\) \{/ {p=1} p {print} p && /^}/ {exit}' "$repo/build/build-image.sh")"
export GATE_TEST_IMAGE="$t/converged.img" GATE_TEST_CALLS="$t/calls" GATE_TEST_PAYLOAD="$MAGNETAR_DIR"
echo medium > "$GATE_TEST_IMAGE"
cat > "$BUILD/kvm-install-gate-gpt.sh" <<'GATE'
set -eu
test "$1" = "$GATE_TEST_IMAGE"
test "$NCZ_GATE_PROFILE" = "$NCZ_UI_CHECK_PROFILE"
test "$NCZ_GATE_PROFILE_PAYLOAD" = "$GATE_TEST_PAYLOAD"
if [ -n "${NCZ_GATE_REINSTALL_FROM:-}" ]; then
    test "$NCZ_GATE_REINSTALL_FROM" = "${GATE_TEST_CALLS%/*}/gate/ext4/desktop/kvm-gate/target.qcow2"
    test "$2" = "${GATE_TEST_CALLS%/*}/gate/reinstall/desktop/kvm-gate"
    echo "reinstall $NCZ_GATE_FS $NCZ_GATE_PROFILE" >> "$GATE_TEST_CALLS"
    if [ "${GATE_TEST_FAILURE:-}" = reinstall ]; then exit 1; fi
    if [ "${GATE_TEST_FAILURE:-}" != evidence ]; then echo '  reinstall: old ESP, rescue and root cleared while udev was probing them'; fi
    echo 'GATE PASS (phase 1+2)'
    exit 0
fi
test "$NCZ_GATE_UI_CHECK" = 1 && test "$NCZ_SKIP_UI_CHECK" = 0
test "$2" = "${GATE_TEST_CALLS%/*}/gate/$NCZ_GATE_FS/$NCZ_GATE_PROFILE/kvm-gate"
echo "$NCZ_GATE_FS $NCZ_GATE_PROFILE" >> "$GATE_TEST_CALLS"
if [ "$NCZ_GATE_PROFILE" = server ] && [ "${GATE_TEST_FAILURE:-}" = install ]; then exit 1; fi
if [ "$NCZ_GATE_PROFILE" != server ] || [ "${GATE_TEST_FAILURE:-}" != ui ]; then echo 'UI CHECK PASS'; fi
echo 'GATE PASS (phase 1+2)'
GATE
for checker in check-default-kernel check-t2-dkms-modules; do
    cat > "$BUILD/$checker.sh" <<'CHECK'
test -d "${!#}/logs"
CHECK
done
ncz_sudo_bash() { bash -c "$@"; }
stage_kvm_gate_converged "$GATE_TEST_IMAGE" "$t/gate" 1000:1000 "$t/python"
printf 'ext4 desktop\next4 server\nbtrfs desktop\nbtrfs server\nreinstall btrfs desktop\n' > "$t/expected-calls"
cmp "$t/expected-calls" "$GATE_TEST_CALLS"
for p in desktop server; do grep -Fxq "$p=PASS" "$RUN_DIR/kvm-gate.result"; done
grep -Fxq 'reinstall=PASS' "$RUN_DIR/kvm-gate.result"
for failure in install ui reinstall evidence; do
    export GATE_TEST_FAILURE="$failure"
    if stage_kvm_gate_converged "$GATE_TEST_IMAGE" "$t/gate" 1000:1000 "$t/python"; then
        echo "FAIL: accepted a failed $failure check" >&2; exit 1
    fi
    grep -Fxq 'result=FAIL' "$RUN_DIR/kvm-gate.result"
done
echo 'PASS both profiles gate the same image and require fresh install and UI evidence'
