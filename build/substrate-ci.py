#!/usr/bin/env python3
"""substrate-ci.py -- decision core for the automatic substrate CI.

Design: docs/automatic-substrate-ci.md.  This module owns the parts that must
never be wrong, and keeps them pure so they can be tested offline:

  * stage 0 preflight -- is the mirror healthy enough to move a pin at all, and
    how close is the current pin to expiry?
  * delta classification -- may this move auto-merge, or does it go to review?
  * the final decision -- gates x coverage x digests x delta x switch

Network access happens in exactly one place (`fetch_url`) and every caller can
inject a replacement, so the whole decision surface is testable without a
network (build/test-substrate-ci.sh).

Exit codes for `preflight`:
  0   proceed (healthy)        0   degraded (deliberately NOT a failure: see below)
  2   pin expired -- every build will refuse, this must be loud
  1   tool/config error

A degraded mirror exiting 0 is intentional.  A pipeline that fails whenever
snapshot.debian.org has a bad morning trains people to ignore it; the alert is
what matters, and no pin motion happens either way.
"""

import argparse
import json
import shlex
import os
from pathlib import Path
import re
import sys
import time
import urllib.error
import urllib.request

# --- stage 0: preflight -----------------------------------------------------

DEFAULT_PROBES = (
    "dists/forky/Release",
    "dists/forky/InRelease",
)


def fetch_url(url, timeout=45):
    """Return (status, nbytes). status 0 means the request itself failed."""
    req = urllib.request.Request(url, headers={"User-Agent": "ncz-substrate-ci/1"})
    try:
        with urllib.request.urlopen(req, timeout=timeout) as r:
            body = r.read()
            return int(getattr(r, "status", 200) or 200), len(body)
    except urllib.error.HTTPError as e:
        try:
            body = e.read()
        except Exception:
            body = b""
        return int(e.code), len(body)
    except Exception:
        return 0, 0


def probe_mirror(base, paths=DEFAULT_PROBES, fetch=None, retries=(0, 5, 15)):
    """Probe a few objects. Each path is retried; 404 is a distinct answer.

    404 means "this object is genuinely absent from this snapshot"; anything
    else that is not 200 is a service problem.  Collapsing the two is exactly
    the bug that scored a 0-byte index as "component absent" (F1).
    """
    fetch = fetch or fetch_url
    out = []
    for path in paths:
        url = base.rstrip("/") + "/" + path.lstrip("/")
        last = (0, 0)
        attempts = 0
        for delay in retries:
            if delay:
                time.sleep(delay)
            attempts += 1
            status, nbytes = fetch(url)
            last = (status, nbytes)
            if status in (200, 404):
                break
        status, nbytes = last
        if status == 200 and nbytes > 0:
            verdict = "ok"
        elif status == 404:
            verdict = "absent"
        elif status == 200:
            verdict = "empty"          # 200 with zero bytes is never healthy
        else:
            verdict = "unreachable"
        out.append({"path": path, "url": url, "status": status,
                    "bytes": nbytes, "attempts": attempts, "verdict": verdict})
    return out


def preflight(probes, pin_age_days, max_age_days):
    """Decide whether the pipeline may resolve/move a pin.

    Returns dict(decision, exit_code, reasons).
    """
    reasons = []
    unreachable = [p for p in probes if p["verdict"] in ("unreachable", "empty")]
    absent = [p for p in probes if p["verdict"] == "absent"]
    if absent:
        # A pinned snapshot must contain every probed object; absence there is
        # a pin problem, not weather.
        reasons.append("pin does not authorize: " + ", ".join(p["path"] for p in absent))
        return {"decision": "broken-pin", "exit_code": 2, "reasons": reasons}
    if unreachable:
        reasons.append("mirror degraded: %d/%d probes unreachable (%s)" % (
            len(unreachable), len(probes),
            ", ".join("%s -> %s" % (p["path"], p["status"] or "error") for p in unreachable)))
        return {"decision": "degraded", "exit_code": 0, "reasons": reasons}
    if max_age_days is not None and pin_age_days is not None:
        if pin_age_days >= max_age_days:
            reasons.append("pin is %d days old, MAX_AGE is %d: builds will refuse"
                           % (pin_age_days, max_age_days))
            return {"decision": "expired", "exit_code": 2, "reasons": reasons}
        if pin_age_days >= max_age_days - 3:
            reasons.append("pin is %d days old, expiry at %d days"
                           % (pin_age_days, max_age_days))
            return {"decision": "proceed-expiry-warning", "exit_code": 0, "reasons": reasons}
    reasons.append("mirror healthy, %d/%d probes served" % (
        sum(1 for p in probes if p["verdict"] == "ok"), len(probes)))
    return {"decision": "proceed", "exit_code": 0, "reasons": reasons}


# --- delta classification ---------------------------------------------------

def _major(version):
    """Upstream major of a Debian version string, or None if unparseable."""
    if not version:
        return None
    v = str(version)
    # strip epoch and revision, keep upstream_version
    if ":" in v:
        v = v.split(":", 1)[1]
    if "-" in v:
        v = v.rsplit("-", 1)[0]
    head = v
    for sep in ("~", "+", "."):
        head = head.split(sep, 1)[0]
    digits = ""
    for ch in head:
        if ch.isdigit():
            digits += ch
        else:
            break
    return int(digits) if digits else None


def classify_delta(old, new, max_delta=150, allow_removals=False):
    """old/new are {package: version}. Returns dict with decision + reasons."""
    reasons = []
    old_names, new_names = set(old), set(new)
    added = sorted(new_names - old_names)
    removed = sorted(old_names - new_names)
    changed = sorted(n for n in (old_names & new_names) if old[n] != new[n])
    count = len(added) + len(removed) + len(changed)
    majors = []
    for name in changed:
        a, b = _major(old[name]), _major(new[name])
        if a is not None and b is not None and a != b:
            majors.append((name, old[name], new[name]))
    reasons.append("%d delta (%d added, %d removed, %d changed)"
                   % (count, len(added), len(removed), len(changed)))
    review = []
    if count > max_delta:
        review.append("delta %d exceeds max_delta %d" % (count, max_delta))
    if removed and not allow_removals:
        review.append("removals not allowed: " + ", ".join(removed[:10]))
    if majors:
        review.append("major version bumps: " + ", ".join(
            "%s %s->%s" % m for m in majors[:10]))
    decision = "review" if review else "auto-merge-eligible"
    return {"decision": decision, "count": count, "added": added,
            "removed": removed, "changed": changed,
            "major_bumps": [{"name": n, "old": o, "new": v} for n, o, v in majors],
            "reasons": reasons + review}


# --- final decision ---------------------------------------------------------

def decide(gates_green, coverage_ok, digests_equal, delta, automerge_enabled,
           snapshot_ok=True):
    """The only place allowed to say 'merge'."""
    blockers = []
    if not gates_green:
        blockers.append("gates not green on both arches")
    if not coverage_ok:
        blockers.append("substrate coverage below the configured minimum")
    if not snapshot_ok:
        blockers.append("arches measured different snapshots")
    if not digests_equal:
        blockers.append("InRelease digests differ between the two hosts")
    if delta.get("decision") != "auto-merge-eligible":
        blockers.append("delta outside the auto-merge envelope: "
                        + "; ".join(delta.get("reasons") or ["classified review"]))
    if not automerge_enabled:
        blockers.append("auto-merge is disabled (NCZ_CI_AUTOMERGE)")
    if blockers:
        return {"decision": "open-mr", "blockers": blockers}
    return {"decision": "auto-merge", "blockers": []}


# --- stage 2: prove aggregation ---------------------------------------------

