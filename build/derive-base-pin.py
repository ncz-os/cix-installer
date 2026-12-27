#!/usr/bin/env python3
"""derive-base-pin.py -- derive the snapshot.debian.org pin for a netinst
substrate, by measurement.

The netinst's own signed `dists/<codename>/*/Packages` indexes name every
package identity (name, version, arch) the substrate ships.  This tool reads
them from the ISO (xorriso), then tries candidate snapshot.debian.org timestamps
around the substrate's own Release date, fetches the same component indexes from
each -- the codename's full set PLUS the same snapshot's development suite's
debian-installer indexes (the netinst's d-i udebs are built from sid) -- and
picks the snapshot that authorizes the LARGEST number of the netinst's
identities.

The result is written to manifests/base.pin (substrate sha256 + date + the
chosen snapshot + measured coverage).  Exit 0 only when the best coverage meets
--min-coverage (default 99); otherwise exit 3 and print the unauthorized
identities -- the substrate is then stale (a newer weekly is needed), NOT a
reason to add a fourth origin.
"""
from __future__ import annotations

import argparse
import datetime as dt
import glob
import gzip
import hashlib
import lzma
import os
import re
import subprocess
import sys
import urllib.error
import time
import urllib.request

COMPONENTS = ("main", "contrib", "non-free-firmware")
# The pinned snapshot's development suite: the netinst substrate's d-i udebs are
# built from it, so its debian-installer indexes take part in the measurement
# (its runtime packages do not).  Mirrors manifests/forky-snapshot.tsv di_suite.
DI_SUITE = "sid"
SNAP = "https://snapshot.debian.org/archive/debian"
KERNEL_RE = None  # set in main


def sha256(path: str) -> str:
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for b in iter(lambda: f.read(1 << 20), b""):
            h.update(b)
    return h.hexdigest()


def xorriso_extract(iso: str, member: str, out: str) -> bool:
    r = subprocess.run(["xorriso", "-osirrox", "on", "-indev", iso,
                        "-extract", member, out],
                       capture_output=True, text=True)
    return r.returncode == 0 and os.path.isfile(out)


def parse_stanzas(text: str) -> list[dict]:
    out = []
    for st in text.split("\n\n"):
        d = {}
        for line in st.split("\n"):
            if ": " in line:
                k, v = line.split(": ", 1)
                d[k] = v.strip()
        if d:
            out.append(d)
    return out


def read_maybe(path: str) -> str:
    if path.endswith(".xz"):
        return lzma.open(path, "rt", errors="replace").read()
    if path.endswith(".gz"):
        return gzip.open(path, "rt", errors="replace").read()
    return open(path, errors="replace").read()


def netinst_identities(iso: str, arch: str, scratch: str) -> tuple[set, str]:
    """(identities, substrate_date) read straight from the ISO."""
    os.makedirs(scratch, exist_ok=True)
    rel = os.path.join(scratch, "Release")
    subprocess.run(["xorriso", "-osirrox", "on", "-indev", iso,
                    "-extract", "/dists/forky/Release", rel],
                   capture_output=True, text=True)
    sub_date = ""
    for line in open(rel, errors="replace").read().splitlines():
        if line.startswith("Date:"):
            sub_date = line.split(":", 1)[1].strip()
    ident = set()
    for comp in COMPONENTS:
        for x in (arch, "all"):
            for path in (f"{comp}/binary-{x}", f"main/debian-installer/binary-{x}"
                         if comp == "main" else None):
                if not path:
                    continue
                for ext in ("Packages.gz", "Packages"):
                    out = os.path.join(scratch, path.replace("/", "_") + "." + ext)
                    if xorriso_extract(iso, f"/dists/forky/{path}/{ext}", out):
                        for d in parse_stanzas(read_maybe(out)):
                            if d.get("Package") and d.get("Version") and d.get("Architecture"):
                                ident.add((d["Package"], d["Version"], d["Architecture"]))
                        break
    return ident, sub_date


