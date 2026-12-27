#!/usr/bin/env bash
# test-default-kernel-gate.sh -- proves build/check-default-kernel.sh is a real
# MATRIX gate for the TWO-LINE policy: it must PASS on a fully consistent tree
# with boot evidence, and FAIL on every broken variant (foreign/retired boot
# kernel, wrong flavour default, drifted compatibility view, recovery pin not
# on the stable line, wrong installer record, PENDING in strict mode).
# Fixtures are synthetic trees; every version in them is READ FROM the real
# KERNEL-LINES contract through the accessor lib (no KVER is restated here).
# Self-contained, no network, no host state. Exit 0 = all cases behaved.
set -u
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
GATE="$ROOT/build/check-default-kernel.sh"
WORK_BASE="${TMPDIR:-$ROOT/.scratch}"
mkdir -p "$WORK_BASE"
WORK="$(mktemp -d "$WORK_BASE/test-default-kernel-gate.XXXXXX")"
trap 'rm -rf "$WORK"; rmdir "$WORK_BASE" 2>/dev/null; true' EXIT
export NCZ_NO_COLOR=1
PASS=0; FAILED=0

# Contract values, asked of the helper -- never hardcoded.
export NCZ_KERNEL_LINES_FILE="$ROOT/assets/kernel/KERNEL-LINES"
# shellcheck source=build/lib/kernel-lines.sh
. "$ROOT/build/lib/kernel-lines.sh"
STABLE_AMD64="$(ncz_kl_kver stable amd64)"
NEXT_AMD64="$(ncz_kl_kver next amd64)"
STABLE_ARM64="$(ncz_kl_kver stable arm64)"
NEXT_ARM64="$(ncz_kl_kver next arm64)"
PKG_STABLE_AMD64="$(ncz_kl_pkg stable amd64)"
PKG_NEXT_AMD64="$(ncz_kl_pkg next amd64)"
PREV_ARM64="$(sed -nE 's/^PREVIOUS_arm64=([^[:space:]#]+).*/\1/p' "$ROOT/assets/kernel/KERNEL-LIFECYCLE" | head -1)"
SHA_STABLE="$(printf 'a%.0s' $(seq 1 64))"
SHA_NEXT="$(printf 'b%.0s' $(seq 1 64))"

say() { printf '%s\n' "$*"; }
ok()  { PASS=$((PASS+1)); say "ok: $*"; }
bad() { FAILED=$((FAILED+1)); say "FAIL: $*"; }

# staged_manifest <file> <kver> <pkgversion> <arch> <sha> <empty-key>
# Artifact maps are keyed by the full versioned deb filename, matching what
# check-kernel-lifecycle.py / verify-kernel-default-policy.sh consume.
staged_manifest() {
    python3 - "$@" <<'PY'
import json,sys
path,kver,pkg,arch,sha,key=sys.argv[1:7]
d={"schema":2,"arch":arch,"kver":kver,"package_revision":pkg,
   "artifacts_status":"staged","staging_mode":"synthetic-fixture",
   "identity":{"kernel_release":kver,"vmlinuz_sha256":sha,
               "image_deb_package":f"linux-image-{kver}",
               "headers_deb_package":f"linux-headers-{kver}"},
   key:{f"linux-image-{kver}_{pkg}_{arch}.deb":{"sha256":sha},
        f"linux-headers-{kver}_{pkg}_{arch}.deb":{"sha256":sha}},
   "policy":"fixture: two-line matrix per assets/kernel/KERNEL-LINES"}
if arch=="amd64":
    d["required_source"]={"t2_cyclops_patch":
        "2010-vga-switcheroo-keep-boot-gpu-guard-on-non-t2-apple.patch"}
json.dump(d,open(path,"w"),indent=2)
PY
}

# pending_manifest <file> <kver> <pkgversion> <arch> <empty-key>
pending_manifest() {
    python3 - "$@" <<'PY'
import json,sys
path,kver,pkg,arch,key=sys.argv[1:6]
d={"schema":2,"arch":arch,"kver":kver,"package_revision":pkg,
   "artifacts_status":"pending","staging_mode":"versioned-pending",
   "identity":{"kernel_release":kver,
               "image_deb_package":f"linux-image-{kver}",
               "headers_deb_package":f"linux-headers-{kver}"},
   key:{},
   "policy":"fixture: two-line matrix per assets/kernel/KERNEL-LINES"}
json.dump(d,open(path,"w"),indent=2)
PY
}