def aggregate_proof(arch_rows, min_coverage=99.0):
    """Combine the per-arch proof results into booleans for `decide`.

    arch_rows = {"amd64": {snapshot, coverage, inrelease_sha256}, "arm64": {...}}

    Three things must hold, and each of them has failed in the field:
      * both arches measured at or above the coverage floor (F1 - a partial
        index must never be scored as low coverage);
      * both arches on the SAME snapshot, because release.conf carries exactly
        one and a split leaves primary and arm64 building different substrates
        (F3);
      * the InRelease digest recorded independently on each host is identical
        (F5 - two hosts, two fetches, one answer).
    """
    blockers = []
    missing = [a for a in ("amd64", "arm64") if not arch_rows.get(a)]
    if missing:
        blockers.append("no proof for: " + ", ".join(missing))
        return {"coverage_ok": False, "digests_equal": False,
                "snapshot": None, "blockers": blockers}

    rows = [arch_rows["amd64"], arch_rows["arm64"]]
    coverage_ok = True
    for arch, row in zip(("amd64", "arm64"), rows):
        cov = row.get("coverage")
        if cov is None or float(cov) < float(min_coverage):
            coverage_ok = False
            blockers.append("%s coverage %s below minimum %s"
                            % (arch, cov, min_coverage))

    snaps = {row.get("snapshot") for row in rows}
    snapshot_ok = len(snaps) == 1 and None not in snaps
    if not snapshot_ok:
        blockers.append("arches measured different snapshots: "
                        + ", ".join(sorted(str(s) for s in snaps)))

    shas = [row.get("inrelease_sha256") for row in rows]
    digests_equal = bool(shas[0]) and shas[0] == shas[1]
    if not digests_equal:
        blockers.append("InRelease digests missing or unequal between hosts")

    return {"coverage_ok": coverage_ok,
            "snapshot_ok": snapshot_ok,
            "digests_equal": digests_equal,
            "snapshot": next(iter(snaps)) if snapshot_ok else None,
            "blockers": blockers}


# --- stage 8: retention -----------------------------------------------------

def retention_plan(items, validated=None, keep_candidates=1):
    """Keep the validated pin plus at most N in-flight candidates; prune the rest.

    items = [{"name": ..., "created": <epoch>, "kind": "pin-branch"|"candidate"}]
    A validated pin is never pruned, and neither is the newest candidate: that
    is the one currently being proven.  Everything older goes.
    """
    ordered = sorted(items, key=lambda i: i.get("created", 0), reverse=True)
    keep, prune = [], []
    candidates_kept = 0
    for item in ordered:
        if validated is not None and item.get("name") == validated:
            keep.append(item)
            continue
        if candidates_kept < keep_candidates:
            keep.append(item)
            candidates_kept += 1
            continue
        prune.append(item)
    return {"keep": [i.get("name") for i in keep],
            "prune": [i.get("name") for i in prune]}


# --- stage 6: gate aggregation ----------------------------------------------

def aggregate_gates(results):
    """Decide whether the gate suite is green.

    results = [{"name": ..., "status": "pass"|"fail"|"skip"|"error"}]

    Only "pass" counts. A gate that DID NOT RUN is a failure, not a pass - the design
    note says so explicitly, because a suite that silently skips a gate reports green
    while proving less than it claims. An empty suite is also not green: nothing was
    proven.
    """
    blockers = []
    if not results:
        blockers.append("no gates ran")
    for r in results:
        name = r.get("name", "<unnamed>")
        status = r.get("status", "error")
        if status == "pass":
            continue
        if status == "skip":
            blockers.append("gate %s was SKIPPED (counted as a failure)" % name)
        else:
            blockers.append("gate %s: %s" % (name, status))
    return {"green": not blockers, "ran": len(results), "blockers": blockers}


# --- rehearsal: the whole verdict in one call -------------------------------

def rehearse(spec, automerge=False, min_coverage=99.0, max_delta=150,
             allow_removals=False):
    """Compose stages 2, 6 and 7 into one verdict, the way a CI dry run would.

    spec = {"arches": {amd64: {...}, arm64: {...}},
            "gates": [{name, status}],
            "old": {pkg: version}, "new": {pkg: version}}

    Nothing here is new logic - it is the composition, so that a reviewer can see the
    three inputs and the one answer together, and so the pipeline has a single call.
    """
    proof = aggregate_proof(spec.get("arches", {}), min_coverage=min_coverage)
    gates = aggregate_gates(spec.get("gates", []))
    delta = classify_delta(spec.get("old", {}), spec.get("new", {}),
                           max_delta=max_delta, allow_removals=allow_removals)
    out = decide(gates_green=gates["green"],
                 coverage_ok=proof["coverage_ok"],
                 digests_equal=proof["digests_equal"],
                 delta=delta,
                 automerge_enabled=automerge,
                 snapshot_ok=proof["snapshot_ok"])
    # decide() summarises a red suite as "gates not green"; a verdict that says only
    # that hides WHICH gate failed, so replace the summary with the specifics.
    blockers = []
    for b in out["blockers"]:
        if b == "gates not green on both arches" and gates["blockers"]:
            blockers.extend(gates["blockers"])
        else:
            blockers.append(b)
    return {"decision": out["decision"], "blockers": blockers,
            "proof": proof, "gates": gates, "delta": delta}


# --- the screensaver plugin's ABI contract -----------------------------------

def read_ssplugin_lock(path):
    """Read post-install/lib/ncz-screensavers-plugin.lock.

    The lock is the single place that says which payload the shipped plugin was built
    against and which libsingularity it links. It is shell assignments, so it is parsed
    here once instead of grepped four times.
    """
    out = {"version": None, "abi_lib": None, "payload": {}, "libsha": {}, "package": None}
    if not os.path.exists(path):
        return out
    for line in open(path, encoding="utf-8", errors="replace"):
        # keys carry the arch in lower case (..._SHA256_arm64), so the key pattern has
        # to accept lower case or the per-arch rows silently vanish
        m = re.match(r'^(NCZ_SSPLUGIN_[A-Za-z0-9_]+)=["\']?([^"\'\n]*)["\']?\s*$', line)
        if not m:
            continue
        key, val = m.group(1), m.group(2).strip()
        if key == "NCZ_SSPLUGIN_VERSION":
            out["version"] = val
        elif key == "NCZ_SSPLUGIN_ABI_LIB":
            out["abi_lib"] = val
        elif key == "NCZ_SSPLUGIN_PACKAGE":
            out["package"] = val
        elif key.startswith("NCZ_SSPLUGIN_PAYLOAD_"):
            out["payload"][key[len("NCZ_SSPLUGIN_PAYLOAD_"):].lower()] = val
        elif key.startswith("NCZ_SSPLUGIN_LIBSINGULARITY_SHA256_"):
            out["libsha"][key[len("NCZ_SSPLUGIN_LIBSINGULARITY_SHA256_"):].lower()] = val
    return out


def abi_verdict(lock, arch, payload_version, lib_sha):
    """Decide whether a payload satisfies the plugin ABI the lock records.

    The same rule as post-install/lib/ncz-ssplugin-install.sh::ssplugin_abi_verdict:
    the payload version matches the locked one, OR the libsingularity it ships is
    byte-identical to the locked library. Anything else is a mismatch - which is not a
    formality: it means the plugin the image installs was never built against this
    payload, and no gate had looked until now.
    """
    locked_payload = lock.get("payload", {}).get(arch)
    locked_lib = lock.get("libsha", {}).get(arch)
    out = {"arch": arch, "payload_version": payload_version, "lib_sha": lib_sha,
           "locked_payload": locked_payload, "locked_libsha": locked_lib,
           "ok": False, "verdict": "mismatch", "why": ""}
    if not locked_payload and not locked_lib:
        out["why"] = "the lock has no row for %s" % arch
        return out
    if payload_version and locked_payload and payload_version == locked_payload:
        out["ok"] = True
        out["verdict"] = "version-match"
        out["why"] = "payload version %s is the one the plugin was built against" % payload_version
        return out
    if lib_sha and locked_lib and lib_sha == locked_lib:
        out["ok"] = True
        out["verdict"] = "lib-identical"
        out["why"] = ("payload %s differs from the locked %s, but libsingularity is "
                      "byte-identical (%s)" % (payload_version, locked_payload, lib_sha[:12]))
        return out
    out["why"] = ("payload %s ships libsingularity %s, the plugin lock expects %s from payload %s"
                  % (payload_version, (lib_sha or "?")[:12], (locked_lib or "?")[:12],
                     locked_payload))
    return out