def snapshot_identities(ts: str, arch: str, cache: str):
    """Return (identities, failed_paths) for one snapshot timestamp.

    A 404 means the component genuinely does not exist at that snapshot and is
    recorded as an empty index.  Any OTHER failure (5xx, timeout, connection
    reset) is a transient service failure: it is retried with backoff and, if
    it still fails, the path is returned in ``failed`` so the caller refuses to
    score coverage from a partial index.  A silent empty file here once
    under-reported coverage (snapshot.debian.org answered 503/504 for the
    contrib, non-free-firmware and debian-installer indices) and made a healthy
    netinst look stale.
    """
    os.makedirs(cache, exist_ok=True)
    ident = set()
    failed = []

    def load(suite: str, relpath: str) -> None:
        f = os.path.join(cache, f"{ts}_{suite}_" + relpath.replace("/", "_"))
        url = f"{SNAP}/{ts}/dists/{suite}/{relpath}"
        text = None
        if os.path.isfile(f) and os.path.getsize(f) > 0:
            try:
                text = read_maybe(f)
            except Exception:  # noqa: BLE001
                # a truncated cache entry (a run killed mid-write): drop it
                # and fall through to a refetch instead of under-counting
                # coverage from a partially parsed index
                try:
                    os.unlink(f)
                except OSError:
                    pass
        if text is None:
            last = None
            for delay in (0, 5):
                if delay:
                    time.sleep(delay)
                try:
                    with urllib.request.urlopen(url, timeout=75) as r, open(f, "wb") as o:
                        o.write(r.read())
                    last = None
                    break
                except urllib.error.HTTPError as e:  # noqa: PERF203
                    last = e
                    if e.code == 404:
                        open(f, "wb").close()
                        return
                except Exception as e:  # noqa: BLE001
                    last = e
            if last is not None:
                failed.append(f"{suite}/{relpath} ({last})")
                try:
                    if os.path.isfile(f) and os.path.getsize(f) == 0:
                        os.unlink(f)
                except OSError:
                    pass
                return
            try:
                text = read_maybe(f)
            except Exception:  # noqa: BLE001
                return
        for d in parse_stanzas(text):
            if d.get("Package") and d.get("Version") and d.get("Architecture"):
                ident.add((d["Package"], d["Version"], d["Architecture"]))

    # The codename (testing/forky) full index set -- the image base closure.
    for comp in COMPONENTS:
        for x in (arch, "all"):
            load("forky", f"{comp}/binary-{x}/Packages.xz")
    for x in (arch, "all"):
        load("forky", f"main/debian-installer/binary-{x}/Packages.xz")
        # The SAME snapshot's development suite (sid) debian-installer indexes
        # only: the netinst substrate's d-i udebs are built from sid.  Its
        # runtime (binary-*) packages are deliberately NOT loaded.
        load(DI_SUITE, f"main/debian-installer/binary-{x}/Packages.xz")
    return ident, failed

RUN_RE = re.compile(r"\b([0-9]{8}T[0-9]{6}Z)\b")


def archive_runs(listing: str, days: set) -> list[str]:
    """The snapshot.debian.org archive run timestamps in a month listing page
    whose date (YYYYMMDD) is one of ``days``."""
    return sorted({ts for ts in RUN_RE.findall(listing) if ts[:8] in days})


def month_listing(year: int, month: int) -> str:
    url = f"{SNAP}/?year={year}&month={month}"
    # Retry: a silently failed listing shrinks the candidate set to the fixed
    # grid and can pick a DIFFERENT snapshot than a run whose listing fetched
    # (2026-11-06 r7/r8: the listing fetch failed, so the 082611Z archive run
    # was not a candidate and amd64 pinned 120000Z while arm64, whose listing
    # had fetched, pinned 082611Z -- one release.conf cannot carry both).
    last = None
    for delay in (0, 5, 15):
        if delay:
            time.sleep(delay)
        try:
            with urllib.request.urlopen(url, timeout=120) as r:
                listing = r.read().decode("utf-8", "replace")
            if RUN_RE.search(listing):
                return listing
            last = "listing page has no archive-run timestamps"
        except Exception as e:  # noqa: BLE001
            last = e
    print(f"WARNING: archive-run listing for {year:04d}-{month:02d} unavailable"
          f" after retries ({last}); candidate set is the fixed grid only",
          file=sys.stderr, flush=True)
    return ""


