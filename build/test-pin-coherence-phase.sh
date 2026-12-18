#!/usr/bin/env bash
# Exercise the pre-deb pin phase and the unchanged strict ledger phase.
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
mkdir -p "$ROOT/tmp"
T="$(mktemp -d "$ROOT/tmp/pin-phase.XXXXXX")"
trap 'rm -rf "$T"' EXIT
mkdir -p "$T/assets/kernel" "$T/packaging/ncz-boot-refresh" "$T/manifests" "$T/build/lib"
cp "$ROOT/assets/kernel/KERNEL-LINES" "$ROOT/assets/kernel/default-kernel.json" \
   "$ROOT/assets/kernel/mainline.release" "$ROOT/assets/kernel/stable.release" "$T/assets/kernel/"
cp "$ROOT/packaging/ncz-boot-refresh/KERNEL-LINES" "$T/packaging/ncz-boot-refresh/"
cp "$ROOT/build/lib/kernel-lines.sh" "$T/build/lib/"
S=20300101T000000Z
printf 'NCZ_BASE_MIRROR_SNAPSHOT="%s"\n' "$S" > "$T/release.conf"
printf 'amd64\tx\tx\t%s\narm64\tx\tx\t%s\n' "$S" "$S" > "$T/manifests/base.pin"
printf 'snapshot\t%s\n' "$S" > "$T/manifests/forky-snapshot.tsv"
printf 'snapshot\t%s\n' "$S" > "$T/manifests/determinism.pin"
printf '{"kernel_debs": []}\n' > "$T/assets/kernel-manifest.json"
PASS=0; FAIL=0
expect() {
    local want="$1" label="$2" rc=0 out
    shift 2
    out="$(bash "$ROOT/build/check-pin-coherence.sh" --root "$T" "$@" 2>&1)" || rc=$?
    if [ "$rc" = "$want" ]; then PASS=$((PASS+1)); printf 'PASS %s\n' "$label"
    else FAIL=$((FAIL+1)); printf 'FAIL %s (rc=%s expected=%s)\n%s\n' "$label" "$rc" "$want" "$out"; fi
}
expect 0 'pin phase accepts pins before debs exist' --arch arm64 --phase pin
expect 1 'default ledger phase rejects missing kernel debs' --arch arm64
expect 1 'explicit ledger phase rejects missing kernel debs' --arch arm64 --phase ledger
printf '\n# drift\n' >> "$T/packaging/ncz-boot-refresh/KERNEL-LINES"
expect 1 'pin phase rejects mismatched copies' --arch arm64 --phase pin
cp "$T/assets/kernel/KERNEL-LINES" "$T/packaging/ncz-boot-refresh/KERNEL-LINES"
cp "$T/assets/kernel/default-kernel.json" "$T/view.save"
python3 - "$T/assets/kernel/default-kernel.json" <<'PYTEST'
import json, sys
p = sys.argv[1]
d = json.load(open(p))
d["arm64"]["pkgversion"] = "wrong"
with open(p, "w") as f:
    json.dump(d, f)
PYTEST
expect 1 'pin phase rejects a stale default package view' --arch arm64 --phase pin
mv "$T/view.save" "$T/assets/kernel/default-kernel.json"
printf 'r1-wrong-20300101\n' > "$T/assets/kernel/mainline.release"
expect 1 'pin phase rejects a stale staged release' --arch arm64 --phase pin
cp "$ROOT/assets/kernel/mainline.release" "$T/assets/kernel/mainline.release"
printf 'r1\n' > "$T/assets/kernel/mainline.deb-revision"
expect 1 'pin phase rejects conflicting deb-revision' --arch arm64 --phase pin
rm "$T/assets/kernel/mainline.deb-revision"
# A populated two-line contract needs all four current records, even when a
# new line is wholly absent from both manifest and ledger.
python3 - "$T" <<'PYTEST'
import json, pathlib, sys
root = pathlib.Path(sys.argv[1])
entries = dict(line.split("=", 1) for line in (root / "assets/kernel/KERNEL-LINES").read_text().splitlines() if line and not line.startswith("#"))
debs, rows = [], []
for line in ("stable", "next"):
    kver, version = entries[f"KVER_{line}_arm64"], entries[f"PKG_{line}_arm64"]
    for kind in ("image", "headers"):
        name = f"linux-{kind}-{kver}"
        sha = "a" * 64
        debs.append({"file": f"{name}_{version}_arm64.deb", "sha256": sha})
        rows.append(f"{name}\t{version}\tarm64\t{sha}\tr\ts\tn\n")
