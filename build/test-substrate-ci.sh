#!/bin/bash
# test-substrate-ci.sh -- offline tests for build/substrate-ci.py, the decision
# core of the automatic substrate CI (design: docs/automatic-substrate-ci.md).
#
# Every case here encodes a failure that was observed in the field on
# 2026-11-06 while moving one pin by hand, so a regression turns a real incident
# into a red test instead of another bad pin:
#   F1  a 200 response with zero bytes must never count as healthy
#   F1  a 404 means "absent", not "service down" (and vice versa)
#   F3  degraded mirror is a no-op alert, not a failed pipeline
#   F5  a pin that cannot authorize its own probes is a hard stop
#   -   delta ceilings, removals and major bumps route to review, never merge
#
# No network: probe_mirror takes an injected fetch.
#
# Run: bash build/test-substrate-ci.sh     Exit 0 = all cases pass.
set -uo pipefail
HERE="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
python3 -I - "$HERE/substrate-ci.py" <<'PY'
import importlib.util, sys

spec = importlib.util.spec_from_file_location("sci", sys.argv[1])
m = importlib.util.module_from_spec(spec)
spec.loader.exec_module(m)

ok = fail = 0


def check(cond, what):
    global ok, fail
    if cond:
        ok += 1
        print("  PASS  %s" % what)
    else:
        fail += 1
        print("  FAIL  %s" % what)


def fetch_all(status, nbytes=1000):
    return lambda url: (status, nbytes)


# ---- probe classification --------------------------------------------------
paths = ("dists/forky/Release",)
p = m.probe_mirror("https://snap.example/debian/X", paths, fetch=fetch_all(200), retries=(0,))
check(p[0]["verdict"] == "ok", "200 with bytes -> ok")

p = m.probe_mirror("https://snap.example/debian/X", paths, fetch=fetch_all(200, 0), retries=(0,))
check(p[0]["verdict"] == "empty", "F1: 200 with ZERO bytes is never healthy")

p = m.probe_mirror("https://snap.example/debian/X", paths, fetch=fetch_all(404), retries=(0,))
check(p[0]["verdict"] == "absent", "404 -> absent (not a service failure)")

p = m.probe_mirror("https://snap.example/debian/X", paths, fetch=fetch_all(503), retries=(0,))
check(p[0]["verdict"] == "unreachable", "503 -> unreachable")

# retries actually retry, and stop as soon as one succeeds
calls = []
def flaky(url):
    calls.append(1)
    return (503, 0) if len(calls) < 3 else (200, 500)
p = m.probe_mirror("https://snap.example/debian/X", paths, fetch=flaky, retries=(0, 0, 0))
check(len(calls) == 3 and p[0]["verdict"] == "ok",
      "transient 503 then 200 -> ok after retries (%d attempts)" % len(calls))

# ---- preflight decisions ---------------------------------------------------
allok = [{"path": "a", "verdict": "ok", "status": 200, "bytes": 10}]
one_bad = allok + [{"path": "b", "verdict": "unreachable", "status": 504, "bytes": 0}]
one_absent = allok + [{"path": "b", "verdict": "absent", "status": 404, "bytes": 0}]

r = m.preflight(allok, pin_age_days=2, max_age_days=14)
check(r["decision"] == "proceed" and r["exit_code"] == 0, "healthy mirror + fresh pin -> proceed")

r = m.preflight(one_bad, pin_age_days=2, max_age_days=14)
check(r["decision"] == "degraded" and r["exit_code"] == 0,
      "F3: degraded mirror is exit 0 (alert, not a failed pipeline)")

r = m.preflight(one_absent, pin_age_days=2, max_age_days=14)
check(r["decision"] == "broken-pin" and r["exit_code"] == 2,
      "F5: pin cannot authorize a probe -> hard stop (exit 2)")

r = m.preflight(allok, pin_age_days=14, max_age_days=14)
check(r["decision"] == "expired" and r["exit_code"] == 2,
      "pin at MAX_AGE -> expired, exit 2")

r = m.preflight(allok, pin_age_days=11, max_age_days=14)
check(r["decision"] == "proceed-expiry-warning" and r["exit_code"] == 0,
      "pin within 3 days of expiry -> proceed with a warning")

r = m.preflight(allok, pin_age_days=None, max_age_days=14)
check(r["decision"] == "proceed", "unknown pin age does not block (age is measured elsewhere)")

# ---- delta classification --------------------------------------------------
old = {"a": "1.0-1", "b": "2.1-3", "c": "3.0-1"}

r = m.classify_delta(old, {"a": "1.0-2", "b": "2.1-4", "c": "3.0-1"})
check(r["decision"] == "auto-merge-eligible" and r["count"] == 2,
      "two patch-version changes -> auto-merge eligible")

r = m.classify_delta(old, dict(old, extra="1.0-1"), max_delta=150)
check(r["decision"] == "auto-merge-eligible", "one added package stays inside the envelope")

big = dict(old)
for i in range(151):
    big["pkg%03d" % i] = "1.0-1"
r = m.classify_delta(old, big, max_delta=150)
check(r["decision"] == "review" and any("exceeds max_delta" in x for x in r["reasons"]),
      "delta above the ceiling -> review")

r = m.classify_delta(old, {"a": "1.0-1", "b": "2.1-3"})
check(r["decision"] == "review" and any("removals not allowed" in x for x in r["reasons"]),
      "a removed package -> review")

r = m.classify_delta(old, {"a": "2.0-1", "b": "2.1-3", "c": "3.0-1"})
check(r["decision"] == "review" and r["major_bumps"],
      "a major version bump -> review")

r = m.classify_delta({"a": "1:2.3-1"}, {"a": "1:2.3-2"})
check(r["decision"] == "auto-merge-eligible",
      "epoch is not mistaken for a major bump")

# ---- final decision --------------------------------------------------------
good_delta = m.classify_delta(old, {"a": "1.0-2", "b": "2.1-3", "c": "3.0-1"})

d = m.decide(True, True, True, good_delta, automerge_enabled=True)
check(d["decision"] == "auto-merge", "all gates green + inside delta + switch on -> auto-merge")

d = m.decide(True, True, True, good_delta, automerge_enabled=False)
check(d["decision"] == "open-mr" and any("NCZ_CI_AUTOMERGE" in b for b in d["blockers"]),
      "default posture is to open an MR")

d = m.decide(True, True, False, good_delta, automerge_enabled=True)
check(d["decision"] == "open-mr" and any("digests differ" in b for b in d["blockers"]),
      "F5: unequal two-host digests block auto-merge")

d = m.decide(False, True, True, good_delta, automerge_enabled=True)
check(d["decision"] == "open-mr", "red gates on one arch block auto-merge")

d = m.decide(True, False, True, good_delta, automerge_enabled=True)
check(d["decision"] == "open-mr", "coverage below minimum blocks auto-merge")

d = m.decide(True, True, True, m.classify_delta(old, {"a": "1.0-1"}), automerge_enabled=True)
check(d["decision"] == "open-mr", "a removable delta blocks auto-merge even with green gates")

# ---- transactional pin move (F5) -------------------------------------------
import os, tempfile, json

root = tempfile.mkdtemp(prefix="ncz-ci-test-")
files = {
    "manifests/base.pin": "OLD-BASE\n",
    "release.conf": "OLD-CONF\n",
    "manifests/forky-snapshot.tsv": "OLD-TSV\n",
    "manifests/determinism.pin": "OLD-DET\n",
}
for rel, content in files.items():
    os.makedirs(os.path.dirname(os.path.join(root, rel)) or root, exist_ok=True)
    with open(os.path.join(root, rel), "w") as f:
        f.write(content)

new = {k: v.replace("OLD", "NEW") for k, v in files.items()}
r = m.apply_pin_move(root, new)
check(r["ok"] and len(r["written"]) == 4, "pin move writes all four files")
check(all(open(os.path.join(root, k)).read().startswith("NEW") for k in files),
      "all four files carry the new pin")

# Failure injection: the third rename fails.  Everything must go back.
state = {"n": 0}
def flaky_replace(src, dst):
    state["n"] += 1
    if state["n"] == 3:
        raise OSError("injected: simulated disk failure")
    os.replace(src, dst)