# mkfixture <dir> <arch>: a fully consistent two-line tree for that arch.
mkfixture() {
    local d="$1" arch="$2" stable
    mkdir -p "$d/build/lib" "$d/assets/kernel/amd64-stable" "$d/assets/kernel/amd64-next" "$d/assets/kernel/installer" "$d/assets/kernel/recovery"
    cp "$GATE" "$d/build/check-default-kernel.sh"
    cp "$ROOT/build/lib/gate-boot-evidence.sh" "$d/build/lib/"
    cp "$ROOT/build/lib/kernel-lines.sh" "$d/build/lib/kernel-lines.sh"
    cp "$ROOT/build/verify-kernel-default-policy.sh" "$d/build/verify-kernel-default-policy.sh"
    cp "$ROOT/build/check-kernel-lifecycle.py" "$d/build/check-kernel-lifecycle.py"
    cp "$ROOT/assets/kernel/KERNEL-LINES" "$d/assets/kernel/KERNEL-LINES"
    cp "$ROOT/assets/kernel/KERNEL-POLICY" "$d/assets/kernel/KERNEL-POLICY"
    cp "$ROOT/assets/kernel/KERNEL-LIFECYCLE" "$d/assets/kernel/KERNEL-LIFECYCLE"
    cp "$ROOT/assets/kernel/default-kernel.json" "$d/assets/kernel/default-kernel.json"
    cp "$ROOT/assets/kernel/amd64-stable/KVER" "$d/assets/kernel/amd64-stable/KVER"
    cp "$ROOT/assets/kernel/amd64-stable/PKGVERSION" "$d/assets/kernel/amd64-stable/PKGVERSION"
    # The lifecycle gate checks BOTH amd64 lines: the next pointers must be
    # present and consistent with KERNEL-LINES, exactly like the stable side.
    printf '%s\n' "$NEXT_AMD64" > "$d/assets/kernel/amd64-next/KVER"
    printf '%s\n' "$PKG_NEXT_AMD64" > "$d/assets/kernel/amd64-next/PKGVERSION"
    cp "$ROOT/assets/kernel/mainline.release" "$d/assets/kernel/mainline.release"
    cp "$ROOT/assets/kernel-manifest.json" "$d/assets/kernel-manifest.json"
    if [ "$arch" = amd64 ]; then stable="$STABLE_AMD64"; else stable="$STABLE_ARM64"; fi
    staged_manifest "$d/assets/kernel/amd64-stable-manifest.json" "$STABLE_AMD64" "$PKG_STABLE_AMD64" amd64 "$SHA_STABLE" artifacts
    staged_manifest "$d/assets/kernel/amd64-next-manifest.json" "$NEXT_AMD64" "$PKG_NEXT_AMD64" amd64 "$SHA_NEXT" artifacts
    staged_manifest "$d/assets/kernel/sky1-manifest.json" "$NEXT_ARM64" PENDING arm64 "$SHA_NEXT" debs
    staged_manifest "$d/assets/kernel/sky1-stable-manifest.json" "$STABLE_ARM64" PENDING arm64 "$SHA_STABLE" debs
    printf '%s\n' "$stable" > "$d/assets/kernel/installer/KVER"
    printf '%s\n' "$stable" > "$d/assets/kernel/recovery/KVER"
    # The lifecycle checker requires every recorded artifact to exist on disk;
    # materialize placeholder payloads for the staged fixture manifests.
    python3 - "$d" <<'PY'
import json,os,sys
d=sys.argv[1]
for m in ('amd64-stable-manifest.json','amd64-next-manifest.json',
          'sky1-manifest.json','sky1-stable-manifest.json'):
    j=json.load(open(os.path.join(d,'assets/kernel',m)))
    for key in ('artifacts','debs'):
        for e in (j.get(key) or {}).values():
            f=e.get('file')
            if f:
                fp=os.path.join(d,f)
                os.makedirs(os.path.dirname(fp),exist_ok=True)
                open(fp,'wb').write(b'fixture-payload')
PY
    CURRENT_GATE="$d/build/check-default-kernel.sh"
}