LIBSINGULARITY_SONAME = "libsingularity.so.0"


def symbol_abi_verdict(baseline_syms, candidate_syms, plugin_undef, needed=(),
                       soname=LIBSINGULARITY_SONAME):
    """Decide whether a plugin built against one payload still resolves on another.

    This answers the question a sha mismatch cannot: the lock's identity rule says
    "rebuild against the exact payload", which is stricter than "the binary still
    works". Given the exports of the baseline library, the exports of the candidate
    library and the plugin's undefined symbols, a pass means

      * the plugin still declares the library's SONAME as NEEDED,
      * the candidate exports every symbol the baseline exported (a superset),
      * and every symbol the plugin took from the baseline is present in the candidate.

    Anything it cannot prove is a failure, not a pass: an empty baseline proves nothing.
    """
    base = set(s for s in baseline_syms if s)
    cand = set(s for s in candidate_syms if s)
    undef = set(s for s in plugin_undef if s)
    need = [n for n in needed if n]
    out = {"soname": soname, "soname_ok": None, "baseline_symbols": len(base),
           "candidate_symbols": len(cand), "plugin_imports": 0, "removed": [],
           "unsatisfied": [], "ok": False, "why": ""}

    # No DT_NEEDED list is not "nothing to check": it is a failed read, and a plugin whose
    # dependency list could not be read has not been shown to link the library at all.
    if not need:
        out["why"] = "no DT_NEEDED list: cannot prove the plugin links %s" % soname
        return out
    out["soname_ok"] = soname in need
    if not out["soname_ok"]:
        out["why"] = "the plugin does not declare %s as NEEDED (it links %s)" % (
            soname, ", ".join(need))
        return out

    if not base:
        out["why"] = "no baseline symbols: nothing to compare, so nothing is proven"
        return out
    if not cand:
        out["why"] = "no candidate symbols: the library could not be read"
        return out

    removed = sorted(base - cand)
    imports = sorted(undef & base)
    unsatisfied = sorted(set(imports) - cand)
    out["removed"] = removed
    out["unsatisfied"] = unsatisfied
    out["plugin_imports"] = len(imports)

    if removed:
        out["why"] = "the candidate dropped %d symbol(s) the baseline exported, e.g. %s" % (
            len(removed), ", ".join(removed[:3]))
        return out
    if unsatisfied:
        out["why"] = ("the plugin takes %d symbol(s) from the baseline that the candidate "
                      "does not export, e.g. %s" % (len(unsatisfied),
                                                    ", ".join(unsatisfied[:3])))
        return out
    out["ok"] = True
    out["why"] = ("superset (+%d) and all %d symbol(s) the plugin imports are present"
                  % (len(cand) - len(base), len(imports)))
    return out


# --- stage 1 input: the current pin inventory -------------------------------

def read_pins(root):
    """Read what the tree is pinned TO, as structured data.

    Stage 1 has to compare candidates against the current pins, so the current pins
    need one machine-readable shape rather than four formats parsed ad hoc. This reads
    only; nothing here decides anything.

    Returns {forky: {snapshot, arches}, runtime: {...}, payload: {arch: {...}},
             singularity: {superproject, count}, sources: {file: found|missing}}
    """
    out = {"forky": {"snapshot": None, "arches": {}},
           "runtime": {}, "payload": {}, "singularity": {}, "sources": {}}

    def path(rel):
        return os.path.join(root, rel)

    # manifests/base.pin: arch 	 substrate 	 date 	 snapshot 	 coverage 	 iso
    bp = path("manifests/base.pin")
    if os.path.exists(bp):
        out["sources"]["base.pin"] = "found"
        for line in open(bp, encoding="utf-8", errors="replace"):
            if line.startswith("#") or not line.strip():
                continue
            f = line.rstrip("\n").split("\t")
            if len(f) >= 5:
                out["forky"]["arches"][f[0]] = {"substrate": f[1], "snapshot": f[3],
                                                "coverage": f[4]}
                out["forky"]["snapshot"] = out["forky"]["snapshot"] or f[3]
    else:
        out["sources"]["base.pin"] = "missing"

    # release.conf: shell assignments
    rc = path("release.conf")
    if os.path.exists(rc):
        out["sources"]["release.conf"] = "found"
        for line in open(rc, encoding="utf-8", errors="replace"):
            m = re.match(r'^NCZ_BASE_MIRROR_SNAPSHOT="?([^"\n]*)"?', line)
            if m:
                out["forky"]["snapshot"] = m.group(1)
            for key, name in (("NCZ_LIBDRM_NCZ_REV", "libdrm"),
                              ("NCZ_DKMS_DEB_REV", "dkms")):
                m = re.match(r'^%s="?([^"\n]*)"?' % key, line)
                if m:
                    out["runtime"][name] = m.group(1)
    else:
        out["sources"]["release.conf"] = "missing"

    # manifests/singularity-payload.tsv: arch \t sha256 \t deb
    sp = path("manifests/singularity-payload.tsv")
    if os.path.exists(sp):
        out["sources"]["singularity-payload.tsv"] = "found"
        for line in open(sp, encoding="utf-8", errors="replace"):
            if line.startswith("#") or not line.strip():
                continue
            f = line.rstrip("\n").split("\t")
            if len(f) == 3:
                out["payload"][f[0]] = {"sha256": f[1], "deb": f[2]}
    else:
        out["sources"]["singularity-payload.tsv"] = "missing"

    # assets/singularity/upstream-pins.tsv: path \t url \t branch \t sha
    up = path("assets/singularity/upstream-pins.tsv")
    if os.path.exists(up):
        out["sources"]["upstream-pins.tsv"] = "found"
        count = 0
        for line in open(up, encoding="utf-8", errors="replace"):
            if line.startswith("#") or not line.strip():
                continue
            f = line.rstrip("\n").split("\t")
            if len(f) == 4:
                count += 1
                if f[0] == ".":
                    out["singularity"]["superproject"] = {"sha": f[3], "branch": f[2]}
        out["singularity"]["count"] = count
    else:
        out["sources"]["upstream-pins.tsv"] = "missing"

    return out


# --- stage 3 composition: rehearse or write the proposal ---------------------

def compose_proposal(spec, write=False, replace=None):
    """Compose the stage-3 artefacts: delta report, changelog, transactional pin move.

    spec = {"root": dir, "changes": {relpath: content}, "old": {pkg: ver},
            "new": {pkg: ver}, "evidence": [...], "title": str,
            "changelog_path": relpath}

    Dry run by default. Nothing is written unless write=True, and even then the pin move
    goes through apply_pin_move, which restores every file if one write fails. The
    changelog path is supplied rather than derived from the clock, so the same spec
    produces the same result twice.
    """
    old = spec.get("old", {})
    new = spec.get("new", {})
    delta = classify_delta(old, new, max_delta=10 ** 9, allow_removals=True)
    changelog = render_changelog(old, new, evidence=spec.get("evidence"),
                                 title=spec.get("title", "Substrate pin update"))
    changes = dict(spec.get("changes", {}))
    cpath = spec.get("changelog_path")
    if cpath:
        # In the SAME transaction as the pins: a changelog written after the move leaves a
        # half-committed proposal when it fails, which is the state apply_pin_move exists
        # to make impossible.
        changes[cpath] = changelog
    out = {"dry_run": not write, "delta": delta, "changelog_bytes": len(changelog),
           "written": [], "error": None}
    if not write:
        return out

    applied = apply_pin_move(spec["root"], changes, replace=replace)
    out["applied"] = applied
    if not applied["ok"]:
        out["error"] = applied["error"]
        return out
    out["written"] = list(applied["written"])
    return out