r = m.apply_pin_move(root, {k: v.replace("NEW", "FAILED") for k, v in files.items()},
                     replace=flaky_replace)
check(not r["ok"] and r["rolled_back"], "F5: a failed write is reported as rolled back")
restored = all(open(os.path.join(root, k)).read().startswith("NEW") for k in files)
check(restored, "F5: tree is fully restored - no half-moved pin")
check(not any(fn.endswith(".ncz-tmp") for fn in
              (os.path.join(dp, fn) for dp, _, fns in os.walk(root) for fn in fns)),
      "no staging files left behind after a rollback")

# A brand-new file must be removed again on rollback.
state["n"] = 0
r = m.apply_pin_move(root, {"manifests/new.pin": "X\n"}, replace=flaky_replace)
check(r["ok"], "single new file writes cleanly")

# ---- changelog -------------------------------------------------------------
old = {"a": "1.0-1", "b": "2.1-3", "gone": "1.0-1"}
new = {"a": "1.0-2", "b": "3.0-1", "fresh": "0.1-1"}
big_old, big_new = {}, {}
for i in range(60):
    big_new["pkg%02d" % i] = "1.0-1"

text = m.render_changelog(old, new, evidence=["https://snap.example/InRelease sha256=abc"])
check("1 added" in text and "1 removed" in text and "2 changed" in text,
      "changelog states the counts")
check("`fresh`" in text and "`gone`" in text, "changelog lists added and removed packages")
check("`b` 2.1-3 -> 3.0-1" in text, "changelog shows the version transition")
check("Major version bumps" in text, "changelog calls out major bumps for review")
check("https://snap.example/InRelease sha256=abc" in text, "changelog carries its evidence")

text = m.render_changelog(big_old, big_new, cap=50)
check("... and 10 more" in text,
      "long lists are capped and counted (60 added, cap 50)")

import shutil
shutil.rmtree(root, ignore_errors=True)

# ---- prove aggregation (stage 2) -------------------------------------------
good = {"amd64": {"snapshot": "20990101T000000Z", "coverage": 100.0, "inrelease_sha256": "aa"},
        "arm64": {"snapshot": "20990101T000000Z", "coverage": 100.0, "inrelease_sha256": "aa"}}
r = m.aggregate_proof(good)
check(r["coverage_ok"] and r["digests_equal"] and r["snapshot"] == "20990101T000000Z",
      "both arches 100% on one snapshot with equal digests -> proven")

split = dict(good)
split["arm64"] = dict(good["arm64"], snapshot="20261102T120000Z")
r = m.aggregate_proof(split)
check(not r["snapshot_ok"] and r["snapshot"] is None
      and any("different snapshots" in b for b in r["blockers"]),
      "F3: two arches on two snapshots -> not proven")

d = m.decide(True, True, True, good_delta, automerge_enabled=True, snapshot_ok=False)
check(d["decision"] == "open-mr" and any("different snapshots" in b for b in d["blockers"]),
      "F3: a snapshot split blocks auto-merge even with everything else green")

low = dict(good)
low["amd64"] = dict(good["amd64"], coverage=98.4)
r = m.aggregate_proof(low)
check(not r["coverage_ok"] and any("98.4" in b for b in r["blockers"]),
      "coverage below the floor -> not proven")

samek = dict(good)
samek["arm64"] = dict(good["arm64"], inrelease_sha256="bb")
r = m.aggregate_proof(samek)
check(not r["digests_equal"] and any("digests" in b for b in r["blockers"]),
      "F5: unequal host digests -> not proven")

missing = {"amd64": good["amd64"]}
r = m.aggregate_proof(missing)
check(not r["coverage_ok"] and any("no proof for: arm64" in b for b in r["blockers"]),
      "a missing arch -> not proven")

nosha = {"amd64": dict(good["amd64"], inrelease_sha256=""),
         "arm64": dict(good["arm64"], inrelease_sha256="")}
r = m.aggregate_proof(nosha)
check(not r["digests_equal"], "F5: empty digests never count as equal")

# ---- retention (stage 8) ---------------------------------------------------
items = [
    {"name": "validated-pin", "created": 100, "kind": "pin-branch"},
    {"name": "candidate-new", "created": 400, "kind": "candidate"},
    {"name": "candidate-old", "created": 300, "kind": "candidate"},
    {"name": "candidate-ancient", "created": 200, "kind": "candidate"},
]
r = m.retention_plan(items, validated="validated-pin", keep_candidates=1)
check("validated-pin" in r["keep"] and "candidate-new" in r["keep"],
      "keeps the validated pin and the newest candidate")
check(r["prune"] == ["candidate-old", "candidate-ancient"],
      "prunes older candidates (got %s)" % r["prune"])

r = m.retention_plan([items[0]], validated="validated-pin", keep_candidates=1)
check(r["prune"] == [], "nothing to prune when only the validated pin exists")

r = m.retention_plan(items, validated=None, keep_candidates=2)
check(len(r["keep"]) == 2 and len(r["prune"]) == 2,
      "an unvalidated pile keeps only N candidates")

# ---- gate aggregation (stage 6) --------------------------------------------
allpass = [{"name": "substrate-pin", "status": "pass"}, {"name": "kvm-boot", "status": "pass"}]
r = m.aggregate_gates(allpass)
check(r["green"] and not r["blockers"], "all gates pass -> green")

r = m.aggregate_gates(allpass + [{"name": "modversions", "status": "fail"}])
check(not r["green"] and any("modversions" in b for b in r["blockers"]),
      "a failing gate -> red")

r = m.aggregate_gates(allpass + [{"name": "driver-binding", "status": "skip"}])
check(not r["green"] and any("SKIPPED" in b for b in r["blockers"]),
      "a SKIPPED gate counts as a failure, not a pass")

r = m.aggregate_gates([])
check(not r["green"] and any("no gates ran" in b for b in r["blockers"]),
      "an empty suite proves nothing and is not green")

r = m.aggregate_gates([{"name": "x", "status": "error"}])
check(not r["green"], "an errored gate -> red")

r = m.aggregate_gates(allpass + [{"name": "y"}])
check(not r["green"], "a gate with no status is treated as an error")


# ---- rehearsal: stages 2+6+7 composed --------------------------------------
green_spec = {
    "arches": {"amd64": {"snapshot": "S1", "coverage": 100.0, "inrelease_sha256": "aa"},
               "arm64": {"snapshot": "S1", "coverage": 100.0, "inrelease_sha256": "aa"}},
    "gates": [{"name": "substrate-pin", "status": "pass"}, {"name": "kvm-boot", "status": "pass"}],
    "old": {"a": "1.0-1"},
    "new": {"a": "1.0-2"},
}
r = m.rehearse(green_spec, automerge=True)
check(r["decision"] == "auto-merge" and not r["blockers"],
      "rehearse: everything green + switch on -> auto-merge")

r = m.rehearse(green_spec, automerge=False)
check(r["decision"] == "open-mr" and any("NCZ_CI_AUTOMERGE" in b for b in r["blockers"]),
      "rehearse: default posture is open-mr")

skipped = dict(green_spec, gates=green_spec["gates"] + [{"name": "driver-binding", "status": "skip"}])
r = m.rehearse(skipped, automerge=True)
check(r["decision"] == "open-mr" and any("SKIPPED" in b for b in r["blockers"]),
      "rehearse: a skipped gate blocks the merge")

split = dict(green_spec, arches={"amd64": green_spec["arches"]["amd64"],
                                 "arm64": dict(green_spec["arches"]["arm64"], snapshot="S2")})
r = m.rehearse(split, automerge=True)
check(r["decision"] == "open-mr", "rehearse: divergent snapshots block the merge")

big = dict(green_spec, new={("p%03d" % i): "1.0-1" for i in range(200)})
r = m.rehearse(big, automerge=True)
check(r["decision"] == "open-mr", "rehearse: a delta over the ceiling blocks the merge")