# mkevidence <dir> <banner-kver> <installer-record>: boot logs for the gate.
# Record shapes mirror the real gate logs: kvm-install-gpt emits
# "installer kernel /linux is the pinned <label> build (<KVER>, ...): <sha>";
# the legacy arm64 form is "is the pinned <KVER> build (sha256 ...)".
mkevidence() {
    local d="$1" banner="$2" record="$3"
    mkdir -p "$d/kvm-gate"
    printf '[    0.000000] Linux version %s (builder@host) #1 SMP\n' "$banner" > "$d/kvm-gate/boot.log"
    case "$record" in
        sha) printf '    installer kernel /linux is the pinned stable build (%s): %s\n' "$STABLE_AMD64" "$SHA_STABLE" > "$d/kvm-gate/install.log" ;;
        kver) printf 'install: installer kernel /cdrom/casper/linux is the pinned %s build (sha256 verified)\n' "$STABLE_AMD64" > "$d/kvm-gate/install.log" ;;
        kver-arm64) printf 'install: installer kernel /cdrom/casper/linux is the pinned %s build (sha256 verified)\n' "$STABLE_ARM64" > "$d/kvm-gate/install.log" ;;
        wrong) printf '    installer kernel /linux is the pinned stable build (%s): %s\n' "$NEXT_AMD64" "$SHA_STABLE" > "$d/kvm-gate/install.log" ;;
        none) : > "$d/kvm-gate/install.log" ;;
    esac
}

# run_case <name> <expected-rc> <gate-args...>: runs the CURRENT fixture's copy
# of the gate (mkfixture sets CURRENT_GATE), so the gate validates the fixture
# tree, not the real repo.
CURRENT_GATE="$GATE"
run_case() {
    local name="$1" want="$2"; shift 2
    local out rc
    out="$(bash "$CURRENT_GATE" "$@" 2>&1)"; rc=$?
    if [ "$rc" = "$want" ]; then
        ok "$name (rc=$rc)"
    else
        bad "$name: expected rc=$want got $rc"; printf '%s\n' "$out" | tail -5
    fi
    LAST_OUT="$out"
}

# 1. GOOD desktop amd64: staged matrix + default boot + installer sha record.
d="$WORK/good-amd64"; mkfixture "$d" amd64
r="$WORK/run-good-amd64"; mkevidence "$r" "$NEXT_AMD64" sha
run_case "good desktop amd64 matrix passes" 0 --arch amd64 --run-dir "$r" --flavour desktop

# 2. GOOD server arm64: stable default boot + kver-form installer record.
d="$WORK/good-arm64"; mkfixture "$d" arm64
r="$WORK/run-good-arm64"; mkevidence "$r" "$STABLE_ARM64" kver-arm64
run_case "good server arm64 matrix passes" 0 --arch arm64 --run-dir "$r" --flavour server

# 2b. Booting only the extra entry cannot prove the default boot.
d="$WORK/extra-entry"; mkfixture "$d" amd64
r="$WORK/run-extra"; mkevidence "$r" "$STABLE_AMD64" sha
run_case "an alternate alone cannot prove the default" 1 --arch amd64 --run-dir "$r" --flavour desktop

# 3. FAIL: a foreign/retired kernel booted.
d="$WORK/foreign"; mkfixture "$d" amd64
r="$WORK/run-foreign"; mkevidence "$r" "7.2.12-t2-ncz" sha
run_case "foreign boot kernel caught" 1 --arch amd64 --run-dir "$r"

# 4. FAIL: compatibility view drift (wrong default recorded).
d="$WORK/view"; mkfixture "$d" amd64
python3 - "$d/assets/kernel/default-kernel.json" "$STABLE_AMD64" <<'PY'
import json,sys
p=sys.argv[1]; d=json.load(open(p)); d["amd64"]["kver"]=sys.argv[2]
json.dump(d,open(p,"w"))
PY
r="$WORK/run-view"; mkevidence "$r" "$NEXT_AMD64" sha
run_case "drifted default-kernel.json view caught" 1 --arch amd64 --run-dir "$r"

# 5. FAIL: wrong default for the flavour (server expects the stable manifest
#    identity, which has been tampered to the next line).
d="$WORK/wrong-flavour"; mkfixture "$d" amd64
python3 - "$d/assets/kernel/amd64-stable-manifest.json" "$NEXT_AMD64" <<'PY'
import json,sys
p=sys.argv[1]; d=json.load(open(p)); d["identity"]["kernel_release"]=sys.argv[2]
json.dump(d,open(p,"w"))
PY
run_case "wrong flavour default (stable manifest identity drifted) caught" 1 --arch amd64 --flavour server

# 6. FAIL: the stable line is retired in the lifecycle (retired kernel pinned).
d="$WORK/retired"; mkfixture "$d" amd64
sed -i "s/^RETIRED=\(.*\)/RETIRED=\1,$STABLE_AMD64/" "$d/assets/kernel/KERNEL-LIFECYCLE"
run_case "retired stable kernel pinned caught" 1 --arch amd64

