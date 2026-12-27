#!/bin/bash
set -eu
cd "$(dirname "$0")/.."
python3 - <<'PY'
import runpy, tempfile, io
from pathlib import Path
from unittest.mock import patch
check = runpy.run_path("build/check-payload-published.py")["check"]
class Reply(io.BytesIO):
    status=200
    headers={"Content-Length":"4"}
with tempfile.TemporaryDirectory() as d:
    p=Path(d)
    (p/"base.squashfs").write_bytes(b"good")
    for body in [b"good",b"oops"]:
        with patch("urllib.request.urlopen",side_effect=lambda *a,**kw: Reply(body)):
            assert bool(check(p,"https://example.invalid")) == (body!=b"good")
    (p/"base.squashfs.sha256").write_bytes(b"good")
    with patch("urllib.request.urlopen",side_effect=lambda *a,**kw: Reply(b"oops")):
        assert any("sidecar differs" in s for s in check(p,"https://example.invalid"))
PY
grep -Fq 'ncz_gate_srv_rebase_manifest "$IMG" "" published' build/kvm-install-gate-gpt.sh
grep -q 'payload_available || abort' preseed/disk-fs-chooser.sh
test "$(grep -n '^payload_available ||' preseed/disk-fs-chooser.sh |cut -d: -f1)" -lt "$(grep -n 'echo advanced >' preseed/disk-fs-chooser.sh|cut -d: -f1)"
grep -Fq 'file=$IMG,if=none,id=release,format=raw,readonly=on' build/kvm-install-gate-gpt.sh

# A standalone profile gate must exercise the supplied directory's bytes
# through the published URLs, even when a different payload is already live.
w=$(mktemp -d)
trap 'rm -rf "$w"' EXIT
WORK=$w NCZ_GATE_PROFILE_PAYLOAD=$w GATE_PROFILE=server NCZ_GATE_SERVER=0 IMG=fixture ARCH=amd64
source build/kvm-gate-profile-lib.sh
PROFILE_LAYERS=$(ncz_gate_profile_layers "$GATE_PROFILE" "$ARCH" "$w")
for file in $PROFILE_LAYERS; do
    echo candidate > "$w/$file"
    digest=$(sha256sum "$w/$file")
    printf '%s\t%s\t10\thttps://example.invalid/%s\n' "$file" "${digest%% *}" "$file"
done > "$w/profile-server.tsv"
fail() { exit 1; }
ncz_gate_srv_rebase_manifest() { :; }
sed -n '/^    .*profile payload requires/,/^fi$/p' build/kvm-install-gate-gpt.sh | sed '$d' > "$w/check"
(source "$w/check")
echo different > "$w/base.squashfs"
if (source "$w/check"); then exit 1; fi