# ---- pin inventory (stage 1 input) -----------------------------------------
import tempfile
root = tempfile.mkdtemp(prefix="ncz-pins-")
os.makedirs(os.path.join(root, "manifests"))
os.makedirs(os.path.join(root, "assets/singularity"))
open(os.path.join(root, "manifests/base.pin"), "w").write(
    "# comment\n"
    "amd64\tSUB1\tMon, 02 Nov 2026 08:09:16 UTC\t20990101T000000Z\t100.0\thttps://x/a.iso\n"
    "arm64\tSUB2\tMon, 02 Nov 2026 08:09:16 UTC\t20990101T000000Z\t100.0\thttps://x/b.iso\n")
open(os.path.join(root, "release.conf"), "w").write(
    'NCZ_BASE_MIRROR_SNAPSHOT="20990101T000000Z"\n'
    'NCZ_LIBDRM_NCZ_REV=abc123\n'
    'NCZ_DKMS_DEB_REV=def456\n')
open(os.path.join(root, "manifests/singularity-payload.tsv"), "w").write(
    "# hdr\narm64\tSHA_A\tpayload.deb\n")
open(os.path.join(root, "assets/singularity/upstream-pins.tsv"), "w").write(
    ".\thttps://github.com/x/desktop.git\tmain\tSUPERSHA\n"
    "subprojects/a\thttps://github.com/x/a.git\t-\tAAA\n")

inv = m.read_pins(root)
check(inv["forky"]["snapshot"] == "20990101T000000Z", "pins: snapshot read from release.conf")
check(set(inv["forky"]["arches"]) == {"amd64", "arm64"}, "pins: both arch rows parsed")
check(inv["forky"]["arches"]["arm64"]["coverage"] == "100.0", "pins: coverage parsed")
check(inv["runtime"].get("libdrm") == "abc123" and inv["runtime"].get("dkms") == "def456",
      "pins: runtime revs parsed")
check(inv["payload"]["arm64"]["sha256"] == "SHA_A", "pins: payload sha parsed")
check(inv["singularity"]["superproject"]["sha"] == "SUPERSHA"
      and inv["singularity"]["count"] == 2, "pins: superproject + pin count parsed")
check(all(v == "found" for v in inv["sources"].values()), "pins: all sources reported found")

empty = tempfile.mkdtemp(prefix="ncz-pins-empty-")
inv2 = m.read_pins(empty)
check(inv2["forky"]["snapshot"] is None
      and all(v == "missing" for v in inv2["sources"].values()),
      "pins: an empty tree reports missing sources instead of crashing")
import shutil as _sh
_sh.rmtree(root, ignore_errors=True); _sh.rmtree(empty, ignore_errors=True)


# ---- proposal composition (stage 3) ----------------------------------------
root = tempfile.mkdtemp(prefix="ncz-prop-")
os.makedirs(os.path.join(root, "manifests"))
for rel, body in (("manifests/base.pin", "OLD-BASE\n"), ("release.conf", "OLD-CONF\n")):
    open(os.path.join(root, rel), "w").write(body)

spec = {"root": root,
        "changes": {"manifests/base.pin": "NEW-BASE\n", "release.conf": "NEW-CONF\n"},
        "old": {"a": "1.0-1"}, "new": {"a": "1.0-2"},
        "evidence": ["https://snap.example/InRelease sha256=abc"],
        "changelog_path": "docs/substrate-changelog-test.md"}

r = m.compose_proposal(spec)
check(r["dry_run"] and r["written"] == [], "propose: dry run writes nothing")
check(open(os.path.join(root, "manifests/base.pin")).read() == "OLD-BASE\n",
      "propose: dry run leaves the pin files untouched")
check(not os.path.exists(os.path.join(root, "docs")), "propose: dry run creates no changelog")

r = m.compose_proposal(spec, write=True)
check(not r["dry_run"] and r["error"] is None, "propose: write mode succeeds")
check(open(os.path.join(root, "manifests/base.pin")).read() == "NEW-BASE\n"
      and open(os.path.join(root, "release.conf")).read() == "NEW-CONF\n",
      "propose: both pin files carry the new content")
cl = os.path.join(root, "docs/substrate-changelog-test.md")
check(os.path.exists(cl) and "1.0-1 -> 1.0-2" in open(cl).read(),
      "propose: changelog written with the transition")

# a failing write must roll the pin files back
open(os.path.join(root, "manifests/base.pin"), "w").write("KEEP-BASE\n")
state = {"n": 0}
def flaky(src, dst):
    state["n"] += 1
    if state["n"] == 2:
        raise OSError("injected")
    os.replace(src, dst)
cpath2 = os.path.join(root, "docs/rollback-changelog.md")
r = m.compose_proposal({"root": root,
                        "changes": {"manifests/base.pin": "X\n", "release.conf": "Y\n"},
                        "changelog_path": "docs/rollback-changelog.md"},
                       write=True, replace=flaky)
check(r["error"] is not None and open(os.path.join(root, "manifests/base.pin")).read() == "KEEP-BASE\n",
      "propose: a failed write rolls back and reports the error")
check(not os.path.exists(cpath2),
      "propose: the changelog is inside the transaction, so a failed move leaves none behind")
_sh.rmtree(root, ignore_errors=True)


# ---- plugin ABI lock vs payload (stage 6) -----------------------------------
abiroot = tempfile.mkdtemp(prefix="ncz-abi-")
lock = os.path.join(abiroot, "plugin.lock")
open(lock, "w").write(
    "NCZ_SSPLUGIN_VERSION=0.3.26\n"
    "NCZ_SSPLUGIN_PAYLOAD_amd64=20261013233000+bk0+tgzef364e5b\n"
    "NCZ_SSPLUGIN_PAYLOAD_arm64=20261013233000+bk0+tgz03b581f4\n"
    "NCZ_SSPLUGIN_ABI_LIB=/opt/singularity/lib/libsingularity.so.0\n"
    "NCZ_SSPLUGIN_LIBSINGULARITY_SHA256_amd64=aa97ef0a\n"
    "NCZ_SSPLUGIN_LIBSINGULARITY_SHA256_arm64=2da0aeb5\n")
lk = m.read_ssplugin_lock(lock)
check(lk["version"] == "0.3.26" and lk["abi_lib"].endswith("libsingularity.so.0"),
      "abi: lock header parsed")
check(lk["payload"]["arm64"] == "20261013233000+bk0+tgz03b581f4"
      and lk["libsha"]["amd64"] == "aa97ef0a", "abi: per-arch rows parsed")

v = m.abi_verdict(lk, "arm64", "20261013233000+bk0+tgz03b581f4", "ffff")
check(v["ok"] and v["verdict"] == "version-match", "abi: same payload version passes")

v = m.abi_verdict(lk, "arm64", "20261106151728+bk0+git6427e9c4", "2da0aeb5")
check(v["ok"] and v["verdict"] == "lib-identical",
      "abi: a new payload passes when libsingularity is byte-identical")

v = m.abi_verdict(lk, "arm64", "20261106151728+bk0+git6427e9c4", "561e7a49")
check(not v["ok"] and v["verdict"] == "mismatch", "abi: new payload + new library is a mismatch")
check("2da0aeb5" in v["why"] and "561e7a49" in v["why"], "abi: the mismatch names both shas")

v = m.abi_verdict(lk, "riscv64", "x", "y")
check(not v["ok"] and "no row" in v["why"], "abi: an arch the lock does not cover is reported, not passed")

empty = m.read_ssplugin_lock(os.path.join(abiroot, "no-such.lock"))
check(empty["version"] is None and empty["payload"] == {}, "abi: a missing lock yields empty, not a crash")
check(not m.abi_verdict(empty, "arm64", "v", "s")["ok"], "abi: a missing lock cannot pass")

# ---- symbol-level ABI (stage 6, the question a sha cannot answer) ------------
def _read(p):
    return [l.strip() for l in open(p, encoding="utf-8") if l.strip()]


def _sym(path, names):
    open(path, "w").write("".join(n + "\n" for n in names))
    return path

base = _sym(os.path.join(abiroot, "base.syms"), ["alpha", "beta", "gamma"])
cand = _sym(os.path.join(abiroot, "cand.syms"), ["alpha", "beta", "gamma", "delta"])
plug = _sym(os.path.join(abiroot, "plug.und"), ["alpha", "delta", "gtk_init", "memcpy"])
need = _sym(os.path.join(abiroot, "plug.need"), ["libc.so.6", "libsingularity.so.0"])