# --- stage 3: transactional pin move + changelog ----------------------------

def apply_pin_move(root, changes, replace=None):
    """Write several files as one transaction.

    A pin move touches base.pin, release.conf, forky-snapshot.tsv and
    determinism.pin.  If a single write fails the tree is left half-moved --
    release.conf on the new snapshot while base.pin still carries the old rows,
    or the reverse -- which is an unbuildable substrate that still looks pinned
    (F5).  Staging every file first and renaming afterwards shrinks the window
    but does not remove it, so the originals are kept in memory and restored on
    the first failure.

    Returns dict(ok, written, rolled_back, error).
    """
    replace = replace or os.replace
    originals = {}
    staged = []
    written = []
    for rel, content in changes.items():
        path = os.path.join(root, rel)
        try:
            with open(path, "r", encoding="utf-8") as f:
                originals[path] = f.read()
        except FileNotFoundError:
            originals[path] = None
        parent = os.path.dirname(path)
        if parent:
            os.makedirs(parent, exist_ok=True)
        tmp = path + ".ncz-tmp"
        with open(tmp, "w", encoding="utf-8") as f:
            f.write(content)
            f.flush()
            os.fsync(f.fileno())
        staged.append((path, tmp))
    try:
        for path, tmp in staged:
            replace(tmp, path)
            written.append(path)
    except OSError as exc:
        rolled = []
        for path in written:
            orig = originals.get(path)
            try:
                if orig is None:
                    os.unlink(path)
                else:
                    with open(path, "w", encoding="utf-8") as f:
                        f.write(orig)
                rolled.append(path)
            except OSError:
                pass
        for _, tmp in staged:
            try:
                os.unlink(tmp)
            except OSError:
                pass
        return {"ok": False, "written": written, "rolled_back": rolled,
                "error": str(exc)}
    return {"ok": True, "written": written, "rolled_back": [], "error": None}


def render_changelog(old, new, evidence=None, title="Substrate pin update", cap=50):
    """Markdown changelog for a pin move. Every list is capped and counted."""
    delta = classify_delta(old, new, max_delta=10 ** 9, allow_removals=True)
    lines = ["# %s" % title, "",
             "%d package changes: %d added, %d removed, %d changed."
             % (delta["count"], len(delta["added"]), len(delta["removed"]),
                len(delta["changed"])), ""]

    def block(heading, items):
        if not items:
            return
        lines.append("## %s (%d)" % (heading, len(items)))
        for name in items[:cap]:
            lines.append("- `%s`" % name)
        if len(items) > cap:
            lines.append("- ... and %d more" % (len(items) - cap))
        lines.append("")

    block("Added", delta["added"])
    block("Removed", delta["removed"])

    if delta["changed"]:
        lines.append("## Changed (%d)" % len(delta["changed"]))
        for name in delta["changed"][:cap]:
            lines.append("- `%s` %s -> %s" % (name, old.get(name, "?"), new.get(name, "?")))
        if len(delta["changed"]) > cap:
            lines.append("- ... and %d more" % (len(delta["changed"]) - cap))
        lines.append("")

    if delta["major_bumps"]:
        lines.append("## Major version bumps (review required)")
        for b in delta["major_bumps"]:
            lines.append("- `%s` %s -> %s" % (b["name"], b["old"], b["new"]))
        lines.append("")

    if evidence:
        lines.append("## Evidence")
        for e in evidence:
            lines.append("- %s" % e)
    return "\n".join(lines).rstrip() + "\n"


# --- phase 1: daily mirror update (docs/automatic-substrate-ci.md section 6) --
#
# Phase 1 checks a prepared pin change and its mirror before publishing a
# proposal to the configured internal remote.
#
# Everything that must not be wrong is a pure function here so build/test-substrate-ci.sh
# can prove the invariants offline:
#
#   * re-pin writes ONE commit that also carries the d-i build-marker rows measured
#     from the new ISOs (a 2026-12-21 re-pin left those out and the build died in
#     provenance-predict);
#   * the mirror cache is keyed by snapshot id and retains the last two plus the
#     pinned one;
#   * the job refuses to start while a build holds the host, refuses on low disk,
#     never merges, and pushes to exactly one (internal) remote.

# The scratch root for a run: ~/Projects/<item>, never a tmpfs (the build policy).
PHASE1_SCRATCH_SUBDIR = "ncz-substrate-ci"
# Build-image.sh refuses to start below ~20 GiB free; the CI checks the same floor
# before it spends anything.
PHASE1_MIN_DISK_MIB = 20 * 1024
# Snapshots kept in the shared mirror cache besides the one the pin uses.
PHASE1_KEEP_SNAPSHOTS = 2
# The mirror cache lives under the shared build store; this placeholder default is
# documented in docs/BUILD-SITE-CONFIG.md and overridden per host by env/config.
PHASE1_MIRROR_CACHE_DEFAULT = "<store>/ncz-mirror-cache"
PHASE1_MIRROR_KINDS = ("forky", "desktop", "vendor")
# The only remote phase 1 is allowed to push to.  The name is a placeholder for the
# fleet-internal store; the driver refuses any other remote or URL.
PHASE1_PUSH_REMOTE_ENV = "NCZ_CI_PUSH_REMOTE"
PHASE1_PUSH_REMOTE_DEFAULT = "origin"


def mirror_cache_dir(store, snapshot, kind):
    """Snapshot-keyed path of one offline mirror in the shared build store.

    Every mirror kind is a directory under <store>/ncz-mirror-cache/<snapshot>/<kind>,
    so a candidate is self-describing and a prune can drop a whole snapshot at once.
    `store` comes from the site config (NCZ_BUILD_INPUTS_DIR handling), never a
    hard-coded host path.
    """
    store = (store or "").rstrip("/")
    if not store or "<" in store:
        raise ValueError("mirror store is not configured (set NCZ_BUILD_INPUTS_DIR or "
                         "the build-inputs-dir site file); got %r" % (store,))
    return os.path.join(store, "ncz-mirror-cache", str(snapshot), str(kind))


def prune_mirror_cache(entries, keep=PHASE1_KEEP_SNAPSHOTS, pinned=None, candidate=None):
    """Keep the newest `keep` directories plus the current pin and candidate.

    entries = [{"snapshot": "YYYYMMDDTHHMMSSZ", "created": <epoch>}] (one per snapshot
    directory in the cache).  A snapshot id sorts chronologically as a string, so the
    ordering is the snapshot itself -- not the mtime, which a copy can reset.  The
    pinned snapshot is never pruned: the build may be using it right now.
    Returns {"keep": [snapshot...], "prune": [snapshot...]}.
    """
    seen = {}
    for e in entries or []:
        s = e.get("snapshot")
        if not s:
            continue
        if e.get("created", 0) > seen.get(s, -1):
            seen[s] = e.get("created", 0)
    ordered = sorted(seen, reverse=True)
    keep_list, prune = [], []
    for i, snap in enumerate(ordered):
        if snap in (pinned, candidate) or i < int(keep):
            keep_list.append(snap)
        else:
            prune.append(snap)
    return {"keep": sorted(keep_list), "prune": sorted(prune)}