boot_version = "1.9+" + entries["BOOT_REV_arm64"]
debs.append({"file": f"cixmini-boot_{boot_version}_arm64.deb", "sha256": "a" * 64})
rows.append(f"cixmini-boot\t{boot_version}\tarm64\t{'a' * 64}\tr\ts\tn\n")
(root / "assets/kernel-manifest.json").write_text(json.dumps({"kernel_debs": debs}))
(root / "manifests/ncz-packages.tsv").write_text("".join(rows))
(root / "all-debs.json").write_text(json.dumps(debs))
(root / "all-rows").write_text("".join(rows))
PYTEST
expect 0 'ledger phase accepts both complete current package pairs' --arch arm64 --phase ledger
python3 - "$T" <<'PYTEST'
import json, pathlib, sys
root = pathlib.Path(sys.argv[1])
entries = dict(line.split("=", 1) for line in (root / "assets/kernel/KERNEL-LINES").read_text().splitlines() if line and not line.startswith("#"))
kver = entries["KVER_next_arm64"]
debs = json.loads((root / "all-debs.json").read_text())
(root / "assets/kernel-manifest.json").write_text(json.dumps({"kernel_debs": [d for d in debs if kver not in d["file"]]}))
(root / "manifests/ncz-packages.tsv").write_text("".join(row for row in (root / "all-rows").read_text().splitlines(keepends=True) if kver not in row))
PYTEST
expect 1 'ledger phase rejects an entirely absent next pair' --arch arm64 --phase ledger
expect 0 'pin phase permits missing next pair before deb build' --arch arm64 --phase pin
python3 - "$T" <<'PYTEST'
import json, pathlib, sys
root = pathlib.Path(sys.argv[1])
entries = dict(line.split("=", 1) for line in (root / "assets/kernel/KERNEL-LINES").read_text().splitlines() if line and not line.startswith("#"))
rows = []
for line in ("stable", "next"):
    kver, version = entries[f"KVER_{line}_amd64"], entries[f"PKG_{line}_amd64"]
    artifacts = {}
    for kind in ("image", "headers"):
        name = f"linux-{kind}-{kver}"
        sha = "b" * 64
        artifacts[f"{name}_{version}_amd64.deb"] = {"sha256": sha}
        rows.append(f"{name}\t{version}\tamd64\t{sha}\tr\ts\tn\n")
    (root / f"assets/kernel/amd64-{line}-manifest.json").write_text(json.dumps({"kver": kver, "package_revision": version, "artifacts": artifacts}))
(root / "manifests/ncz-packages.tsv").write_text("".join(rows))
PYTEST
expect 0 'amd64 ledger phase accepts both current pairs' --arch amd64 --phase ledger
# A complete future plus-r pair must be looked up by its full version.
python3 - "$T" <<'PYTEST'
import json, pathlib, sys
root = pathlib.Path(sys.argv[1])
lines = root / "assets/kernel/KERNEL-LINES"
text = lines.read_text()
entries = dict(line.split("=", 1) for line in text.splitlines() if line and not line.startswith("#"))
kver, old = entries["KVER_next_amd64"], entries["PKG_next_amd64"]
new = kver + "+r1"
lines.write_text(text.replace("PKG_next_amd64=" + old, "PKG_next_amd64=" + new))
(root / "packaging/ncz-boot-refresh/KERNEL-LINES").write_text(lines.read_text())
view = root / "assets/kernel/default-kernel.json"
d = json.loads(view.read_text())
if entries["DEFAULT_LINE_desktop"] == "next":
    d["amd64"]["pkgversion"] = new
view.write_text(json.dumps(d))
manifest = root / "assets/kernel/amd64-next-manifest.json"
d = json.loads(manifest.read_text())
d["package_revision"] = new
d["artifacts"] = {key.replace("_" + old + "_", "_" + new + "_"): value for key, value in d["artifacts"].items()}
manifest.write_text(json.dumps(d))
ledger = root / "manifests/ncz-packages.tsv"
ledger.write_text(ledger.read_text().replace("\t" + old + "\tamd64\t", "\t" + new + "\tamd64\t"))
PYTEST
expect 0 'amd64 ledger phase accepts a plus-r package pair' --arch amd64 --phase ledger
python3 - "$T/manifests/ncz-packages.tsv" <<'PYTEST'
import pathlib, sys
p = pathlib.Path(sys.argv[1])
rows = p.read_text().splitlines(keepends=True)
p.write_text("".join(rows[1:]))
PYTEST
expect 1 'amd64 ledger phase rejects a missing row' --arch amd64 --phase ledger
expect 0 'amd64 pin phase permits missing ledger row' --arch amd64 --phase pin
printf 'snapshot\t20290101T000000Z\n' > "$T/manifests/forky-snapshot.tsv"
expect 1 'pin phase still rejects unrelated pin drift' --arch arm64 --phase pin
expect 2 'invalid phase is rejected' --phase unknown
printf 'pin phase tests: %s passed, %s failed\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