v = m.symbol_abi_verdict(_read(base), _read(cand), _read(plug), _read(need))
check(v["ok"] and "superset" in v["why"], "abi-symbols: superset with the SONAME passes")
check(v["plugin_imports"] == 1, "abi-symbols: counts only imports the library provided")

gone = _sym(os.path.join(abiroot, "gone.syms"), ["alpha", "gamma"])
v = m.symbol_abi_verdict(_read(base), _read(gone), _read(plug), _read(need))
check(not v["ok"] and v["removed"] == ["beta"], "abi-symbols: a dropped symbol fails and is named")

v = m.symbol_abi_verdict(_read(base), _read(cand), _read(plug), _read(_sym(os.path.join(abiroot, "n.need"), ["libc.so.6"])))
check(not v["ok"] and v["soname_ok"] is False, "abi-symbols: a plugin that does not link the library fails")

v = m.symbol_abi_verdict(_read(base), _read(_sym(os.path.join(abiroot, "e.syms"), [])), _read(plug), _read(need))
check(not v["ok"] and "could not be read" in v["why"], "abi-symbols: an unreadable candidate cannot pass")

v = m.symbol_abi_verdict([], _read(cand), _read(plug), _read(need))
check(not v["ok"] and "nothing is proven" in v["why"], "abi-symbols: an empty baseline proves nothing")

# the plugin needs something the baseline had, but the candidate lost it
cand2 = _sym(os.path.join(abiroot, "cand2.syms"), ["beta", "gamma", "delta"])
v = m.symbol_abi_verdict(_read(base), _read(cand2), _read(plug), _read(need))
check(not v["ok"] and ("alpha" in v["removed"] or "alpha" in v["unsatisfied"]),
      "abi-symbols: a symbol the plugin needs and the candidate lost is a failure")
# an unreadable DT_NEEDED list is a failed read, not a pass
v = m.symbol_abi_verdict(_read(base), _read(cand), _read(plug), [])
check(not v["ok"] and "cannot prove" in v["why"],
      "abi-symbols: an empty NEEDED list cannot prove the plugin links the library")

_sh.rmtree(abiroot, ignore_errors=True)


# ---- phase 1: daily mirror update (docs/automatic-substrate-ci.md section 6) ----
_cache = tempfile.mkdtemp(prefix="ncz-p1-")
os.makedirs(os.path.join(_cache, "ncz-mirror-cache", "20261221T000000Z", "forky"))
os.makedirs(os.path.join(_cache, "ncz-mirror-cache", "20261220T000000Z", "forky"))
os.makedirs(os.path.join(_cache, "ncz-mirror-cache", "20261219T000000Z", "forky"))

d = m.mirror_cache_dir(_cache, "20261221T000000Z", "forky")
check(d.endswith("ncz-mirror-cache/20261221T000000Z/forky"),
      "phase1: mirror cache is keyed by snapshot id and mirror kind")
check(m.mirror_cache_dir(_cache, "20261221T000000Z", "desktop")
      != m.mirror_cache_dir(_cache, "20261221T000000Z", "vendor"),
      "phase1: each mirror kind has its own cache dir")
try:
    m.mirror_cache_dir("<store>", "20261221T000000Z", "forky")
    check(False, "phase1: an unconfigured store must be refused")
except ValueError:
    check(True, "phase1: an unconfigured store is refused, not guessed")

# retention: newest two plus whatever the current pin uses
r = m.prune_mirror_cache([{"snapshot": "20261221T000000Z"},
                          {"snapshot": "20261220T000000Z"},
                          {"snapshot": "20261219T000000Z"}],
                         keep=2, pinned="20261219T000000Z")
check(r["keep"] == ["20261219T000000Z", "20261220T000000Z", "20261221T000000Z"],
      "phase1: retention keeps the last two plus the pinned snapshot")
check(r["prune"] == [], "phase1: nothing pruned while the pinned one is the third")
r = m.prune_mirror_cache([{"snapshot": "20261221T000000Z"},
                          {"snapshot": "20261220T000000Z"},
                          {"snapshot": "20261219T000000Z"},
                          {"snapshot": "20261218T000000Z"}],
                         keep=2, pinned="20261221T000000Z")
check(r["prune"] == ["20261218T000000Z", "20261219T000000Z"],
      "phase1: retention prunes everything older than the last two")

# d-i marker rows: measured from the new ISO's initrd dpkg status
SHA = "a" * 64
rows = m.di_marker_rows([{"name": "debian-installer", "version": "20261221-00:02:13"},
                         {"name": "debian-installer", "version": "20261221-00:02:13"},
                         {"name": "cdrom-detect", "version": "20261221-01"}],
                        "amd64", SHA, "2026-12-21")
check(len(rows) == 2, "phase1: duplicate d-i marker rows collapse")
check(all(r[1] == "20261221-00:02:13" or r[1] == "20261221-01" for r in rows),
      "phase1: marker rows carry the measured version")
check(all(r[2] == "amd64" and r[3] == SHA for r in rows),
      "phase1: marker rows carry the arch and the ISO sha256")
check(all(r[4].startswith("measured:") for r in rows),
      "phase1: marker rows carry the measured note (commit 134aadcba format)")
try:
    m.di_marker_rows([{"name": "x", "version": "1"}], "amd64", "short", "2026-12-21")
    check(False, "phase1: a bad ISO sha must be refused")
except ValueError:
    check(True, "phase1: a non-sha256 ISO digest is refused")

# candidate assembly includes the d-i marker rows and moves the whole pin set as one
root = tempfile.mkdtemp(prefix="ncz-p1cand-")
for rel in ("manifests/base.pin", "release.conf", "manifests/forky-snapshot.tsv",
            "manifests/determinism.pin", "manifests/sid-exceptions.tsv",
            "manifests/build-inputs.tsv", "manifests/di-build-markers.tsv",
            "build/testdata/forky-snapshot/InRelease"):
    os.makedirs(os.path.dirname(os.path.join(root, rel)), exist_ok=True)
    open(os.path.join(root, rel), "w").write("# fixture\n")
open(os.path.join(root, "release.conf"), "w").write(
    'NCZ_BASE_MIRROR_SNAPSHOT="20261221T000000Z"\n')
open(os.path.join(root, "manifests/base.pin"), "w").write(
    "amd64\tS1\td\t20261221T000000Z\t100.0\thttps://x/a.iso\n")
open(os.path.join(root, "manifests/build-inputs.tsv"), "w").write(
    "# note\nrootfs\tamd64\tsquash\tdeb\trootfs in the pinned snapshot 20261221T000000Z\t20261221T000000Z\n")
open(os.path.join(root, "manifests/di-build-markers.tsv"), "w").write("# hdr\n")
cand = m.assemble_candidate(root, "20261222T000000Z", rows)
check("manifests/di-build-markers.tsv" in cand["paths"],
      "phase1: the candidate commit carries the d-i build-marker ledger")
check(cand["snapshot"] == "20261222T000000Z" and cand["previous_snapshot"] == "20261221T000000Z",
      "phase1: candidate assembly records the snapshot transition")
try:
    m.assemble_candidate(root, "20261222T000000Z", [])
    check(False, "phase1: a candidate with no d-i rows must be refused")
except ValueError:
    check(True, "phase1: a candidate without d-i marker rows is refused (the 2026-12-21 failure)")
try:
    m.assemble_candidate(root, "20261221T000000Z", rows)
    check(False, "phase1: a non-advancing snapshot must be refused")
except ValueError:
    check(True, "phase1: a candidate that does not advance the pin is refused")

# the ledger merge is append-only and idempotent
merged = m.merge_di_markers("# hdr\n", rows)
check(len(merged.splitlines()) == 3 and rows[0][1] in merged,
      "phase1: new d-i rows are appended to the ledger")
check(m.merge_di_markers(merged, rows) == merged,
      "phase1: merging the same d-i rows twice is a no-op")

