#!/bin/bash
set -eu
cd "$(dirname "$0")/.."
python3 - <<'PY'
from pathlib import Path
import runpy,tempfile
v=runpy.run_path("build/verify-sky1-initrd.py")["verify"]
with tempfile.TemporaryDirectory() as tmp:
    p=Path(tmp)
    (p/"KVER").write_text("v")
    name="lib/modules/v/a.ko"
    f=p/"usr"/name
    f.parent.mkdir(parents=True)
    f.write_bytes(b"module")
    v(p,[dict(name=name,payload=b"module")])
    module = dict(name=name,payload=b"module")
    alias = dict(name="usr/lib/modules/v/./a.ko",payload=b"module")
    for bad in [[],[dict(name=name,payload=b"other")],[module,alias]]:
        try: v(p,bad)
        except ValueError: continue
        raise AssertionError()
PY

# Exercise the real staging and cleanup paths with a tiny package fixture.
w=$(mktemp -d)
trap 'rm -rf "$w"' EXIT
export ROOT=$w WORK=$w WORK_DIR=$w SCRIPT_DIR=$w/build TEST_IMG=fixture ESP_OFF=0
mkdir "$SCRIPT_DIR"
cat > "$SCRIPT_DIR/sky1-installer-package.sh" <<'PKG'
mkdir "$1/boot"
echo fixture > "$1/KVER"
echo linux > "$1/boot/vmlinuz-fixture"
exit "$package_rc"
PKG
sed -n '/^  SKY1_KERNEL_DIR=$(mktemp/,/^  bash .*sky1-installer-package/p' build/build-installer-image.sh > "$w/stage"
echo 'trap "touch $WORK/gate-cleanup" EXIT' > "$w/check"
sed -n '/^  ( # Sky1/p; /^ *sky=$(mktemp/,/^fi$/p' build/kvm-install-gate-gpt.sh | sed '$d' >> "$w/check"
for stage in stage check; do
    export package_rc=9
    rc=0
    bash -eu "$w/$stage" || rc=$?
    test "$rc" != 0
    if compgen -G "$w/sky1.*"; then exit 1; fi
done
test -f "$WORK/gate-cleanup"
export package_rc=0
bash -eu "$w/stage"
if compgen -G "$w/sky1.*"; then exit 1; fi
