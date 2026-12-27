#!/bin/bash
set -eu
cd "$(dirname "$0")/.."
w=$(mktemp -d)
scratch=$w
trap 'rm -rf "$scratch"' EXIT
ev() { python3 -I build/run-evidence.py "$1" "$w" "${@:2}"; }
receipt() { python3 -I build/receipt-gates.py "$w" --require-bound --variant converged; }
echo pin > "$w/run.pin"
ev init . amd64 converged medium ''
if ev init . arm64 converged medium '' 2>"$w/error"; then exit 1; fi
grep -q "incompatible build evidence" "$w/error"
echo "$w/img" > "$w/image.path"
echo bytes > "$w/img"
ev seal
for g in provenance kvm-gate sbom-gate secret-scan; do
    printf 'result=PASS\nui=PASS\none_kernel=PASS\n' > "$w/$g.result"
    ev "$g"
done
printf 'variant=converged\nprofiles=desktop,server\ndesktop=PASS\nserver=PASS\n' >> "$w/kvm-gate.result"
rc=0
receipt >/dev/null || rc=$?
test "$rc" = 1
python3 -I build/receipt-gates.py "$w" --variant converged > "$w/summary"
python3 -c 'import json,sys; d=json.load(sys.stdin); assert [g for g in d["required"] if d["gates"][g] != "PASS"] == ["kvm"]' < "$w/summary"
echo filesystems=ext4,btrfs >> "$w/kvm-gate.result"
receipt > "$w/img.gates.json"
echo result=PASS > "$w/sbom-gate.result"
rc=0
receipt >/dev/null || rc=$?
test "$rc" = 1
python3 -I build/receipt-gates.py "$w" --variant converged > "$w/summary"
python3 -c 'import json,sys; d=json.load(sys.stdin); assert [g for g in d["required"] if d["gates"][g] != "PASS"] == ["sbom"]' < "$w/summary"
echo changed > "$w/img"
if ev check 2>"$w/error"; then exit 1; fi
grep -q "retained image or payload changed" "$w/error"

# Exercise the server writer, bound summary and admission together.
w=$w/server
mkdir "$w"
RUN_DIR=$w ROOT=$PWD ARCH=amd64 NCZ_VARIANT=server MAGNETAR_DIR=$w
echo pin > "$w/run.pin"
echo "$w/img" > "$w/image.path"
echo bytes > "$w/img"
touch "$w/base.squashfs"
ev init . amd64 server medium ''
ev seal
for g in provenance sbom-gate secret-scan; do
    printf 'result=PASS\none_kernel=PASS\n' > "$w/$g.result"
    ev "$g"
done
source <(sed -n '/^stage_kvm_gate_server() {/,/^}/p' build/build-image.sh)
ncz_sudo_bash() { echo 'MATRIX PASS: server-medium'; }
NCZ_SERVER_PAYLOAD=medium stage_kvm_gate_server log "$w/img" work user
ev kvm-gate
python3 -I build/receipt-gates.py "$w" --require-bound --variant server > "$w/doc"
ev admit "$w/doc" "$w/img" amd64

# A run inside the checkout has a sibling PID lock. A resumed invocation
# necessarily writes a new PID, even if the release inputs are identical.
(
    root=$scratch/checkout
    w=$root/runs/release
    mkdir -p "$w" "$root/build"
    cp .gitignore "$root/"
    git -C "$root" init -q
    echo original > "$root/build/source.sh"
    git -C "$root" add .gitignore build/source.sh
    git -C "$root" -c user.name=Fixture -c user.email=test@example.invalid commit -qm fixture
    export NCZ_BUILD_LOCK=$root/runs/.ncz-build.lock NCZ_LAYERS_DIR=$root/staged
    init() { ev init "$root" amd64 desktop online https://example.invalid; }
    echo 101 > "$NCZ_BUILD_LOCK"
    echo pin > "$w/run.pin"
    init
    cp "$w/inputs.json" "$w/original"
    echo 202 > "$NCZ_BUILD_LOCK"
    init
    # An interrupted publication can leave its temporary owner file.
    mkdir -p "$NCZ_LAYERS_DIR/.build-amd64-run-base.example"
    touch "$NCZ_LAYERS_DIR/.build-amd64-run-base.example/owner"
    init
    export NCZ_AMD64_STAGE_ROOT=$root/kernel-pool
    mkdir -p "$NCZ_AMD64_STAGE_ROOT/amd64-next"
    touch "$NCZ_AMD64_STAGE_ROOT/amd64-next"/{KVER,PKGVERSION,linux-image-example_1_amd64.deb}
    init
    mkdir -p "$root/assets/squashfs" "$root/assets/kernel/amd64-next" "$root/build/.ncz-tmp/work" \
        "$NCZ_LAYERS_DIR/.previous" "$w/payload"
    touch "$root/assets/squashfs/base.squashfs" "$root/assets/kernel/amd64-next/image.deb" \
        "$root/build/.ncz-tmp/work/data" "$NCZ_LAYERS_DIR"/{base.squashfs,base.build-fingerprint,.previous/base.squashfs,.previous/base.squashfs.owner}
    init
    echo bytes > "$root/build/release.img"
    echo "$root/build/release.img" > "$w/image.path"
    echo online > "$w/payload/data"
    ev seal
    echo 303 > "$NCZ_BUILD_LOCK"
    init
    ev check "$root/build/release.img"
    cmp "$w/original" "$w/inputs.json"
    reject_change() {
        if init 2>"$w/error"; then echo "accepted change to $1" >&2; exit 1; fi
        grep -q 'incompatible build evidence' "$w/error"
    }
    echo changed > "$root/build/source.sh"
    reject_change tracked
    echo original > "$root/build/source.sh"
    echo extra > "$root/build/untracked.sh"
    reject_change untracked
    rm "$root/build/untracked.sh"
    echo extra > "$NCZ_LAYERS_DIR/local.sh"
    reject_change sibling
    rm "$NCZ_LAYERS_DIR/local.sh"
    init
    echo changed > "$w/run.pin"
    reject_change pin
    echo changed > "$w/payload/data"
    if ev check 2>"$w/error"; then exit 1; fi
    grep -q 'retained image or payload changed' "$w/error"

    w=$root/runs/arm64
    export KERNEL_DEBS=$root/sky1-pool
    mkdir -p "$w" "$KERNEL_DEBS"
    echo pin > "$w/run.pin"
    ev init "$root" arm64 desktop medium ''
    touch "$KERNEL_DEBS"/{linux-headers-example_1,cixmini-boot_1}_arm64.deb
    ev init "$root" arm64 desktop medium ''
)