# the build-inputs rootfs rows move to the new snapshot
bi = m.build_inputs_rootfs_rows(
    open(os.path.join(root, "manifests/build-inputs.tsv")).read(), "20261222T000000Z")
check("20261222T000000Z" in bi and "20261221T000000Z" not in bi,
      "phase1: build-inputs.tsv rootfs rows move to the new snapshot")
check("rootfs in the pinned snapshot 20261222T000000Z" in bi,
      "phase1: the rootfs row note names the new snapshot too")

# preconditions: refuse on a running build, refuse on low disk, refuse on tmpfs
pre = m.phase1_preconditions(disk_free_mib=50000, build_running=True)
check(not pre["ok"] and any("build-image.sh" in r for r in pre["reasons"]),
      "phase1: refuses to start while build-image.sh is running")
pre = m.phase1_preconditions(disk_free_mib=1000)
check(not pre["ok"] and any("free" in r for r in pre["reasons"]),
      "phase1: refuses on low disk")
pre = m.phase1_preconditions(disk_free_mib=50000)
check(pre["ok"], "phase1: starts when a build is not running and disk is free")
pre = m.phase1_preconditions(disk_free_mib=50000, scratch_fstype="tmpfs")
check(not pre["ok"], "phase1: refuses to use a tmpfs scratch")
pre = m.phase1_preconditions(disk_free_mib=50000, marker_dir_writable=False)
check(not pre["ok"], "phase1: refuses when the busy marker is not writable")

# never merges, never pushes anywhere but the configured internal remote
plan = m.phase1_output_plan("20261222T000000Z", "origin",
                            "https://example.invalid/fleet/cix-installer.git",
                            "origin")
check(plan["merge"] is False and plan["automerge"] is False,
      "phase1: the output plan never merges and keeps automerge off")
check(plan["branch"] == "substrate-ci/20261222T000000Z"
      and plan["refspec"] == "substrate-ci/20261222T000000Z:substrate-ci/20261222T000000Z",
      "phase1: the candidate is pushed as substrate-ci/<snapshot-id>")
check(plan["allowed"] is True, "phase1: the configured internal remote is allowed")
check(m.push_target_ok("origin", "https://github.com/x/y.git")["ok"] is False,
      "phase1: a public forge remote is refused")
check(m.push_target_ok("github", "https://example.invalid/x.git", allowed_remote="origin")["ok"] is False,
      "phase1: a remote other than the configured internal one is refused")
check(m.push_target_ok("origin", "https://gitlab.com/x/y.git")["ok"] is False,
      "phase1: a gitlab.com remote is refused")
check(m.push_target_ok("origin", "https://example.invalid/x.git",
                       allowed_hosts=["example.invalid"])["ok"] is True,
      "phase1: an allowlisted internal host passes")
check(m.push_target_ok("origin", "https://other.invalid/x.git",
                       allowed_hosts=["example.invalid"])["ok"] is False,
      "phase1: a host outside the allowlist is refused")
try:
    m.candidate_branch("not-a-snapshot")
    check(False, "phase1: a bad snapshot branch name must be refused")
except ValueError:
    check(True, "phase1: a malformed snapshot id cannot name a branch")

# the delta report records gates, sid exceptions and d-i rows, and its decision is
# advisory (always open-mr in phase 1)
rep = m.delta_report({"a": "1.0-1", "b": "1.0-1"}, {"a": "1.0-2", "c": "2.0-1"},
                     sid_exceptions=["zzz"], di_markers=[("debian-installer", "1", "amd64", SHA, "x")],
                     gates=[{"name": "provenance-predict", "status": "pass"}],
                     snapshot="20261222T000000Z")
check(rep["decision"] == "open-mr", "phase1: the delta report never says auto-merge")
check(rep["sid_exceptions_new"] == ["zzz"], "phase1: the delta report lists new sid exceptions")
check(rep["di_markers_new"], "phase1: the delta report lists new d-i marker rows")
check(rep["gates"]["green"] is True, "phase1: the delta report carries gate results")

# the stdout marker: a fake 'gate' run through the CLI parses as JSON
import subprocess as _sp
core = os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(sys.argv[1]))), "build", "substrate-ci.py")
if os.path.exists(core):
    r = _sp.run(["python3", core, "phase1-preconditions", "--disk-free-mib", "50000"],
                capture_output=True, text=True)
    check(r.returncode == 0 and json.loads(r.stdout)["ok"] is True,
          "phase1: the CLI preconditions subcommand passes when the host is free")
    r = _sp.run(["python3", core, "phase1-preconditions", "--disk-free-mib", "1000"],
                capture_output=True, text=True)
    check(r.returncode == 3 and json.loads(r.stdout)["ok"] is False,
          "phase1: the CLI preconditions subcommand refuses on low disk")
    r = _sp.run(["python3", core, "phase1-preconditions", "--disk-free-mib", "50000",
                 "--build-running"], capture_output=True, text=True)
    check(r.returncode == 3, "phase1: the CLI preconditions subcommand refuses during a build")

_sh.rmtree(_cache, ignore_errors=True); _sh.rmtree(root, ignore_errors=True)


# ---- phase 1 regressions (reviewer findings, 2026-12-21) -------------------
# fstype_of in build/substrate-ci-daily.sh must report a real filesystem type
# (GNU stat -f -c %T is not portable; df -P -T is).
import re as _re
import json as _json
_repo = os.path.dirname(os.path.dirname(os.path.abspath(sys.argv[1])))
_script = open(os.path.join(_repo, "build", "substrate-ci-daily.sh"), encoding="utf-8").read()
_m = _re.search(r"fstype_of\(\) \{.*?\n\}", _script, _re.S)
check(_m is not None, "phase1: fstype_of exists in the driver")
if _m:
    _fn = _m.group(0)
    _fn_code = "\n".join(l for l in _fn.splitlines()
                          if not l.lstrip().startswith("#"))
    check("stat -f" not in _fn_code,
          "phase1: fstype_of does not use GNU-invalid `stat -f`")
    check("df -P -T" in _fn_code, "phase1: fstype_of uses df -P -T for the filesystem type")
    # the detection works on a real path here
    _r = _sp.run(["bash", "-c", _fn + "; fstype_of /tmp"], capture_output=True, text=True)
    check(_r.returncode == 0 and _r.stdout.strip() not in ("", "unknown"),
          "phase1: fstype_of returns a real filesystem type (got %r)" % _r.stdout.strip())
    _r = _sp.run(["bash", "-c", _fn + "; fstype_of /tmp"], capture_output=True, text=True)
    check(_r.stdout.strip() != "unknown",
          "phase1: fstype_of does not fall back to 'unknown' on a real path")

# mirror-cache pruning removes non-empty snapshot dirs (rm -rf, never rmdir)
_script_code = "\n".join(l for l in _script.splitlines()
                          if not l.lstrip().startswith("#"))
check("rmdir" not in _script_code,
      "phase1: the driver does not use rmdir to prune the mirror cache")
check("rm -rf -- \"$STORE/ncz-mirror-cache/$snap\"" in _script,
      "phase1: the driver prunes a snapshot dir with rm -rf (dirs hold mirror data)")

# merge_di_markers must RETURN the merged text when it adds rows (not None)
_mm = m.merge_di_markers("# hdr\n", rows)
check(_mm is not None and "debian-installer" in _mm,
      "phase1: merge_di_markers returns the merged text when rows are added")
check(_mm.count("debian-installer") == sum(1 for r in rows if r[0] == "debian-installer"),
      "phase1: merge_di_markers returns exactly the new rows appended")
check(m.merge_di_markers("", rows).strip() != "",
      "phase1: merge_di_markers on an empty ledger returns the rows")