# 7. FAIL: recovery pin is not the stable line.
d="$WORK/recovery"; mkfixture "$d" amd64
printf '%s\n' "$NEXT_AMD64" > "$d/assets/kernel/recovery/KVER"
run_case "recovery pin not on the stable line caught" 1 --arch amd64

# 8. PENDING: the default-line build is not staged. Strict fails closed;
#    non-strict passes with a clear WARN.
d="$WORK/pending"; mkfixture "$d" amd64
pending_manifest "$d/assets/kernel/amd64-next-manifest.json" "$NEXT_AMD64" PENDING amd64 artifacts
r="$WORK/run-pending"; mkevidence "$r" "$NEXT_AMD64" sha
run_case "PENDING default line fails closed in strict mode" 1 --arch amd64 --run-dir "$r" --strict
run_case "PENDING default line passes with WARN in non-strict mode" 0 --arch amd64 --run-dir "$r"
printf '%s\n' "$LAST_OUT" | grep -q 'WARN.*pending\|WARN.*no staged build' \
    && ok "non-strict PENDING emits a clear WARN" || bad "non-strict PENDING did not WARN"

# 9. FAIL: missing arch is a misuse error (exit 2).
run_case "missing --arch refused" 2

# 10. FAIL: arm64 release names a retired kernel.
d="$WORK/rel-retired"; mkfixture "$d" arm64
printf 'r101-7.2.12-sky1-ncz-20260101\n' > "$d/assets/kernel/mainline.release"
run_case "arm64 release naming a retired kernel caught" 1 --arch arm64

# 10b. Transitional arm64 release (PREVIOUS build) WARNs non-strict.
d="$WORK/rel-prev"; mkfixture "$d" arm64
printf 'r303-%s-20261109\n' "$PREV_ARM64" > "$d/assets/kernel/mainline.release"
run_case "arm64 PREVIOUS release passes with WARN non-strict" 0 --arch arm64

# 11. FAIL: default-line manifest identity drift.
d="$WORK/man-drift"; mkfixture "$d" amd64
python3 - "$d/assets/kernel/amd64-next-manifest.json" "$STABLE_AMD64" <<'PY'
import json,sys
p=sys.argv[1]; d=json.load(open(p)); d["identity"]["kernel_release"]=sys.argv[2]
json.dump(d,open(p,"w"))
PY
run_case "default-line manifest identity drift caught" 1 --arch amd64

# 12. FAIL: amd64 stable pointer drift.
d="$WORK/pin-drift"; mkfixture "$d" amd64
printf '%s\n' "$NEXT_AMD64" > "$d/assets/kernel/amd64-stable/KVER"
run_case "amd64 stable pointer drift caught" 1 --arch amd64

# 13. FAIL: installer record names the wrong (next-line) kernel.
d="$WORK/inst-wrong"; mkfixture "$d" amd64
r="$WORK/run-inst-wrong"; mkevidence "$r" "$NEXT_AMD64" wrong
run_case "installer record not on the stable line caught" 1 --arch amd64 --run-dir "$r"

# 14. FAIL: run-dir given but no boot evidence at all.
d="$WORK/no-evidence"; mkfixture "$d" amd64
r="$WORK/run-empty"; mkdir -p "$r/kvm-gate"
run_case "missing boot evidence caught" 1 --arch amd64 --run-dir "$r"

# 15. Evidence discovery: target-logs and kvm-gate-options layouts are read.
d="$WORK/discovery"; mkfixture "$d" amd64
r="$WORK/run-target"; mkdir -p "$r/kvm-gate/target-logs/server"
printf '[    0.000000] Linux version %s (builder@host) #1 SMP\n' "7.2.12-t2-ncz" > "$r/kvm-gate/target-logs/server/serial.log"
run_case "target-logs evidence is discovered (foreign kernel caught)" 1 --arch amd64 --run-dir "$r"
r="$WORK/run-options"; mkdir -p "$r/kvm-gate-options/server-standard"
printf '[    0.000000] Linux version %s (builder@host) #1 SMP\n' "$NEXT_AMD64" > "$r/kvm-gate-options/server-standard/serial.log"
printf 'install: installer kernel /cdrom/casper/vmlinuz is the pinned build (%s)\n' "$SHA_STABLE" > "$r/kvm-gate-options/server-standard/install.log"
run_case "options and installer evidence alone fail" 1 --arch amd64 --run-dir "$r"

say ""
say "RESULT: $PASS passed, $FAILED failed"
[ "$FAILED" = 0 ] || exit 1
exit 0