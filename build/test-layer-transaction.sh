#!/bin/bash
set -eu
cd "$(dirname "$0")/.."
OUT=$(mktemp -d)
trap 'rm -rf "$OUT"' EXIT
f=build/build-squashfs-layers.sh
source <(sed -n '/^publish_layer() (/,/^)/p' "$f")
ncz_layer_stamp_write() { echo stamp > "$OUT/base.build-fingerprint"; }
ncz_layer_postcheck() { :; }
make_base() { echo new > "$OUT/base.squashfs"; "$step"; echo done; }
echo old > "$OUT/base.squashfs"
step=false
set +e
( set -e; publish_layer base make_base )
rc=$?
set -e
test "$rc" != 0
grep -qx old "$OUT/base.squashfs"
echo oldstamp >"$OUT/base.build-fingerprint"
step=true
publish_layer base make_base
test ! -e "$OUT/.previous/base.squashfs"  # standalone, no run identity
grep -qx new "$OUT/base.squashfs"
grep -qx stamp "$OUT/base.build-fingerprint"
if grep -Eq 'run_.*_layer \|\| exit|ncz-verify-.*return 0' "$f"; then exit 1; fi

# Execute the real all-stage dispatch in a fresh shell. Calling the dispatcher
# from an if/|| here would turn off errexit throughout the builders.
{
    sed -n '/^set -euo pipefail$/p' "$f"
    cat <<'STUB'
OUT=$1 dest_dir=$1 STAGE=${3:-all} DESKTOP_MANIFEST=fixture fault=$2
ncz_layer_decision() { echo rebuild; }
ncz_layer_stamp_write() { echo stamp > "$OUT/$1.build-fingerprint"; }
ncz_layer_postcheck() { [ "$fault/$1" != post/base ]; }
build_base() { echo made > "$OUT/base.squashfs"; [ "$fault" != base ]; echo complete; }
build_singularity_payload() { [ "$fault" != payload ]; }
ensure_wallpaper_packs() { :; }
build_layer() {
    touch "$dest_dir/desktop-ran"
    echo desktop > "$OUT/desktop.squashfs"
    printf 'invalid\tpath\n' > "$OUT/desktop.overlay-manifest"
}
build_hotfix() { touch "$dest_dir/hotfix-ran"; }
STUB
    sed -n '/^publish_layer() (/,$p' "$f"
} > "$OUT/all"
for fault in base post payload manifest; do
    d=$OUT/$fault
    mkdir "$d"
    echo old > "$d/base.squashfs"
    if bash "$OUT/all" "$d" "$fault"; then exit 1; fi
    if [ "$fault" = base ] || [ "$fault" = post ]; then grep -qx old "$d/base.squashfs"; fi
    test ! -e "$d/desktop.squashfs"
    if [ "$fault" = manifest ]; then test -e "$d/desktop-ran"; else test ! -e "$d/desktop-ran"; fi
    test ! -e "$d/hotfix-ran"
done

# Publishing an upper layer requires all files used by its ancestry stamp.
for stage in desktop hotfix; do
    d=$OUT/missing-$stage
    mkdir "$d"
    echo prior > "$d/$stage.build-fingerprint"
    for parent in base.squashfs desktop.squashfs desktop.overlay-manifest; do
        if bash "$OUT/all" "$d" none "$stage" 2>"$d/error"; then exit 1; fi
        grep -Fq "$stage requires $d/$parent" "$d/error" || { cat "$d/error" >&2; exit 1; }
        test ! -e "$d/$stage-ran"
        grep -qx prior "$d/$stage.build-fingerprint"
        [ "$stage" = hotfix ] || break
        echo ready > "$d/$parent"
    done
done

# A conditional caller cannot rely on errexit to catch a failed host-state write.
source <(sed -n '/^strip_build_host_state(){/,/^}/p' "$f")
log() { :; }
ncz_hosts_foreign_names() { :; }
# Stub all privileged commands, including the final read of the existing hostname.
sudo() { case "$1" in tee) cat >/dev/null; return 8 ;; cat) echo localhost ;; grep) return 1 ;; *) return 0 ;; esac; }
if strip_build_host_state "$OUT" base; then exit 1; fi