def di_marker_rows(markers, arch, substrate_sha256, note_date):
    """The manifests/di-build-markers.tsv rows for one newly pinned ISO.

    markers = [{"name": "debian-installer", "version": "cdrom-gtk-20261221-00:02:13"},
               ...] measured from that ISO's initrd dpkg status.  The row is
    (name, version, arch, substrate_sha256, "measured: ...") -- the shape commit
    134aadcba recorded after the 2026-12-21 re-pin failed provenance-predict because
    the rows were missing.  Rows are sorted and de-duplicated so the result is stable.
    """
    out = []
    seen = set()
    sha = (substrate_sha256 or "").strip().lower()
    if len(sha) != 64 or any(c not in "0123456789abcdef" for c in sha):
        raise ValueError("substrate_sha256 must be 64 hex chars (got %r)" % (substrate_sha256,))
    for m in markers or []:
        name = (m.get("name") or "").strip()
        ver = (m.get("version") or "").strip()
        if not name or not ver:
            continue
        key = (name, ver)
        if key in seen:
            continue
        seen.add(key)
        note = ("measured: initrd dpkg status of the pinned %s netinst "
                "(daily substrate-ci %s)" % (arch, note_date))
        out.append((name, ver, arch, sha, note))
    return sorted(out)


def render_di_marker_rows(rows):
    """Render the rows as the TAB-separated lines di-build-markers.tsv carries."""
    return "".join("\t".join(r) + "\n" for r in rows)


def merge_di_markers(existing_text, rows):
    """Append the new d-i marker rows to the ledger, skipping exact duplicates.

    The ledger is append-only (every past substrate keeps its rows), so a re-pin
    adds rows and removes nothing.  Returns the merged text; an identical row
    already present is not duplicated.
    """
    body = existing_text or ""
    if body and not body.endswith("\n"):
        body += "\n"
    present = set()
    for line in body.splitlines():
        if line.startswith("#") or not line.strip():
            continue
        present.add(line.rstrip("\n"))
    extra = [line for line in render_di_marker_rows(rows).splitlines()
             if line not in present]
    if not extra:
        return body
    return body + "".join(line + "\n" for line in extra)


def build_inputs_rootfs_rows(base_text, snapshot):
    """Point every rootfs row of manifests/build-inputs.tsv at the new snapshot.

    The rootfs tarballs are rebuilt at the new archive state (repin.sh lists them and
    refuses a half re-pin), so the ledger's snapshot column -- and the note that names
    the archive state -- must move with the pin.  Only rows that carry a snapshot
    column (the rootfs rows) are touched; the note's prose is updated the same way the
    committed rows spell it.
    """
    snap = str(snapshot)
    if not re.match(r"^\d{8}T\d{6}Z$", snap):
        raise ValueError("snapshot must be YYYYMMDDTHHMMSSZ (got %r)" % (snapshot,))
    out = []
    for line in (base_text or "").splitlines(True):
        raw = line.rstrip("\n")
        if raw.startswith("#") or not raw.strip():
            out.append(line)
            continue
        f = raw.split("\t")
        if len(f) >= 6 and re.match(r"^\d{8}T\d{6}Z$", f[5].strip() or ""):
            f[4] = re.sub(r"pinned snapshot \d{8}T\d{6}Z", "pinned snapshot " + snap, f[4])
            f[5] = snap
            out.append("\t".join(f) + ("\n" if line.endswith("\n") else ""))
            continue
        out.append(line)
    return "".join(out)


PHASE1_PIN_PATHS = (
    "manifests/base.pin", "release.conf", "manifests/forky-snapshot.tsv",
    "manifests/determinism.pin", "manifests/sid-exceptions.tsv",
    "manifests/build-inputs.tsv", "manifests/di-build-markers.tsv",
    "build/testdata/forky-snapshot/InRelease",
)


def assemble_candidate(root, snapshot, marker_rows, base_inputs_text=None):
    """Collect the candidate commit's pin files: the full set that moves together.

    A re-pin that moves only some of these is the half-pin failure class (F5).  This
    returns the list of repo-relative paths a candidate commit must carry, plus the
    assert that the snapshot strictly advances and that d-i marker rows are non-empty.
    It does not write anything; apply_pin_move does the transactional write.
    """
    snap = str(snapshot)
    if not re.match(r"^\d{8}T\d{6}Z$", snap):
        raise ValueError("snapshot must be YYYYMMDDTHHMMSSZ (got %r)" % (snapshot,))
    inv = read_pins(root)
    cur = (inv["forky"].get("snapshot") or "").strip()
    if cur and snap <= cur:
        raise ValueError("candidate snapshot %s does not advance the pin (%s)" % (snap, cur))
    if not marker_rows:
        raise ValueError("candidate carries no d-i build-marker rows; a re-pin without "
                         "rows measured from each new ISO fails provenance-predict")
    paths = list(PHASE1_PIN_PATHS)
    missing = [p for p in paths if not os.path.exists(os.path.join(root, p))]
    if missing:
        raise ValueError("candidate tree is missing pin files: " + ", ".join(missing))
    return {"snapshot": snap, "previous_snapshot": cur or None, "paths": paths,
            "di_marker_rows": len(marker_rows)}


def candidate_branch(snapshot):
    """The branch name a phase-1 candidate is pushed to."""
    snap = str(snapshot)
    if not re.match(r"^\d{8}T\d{6}Z$", snap):
        raise ValueError("snapshot must be YYYYMMDDTHHMMSSZ (got %r)" % (snapshot,))
    return "substrate-ci/%s" % snap


def delta_report(old, new, sid_exceptions=None, di_markers=None, gates=None,
                 snapshot=None, max_delta=150, allow_removals=False):
    """The machine-readable delta report for a candidate snapshot.

    Reuses classify_delta for the package counts / removals / major bumps and adds the
    new sid exceptions, the new d-i marker rows and the gate results -- the three
    things a reviewer cannot see from the package diff alone.  The verdict field is
    advisory: phase 1 is read-only, so the decision is always "open-mr" regardless.
    """
    delta = classify_delta(old, new, max_delta=max_delta, allow_removals=allow_removals)
    gates_out = aggregate_gates(gates or [])
    out = {"snapshot": snapshot, "delta": delta,
           "sid_exceptions_new": sorted(sid_exceptions or []),
           "di_markers_new": sorted(di_markers or []),
           "gates": gates_out}
    # The phase-1 decision is never auto-merge, whatever the inputs say, because the
    # switch is hard off; decide() enforces that and this records its answer.
    verdict = decide(gates_green=gates_out["green"], coverage_ok=True,
                     digests_equal=True, delta=delta, automerge_enabled=False)
    out["decision"] = verdict["decision"]
    out["blockers"] = verdict["blockers"]
    return out


def phase1_preconditions(disk_free_mib, min_disk_mib=PHASE1_MIN_DISK_MIB,
                         build_running=False, marker_dir_writable=True,
                         scratch_fstype="ext4"):
    """Everything that must hold before a daily run spends a byte.

    The order is deliberate: a running build is the loudest refusal, the disk floor is
    next (the same ~20 GiB build-image.sh refuses under), the scratch must be a real
    disk, and the busy marker must be writable so Hive workers can see it.
    Returns {"ok": bool, "reasons": [...], "exit_code": 0|3}.
    """
    reasons = []
    if build_running:
        reasons.append("build-image.sh is running on this host; refusing to start")
    if disk_free_mib is not None and int(disk_free_mib) < int(min_disk_mib):
        reasons.append("only %sMiB free (need %sMiB, the build-image floor)"
                       % (disk_free_mib, min_disk_mib))
    if not scratch_fstype or scratch_fstype == "unknown":
        reasons.append("could not determine scratch filesystem type")
    elif scratch_fstype in ("tmpfs", "ramfs"):
        reasons.append("scratch is on %s; put it on a real disk" % scratch_fstype)
    if not marker_dir_writable:
        reasons.append("busy marker directory is not writable; Hive workers would not "
                       "see this run")
    return {"ok": not reasons, "reasons": reasons, "exit_code": 0 if not reasons else 3}