def candidate_timestamps(sub_date: str, listing=month_listing) -> list[str]:
    """Candidate snapshot timestamps around the substrate date: a fixed grid
    (00:00, 12:00, 23:59:59 per day) PLUS every real archive run that
    snapshot.debian.org lists for those days.  A grid point resolves to the
    latest run at or before it, so the runs between grid points (about every
    six hours) are only measured when they are candidates themselves."""
    try:
        d = dt.datetime.strptime(sub_date.split()[1] + " " + sub_date.split()[2] + " "
                                 + sub_date.split()[3], "%d %b %Y")
    except Exception:  # noqa: BLE001
        d = dt.datetime.utcnow()
    out = set()
    days = set()
    for delta in (-2, -1, 0, 1):
        day = d + dt.timedelta(days=delta)
        days.add(day.strftime("%Y%m%d"))
        for hh in ("000000", "120000", "235959"):
            out.add(day.strftime("%Y%m%dT") + hh + "Z")
    for ym in sorted({(int(x[:4]), int(x[4:6])) for x in days}):
        out.update(archive_runs(listing(*ym), days))
    return sorted(out)


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--arch", required=True, choices=["amd64", "arm64"])
    ap.add_argument("--iso", required=True)
    ap.add_argument("--pin-out", default=os.path.join(
        os.path.dirname(os.path.dirname(os.path.abspath(__file__))),
        "manifests", "base.pin"))
    ap.add_argument("--scratch", required=True)
    ap.add_argument("--min-coverage", type=float, default=99.0)
    a = ap.parse_args()
    # Reject a bad channel before the long snapshot scan.
    channel = os.environ.get("NCZ_SUBSTRATE_CHANNEL") or "weekly"
    if channel not in ("weekly", "daily"):
        ap.error("NCZ_SUBSTRATE_CHANNEL must be weekly or daily")
    # The per-candidate index cache persists across runs (entries are keyed by
    # snapshot timestamp, so they stay valid) instead of living in the
    # throwaway --scratch dir: a re-run against a flaky service then only
    # fetches what it has not fetched before.
    cache = os.environ.get("NCZ_SUBSTRATE_DERIVE_CACHE") or os.path.join(
        os.path.dirname(os.path.dirname(os.path.abspath(__file__))),
        "build", ".substrate-derive-cache", a.arch)

    iso_sha = sha256(a.iso)
    sub, sub_date = netinst_identities(a.iso, a.arch, a.scratch)
    if not sub:
        print(f"ERROR: no netinst identities extracted from {a.iso}", file=sys.stderr)
        return 2
    best = None
    unverifiable = []
    streak = 0
    for ts in candidate_timestamps(sub_date):
        snap, failed = snapshot_identities(ts, a.arch, cache)
        if failed:
            print(f"  candidate snapshot {ts}: UNVERIFIABLE - {len(failed)} index"
                  f" fetches failed, first: {failed[0]}", file=sys.stderr)
            unverifiable.append(ts)
            streak += 1
            if streak >= 3:
                print("ERROR: three consecutive candidates could not be verified;"
                      " the snapshot.debian.org service is degraded. Aborting"
                      " without a pin.", file=sys.stderr)
                return 2
            continue
        if not snap:
            continue
        streak = 0
        cov = 100.0 * len(sub & snap) / len(sub)
        print(f"  candidate snapshot {ts}: {len(sub & snap)}/{len(sub)} = {cov:.1f}%",
              flush=True)
        if best is None or cov > best[1]:
            best = (ts, cov, sub - snap)
        if len(sub & snap) == len(sub):
            # Ascending scan, and coverage cannot exceed 100%: this is the
            # EARLIEST full-coverage candidate, exactly what a complete scan
            # would select (max coverage, earliest on a tie).  Stopping here
            # keeps a verified 100% pin from being thrown away by transient
            # failures on later candidates (2026-11-06 amd64 r6: 100.0% at
            # 20261102T082611Z, then the breaker tripped on three late
            # 503/504 candidates and the pin was lost).
            break
    if best is None:
        if unverifiable:
            print(f"ERROR: no candidate snapshot could be verified ({len(unverifiable)}"
                  " timestamps had failed index fetches). The snapshot.debian.org"
                  " service is degraded; re-run when it recovers. No pin written.",
                  file=sys.stderr)
            return 2
        print("ERROR: no candidate snapshot index could be fetched", file=sys.stderr)
        return 2
    # release.conf carries a single snapshot for both arches.  If the other
    # arch's base.pin row already pins a snapshot that authorises THIS
    # substrate at >= min-coverage, adopt it so both rows -- and the one
    # release.conf -- agree; otherwise keep this run's own pick.  Measured,
    # never assumed: an unverifiable other-arch snapshot is skipped.
    if os.path.isfile(a.pin_out):
        other = {}
        for ln in open(a.pin_out, errors="replace"):
            if ln.startswith("#") or not ln.strip():
                continue
            f = ln.rstrip("\n").split("\t")
            if len(f) >= 6 and f[0] != a.arch:
                other[f[0]] = f[3]
        for arch_o in sorted(other):
            ts_o = other[arch_o]
            if ts_o == best[0]:
                continue
            snap_o, failed_o = snapshot_identities(ts_o, a.arch, cache)
            if failed_o:
                print(f"  cross-arch check {ts_o} ({arch_o} row): UNVERIFIABLE"
                      f" ({len(failed_o)} fetches); keeping this run's pick",
                      flush=True)
                break
            cov_o = 100.0 * len(sub & snap_o) / len(sub)
            print(f"  cross-arch check {ts_o} ({arch_o} row): {len(sub & snap_o)}"
                  f"/{len(sub)} = {cov_o:.1f}%", flush=True)
            if cov_o >= a.min_coverage:
                print(f"  adopting {ts_o} for cross-arch consistency"
                      f" (release.conf is single-snapshot)", flush=True)
                best = (ts_o, cov_o, sub - snap_o)
            break
    ts, cov, missing = best

    hdr = ("# manifests/base.pin -- the single BUILD+provenance base pin.\n"
           "# Substrate (Debian testing netinst) sha256 + its archive date, and the\n"
           "# snapshot.debian.org timestamp DERIVED from it (the snapshot that\n"
           "# authorizes the most of the netinst's own package identities).  Written\n"
           "# by build/refresh-substrate.sh; the provenance gate fails if the pinned\n"
           "# snapshot does not authorize the substrate, or if the substrate is\n"
           "# older than NCZ_SUBSTRATE_MAX_AGE_DAYS at build time.\n"
           "# arch\tsubstrate_sha256\tsubstrate_date\tsnapshot\tcoverage_pct\tsource_url\n")
    channel_path = {"weekly": "weekly-builds",
                    "daily": "daily-builds/daily/arch-latest"}[channel]
    line = (f"{a.arch}\t{iso_sha}\t{sub_date}\t{ts}\t{cov:.1f}\t"
            f"https://cdimage.debian.org/cdimage/{channel_path}/{a.arch}/iso-cd/"
            f"debian-testing-{a.arch}-netinst.iso\n")
    # merge: keep other arches' rows
    rows = {}
    if os.path.isfile(a.pin_out):
        for ln in open(a.pin_out, errors="replace"):
            if ln.startswith("#") or not ln.strip():
                continue
            f = ln.rstrip("\n").split("\t")
            if len(f) >= 6:
                rows[f[0]] = ln
    rows[a.arch] = line
    os.makedirs(os.path.dirname(a.pin_out), exist_ok=True)
    with open(a.pin_out, "w") as o:
        o.write(hdr)
        for arch in sorted(rows):
            o.write(rows[arch])
    print(f"wrote {a.pin_out}: {a.arch} substrate {iso_sha[:8]} ({sub_date}) "
          f"-> snapshot {ts} coverage {cov:.1f}%")
    if cov < a.min_coverage:
        print(f"ERROR: coverage {cov:.1f}% < required {a.min_coverage:.1f}%; the "
              f"pinned netinst is STALE relative to testing.  Unauthorized "
              f"identities ({len(missing)}):", file=sys.stderr)
        for m in sorted(missing):
            print("  MISS", m[0], m[1], m[2], file=sys.stderr)
        return 3
    return 0


if __name__ == "__main__":
    sys.exit(main())
