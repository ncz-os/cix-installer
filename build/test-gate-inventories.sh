#!/bin/bash
set -eu
cd "$(dirname "$0")/.."
eval "$(sed -n '/^chk_services()/,/^}/p' build/check-layers.sh)"
LOWERS=()
_has() { return 0; }
_listing() { echo "$units"; }
_rec() { echo "$3"; }
units=etc/systemd/system
[ "$(chk_services fixture base)" = FAIL ]
units=etc/systemd/system/multi-user.target.wants/ssh.service
[ "$(chk_services fixture base)" = PASS ]
python3 -B - <<'PY'
import runpy
from types import SimpleNamespace
m=runpy.run_path('build/forky-provenance.py')
m['audit_kernel_purity'](SimpleNamespace(seen_kernel=set(), ncz={}), "test", True)
assert m["FAILS"]
PY

# Keep the pipeline status even when the inventory marker is absent.
source <(sed -n '/^set -uo pipefail$/p; /^stage_provenance_gate() {/,/^}/p' build/build-image.sh)
RUN_DIR=$(mktemp -d)
trap 'rm -rf "$RUN_DIR"' EXIT
ROOT=$PWD ARCH=amd64 NCZ_VARIANT=desktop IMAGE_ARG=$RUN_DIR/image
touch "$IMAGE_ARG"
ncz_sudo_bash() {
    if [ "$marker" = yes ]; then echo "NCZ kernel inventory PASS $ARCH"; fi
    return "$scanner_rc"
}
for marker in yes no; do
    scanner_rc=17
    rc=0
    stage_provenance_gate log >/dev/null || rc=$?
    test "$rc" = 17
    test ! -e "$RUN_DIR/provenance.result"
done
# Preserve the primary failure if the scanner and inventory log both fail.
tee() { cat; return 19; }
for scanner_rc in 0 17; do
    rc=0
    stage_provenance_gate log >/dev/null || rc=$?
    if [ "$scanner_rc" = 0 ]; then test "$rc" = 19; else test "$rc" = 17; fi
    test ! -e "$RUN_DIR/provenance.result"
done
unset -f tee
scanner_rc=0
if stage_provenance_gate log; then exit 1; fi
marker=yes
stage_provenance_gate log
grep -qx result=PASS "$RUN_DIR/provenance.result"

# A successful stage must also write its log and result.
source <(sed -n '/^run_stage() {/,/^}/p' build/build-image.sh)
stage_index() { echo 1; }
stage_skip_state() { echo run; }
ncz_log() { :; }
ncz_err() { :; }
ncz_audit_stage_ownership() { :; }
LOGS=$RUN_DIR STAGE_TIMES=$RUN_DIR/times
tee() { cat; return 19; }
stage_stub() { echo done; return "$producer"; }
for producer in 0 17; do
    rc=0
    run_stage preflight stage_stub || rc=$?
    if [ "$producer" = 0 ]; then test "$rc" = 19; else test "$rc" = 17; fi
done
unset -f tee
mkdir "$RUN_DIR/provenance-block"
mv "$RUN_DIR/provenance.result" "$RUN_DIR/provenance-block/"
mkdir "$RUN_DIR/provenance.result"
if stage_provenance_gate log 2>/dev/null; then exit 1; fi

# Partial listings are neither authoritative nor cacheable.
_listing() { echo "$units"; return 6; }
test "$(chk_services fixture base)" = FAIL
source <(sed -n '/^_cache_key()/p; /^_cached() {/,/^}/p' build/check-layers.sh)
_CACHE=$RUN_DIR
if _cached listing fixture _listing >/dev/null; then exit 1; fi
_listing() { echo complete; }
test "$(_cached listing fixture _listing)" = complete
source <(sed -n '/^chk_dpkg_status() {/,/^}/p; /^chk_manifest() {/,/^}/p' build/check-layers.sh)
_has_stack() { :; }
_cat_stack() { printf 'Package: pkg\nVersion: 1\nStatus: install ok installed\n'; return 4; }
echo pkg > "$RUN_DIR/manifest"
test "$(chk_dpkg_status fixture base)" = FAIL
test "$(chk_manifest fixture base "$RUN_DIR/manifest")" = FAIL
source <(sed -n '/^chk_no_ubuntu() {/,/^}/p; /^chk_content_assertions() {/,/^}/p' build/check-layers.sh)
_cat_stack() {
    case "$2" in
        var/lib/dpkg/status) printf 'Package: pkg\nStatus: install ok installed\n' ;;
        etc/apt/sources.list) echo 'deb file:///repo forky main' ;;
        etc/modprobe.d/ncz-gpu.conf) printf 'blacklist mali\nblacklist panthor\n' ;;
        boot/efi/EFI/BOOT/refind.conf) echo 'default_selection Mali' ;;
        */install-extra.pkgs) echo ncz-apt-policy ;;
    esac
    [ "$2" != "$broken" ] || return 4
}
broken=
test "$(chk_no_ubuntu fixture base)" = PASS
test "$(chk_content_assertions fixture base)" = PASS
for broken in var/lib/dpkg/status etc/apt/sources.list; do
    test "$(chk_no_ubuntu fixture base)" = FAIL
done
for broken in var/lib/dpkg/status etc/modprobe.d/ncz-gpu.conf boot/efi/EFI/BOOT/refind.conf; do
    test "$(chk_content_assertions fixture base)" = FAIL
done