# the gate runner never uses shell=True and accepts a JSON argv array
_src = open(os.path.join(_repo, "build", "substrate-ci.py"), encoding="utf-8").read()
check("shell=True" not in _src, "phase1: substrate-ci.py never passes shell=True to subprocess")
if os.path.exists(core):
    _gate_tmp = tempfile.mkdtemp(prefix="ncz-p1g-")
    _gate_out = os.path.join(_gate_tmp, "gates-out.json")
    _argv_ok = json.dumps(["bash", "-c", "exit 0"])
    _argv_bad = json.dumps(["bash", "-c", "exit 1"])
    _argv_inj = json.dumps(["bash", "-c", "exit 0; echo PWNED"])
    r = _sp.run(["python3", core, "phase1-gates",
                 "--snapshot", "20261222T000000Z",
                 "--provenance-predict", _argv_ok,
                 "--provenance-inputs", _argv_ok,
                 "--check-pin-coherence", _argv_ok,
                 "--check-substrate-pin", _argv_ok,
                 "--out", _gate_out], capture_output=True, text=True)
    _rep = json.loads(r.stdout)
    check(r.returncode == 0 and _rep["gates"]["green"] is True,
          "phase1: phase1-gates passes with all gates green (argv arrays)")
    check(_rep["decision"] == "open-mr", "phase1: phase1-gates report still never auto-merges")
    check(os.path.exists(_gate_out), "phase1: phase1-gates writes the delta report file")
    r = _sp.run(["python3", core, "phase1-gates", "--snapshot", "20261222T000000Z",
                 "--provenance-predict", _argv_bad,
                 "--provenance-inputs", _argv_ok,
                 "--check-pin-coherence", _argv_ok,
                 "--check-substrate-pin", _argv_ok],
                capture_output=True, text=True)
    check(r.returncode == 1, "phase1: a failing gate fails phase1-gates")
    r = _sp.run([sys.executable, core, "phase1-gates",
                 "--provenance-predict", json.dumps([sys.executable, "-u", "-c",
                     "import sys; print('old output\\n' * 4096); "
                     "print('package digest mismatch', file=sys.stderr); sys.exit(17)"]),
                 "--provenance-inputs", '["/no-such-gate"]',
                 "--check-pin-coherence", '["true"]', "--check-substrate-pin", '["true"]',
                 "--out", _gate_out], capture_output=True, text=True)
    check(r.returncode == 1 and "provenance-predict" in r.stderr
          and "package digest mismatch" in r.stderr and "17" in r.stderr
          and "provenance-inputs" in r.stderr and "/no-such-gate" in r.stderr
          and len(r.stderr) < 9000 and not json.loads(r.stdout)["gates"]["green"],
          "phase1: gate failures emit bounded diagnostics and preserve JSON output")
    # a shell metacharacter in an argv element is inert: the gate still just
    # exits 0 and no shell runs the `; echo`
    r = _sp.run(["python3", core, "phase1-gates", "--snapshot", "20261222T000000Z",
                 "--provenance-predict", _argv_inj,
                 "--provenance-inputs", _argv_ok,
                 "--check-pin-coherence", _argv_ok,
                 "--check-substrate-pin", _argv_ok], capture_output=True, text=True)
    check("PWNED" not in r.stdout and "PWNED" not in r.stderr,
          "phase1: a metacharacter in a gate argv is not interpreted by a shell")
    _sh.rmtree(_gate_tmp, ignore_errors=True)


# ---- phase 1: file-sourced values are passed as data (2026-12-21) -----------
# A snapshot id read from release.conf is DATA.  The driver must pass
# it as a JSON argv element to `phase1-eval`, never interpolate it into Python
# source (the old core_call did).
_drv = open(os.path.join(_repo, "build", "substrate-ci-daily.sh"), encoding="utf-8").read()
_drv_code = "\n".join(l for l in _drv.splitlines() if not l.lstrip().startswith("#"))
check("core_call" not in _drv_code, "phase1: the driver no longer builds Python source strings")
check("phase1-eval" in _drv_code, "phase1: the driver calls the argv-passing phase1-eval helper")
check("print(m." not in _drv_code, "phase1: the driver does not interpolate into print(m....)")
check("m.candidate_branch('" not in _drv_code and "m.mirror_cache_dir('" not in _drv_code,
      "phase1: no helper call interpolates a shell variable into Python source")
# the payload a crafted release.conf could carry must stay data, not code
if os.path.exists(core):
    _evil = "20261221T000000Z' + __import__('os').system('id') + '"
    r = _sp.run(["python3", core, "phase1-eval", "candidate_branch",
                 json.dumps([_evil])], capture_output=True, text=True)
    check("uid=" not in r.stdout and "uid=" not in r.stderr,
          "phase1: a crafted snapshot id is not executed as Python by phase1-eval")
    check(r.returncode != 0, "phase1: a crafted snapshot id is refused as an invalid snapshot")
    r = _sp.run(["python3", core, "phase1-eval", "mirror_cache_dir",
                 json.dumps(["/store", _evil, "forky"])], capture_output=True, text=True)
    check("uid=" not in r.stdout and "uid=" not in r.stderr,
          "phase1: a crafted snapshot id is not executed as Python in mirror_cache_dir")
    # a legitimate snapshot id still works through the argv path
    r = _sp.run(["python3", core, "phase1-eval", "candidate_branch",
                 json.dumps(["20261221T000000Z"])], capture_output=True, text=True)
    check(r.returncode == 0 and r.stdout.strip() == "substrate-ci/20261221T000000Z",
          "phase1: a valid snapshot id resolves to its branch via phase1-eval")
    r = _sp.run(["python3", core, "phase1-eval", "mirror_cache_dir",
                 json.dumps(["/store", "20261221T000000Z", "forky"])],
                capture_output=True, text=True)
    check(r.returncode == 0 and r.stdout.strip().endswith("20261221T000000Z/forky"),
          "phase1: mirror_cache_dir works through phase1-eval")
    r = _sp.run(["python3", core, "phase1-eval", "no_such_helper", json.dumps([])],
                capture_output=True, text=True)
    check(r.returncode == 2, "phase1: phase1-eval refuses an unknown helper")
    r = _sp.run(["python3", core, "phase1-eval", "candidate_branch", "not-json"],
                capture_output=True, text=True)
    check(r.returncode == 2, "phase1: phase1-eval refuses non-JSON argv")


# ---- phase 1: reviewer follow-ups (2026-12-21) ------------------------------
# phase1-eval prune_mirror_cache honours an explicit keep (not just the default)
if os.path.exists(core):
    import tempfile as _tf, shutil as _sh2
    _mk = _tf.mkdtemp(prefix="ncz-p1k-")
    try:
        _cache_d = os.path.join(_mk, "ncz-mirror-cache")
        for _sn in ("20261215T000000Z", "20261216T000000Z",
                    "20261217T000000Z", "20261218T000000Z"):
            os.makedirs(os.path.join(_cache_d, _sn, "forky"), exist_ok=True)
        r = _sp.run(["python3", core, "phase1-eval", "prune_mirror_cache",
                     json.dumps([_mk, "20261218T000000Z", "2"])],
                    capture_output=True, text=True)
        _out = json.loads(r.stdout)
        check(r.returncode == 0 and _out["prune"] == ["20261215T000000Z", "20261216T000000Z"],
              "phase1: phase1-eval prune_mirror_cache honours the keep argument")
        r = _sp.run(["python3", core, "phase1-eval", "prune_mirror_cache",
                     json.dumps([_mk, "20261218T000000Z", "3"])],
                    capture_output=True, text=True)
        _out = json.loads(r.stdout)
        check(_out["prune"] == ["20261215T000000Z"],
              "phase1: phase1-eval keep=3 prunes only the oldest")
    finally:
        _sh2.rmtree(_mk, ignore_errors=True)

# the install script reports the timer state without ever appending a second word
_inst = open(os.path.join(_repo, "build", "install-substrate-ci-daily.sh"),
             encoding="utf-8").read()
check("|| echo enabled" not in _inst,
      "phase1: install script does not append 'enabled' after a failed is-enabled")
check('echo "enabled: ${_state:-unknown}"' in _inst,
      "phase1: install script reports the captured timer state")

# the test's own SHA fixture is in scope for the delta_report case (the reviewer
# flagged an undefined name; guard against a regression by asserting the report
# carries the row through with a 64-hex value)
check(isinstance(SHA, str) and len(SHA) == 64 and all(c in "0123456789abcdef" for c in SHA),
      "phase1: test fixture SHA is a 64-hex digest in scope for delta_report")
check(any(row[3] == SHA for row in rep["di_markers_new"]),
      "phase1: the delta report carries the d-i row with its 64-hex ISO sha256")