def push_target_ok(remote_name, remote_url, allowed_remote=PHASE1_PUSH_REMOTE_DEFAULT,
                   allowed_hosts=None):
    """May phase 1 push this candidate, and is the target internal only?

    The design's hard rule: never push to a public forge.  A remote whose URL names a
    public forge host (github, gitlab, bitbucket, codeberg, sourcehut) is refused even
    if someone renamed it; only the configured internal remote name is accepted.
    """
    PUBLIC = ("github.com", "gitlab.com", "bitbucket.org", "codeberg.org",
              "git.sr.ht", "sourceforge.net", "gitlab.freedesktop.org")
    if not remote_name or remote_name != allowed_remote:
        return {"ok": False, "reason": "remote %r is not the configured internal remote %r"
                % (remote_name, allowed_remote)}
    url = (remote_url or "").strip()
    if not url or len(url.splitlines()) != 1:
        return {"ok": False, "reason": "expected exactly one push URL for %r" % remote_name}
    low = url.lower()
    for host in PUBLIC:
        if host in low:
            return {"ok": False,
                    "reason": "remote %r points at a public forge (%s); phase 1 never "
                              "pushes there" % (remote_name, host)}
    if allowed_hosts:
        okhost = any(h in low for h in allowed_hosts)
        if not okhost:
            return {"ok": False, "reason": "remote URL is not on an allowed internal host"}
    return {"ok": True, "reason": "internal remote %s (%s)" % (remote_name, url)}


def phase1_output_plan(candidate_snapshot, remote_name="origin",
                       remote_url="", allowed_remote=PHASE1_PUSH_REMOTE_DEFAULT,
                       allowed_hosts=None):
    """What phase 1 does with the candidate: one branch, one delta file, no merge.

    Returns the exact refspec and the local delta report filename.
    Refuses a public/unknown remote.
    """
    branch = candidate_branch(candidate_snapshot)
    tgt = push_target_ok(remote_name, remote_url, allowed_remote, allowed_hosts)
    return {"branch": branch,
            "refspec": "%s:%s" % (branch, branch),
            "remote": remote_name,
            "remote_url": remote_url,
            "allowed": tgt["ok"],
            "allowed_reason": tgt["reason"],
            "delta_report": "substrate-ci-delta-%s.json" % candidate_snapshot,
            "merge": False,        # phase 1 NEVER merges
            "automerge": False}    # NCZ_CI_AUTOMERGE=false is hard-coded here


# --- CLI --------------------------------------------------------------------

def _cmd_preflight(args):
    base = args.base
    probes = probe_mirror(base, retries=(0, 5, 15) if not args.no_retry else (0,))
    result = preflight(probes, args.pin_age_days, args.max_age_days)
    result["probes"] = probes
    if args.json:
        print(json.dumps(result, indent=2))
    else:
        print("substrate-ci preflight: %s" % result["decision"])
        for p in probes:
            print("  %-28s %-11s %s %d B" % (p["path"], p["verdict"], p["status"], p["bytes"]))
        for r in result["reasons"]:
            print("  - %s" % r)
    return result["exit_code"]


def _cmd_decide(args):
    with open(args.delta, "r", encoding="utf-8") as f:
        payload = json.load(f)
    delta = classify_delta(payload.get("old", {}), payload.get("new", {}),
                           max_delta=args.max_delta,
                           allow_removals=args.allow_removals)
    out = decide(gates_green=payload.get("gates_green", False),
                 coverage_ok=payload.get("coverage_ok", False),
                 digests_equal=payload.get("digests_equal", False),
                 delta=delta,
                 automerge_enabled=args.automerge,
                 snapshot_ok=payload.get("snapshot_ok", True))
    out["delta"] = delta
    print(json.dumps(out, indent=2))
    return 0


def _cmd_apply_pin(args):
    with open(args.spec, "r", encoding="utf-8") as f:
        spec = json.load(f)
    result = apply_pin_move(spec["root"], spec["changes"])
    print(json.dumps(result, indent=2))
    return 0 if result["ok"] else 2


def _cmd_changelog(args):
    with open(args.spec, "r", encoding="utf-8") as f:
        spec = json.load(f)
    text = render_changelog(spec.get("old", {}), spec.get("new", {}),
                            evidence=spec.get("evidence"),
                            title=spec.get("title", "Substrate pin update"))
    if args.out:
        with open(args.out, "w", encoding="utf-8") as f:
            f.write(text)
        print("wrote %s" % args.out)
    else:
        sys.stdout.write(text)
    return 0


def _cmd_aggregate(args):
    with open(args.spec, "r", encoding="utf-8") as f:
        spec = json.load(f)
    rows = spec.get("arches", spec)
    out = aggregate_proof(rows, min_coverage=args.min_coverage)
    print(json.dumps(out, indent=2))
    return 0


def _cmd_retention(args):
    with open(args.spec, "r", encoding="utf-8") as f:
        spec = json.load(f)
    out = retention_plan(spec.get("items", []),
                         validated=spec.get("validated"),
                         keep_candidates=int(spec.get("keep_candidates", 1)))
    print(json.dumps(out, indent=2))
    return 0


def _cmd_gates(args):
    with open(args.spec, "r", encoding="utf-8") as f:
        spec = json.load(f)
    out = aggregate_gates(spec if isinstance(spec, list) else spec.get("gates", []))
    print(json.dumps(out, indent=2))
    return 0 if out["green"] else 1


def _cmd_rehearse(args):
    with open(args.spec, "r", encoding="utf-8") as f:
        spec = json.load(f)
    out = rehearse(spec, automerge=args.automerge, max_delta=args.max_delta)
    print(json.dumps(out, indent=2))
    return 0 if out["decision"] == "auto-merge" else 0


def _cmd_pins(args):
    print(json.dumps(read_pins(args.root), indent=2, sort_keys=True))
    return 0


def _cmd_phase1_preconditions(args):
    out = phase1_preconditions(args.disk_free_mib, args.min_disk_mib,
                               args.build_running, args.marker_dir_writable,
                               args.scratch_fstype)
    print(json.dumps(out, sort_keys=True))
    return 0 if out["ok"] else 3


def _cmd_phase1_mirror_dir(args):
    print(mirror_cache_dir(args.store, args.snapshot, args.kind))
    return 0


def _mirror_cache_entries(store):
    cache = Path(store, "ncz-mirror-cache")
    if not cache.is_dir():
        return []
    return [{"snapshot": entry.name} for entry in cache.iterdir()
            if re.fullmatch(r"[0-9]{8}T[0-9]{6}Z", entry.name)
            and entry.is_dir() and not entry.is_symlink()]


def _cmd_phase1_retain(args):
    entries = _mirror_cache_entries(args.store)
    out = prune_mirror_cache(entries, keep=args.keep, pinned=args.pinned or None)
    print(json.dumps(out, sort_keys=True))
    return 0


def _cmd_phase1_eval(args):
    """phase 1: run ONE pure helper with JSON-passed arguments (no shell interpolation).

    The driver calls this as `phase1-eval <fn> <argv-json>` so a value read from a file
    (a snapshot id, a store path, a kind) is always an argv element -- it can never
    become Python source.  Only the whitelisted helpers below are callable.
    """
    try:
        argv = json.loads(args.argv)
    except ValueError:
        print("phase1-eval: argv must be a JSON array", file=sys.stderr)
        return 2
    if not isinstance(argv, list):
        print("phase1-eval: argv must be a JSON array", file=sys.stderr)
        return 2
    fn = args.fn
    required = {"candidate_branch": 1, "mirror_cache_dir": 3,
                "prune_mirror_cache": 1, "push_target_ok": 2}.get(fn)
    if required is None:
        print("phase1-eval: no such helper: %s" % fn, file=sys.stderr)
        return 2
    if len(argv) < required:
        print("phase1-eval: %s requires at least %d argument(s)" % (fn, required),
              file=sys.stderr)
        return 2
    if fn == "candidate_branch":
        out = candidate_branch(argv[0])
    elif fn == "mirror_cache_dir":
        out = mirror_cache_dir(argv[0], argv[1], argv[2])
    elif fn == "prune_mirror_cache":
        try:
            keep = int(argv[2]) if len(argv) > 2 else PHASE1_KEEP_SNAPSHOTS
        except (ValueError, TypeError, OverflowError):
            print("phase1-eval: invalid mirror cache keep count", file=sys.stderr)
            return 2
        out = prune_mirror_cache(_mirror_cache_entries(argv[0]), keep=keep,
                                 pinned=argv[1] if len(argv) > 1 else None,
                                 candidate=argv[3] if len(argv) > 3 else None)
    else:
        out = push_target_ok(argv[0], argv[1],
                             argv[2] if len(argv) > 2 else PHASE1_PUSH_REMOTE_DEFAULT)
    print(json.dumps(out) if isinstance(out, (dict, list)) else out)
    return 0