source <(sed -n '/^verify_squashfs(){/,/^}/p' "$f")
WORK=$OUT
sudo() { [ "$1" = mkdir ]; }
rc=0
TMPDIR=$OUT verify_squashfs "$OUT/base.squashfs" base || rc=$?
test "$rc" = 2
if compgen -G "$OUT/ncz-verify-*"; then exit 1; fi
grep -qx new "$OUT/base.squashfs"

# Both apt paths must propagate a failed update through tail.
source <(grep '^set -euo pipefail$' "$f")
sudo() { echo 'index error'; return 4; }
c=fixture
mapfile -t updates < <(grep 'sudo chroot .*apt-get update -y .*tail' "$f")
test "${#updates[@]}" = 2
for line in "${updates[@]}"; do
    eval "update() { ${line%; \}}; }"
    rc=0
    update || rc=$?
    test "$rc" = 1
done

# Exercise the actual publisher and the authoritative --prev consumer.
# No run owns the pre-existing archive, even if its stamp is nonempty.
(
    source <(sed -n '/^stage_layers() {/,/^}/p' build/build-image.sh)
    ROOT=$OUT/checkout LAYERS_DIR=$OUT/shared RUN_DIR=$OUT/a
    ARCH=amd64 NCZ_VARIANT=desktop NCZ_LAYER_PLAN=base=rebuild
    mkdir -p "$ROOT/build" "$LAYERS_DIR/.previous" "$RUN_DIR/tmp"
    echo ancient > "$LAYERS_DIR/.previous/base.squashfs"
    echo legacy > "$LAYERS_DIR/base.squashfs"
    echo stamp > "$LAYERS_DIR/base.build-fingerprint"
    cat > "$ROOT/build/check-layers.sh" <<'CHECK'
while [ "$#" -gt 0 ]; do
    if [ "$1" = --prev ]; then cat "$2"; exit; fi
    shift
done
echo none
CHECK
    cat > "$ROOT/build/build-squashfs-layers.sh" <<'BUILD'
set -euo pipefail
ncz_layer_stamp_write() { echo stamp > "$OUT/$1.build-fingerprint"; }
ncz_layer_reuse_ok() { grep -qx stamp "$OUT/$1.build-fingerprint"; }
ncz_layer_postcheck() { :; }
make_base() { echo "$bytes" > "$OUT/base.squashfs"; }
BUILD
    sed -n '/^publish_layer() (/,/^)/p' "$f" >> "$ROOT/build/build-squashfs-layers.sh"
    echo 'if [ "$bytes" != reuse ]; then publish_layer base make_base; fi' >> "$ROOT/build/build-squashfs-layers.sh"
    ncz_warn() { :; }
    ncz_sudo_bash() { bash -c "$1"; }
    expect_parent() {
        export bytes=$1
        stage_layers log > "$OUT/observed"
        grep -qx "$2" "$OUT/observed" || {
            echo "$1: expected parent $2, got $(cat "$OUT/observed")" >&2
            exit 1
        }
    }
    expect_parent first none
    expect_parent second first
    expect_parent reuse none
    expect_parent third second
    rm "$LAYERS_DIR/base.build-fingerprint"
    expect_parent unstamped none
    echo invalid > "$LAYERS_DIR/base.build-fingerprint"
    expect_parent invalid none
    ARCH=arm64
    expect_parent other-arch none
    expect_parent same-arch other-arch
    RUN_DIR=$OUT/b
    mkdir -p "$RUN_DIR/tmp"
    expect_parent reuse none
    expect_parent other-run none
    expect_parent next other-run
    mv "$RUN_DIR" "$OUT/completed"
    mkdir -p "$RUN_DIR/tmp"
    expect_parent recreated none
)