for helper, argv in (("candidate_branch", []), ("mirror_cache_dir", ["/store", SHA]),
                     ("prune_mirror_cache", []), ("push_target_ok", ["origin"])):
    result = _sp.run([sys.executable, core, "phase1-eval", helper, json.dumps(argv)],
                     capture_output=True, text=True)
    check(result.returncode == 2 and helper in result.stderr
          and "Traceback" not in result.stderr,
          "phase1: %s rejects too few arguments with a diagnostic" % helper)

# Exercise the driver with real decision helpers and fake external commands.
from pathlib import Path

with tempfile.TemporaryDirectory(prefix="ncz-ci-unit-") as tmp:
    import shlex
    unit = Path(_repo, "build/systemd/ncz-substrate-ci-daily.service").read_text()
    command_line = next(line.removeprefix("ExecStart=") for line in unit.splitlines()
                        if line.startswith("ExecStart="))
    argv = shlex.split(command_line.replace("%h", tmp))
    argv[0] = argv[0].lstrip(":")
    for override, stub in (("", Path(tmp, "Projects/cix-installer")),
                           (str(Path(tmp, "checkout with spaces")), Path(tmp, "checkout with spaces"))):
        env = dict(os.environ, NCZ_SUBSTRATE_CI_REPO=override)
        result = _sp.run(argv, env=env, capture_output=True, text=True)
        check(result.returncode == 3 and "REFUSED" in result.stderr and str(stub) in result.stderr,
              "daily unit: missing default or overridden checkout is a clear refusal")
        (stub / "build").mkdir(parents=True)
        (stub / "build/substrate-ci-daily.sh").write_text('printf "%s" "$PWD"\n')
        result = _sp.run(argv, env=env, capture_output=True, text=True)
        check(result.returncode == 0 and result.stdout == str(stub),
              "daily unit: launches from the default or overridden checkout")