def _cmd_phase1_stage(args):
    """Copy the prepared pin set into a disposable checkout."""
    ledger = "manifests/di-build-markers.tsv"
    try:
        changes = {}
        for path in PHASE1_PIN_PATHS:
            with Path(args.prepared, path).open(encoding="utf-8", newline="") as source:
                changes[path] = source.read()
        old_rows = {line for line in Path(args.root, ledger).read_text(encoding="utf-8").splitlines()
                    if line.strip() and not line.startswith("#")}
        prepared_rows = {line for line in changes[ledger].splitlines()
                         if line.strip() and not line.startswith("#")}
        if not old_rows.issubset(prepared_rows):
            raise ValueError("candidate drops existing d-i marker rows")
        new_rows = [line.split("\t") for line in sorted(prepared_rows - old_rows)]
        plan = assemble_candidate(args.root, args.snapshot, new_rows)
        if plan["previous_snapshot"] != args.pinned:
            raise ValueError("the committed pin differs from the checkout pin")
        applied = apply_pin_move(args.root, changes)
        if not applied["ok"]:
            raise OSError(applied["error"])
        arches = read_pins(args.root)["forky"]["arches"]
        for arch in ("amd64", "arm64"):
            pin = arches.get(arch, {})
            if not any(len(row) == 5 and row[0] == "debian-installer"
                       and row[2] == arch and row[3] == pin.get("substrate")
                       for row in new_rows):
                raise ValueError(f"candidate has no new d-i marker row for the {arch} ISO")
    except (OSError, ValueError) as exc:
        print(f"phase1-stage: {exc}", file=sys.stderr)
        return 1
    print("\n".join(plan["paths"]))
    return 0


def _cmd_phase1_gates(args):
    """phase 1: run the provenance/pin gates on a candidate and write a delta report.

    Each gate is an argv list (passed as a JSON array by the driver).  The gates are
    run with shell=False -- a gate command can never reach a shell, so a
    metacharacter in a path or argument is inert.  A gate that is not supplied is
    recorded "skip", which aggregate_gates() counts as a failure.
    """
    import subprocess as _sp
    results = []

    def argv_of(value):
        """Accept a JSON argv array (preferred) or a plain command line."""
        if not value:
            return None
        if value.lstrip().startswith("["):
            argv = json.loads(value)
            if not isinstance(argv, list) or not all(isinstance(a, str) for a in argv):
                raise ValueError("gate argv must be a JSON array of strings")
            return argv
        return shlex.split(value)

    output_limit = 8192
    for name, value in (("provenance-predict", args.provenance_predict),
                        ("provenance-inputs", args.provenance_inputs),
                        ("check-pin-coherence", args.check_pin_coherence),
                        ("check-substrate-pin", args.check_substrate_pin)):
        if not value:
            results.append({"name": name, "status": "skip"})
            continue
        tail = b""
        truncated = False
        try:
            argv = argv_of(value)
            if not argv:
                raise ValueError("gate argv is empty")
            with _sp.Popen(argv, stdout=_sp.PIPE, stderr=_sp.STDOUT) as proc:
                for chunk in iter(lambda: proc.stdout.read(output_limit), b""):
                    truncated |= len(tail) + len(chunk) > output_limit
                    tail = (tail + chunk)[-output_limit:]
                rc = proc.wait()
        except (OSError, ValueError) as exc:
            print(f"{name}: could not run gate: {exc}", file=sys.stderr)
            results.append({"name": name, "status": "error"})
            continue
        if rc != 0:
            note = f" (showing last {output_limit} bytes)" if truncated else ""
            print(f"{name}: exit {rc}{note}", file=sys.stderr)
            if tail:
                print(tail.decode("utf-8", errors="replace").rstrip(), file=sys.stderr)
        results.append({"name": name, "status": "pass" if rc == 0 else "fail"})
    gates = aggregate_gates(results)
    rep = delta_report({}, {}, gates=results, snapshot=args.snapshot or None)
    if args.out:
        with open(args.out, "w", encoding="utf-8") as f:
            json.dump(rep, f, indent=2, sort_keys=True)
    print(json.dumps(rep, indent=2, sort_keys=True))
    return 0 if gates["green"] else 1


def _cmd_phase1_plan(args):
    with open(args.spec, "r", encoding="utf-8") as f:
        spec = json.load(f)
    pre = phase1_preconditions(spec.get("disk_free_mib"),
                               spec.get("min_disk_mib", PHASE1_MIN_DISK_MIB),
                               spec.get("build_running", False),
                               spec.get("marker_dir_writable", True),
                               spec.get("scratch_fstype", "ext4"))
    out = {"preconditions": pre}
    if pre["ok"]:
        snap = spec.get("snapshot", "")
        try:
            out["output_plan"] = phase1_output_plan(
                snap, spec.get("remote_name", "origin"),
                spec.get("remote_url", ""),
                spec.get("allowed_remote", PHASE1_PUSH_REMOTE_DEFAULT),
                spec.get("allowed_hosts"))
            out["candidate"] = assemble_candidate(spec.get("root", "."), snap,
                                                  spec.get("marker_rows", []))
            prev = spec.get("previous_snapshot", "")
            if prev:
                cache = mirror_cache_dir(spec.get("mirror_store", ""), snap, "forky")
                out["mirror_cache"] = {"forky": cache,
                                       "desktop": mirror_cache_dir(spec.get("mirror_store", ""), snap, "desktop"),
                                       "vendor": mirror_cache_dir(spec.get("mirror_store", ""), snap, "vendor")}
            if spec.get("old") is not None:
                out["delta_report"] = delta_report(
                    spec.get("old", {}), spec.get("new", {}),
                    sid_exceptions=spec.get("sid_exceptions"),
                    di_markers=spec.get("di_markers"),
                    gates=spec.get("gates"), snapshot=snap)
        except ValueError as exc:
            out["error"] = str(exc)
    print(json.dumps(out, indent=2, sort_keys=True))
    return 0 if pre["ok"] and not out.get("error") else 2


def _cmd_propose(args):
    with open(args.spec, "r", encoding="utf-8") as f:
        spec = json.load(f)
    out = compose_proposal(spec, write=args.write)
    print(json.dumps(out, indent=2))
    return 0 if out.get("error") is None else 2


def _cmd_abi(args):
    lock = read_ssplugin_lock(args.lock)
    out = abi_verdict(lock, args.arch, args.payload_version, args.lib_sha)
    print(json.dumps(out, indent=2, sort_keys=True))
    # one readable line last: the CI driver reports the last line of a gate's output
    print("abi: %s - %s" % (out["verdict"], out["why"]))
    return 0 if out["ok"] else 1


def _read_list(path):
    if not path:
        return []
    with open(path, "r", encoding="utf-8", errors="replace") as f:
        return [line.strip() for line in f if line.strip()]


def _cmd_abi_symbols(args):
    out = symbol_abi_verdict(_read_list(args.baseline), _read_list(args.candidate),
                             _read_list(args.plugin), _read_list(args.needed),
                             soname=args.soname)
    print(json.dumps(out, indent=2, sort_keys=True))
    print("abi-symbols: %s - %s" % ("OK" if out["ok"] else "MISMATCH", out["why"]))
    return 0 if out["ok"] else 1