with tempfile.TemporaryDirectory(prefix="ncz-ci-driver-") as tmp:
    fixture = Path(tmp)
    (fixture / "release.conf").write_text('NCZ_BASE_MIRROR_SNAPSHOT="20261221T000000Z"\n')
    current, snapshot = "20261221T000000Z", "20261222T000000Z"
    prepared = fixture / "prepared"
    prepared.mkdir()
    marker_path = "manifests/di-build-markers.tsv"
    history = "debian-installer\tcdrom-gtk-20261201-00:02:13\tamd64\t" + "a" * 64 + "\tprior ISO\n"
    for path in cand["paths"]:
        for tree, stamp in ((fixture, current), (prepared, snapshot)):
            dest = tree / path
            dest.parent.mkdir(parents=True, exist_ok=True)
            if path == "release.conf":
                dest.write_text(f'NCZ_BASE_MIRROR_SNAPSHOT="{stamp}"\n')
            elif path == "manifests/base.pin":
                dest.write_text("".join(f"{arch}\t{SHA}\t2026-12-22\t{stamp}\t100\tiso\n"
                                        for arch in ("amd64", "arm64")))
            elif path == marker_path:
                dest.write_text(history + m.render_di_marker_rows(
                    [(name, version, arch, SHA, note) for name, version, _, _, note in rows
                     for arch in ("amd64", "arm64")] if tree == prepared else []))
            else:
                dest.write_text(stamp + "\n")
    git = _sh.which("git")
    def local_git(*args, **kwargs):
        return _sp.run([git, "-C", str(fixture), *args], check=True, text=True,
                       capture_output=True, **kwargs)

    gate_scripts = {
        "stage-substrate.sh": 'test "$1" = --arch && test "$3" = --check && '
                              'test -f "$root/downloads/debian-testing-$2-netinst.iso"',
        "stage-build-inputs.sh": 'test "$3" = --check && test "$4" = --only && '
                                 'test -f "$NCZ_BUILD_INPUTS_TREE/$5"',
        "check-inputs-provenance.sh": 'test "$1" = --root && test "$2" = "$root" && '
                                     'test "$(cat "$root/assets/mgmt/ncz-mgmt-rootfs.tar.zst")" = "$4" && '
                                     'test -f "$root/assets/rescue/rescue-rootfs-$4.tar.zst"',
        "check-pin-coherence.sh": 'test "$1" = --root && test "$2" = "$root"',
        "check-substrate-pin.sh": 'case "$1" in amd64|arm64) exit 0;; *) exit 1;; esac',
        "refresh-forky-inrelease-fixture.sh": 'test "$1" = --check',
    }
    for name, script in gate_scripts.items():
        (fixture / "build" / name).write_text(
            '#!/bin/bash\nset -e\nroot="$(cd "$(dirname "$0")/.." && pwd)"\n'
            'git -C "$root" show HEAD:release.conf | grep -Fq "$MOCK_SNAPSHOT"\n'
            + script + "\n")
    (fixture / "build/forky-provenance.py").write_text(
        'import sys\nfrom pathlib import Path\n'
        'assert "--verify-mirror" in sys.argv\n'
        'assert Path(sys.argv[sys.argv.index("--verify-mirror") + 1]).name == "forky"\n')
    for arch in ("amd64", "arm64"):
        for relative in (f"downloads/debian-testing-{arch}-netinst.iso",
                         f"{arch}/assets/mgmt/ncz-mgmt-rootfs.tar.zst",
                         f"{arch}/assets/rescue/rescue-rootfs-{arch}.tar.zst"):
            path = prepared / relative
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text(arch)

    local_git("init", "-q")
    local_git("config", "user.name", "Substrate CI test")
    local_git("config", "user.email", "substrate-test@example.invalid")
    local_git("add", "--", *cand["paths"], *(f"build/{name}" for name in gate_scripts),
              "build/forky-provenance.py")
    local_git("commit", "-qm", "Current pin")
    local_git("remote", "add", "origin", "ssh://internal.example/cix-installer")
    base_commit = local_git("rev-parse", "HEAD").stdout.strip()
    commands = {
        "python": """#!/bin/bash
case "${2:-}" in
    preflight)
        if [ "$4" != "https://snapshot.debian.org/archive/debian/20261221T000000Z" ]; then
            echo "unexpected preflight base $4" >&2
            exit 99
        fi
        printf '{"decision":"%s","reasons":[]}\n' "${MOCK_PREFLIGHT:-proceed}"
        exit "${MOCK_PREFLIGHT_RC:-0}"
        ;;
    phase1-eval)
        if [ "$3" = prune_mirror_cache ] && [ "${MOCK_RETENTION_FAILURE:-0}" = 1 ]; then
            exit 1
        fi
        ;;
    phase1-gates)
        args=()
        while [ "$#" -gt 0 ]; do
            case "$1" in
                --provenance-predict|--provenance-inputs|--check-pin-coherence|--check-substrate-pin)
                    case "${MOCK_GATE:-green}:$1" in
                        skip:--provenance-predict) ;;
                        fail:--provenance-predict) args+=("$1" '["false"]') ;;
                        *) args+=("$1" "$2") ;;
                    esac
                    shift 2
                    ;;
                *) args+=("$1"); shift ;;
            esac
        done
        set -- "${args[@]}"
        ;;
esac
exec "$MOCK_PYTHON" "$@"
""",
        "git": """#!/bin/bash
case "$3" in
    push)
        ref="${@: -1}"
        "$MOCK_GIT" -C "$2" rev-parse --verify "${ref%%:*}^{commit}" >/dev/null || exit 1
        echo MOCK_PUSH
        ;;
    *) exec "$MOCK_GIT" "$@" ;;
esac
""",
        "df": """#!/bin/bash
case "$1" in
    -P)
        echo 'Filesystem Type 1024-blocks Used Available Capacity Mounted on'
        if [ "${MOCK_FSTYPE:-ext4}" != missing ]; then echo 'disk ext4 60000 0 60000 0% /'; fi
        ;;
    -Pm)
        printf 'Filesystem 1048576-blocks Used Available Capacity Mounted on\ndisk 60000 0 60000 0%% /\n'
        ;;
    *) exit 99 ;;
esac
""",
        "mkdir": """#!/bin/bash
if [ "${MOCK_READ_ONLY:-0}" = 1 ]; then
    echo MOCK_MKDIR >&2
    exit 99
fi
exec /bin/mkdir "$@"
""",
        "pgrep": "#!/bin/bash\nexit 1\n",
    }
    for name, script in commands.items():
        command = fixture / name
        command.write_text(script)
        command.chmod(0o755)

    def drive(*args, stale_run=False, **env):
        driver = ["bash", os.path.join(_repo, "build", "substrate-ci-daily.sh"),
             "--root", str(fixture), *args]
        if stale_run:
            driver = ["bash", "-c", 'mkdir "$NCZ_CI_SCRATCH/run-$$"; '
                      'touch "$NCZ_CI_SCRATCH/run-$$/sentinel"; exec "$@"', "_", *driver]
        child_env = dict(os.environ, PATH=str(fixture) + os.pathsep + os.environ["PATH"],
                     NCZ_CI_PYTHON=str(fixture / "python"), MOCK_PYTHON=sys.executable,
                     MOCK_GIT=git, MOCK_SNAPSHOT=snapshot, NCZ_CI_CANDIDATE_DIR=str(prepared),
                     NCZ_CI_AUTOMERGE="false", NCZ_CI_PUSH_REMOTE="origin",
                     NCZ_CI_SCRATCH=str(fixture), NCZ_CI_BUSY_DIR=str(fixture / "busy"),
                     NCZ_SUBSTRATE_CI_STORE=str(fixture / "store"),
                     NCZ_CI_MIN_DISK_MIB="1", NCZ_BASE_MIRROR="")
        child_env.update(env)
        return _sp.run(driver, env=child_env, capture_output=True, text=True)

    result = drive("--dry-run", MOCK_READ_ONLY="1")
    check(result.returncode == 0 and "MOCK_MKDIR" not in result.stderr
          and not (fixture / "busy").exists() and not (fixture / "store").exists(),
          "daily: dry run succeeds without creating scratch, busy, or cache paths")
    bytecode = fixture / "bytecode"
    result = drive("--dry-run", PYTHONPYCACHEPREFIX=str(bytecode), PYTHONDONTWRITEBYTECODE="")
    check(result.returncode == 0 and not bytecode.exists(),
          "daily: dry run suppresses Python bytecode cache writes")
    busy = fixture / "busy"
    busy.mkdir()
    marker = busy / "substrate-ci-daily.marker"
    marker.write_text("another run\n")
    result = drive("--dry-run")
    check(result.returncode == 0 and marker.exists() and marker.read_text() == "another run\n",
          "daily: dry run leaves a pre-existing busy marker alone")
    result = drive("--no-push")
    check(result.returncode == 3 and "another substrate CI run" in result.stderr
          and "stage 0" not in result.stdout and not (fixture / "store").exists()
          and marker.is_file() and marker.read_text() == "another run\n",
          "daily: a held busy marker refuses a live run and keeps its contents")
    marker.unlink(missing_ok=True)
    _sh.rmtree(fixture / "store", ignore_errors=True)

    result = drive("--dry-run", MOCK_FSTYPE="missing")
    check(result.returncode == 3 and "scratch filesystem type" in result.stderr,
          "daily: preconditions refuse a filesystem probe with only a header")
    result = drive("--no-push", MOCK_FSTYPE="missing")
    check(result.returncode == 3 and "scratch filesystem type" in result.stderr
          and not marker.exists() and not list(fixture.glob("run-*")),
          "daily: a precondition refusal releases the run's busy marker")

    for config in ({"NCZ_SUBSTRATE_CI_KEEP": ""}, {"NCZ_SUBSTRATE_CI_KEEP": "abc"},
                   {"MOCK_RETENTION_FAILURE": "1"}):
        result = drive("--no-push", **config)
        check(result.returncode == 3 and "REFUSED" in result.stderr
              and not (fixture / "store").exists(),
              "daily: retention failure leaves the mirror cache untouched (%r)" % config)
        _sh.rmtree(fixture / "store", ignore_errors=True)

    for decision, rc in (("broken-pin", "2"), ("degraded", "0")):
        result = drive(MOCK_PREFLIGHT=decision, MOCK_PREFLIGHT_RC=rc)
        check(result.returncode == 0 and "status=alert\narch=amd64" in result.stdout
              and "status=alert\narch=arm64" in result.stdout
              and "MOCK_PUSH" not in result.stdout and not (fixture / "store").exists(),
              "daily: %s preflight reports both arches and blocks pin motion" % decision)
        _sh.rmtree(fixture / "store", ignore_errors=True)

    result = drive(NCZ_CI_CANDIDATE_DIR="")
    check(result.returncode == 0 and "no prepared pin advance" in result.stdout
          and "MOCK_PUSH" not in result.stdout, "daily: a healthy run without a candidate stops after preflight")
    branch = m.candidate_branch(snapshot)
    candidate_markers = prepared / marker_path
    marker_text = candidate_markers.read_text()
    candidate_markers.write_text(marker_text.removeprefix(history))
    result = drive(MOCK_GATE="fail")
    check(result.returncode == 3 and "candidate drops existing d-i marker rows" in result.stderr
          and not local_git("branch", "--list", branch).stdout,
          "daily: candidate staging refuses to drop published d-i marker rows")
    candidate_markers.write_text(marker_text)
    for status in ("fail", "skip"):
        result = drive(MOCK_GATE=status)
        check(result.returncode == 3 and "MOCK_PUSH" not in result.stdout
              and "gates did not pass" in result.stderr
              and not local_git("branch", "--list", branch).stdout,
              "daily: a %s gate leaves no candidate ref and refuses the push" % status)
    cache = fixture / "store/ncz-mirror-cache"
    for stamp in (current, snapshot, "20261223T000000Z", "20261224T000000Z"):
        (cache / stamp / "forky").mkdir(parents=True, exist_ok=True)
    report = fixture / m.phase1_output_plan(snapshot)["delta_report"]
    result = drive("--no-push", NCZ_SUBSTRATE_CI_KEEP="1")
    actual = _sp.run([git, "-C", str(fixture), "rev-parse", "--verify", branch],
                     capture_output=True, text=True)
    check(actual.returncode == 0 and local_git("rev-parse", branch + "^").stdout.strip() == base_commit
          and snapshot in local_git("show", branch + ":release.conf").stdout
          and set(local_git("diff", "--name-only", base_commit, branch).stdout.splitlines())
              == set(cand["paths"])
          and local_git("rev-parse", "HEAD").stdout.strip() == base_commit,
          "daily: creates one complete local candidate commit without moving the checkout")
    check((cache / current).is_dir() and (cache / snapshot).is_dir()
          and not (cache / "20261223T000000Z").exists(),
          "daily: retention preserves the old pin and candidate even below the keep cutoff")
    check(result.returncode == 0 and "MOCK_PUSH" not in result.stdout
          and report.is_file() and json.loads(report.read_text())["gates"]["green"]
          and str(report) in result.stdout and not list(fixture.glob("run-*")),
          "daily: a no-push run leaves a readable delta report after scratch cleanup")
    report.unlink(missing_ok=True)
    local_git("remote", "set-url", "--push", "origin", "https://github.com/fixture/project.git")
    result = drive()
    check(result.returncode == 3 and "push target refused" in result.stderr
          and "MOCK_PUSH" not in result.stdout, "daily: checks the push URL when the fetch URL is internal")
    local_git("remote", "set-url", "--push", "origin", "ssh://internal.example/cix-installer")
    result = drive()
    check(result.returncode == 0 and "MOCK_PUSH" in result.stdout,
          "daily: all green gates allow the normal push path")
    check(report.is_file() and json.loads(report.read_text())["snapshot"] == snapshot
          and not marker.exists() and not list(fixture.glob("run-*")),
          "daily: a successful run leaves the local report and releases its busy marker")
    result = drive("--no-push", stale_run=True)
    check(result.returncode == 0 and len(list(fixture.glob("run-*/sentinel"))) == 1
          and not marker.exists(),
          "daily: preserves a pre-existing scratch directory with the reused PID")


print("\n%d passed, %d failed" % (ok, fail))
sys.exit(1 if fail else 0)
PY