def main(argv=None):
    ap = argparse.ArgumentParser(description="automatic substrate CI decision core")
    sub = ap.add_subparsers(dest="cmd", required=True)

    p = sub.add_parser("preflight", help="stage 0: mirror health + pin age")
    p.add_argument("--base", default=os.environ.get("NCZ_BASE_MIRROR", ""),
                   help="snapshot base URL (default $NCZ_BASE_MIRROR)")
    p.add_argument("--pin-age-days", type=int, default=None)
    p.add_argument("--max-age-days", type=int,
                   default=int(os.environ.get("NCZ_BASE_MIRROR_SNAPSHOT_MAX_AGE_DAYS", "14")))
    p.add_argument("--no-retry", action="store_true")
    p.add_argument("--json", action="store_true")
    p.set_defaults(func=_cmd_preflight)

    d = sub.add_parser("decide", help="stage 7: auto-merge or open an MR")
    d.add_argument("delta", help="JSON with old/new package maps and gate booleans")
    d.add_argument("--max-delta", type=int,
                   default=int(os.environ.get("NCZ_CI_MAX_PKG_DELTA", "150")))
    d.add_argument("--allow-removals", action="store_true")
    d.add_argument("--automerge", action="store_true",
                   help="honour NCZ_CI_AUTOMERGE=1 (default is to open an MR)")
    d.set_defaults(func=_cmd_decide)

    a = sub.add_parser("apply-pin", help="stage 3: transactional pin move")
    a.add_argument("spec", help="JSON: {\"root\": path, \"changes\": {relpath: content}}")
    a.set_defaults(func=_cmd_apply_pin)

    c = sub.add_parser("changelog", help="stage 3: render a pin-move changelog")
    c.add_argument("spec", help="JSON: {\"old\": {pkg: ver}, \"new\": {...}, \"evidence\": [...]}")
    c.add_argument("--out", default=None)
    c.set_defaults(func=_cmd_changelog)

    g = sub.add_parser("aggregate", help="stage 2: combine per-arch proof results")
    g.add_argument("spec", help="JSON: {\"amd64\": {...}, \"arm64\": {...}} or {\"arches\": {...}}")
    g.add_argument("--min-coverage", type=float,
                   default=float(os.environ.get("NCZ_CI_MIN_COVERAGE", "99")))
    g.set_defaults(func=_cmd_aggregate)

    g2 = sub.add_parser("gates", help="stage 6: aggregate gate results")
    g2.add_argument("spec", help="JSON: [{\"name\": ..., \"status\": pass|fail|skip|error}, ...]")
    g2.set_defaults(func=_cmd_gates)

    rh = sub.add_parser("rehearse", help="compose stages 2+6+7 into one verdict")
    rh.add_argument("spec", help="JSON: arches, gates, old, new")
    rh.add_argument("--automerge", action="store_true")
    rh.add_argument("--max-delta", type=int,
                    default=int(os.environ.get("NCZ_CI_MAX_PKG_DELTA", "150")))
    rh.set_defaults(func=_cmd_rehearse)

    pn = sub.add_parser("pins", help="read the current pin inventory as JSON")
    pn.add_argument("--root", default=os.path.dirname(os.path.dirname(
        os.path.abspath(__file__))))
    pn.set_defaults(func=_cmd_pins)

    absym = sub.add_parser("abi-symbols", help="stage 6: does the plugin still resolve on a payload")
    absym.add_argument("--baseline", required=True, help="file of the baseline library's exported symbols")
    absym.add_argument("--candidate", required=True, help="file of the candidate library's exported symbols")
    absym.add_argument("--plugin", required=True, help="file of the plugin's undefined symbols")
    absym.add_argument("--needed", default="", help="file of the plugin's DT_NEEDED entries")
    absym.add_argument("--soname", default=LIBSINGULARITY_SONAME)
    absym.set_defaults(func=_cmd_abi_symbols)

    ab = sub.add_parser("abi", help="stage 6: does a payload satisfy the plugin ABI lock")
    ab.add_argument("--lock", required=True, help="post-install/lib/ncz-screensavers-plugin.lock")
    ab.add_argument("--arch", required=True, choices=["amd64", "arm64"])
    ab.add_argument("--payload-version", default="")
    ab.add_argument("--lib-sha", default="")
    ab.set_defaults(func=_cmd_abi)

    pr = sub.add_parser("propose", help="stage 3: rehearse or write a pin move")
    pr.add_argument("spec", help="JSON: root, changes, old, new, evidence, changelog_path")
    pr.add_argument("--write", action="store_true", help="actually write (default is a dry run)")
    pr.set_defaults(func=_cmd_propose)

    r = sub.add_parser("retention", help="stage 8: what to keep and what to prune")
    r.add_argument("spec", help="JSON: {\"items\": [...], \"validated\": name, \"keep_candidates\": 1}")
    r.set_defaults(func=_cmd_retention)

    ph = sub.add_parser("phase1-plan", help="phase 1: preconditions + output plan for a candidate")
    ph.add_argument("spec", help="JSON: snapshot, marker_rows, disk_free_mib, build_running, remote_name, remote_url, ...")
    ph.set_defaults(func=_cmd_phase1_plan)

    pp = sub.add_parser("phase1-preconditions", help="phase 1: refuse on build/low disk/tmpfs")
    pp.add_argument("--disk-free-mib", type=int, default=None)
    pp.add_argument("--min-disk-mib", type=int, default=PHASE1_MIN_DISK_MIB)
    pp.add_argument("--build-running", action="store_true")
    pp.add_argument("--marker-dir-not-writable", dest="marker_dir_writable",
                    action="store_false")
    pp.add_argument("--scratch-fstype", default="ext4")
    pp.set_defaults(func=_cmd_phase1_preconditions)

    pm = sub.add_parser("phase1-mirror-dir", help="phase 1: snapshot-keyed mirror cache path")
    pm.add_argument("--store", required=True)
    pm.add_argument("--snapshot", required=True)
    pm.add_argument("--kind", default="forky", choices=list(PHASE1_MIRROR_KINDS))
    pm.set_defaults(func=_cmd_phase1_mirror_dir)

    prt = sub.add_parser("phase1-retain", help="phase 1: which snapshots to keep/prune")
    prt.add_argument("--store", required=True)
    prt.add_argument("--pinned", default="")
    prt.add_argument("--keep", type=int, default=PHASE1_KEEP_SNAPSHOTS)
    prt.set_defaults(func=_cmd_phase1_retain)

    pe = sub.add_parser("phase1-eval", help="phase 1: call one pure helper with JSON argv")
    pe.add_argument("fn", help="candidate_branch | mirror_cache_dir | prune_mirror_cache | push_target_ok")
    pe.add_argument("argv", help="JSON array of string arguments")
    pe.set_defaults(func=_cmd_phase1_eval)

    ps = sub.add_parser("phase1-stage", help="stage a prepared pin set in a temporary checkout")
    ps.add_argument("--root", required=True)
    ps.add_argument("--prepared", required=True)
    ps.add_argument("--snapshot", required=True)
    ps.add_argument("--pinned", required=True)
    ps.set_defaults(func=_cmd_phase1_stage)

    pg = sub.add_parser("phase1-gates", help="phase 1: run the gates, write the delta report")
    pg.add_argument("--snapshot", default="")
    pg.add_argument("--provenance-predict", default="", help="argv JSON array or command line")
    pg.add_argument("--provenance-inputs", default="", help="argv JSON array or command line")
    pg.add_argument("--check-pin-coherence", default="", help="argv JSON array or command line")
    pg.add_argument("--check-substrate-pin", default="", help="argv JSON array or command line")
    pg.add_argument("--out", default="")
    pg.set_defaults(func=_cmd_phase1_gates)

    args = ap.parse_args(argv)
    if args.cmd == "preflight" and not args.base:
        print("substrate-ci: --base (or NCZ_BASE_MIRROR) is required", file=sys.stderr)
        return 1
    return args.func(args)


if __name__ == "__main__":
    sys.exit(main())
