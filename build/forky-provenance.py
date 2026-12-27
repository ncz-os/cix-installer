#!/usr/bin/env python3
"""forky-provenance.py -- every package must have exactly one reviewed origin.

  NCZ     its exact (name, version, arch) is in manifests/ncz-packages.tsv, a
          reviewed build ledger that names a canonical recipe + source revision
          and a reviewed sha256.  Package-name prefixes and "+ncz" versions are
          NOT proof of anything.
  VENDOR  a third-party vendor's own deb, listed in manifests/vendor-debs.tsv
          (name, version, arch, vendor, source, sha256, note); sha enforced when
          the deb bytes are available.
  FORKY   (name, version, arch) present in the PINNED Debian snapshot's
          codename (forky/testing) index set, whose signed Release is verified
          against the committed keyring and InRelease digest in
          manifests/forky-snapshot.tsv, with a sha256+size chain to every
          Packages index.  When the deb itself is available it must be
          byte-identical.
  SID-EXC a debian-installer udeb from the pinned snapshot's development suite
          (sid/unstable), authorized ONLY by an EXACT (name, version, arch,
          sha256) row in the reviewed manifests/sid-exceptions.tsv ledger.  The
          substrate's d-i udebs are built from sid, so a small, reviewed and
          SHRINKING set of them is unavoidable at any moment; the ledger names
          them one by one (reason, forky gap, owner action, review-by date,
          tracking URL).  Each row's sha256 is chained to the signed sid index at
          the SAME pinned snapshot (the sid InRelease digest is committed in
          manifests/forky-snapshot.tsv as di_suite/di_inrelease_sha256), so a
          SID-EXC package still has exactly one reviewed, signed-archive origin
          -- this is NOT a fourth origin and NOT a blanket suite grant: a sid
          d-i package with no ledger row FAILS, and a ledger row whose package
          forky now provides at the same-or-newer version FAILS ("use forky").

Anything else -- Ubuntu, another Debian suite, an older snapshot, an
unreviewed sid d-i package, unknown -- is a hard failure.  There is
deliberately NO allow-by-reason mechanism and NO allow-by-suite mechanism: the
only sid allowance is the per-package reviewed ledger.

Trust root: the checkout that contains this file.  No environment variable and
no command-line flag relocates the trust metadata (manifests/, release.conf).
The snapshot index DIRECTORY may be pointed anywhere, because its contents are
cryptographically verified against the committed InRelease digest and the
signed Release every run -- a location is not a trust decision.

Modes: --ubuntu-only is the offline lint mode (no network, no index, no trust
metadata); it fails only on explicit Ubuntu evidence and is what
`build/check-no-ubuntu.sh` runs.  Without it, a verified index is required (fail
closed).
"""

import argparse
import datetime as dt
import fnmatch
import glob
import gzip
import hashlib
import json
import lzma
import os
import re
import runpy
import shutil
import stat
import subprocess
import sys
import tarfile
import tempfile
import time
import urllib.error
import urllib.request
from pathlib import Path

HERE = os.path.dirname(os.path.abspath(__file__))
# The checkout containing this verifier is the trust root.  Do NOT let an
# environment variable redirect a ship-mode invocation to a different tree with
# different release.conf/manifests.
ROOT = os.path.dirname(HERE) if os.path.basename(HERE) == "build" else HERE

# External tools run with a fixed, scrubbed environment: no inherited PATH
# tricks, no BASH_ENV, no BASH_FUNC_*, no NCZ_* overrides leaking into anything
# the verifier shells out to.
TOOL_PATH = "/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"

PIN_RE = re.compile(r"^[0-9]{8}T[0-9]{6}Z$")
SHA256_RE = re.compile(r"^[0-9a-f]{64}$")


def rglob(root, pattern):
    """Like ``glob.glob(os.path.join(root, '**', pattern), recursive=True)`` but
    it NEVER descends into a symlinked directory.

    A finished image legitimately contains absolute symlinks (e.g.
    ``usr/local/lib/cix-installer/assets/kernel/mainline ->
    <yocto-shared>/kernel-staging/...``).  Python's glob ``**``
    follows such a link, so the scanner walked the BUILD HOST's NFS trees
    (kernel sources, Yocto work dirs) -- millions of files that are not in the
    image -- and the gate never finished.  os.walk(followlinks=False) enumerates
    only what is actually inside ``root``.  ``pattern`` is matched against the
    basename, or against the path relative to ``root`` when it contains a '/'
    (e.g. 'var/lib/dpkg/status')."""
    out = []
    if not os.path.isdir(root):
        return out
    for dp, dns, fns in os.walk(root, followlinks=False):
        # os.walk already refuses to recurse into symlinked dirs with
        # followlinks=False; prune them explicitly so the intent is obvious and
        # a future followlinks=True cannot creep back in unnoticed.
        dns[:] = [d for d in dns if not os.path.islink(os.path.join(dp, d))]
        for fn in fns:
            rel = os.path.relpath(os.path.join(dp, fn), root)
            if "/" in pattern:
                if fnmatch.fnmatch(rel, pattern) or fnmatch.fnmatch(rel, "*/" + pattern):
                    out.append(os.path.join(dp, fn))
            elif fnmatch.fnmatch(fn, pattern):
                out.append(os.path.join(dp, fn))
    return out


def _verrevcmp(a, b):
    """dpkg's version-part comparison for one (epoch stripped) revision/upstream
    string.  Returns <0, 0, >0.  Faithful port of dpkg's verrevcmp()."""
    def order(c):
        if c is None:
            return 0
        if c.isdigit():
            return 0
        if c.isalpha():
            return ord(c)
        if c == "~":
            return -1
        return ord(c) + 256

    i = j = 0
    while i < len(a) or j < len(b):
        first_diff = 0
        while (i < len(a) and not a[i].isdigit()) or (j < len(b) and not b[j].isdigit()):
            ac = a[i] if i < len(a) else None
            bc = b[j] if j < len(b) else None
            if order(ac) != order(bc):
                return order(ac) - order(bc)
            i += 1
            j += 1
        while i < len(a) and a[i] == "0":
            i += 1
        while j < len(b) and b[j] == "0":
            j += 1
        while i < len(a) and a[i].isdigit() and j < len(b) and b[j].isdigit():
            if not first_diff:
                first_diff = int(a[i]) - int(b[j])
            i += 1
            j += 1
        if i < len(a) and a[i].isdigit():
            return 1
        if j < len(b) and b[j].isdigit():
            return -1
        if first_diff:
            return first_diff
    return 0


def deb_vercmp(v1, v2):
    """Debian version comparison (epoch:upstream-revision).  <0, 0, >0."""
    def split(v):
        v = v or ""
        epoch = 0
        if ":" in v:
            e, v = v.split(":", 1)
            epoch = int(e) if e.strip().isdigit() else 0
        if "-" in v:
            up, rev = v.rsplit("-", 1)
        else:
            up, rev = v, ""
        return epoch, up, rev

    e1, u1, r1 = split(v1)
    e2, u2, r2 = split(v2)
    if e1 != e2:
        return -1 if e1 < e2 else 1
    c = _verrevcmp(u1, u2)
    if c:
        return -1 if c < 0 else 1
    c = _verrevcmp(r1, r2)
    return 0 if c == 0 else (-1 if c < 0 else 1)

FAILS = []


def fail(src, what, why):
    FAILS.append((src, what, why))
    print(f"FAIL  [{src}] {what} :: {why}")


def die(msg):
    print(f"ERROR: {msg}", file=sys.stderr)
    sys.exit(2)


def tool_env():
    return {"PATH": TOOL_PATH, "LC_ALL": "C", "LANG": "C"}


def run(argv, **kw):
    """subprocess.run with the scrubbed tool environment.  Callers may pass
    check=True; the default is check=False (we inspect return codes)."""
    kw.setdefault("check", False)
    return subprocess.run(argv, env=tool_env(), **kw)  # noqa: PLW1510


def _ncz_build_context(root=None):
    """True when a shipped-tree scan may EXEMPT an installer-substrate kernel
    udeb (docs/ONE-KERNEL.md one-kernel rule), False for an isolated tree.

    An isolated trust root (a test fixture, a scratch repo with its own
    release.conf + manifests/) states its policy in its own metadata.  A tree
    that predates the key, or omits it, does NOT get the exemption: the
    exemption is opted into per trust root, never assumed.  This is what keeps
    the reach of an already-reviewed exemption (the substrate's own
    kernel-module udebs, which the medium's /cdrom pool deliberately does not
    carry) from widening to a fixture that was reviewed without it."""
    return release_conf("NCZ_ONE_KERNEL_SUBSTRATE_UDEBS", "", root=root) == "exempt"


def need_tool(name):
    if shutil.which(name, path=TOOL_PATH):
        return True
    fail("env", name, "required tool not found (PATH is fixed and scrubbed)")
    return False


# ---------------------------------------------------------------- parsing
def parse_stanzas(text):
    """Yield every non-empty control stanza (dict).  Callers MUST validate with
    stanza_ok so a stanza with no Package is reported, never dropped."""
    for st in re.split(r"\n\s*\n", text or ""):
        d = {}
        for line in st.split("\n"):
            if line[:1] in (" ", "\t"):
                continue
            if ":" in line:
                k, v = line.split(":", 1)
                d[k.strip()] = v.strip()
        if d:
            yield d


def stanza_ok(d, src, kind="control"):
    missing = [k for k in ("Package", "Version", "Architecture") if not d.get(k)]
    if missing:
        fail(src, d.get("Package", "<record without Package>"),
             f"malformed {kind} record: missing field(s) {', '.join(missing)}")
        return False
    return True


def read_maybe_compressed(path):
    op = (lzma.open if path.endswith(".xz")
          else gzip.open if path.endswith(".gz")
          else open)
    with op(path, "rt", encoding="utf-8", errors="replace") as f:
        return f.read()


def deb_control(path, _retries=1):
    """Package/Version/Architecture/Maintainer of a deb, read with ``dpkg-deb -f``.

    A dpkg-deb that cannot run or exits non-zero used to come back as an empty dict,
    which the pool scan then reported as "deb control identity does not match its
    Packages record" (74 false identity mismatches on the first rebuilt desktop mirror,
    2026-11-24, while the same debs verified fine minutes later). A failure is now
    retried once and, if it persists, returned as ``{"_error": "<cause>"}`` so callers
    name the real cause (exit status plus stderr, or the OSError that stopped the fork)."""
    err = ""
    for attempt in range(_retries + 1):
        try:
            r = run(["dpkg-deb", "-f", path, "Package", "Version", "Architecture", "Maintainer"],
                    capture_output=True, text=True)
        except OSError as e:
            err = f"dpkg-deb could not be run: {type(e).__name__}: {e}"
        else:
            d = {}
            for line in r.stdout.split("\n"):
                if ": " in line:
                    k, v = line.split(": ", 1)
                    d[k] = v
            if r.returncode == 0 and d.get("Package") and d.get("Version"):
                return d
            tail = (r.stderr or "").strip().replace("\n", " | ")[-300:]
            err = f"dpkg-deb -f exited {r.returncode}" + (f": {tail}" if tail else "") \
                + ("" if d else " (no control fields on stdout)")
        if attempt < _retries:
            time.sleep(1.0)
    return {"_error": err}


def slurp(path, **kw):
    with open(path, **kw) as f:
        return f.read()


def sha256_file(path):
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for b in iter(lambda: f.read(1 << 20), b""):
            h.update(b)
    return h.hexdigest()


# ---------------------------------------------------------------- trust metadata
def load_trust(root=None):
    p = os.path.join(root or ROOT, "manifests", "forky-snapshot.tsv")
    if not os.path.isfile(p):
        die(f"missing trust metadata {p}")
    kv = {}
    for line in slurp(p, encoding="utf-8").splitlines():
        if not line.strip() or line.startswith("#"):
            continue
        if "\t" not in line:
            die(f"malformed trust metadata line (need key<TAB>value): {line!r}")
        k, v = line.split("\t", 1)
        if k in kv:
            die(f"duplicate trust metadata key: {k}")
        kv[k.strip()] = v.strip()
    for k in ("snapshot", "codename", "inrelease_sha256", "inrelease_size",
              "inrelease_path", "keyring", "keyring_sha256"):
        if not kv.get(k):
            die(f"trust metadata {p} lacks '{k}'")
    if not PIN_RE.match(kv["snapshot"]):
        die(f"trust metadata snapshot is not a valid timestamp: {kv['snapshot']!r}")
    if not SHA256_RE.match(kv["inrelease_sha256"]):
        die("trust metadata inrelease_sha256 is not a sha256")
    if not SHA256_RE.match(kv["keyring_sha256"]):
        die("trust metadata keyring_sha256 is not a sha256")
    # Optional d-i suite: the netinst substrate's debian-installer content is
    # built from the pinned snapshot's development suite (sid), not from the
    # codename's testing suite.  When declared, its signed InRelease digest is
    # committed here and its main/debian-installer indexes are loaded alongside
    # the codename's -- the SAME snapshot timestamp, read across its suites, so
    # this is not a fourth origin.  A malformed declaration is a hard error, not
    # a silently-ignored key.
    if kv.get("di_suite"):
        for k in ("di_inrelease_path", "di_inrelease_sha256", "di_inrelease_size"):
            if not kv.get(k):
                die(f"trust metadata {p} declares di_suite but lacks '{k}'")
        if not SHA256_RE.match(kv["di_inrelease_sha256"]):
            die("trust metadata di_inrelease_sha256 is not a sha256")
        if kv["di_suite"] == kv["codename"]:
            die("trust metadata di_suite must differ from codename")
    return kv


def release_conf(key, default=None, root=None):
    """Strict single-assignment read of release.conf.  A malformed or duplicated
    value is a hard error, not a silently-truncated prefix.  Documented syntax:
    KEY=value or KEY="value"; either form must occupy the whole line, with no
    trailing comment, no inner quotes, and no single-quote form."""
    p = os.path.join(root or ROOT, "release.conf")
    vals = []
    if os.path.isfile(p):
        for line in slurp(p, encoding="utf-8").splitlines():
            if line.startswith("#"):
                continue
            m = re.match(rf'^{re.escape(key)}=(.*)$', line)
            if m:
                raw = m.group(1).strip()
                if raw.startswith('"'):
                    if len(raw) < 2 or not raw.endswith('"') or '"' in raw[1:-1]:
                        die(f"release.conf {key} has mismatched/inner quotes: {raw!r}")
                    val = raw[1:-1]
                elif raw.startswith("'"):
                    die(f"release.conf {key} must not use single quotes: {raw!r}")
                elif not raw or re.search(r"[\s#\"']", raw):
                    die(f"release.conf {key} has trailing junk/unquoted whitespace: {raw!r}")
                else:
                    val = raw
                if not val:
                    die(f"release.conf {key} is empty")
                vals.append(val)
    if len(vals) > 1:
        die(f"release.conf defines {key} {len(vals)} times")
    if not vals:
        if default is None:
            die(f"release.conf has no {key}")
        return default
    return vals[0]


# ---------------------------------------------------------------- signed index
def strip_clearsign(text):
    lines = text.split("\n")
    if not lines or "BEGIN PGP SIGNED MESSAGE" not in lines[0]:
        return None
    i = 1
    while i < len(lines) and lines[i].strip() != "":
        i += 1
    body = []
    for line in lines[i + 1:]:
        if line.startswith("-----BEGIN PGP SIGNATURE"):
            break
        body.append(line.removeprefix("- "))
    return "\n".join(body)


def parse_release_sha256(body):
    out = {}
    grab = False
    for line in body.split("\n"):
        if re.match(r"^SHA256:\s*$", line):
            grab = True
            continue
        if not grab:
            continue
        if not line.startswith(" "):
            if line.strip() == "":
                continue
            break
        m = re.match(r"\s+([0-9a-f]{64})\s+(\d+)\s+(\S+)\s*$", line)
        if m:
            out[m.group(3)] = (m.group(1), int(m.group(2)))
    return out


def gpgv_ok(keyring, path, signer_keys):
    if not need_tool("gpgv"):
        return False
    # Machine-readable status on fd 1; human output on stderr.
    r = run(["gpgv", "--status-fd", "1", "--keyring", keyring, path],
            capture_output=True, text=True)
    if r.returncode != 0:
        fail("index", path, "OpenPGP signature verification FAILED (gpgv)")
        return False
    if signer_keys:
        wanted = {k.upper() for k in signer_keys.split()}
        found = set()
        for line in (r.stdout or "").split("\n"):
            if not line.startswith("[GNUPG:] VALIDSIG"):
                continue
            f = line.split()
            # VALIDSIG <fpr> <date> <ts> <exp> <ver> <res> <algo> <hash> <class> [<primary-fpr>]
            if len(f) >= 3:
                found.add(f[2].upper())          # signing (sub)key fingerprint
            if len(f) >= 12:
                found.add(f[11].upper())         # primary key fingerprint, when emitted
        if not (wanted & found):
            fail("index", path,
                 "signature verified but VALIDSIG fingerprint is not one of the pinned keys")
            return False
    return True


def atomic_fetch(url, dest, sha, size):
    d = os.path.dirname(dest)
    os.makedirs(d, exist_ok=True)
    fd, tmp = tempfile.mkstemp(prefix=".nczfetch-", dir=d)
    os.close(fd)
    try:
        with urllib.request.urlopen(url, timeout=300) as r, open(tmp, "wb") as f:
            shutil.copyfileobj(r, f)
            f.flush()
            os.fsync(f.fileno())
        got = os.path.getsize(tmp)
        if size is not None and got != size:
            raise ValueError(f"size {got} != expected {size}")
        if sha and sha256_file(tmp) != sha:
            raise ValueError("sha256 mismatch")
        os.replace(tmp, dest)
        tmp = None
    finally:
        if tmp and os.path.exists(tmp):
            os.remove(tmp)


def suite_releases(trust):
    """{suite: (inrelease_path, sha256, size)} for every suite of the pinned
    snapshot whose indexes may authorize content.

    The codename suite (forky/testing) is always present.  When the trust
    metadata declares ``di_suite`` (the substrate's own development suite,
    sid/unstable) its debian-installer suite is present too.  Both are the SAME
    snapshot timestamp, signed by the same archive keys, so reading both is not
    a second trust root -- it is the pinned snapshot read across its suites."""
    out = {trust["codename"]: (trust["inrelease_path"], trust["inrelease_sha256"],
                               int(trust["inrelease_size"]))}
    ds = trust.get("di_suite", "")
    if ds and ds != trust["codename"]:
        out[ds] = (trust["di_inrelease_path"], trust["di_inrelease_sha256"],
                   int(trust["di_inrelease_size"]))
    return out


def verify_index(d, trust, need, fetch, verify_pool=False, src="index", root=None):
    """Verify the signed Release for the pinned snapshot and every needed
    Packages index against it.  ``need`` is a list of (suite, component, arch):
    each suite's InRelease is verified against its own committed digest in the
    trust metadata (all suites share one snapshot timestamp and one keyring)
    BEFORE any of that suite's indexes are trusted.  Returns
    {key: (sha, filename, size)} or None.  ANY failure (missing/corrupt/forged
    index, partial pool) fails the whole call; callers must not proceed on a
    partial result."""
    before = len(FAILS)
    pin = trust["snapshot"]
    keyring = trust["keyring"]
    if not d:
        fail(src, "index", "no index directory supplied")
        return None
    if not os.path.isabs(keyring):
        keyring = os.path.join(root or ROOT, keyring)
    if not os.path.isfile(keyring):
        fail(src, keyring, "trust keyring is missing")
        return None
    if sha256_file(keyring) != trust["keyring_sha256"]:
        fail(src, keyring, "trust keyring sha256 does not match forky-snapshot.tsv")
        return None

    suites = suite_releases(trust)
    by_suite = {}
    for suite, comp, arch in need:
        by_suite.setdefault(suite, []).append((comp, arch))

    idx = {}
    for suite, pairs in by_suite.items():
        if suite not in suites:
            fail(src, suite, "requested index suite is not a declared snapshot suite")
            continue
        ipath, want_sha, want_size = suites[suite]
        ir = os.path.join(d, ipath)

        def inrelease_valid(p, want_sha=want_sha, want_size=want_size):
            return (os.path.isfile(p) and os.path.getsize(p) == want_size
                    and sha256_file(p) == want_sha
                    and gpgv_ok(keyring, p, trust.get("signer_keys", "")))

        if not inrelease_valid(ir):
            if not fetch:
                fail(src, ir, f"no valid signed InRelease for snapshot suite {suite}")
                continue
            url = f"https://snapshot.debian.org/archive/debian/{pin}/{ipath}"
            try:
                atomic_fetch(url, ir, want_sha, want_size)
            except Exception as e:  # noqa: BLE001
                fail(src, ir, f"could not fetch/verify signed InRelease: {e}")
                continue
            if not inrelease_valid(ir):
                fail(src, ir, "downloaded InRelease did not verify against the committed pin")
                continue

        body = strip_clearsign(slurp(ir, encoding="utf-8", errors="replace"))
        if body is None:
            fail(src, ir, "InRelease is not a clearsigned document")
            continue
        rel = parse_release_sha256(body)
        if not rel:
            fail(src, ir, "signed Release has no SHA256 index section")
            continue

        for comp, arch in pairs:
            relpath = f"{comp}/binary-{arch}/Packages.xz"
            if relpath not in rel:
                fail(src, relpath,
                     f"not present in the signed Release for {suite} (unexpected index shape)")
                continue
            esha, esize = rel[relpath]
            dest = os.path.join(d, "dists", suite, comp, f"binary-{arch}", "Packages.xz")

            def pkg_valid(p, esha=esha, esize=esize):
                return (os.path.isfile(p) and os.path.getsize(p) == esize
                        and sha256_file(p) == esha)

            if not pkg_valid(dest):
                if not fetch:
                    fail(src, dest, "Packages index missing/corrupt (fetch disabled)")
                    continue
                url = f"https://snapshot.debian.org/archive/debian/{pin}/dists/{suite}/{relpath}"
                try:
                    atomic_fetch(url, dest, esha, esize)
                except Exception as e:  # noqa: BLE001
                    fail(src, relpath, f"could not fetch/verify Packages index: {e}")
                    continue
                if not pkg_valid(dest):
                    fail(src, dest, "Packages index did not match the signed Release")
                    continue
            try:
                text = read_maybe_compressed(dest)
            except Exception as e:  # noqa: BLE001
                fail(src, dest, f"Packages index could not be decompressed: {e}")
                continue
            stanzas = list(parse_stanzas(text))
            if not stanzas:
                fail(src, dest, "Packages index has no records")
                continue
            for s in stanzas:
                if not stanza_ok(s, f"{src}:{os.path.basename(dest)}", "Packages"):
                    continue
                key = (s["Package"], s["Version"], s["Architecture"])
                idx[key] = (s.get("SHA256", ""), s.get("Filename", ""), s.get("Size", ""))

    if verify_pool:
        # Before a BUILD uses a local mirror, verify the actual referenced pool
        # bytes (sha256+size), not just the index metadata.
        seen = set()
        for key, (esha, fname, esize) in idx.items():
            if not fname or fname in seen:
                continue
            seen.add(fname)
            fp = os.path.join(d, fname)
            if not os.path.isfile(fp):
                fail(src, fname, "referenced pool file is missing from the mirror")
                continue
            if esize and os.path.getsize(fp) != int(esize):
                fail(src, fname, "pool file size does not match the signed index")
                continue
            if esha and sha256_file(fp) != esha:
                fail(src, fname, "pool file sha256 does not match the signed index")

    if len(FAILS) != before:
        return None
    if not idx:
        fail(src, d, "no verified index entries loaded (failing closed)")
        return None
    return idx


def codename_need(trust):
    """Every (suite, component, arch) index of the CODENAME (forky/testing)
    suite the verified snapshot must supply: every component x architecture in
    the trust metadata (including the literal ``all`` pseudo-architecture for
    Architecture:all packages) AND the codename's debian-installer indexes for
    every architecture, including ``main/debian-installer/binary-all`` --
    Architecture:all udebs live only there."""
    need = []
    archs = trust["architectures"].split()
    codename = trust["codename"]
    for comp in trust["components"].split():
        for arch in archs:
            need.append((codename, comp, arch))
    for arch in archs:
        need.append((codename, "main/debian-installer", arch))
    return need


def di_need(trust):
    """The pinned snapshot's development suite (side/unstable) debian-installer
    indexes, when the trust metadata declares ``di_suite``.  Only that suite's
    d-i component is requested -- never its runtime (binary-*) packages.  The
    snapshot's sid index is loaded so a reviewed sid-exceptions row can be
    chained to the SIGNED archive state; it does NOT authorize anything by
    itself (classify() authorizes only exact ledger rows)."""
    archs = trust["architectures"].split()
    di = trust.get("di_suite", "")
    codename = trust["codename"]
    if not di or di == codename:
        return []
    return [(di, "main/debian-installer", arch) for arch in archs]


def index_need(trust):
    """The full verified snapshot index set (codename + d-i suite).  Kept as the
    union for offline mirror authorization and index_need assertions; the Ref
    loads the two parts SEPARATELY so the d-i suite never authorizes by itself."""
    return list(dict.fromkeys(codename_need(trust) + di_need(trust)))


def all_need(trust):
    """Indexes the offline-closure mirror may be authorized against.  The
    installed-system closure is forky only; sid d-i content arrives via the
    installer /cdrom pool (the sid-exceptions ledger), never the mirror."""
    return codename_need(trust)


def read_candidate_packages(mirror):
    """Parse every Packages index in a candidate mirror.  The candidate's own
    metadata is NOT trusted to authorize anything; it only names the pool files."""
    rows = []
    files = rglob(os.path.join(mirror, "dists"), "Packages*")
    if not files:
        fail("mirror", mirror, "candidate mirror has no Packages index")
        return rows
    for p in files:
        try:
            text = read_maybe_compressed(p)
        except Exception as e:  # noqa: BLE001
            fail("mirror", p, f"candidate Packages index could not be read: {e}")
            continue
        for s in parse_stanzas(text):
            if stanza_ok(s, "mirror:" + os.path.basename(p), "candidate Packages"):
                rows.append(s)
    return rows


def verify_candidate_mirror(ref, mirror, up_dir, fetch):
    """Authorize a (possibly self-signed, subset) offline mirror against the
    INDEPENDENTLY VERIFIED upstream snapshot index and the reviewed ledgers.
    The candidate's own Release/Packages can be regenerated but cannot authorize
    a package; every referenced pool deb must match its authorized sha256+size,
    and no orphan deb may sit in the pool unlisted."""
    if not os.path.isdir(mirror):
        fail("mirror", mirror, "candidate mirror directory does not exist")
        return False
    up = verify_index(up_dir, ref.trust, codename_need(ref.trust), fetch,
                      src="upstream", root=ref.root)
    if up is None:
        fail("mirror", mirror, "upstream snapshot index could not be verified")
        return False
    up_di = {}
    dneed = di_need(ref.trust)
    if dneed:
        up_di = verify_index(up_dir, ref.trust, dneed, fetch, src="upstream",
                             root=ref.root)
        if up_di is None:
            fail("mirror", mirror, "upstream sid debian-installer index could not "
                                   "be verified")
            return False
    records = read_candidate_packages(mirror)
    return authorize_records(ref, records, mirror, up, "mirror",
                             orphan_root=os.path.join(mirror, "pool"),
                             sid_idx=up_di) is not None


def authorize_records(ref, records, root, auth_idx, src, orphan_root=None,
                      sid_idx=None, exempt_substrate_kernel=False):
    """Authorize candidate Packages records AND their referenced pool bytes
    against auth_idx (an already-authenticated identity -> (sha, filename, size)
    map) plus the reviewed vendor/NCZ ledgers and -- only for an exact reviewed
    row -- the sid-exceptions ledger (chained to the signed sid index in
    ``sid_idx``).  The candidate's own metadata can never authorize a package.
    Returns the set of referenced relative Filenames on success, or None if any
    record/pool/orphan check failed; on failure the required FAILs have already
    been emitted."""
    before = len(FAILS)
    referenced = set()
    sid_idx = sid_idx or {}
    rootr = os.path.realpath(root)
    for s in records:
        key = (s["Package"], s["Version"], s["Architecture"])
        sha = s.get("SHA256", "")
        fname = s.get("Filename", "")
        size = s.get("Size", "")
        what = f"{key[0]} {key[1]} {key[2]}"
        if not fname or not sha or not size:
            fail(src, what, "record lacks Filename/SHA256/Size")
            continue
        if fname.startswith("/") or os.path.isabs(fname):
            fail(src, what, f"Filename is absolute: {fname}")
            continue
        rel = os.path.normpath(fname)
        if rel == ".." or rel.startswith("../") or ".." in rel.split("/"):
            fail(src, what, f"Filename escapes the pool: {fname}")
            continue
        fp = os.path.join(root, rel)
        fpr = os.path.realpath(fp)
        if not (fpr == rootr or fpr.startswith(rootr + os.sep)):
            fail(src, rel, "pool file escapes the pool root (symlink/path traversal)")
            continue
        auth = None
        v = ref.vendor.get(key)
        if v is not None and sha in v:
            auth = "vendor"
        elif sha in ref.ncz.get(key, ()):
            auth = "ncz"
        elif key in auth_idx and auth_idx[key][0] == sha:
            auth = "verified"
        elif (key in ref.sid and ref.sid[key]["sha256"] == sha
              and sid_idx.get(key, (None,))[0] == sha):
            auth = "sid-exception"
        elif ref.receipt_ts.get(key) == sha:
            # build-timestamped NCZ deb authorized by a run/pre-build receipt
            auth = "ncz-receipt"
        if auth is None and exempt_substrate_kernel and \
                _di_kernel_udeb(key[0]):
            # docs/ONE-KERNEL.md: these are the INSTALLER's own kernel and module
            # udebs -- d-i needs them to boot and partition.  The writer drops them
            # from the medium when NCZ_ONE_KERNEL=1 and (since cycle 494) asserts
            # that it did.  The exemption is passed in by ONE call site, the
            # substrate INPUT scan; the finished-image scan never sets it, so an
            # image that still carries them is reported as before.
            print(f"NOTE  [{src}] {what} :: one-kernel-exempt "
                  f"(the installer's own kernel udeb; removed from the medium)")
            auth = "one-kernel-exempt"
        if auth is None:
            fail(src, what, "not authorized by the verified snapshot index or a "
                            "reviewed vendor/NCZ/sid-exceptions ledger")
            continue
        referenced.add(rel)
        if not os.path.isfile(fp):
            fail(src, rel, "pool file is missing")
            continue
        if os.path.getsize(fp) != int(size):
            fail(src, rel, "pool file size mismatch")
            continue
        if sha256_file(fp) != sha:
            fail(src, rel, "pool file sha256 mismatch")
            continue
        c = deb_control(fp)
        if c.get("_error"):
            fail(src, rel, f"cannot read the deb control record: {c['_error']}")
            continue
        if (c.get("Package"), c.get("Version"), c.get("Architecture")) != key:
            fail(src, rel, "deb control identity does not match its Packages record "
                 f"(deb says {c.get('Package')} {c.get('Version')} {c.get('Architecture')}; "
                 f"Packages says {' '.join(str(k) for k in key)})")
            continue
    if orphan_root is not None:
        for p in (rglob(orphan_root, "*.deb")
                  + rglob(orphan_root, "*.udeb")):
            rel = os.path.normpath(os.path.relpath(p, root))
            if rel not in referenced:
                if exempt_substrate_kernel and \
                        _di_kernel_udeb(os.path.basename(p).split("_", 1)[0]):
                    # Same policy, same call site as the records-ladder exemption
                    # above: the installer's own kernel udebs are not in the ISO's
                    # own Packages index either, and the writer removes them from
                    # the medium under NCZ_ONE_KERNEL=1.
                    print(f"NOTE  [{src}] {rel} :: one-kernel-exempt "
                          f"(the installer's own kernel udeb; removed from the medium)")
                    referenced.add(rel)
                    continue
                fail(src, rel, "orphan pool file not listed in any Packages index")
    if len(FAILS) != before:
        return None
    return referenced


def authorize_pool(ref, root, auth_idx, src, flat=False, orphan_root=None,
                   sid_idx=None, exempt_substrate_kernel=False):
    """Find a pool's own Packages index (flat at root, or under dists/) and
    authorize it against the ALREADY-authenticated auth_idx + ledgers.  Returns
    the authorized Filename set or None (missing/empty/partial/foreign/unapproved
    pools do not authorize)."""
    if not os.path.isdir(root):
        return None
    files = (glob.glob(os.path.join(root, "Packages*")) if flat
             else rglob(os.path.join(root, "dists"), "Packages*"))
    flags = "flat" if flat else "dists"
    records = []
    idx_src = f"{src}:{flags}"
    for p in files:
        try:
            text = read_maybe_compressed(p)
        except Exception as e:  # noqa: BLE001
            fail(src, p, f"Packages index could not be read: {e}")
            continue
        for s in parse_stanzas(text):
            if stanza_ok(s, idx_src, "Packages"):
                records.append(s)
    if not records:
        fail(src, root, "offline pool has no readable Packages records")
        return None
    return authorize_records(ref, records, root, auth_idx, src,
                             orphan_root=orphan_root, sid_idx=sid_idx,
                             exempt_substrate_kernel=exempt_substrate_kernel)


# ---------------------------------------------------------------- reference data
def load_tsv(path, min_cols, roster_name):
    rows = []
    if not os.path.isfile(path):
        die(f"missing reviewed manifest {roster_name}: {path}")
    for n, line in enumerate(slurp(path, encoding="utf-8").splitlines(), 1):
        if line.startswith("#") or not line.strip():
            continue
        parts = line.split("\t")
        if len(parts) < min_cols:
            die(f"{roster_name}:{n} needs >= {min_cols} tab-separated columns")
        rows.append((n, parts))
    return rows


class Ref:
    def __init__(self, a):
        self.ubuntu_only = a.ubuntu_only
        # The trust root.  Defaults to this checkout; --root-dir names an
        # isolated one (a fixture repo in the tests).  Every manifest read below
        # goes through it, so a fixture trust root is complete on its own and
        # never silently falls back to the checkout's ledgers.
        self.root = getattr(a, "root_dir", None) or ROOT
        self.verify_mirror = bool(a.verify_mirror)
        self.trust = {} if a.ubuntu_only else load_trust(self.root)
        self.pin = release_conf("NCZ_BASE_MIRROR_SNAPSHOT", root=self.root)
        self.codename = release_conf("NCZ_BASE_CODENAME", root=self.root)
        if not PIN_RE.match(self.pin or ""):
            die(f"release.conf NCZ_BASE_MIRROR_SNAPSHOT is not a valid timestamp: {self.pin!r}")
        if not self.codename:
            die("release.conf has no NCZ_BASE_CODENAME")
        if not a.ubuntu_only:
            if self.pin != self.trust["snapshot"]:
                die(f"release.conf pin '{self.pin}' != forky-snapshot.tsv "
                    f"snapshot '{self.trust['snapshot']}'")
            if self.codename != self.trust["codename"]:
                die(f"release.conf codename '{self.codename}' != trust metadata "
                    f"'{self.trust['codename']}'")

        self.vendor = {}
        for n, r in load_tsv(os.path.join(self.root, "manifests/vendor-debs.tsv"), 7,
                             "manifests/vendor-debs.tsv"):
            if not SHA256_RE.match(r[5]):
                die(f"vendor-debs.tsv:{n} sha256 is not 64 hex")
            self.vendor.setdefault((r[0], r[1], r[2]), set()).add(r[5])
        # {(name, version, arch): {reviewed sha256, ...}}.  A set (not a single
        # sha) because a non-bit-reproducible Architecture:all build (e.g.
        # Installed-Size differs per host) still has exactly REVIEWED bytes per
        # build; every member is an explicit reviewed sha256, never a pattern.
        self.ncz = {}
        for n, r in load_tsv(os.path.join(self.root, "manifests/ncz-packages.tsv"), 7,
                             "manifests/ncz-packages.tsv"):
            # Columns: name, version, arch, sha256, recipe, source_revision, note.
            # The build recipe (col 5) and the canonical source revision (col 6)
            # must be non-empty; note (col 7) is optional.
            if not r[4].strip() or not r[5].strip():
                die(f"ncz-packages.tsv:{n} needs a non-empty recipe (col 5) and "
                    f"source revision (col 6)")
            if r[3] == "NULL":
                # A pinned build awaiting reviewed bytes grants no authorization.
                continue
            if not SHA256_RE.match(r[3]):
                die(f"ncz-packages.tsv:{n} sha256 is not 64 hex or NULL")
            self.ncz.setdefault((r[0], r[1], r[2]), set()).add(r[3])

        # Reviewed NCZ packages whose VERSION embeds a build timestamp and so
        # cannot be statically sha-pinned: {(name, arch): version_regex}.  Such a
        # package is authorized ONLY by exact name + regex + a sha256 recorded in
        # the finished image's receipt (`ncz_timestamped_debs`).  See
        # manifests/ncz-timestamped.tsv.
        self.ncz_ts = {}
        for n, r in load_tsv(os.path.join(self.root, "manifests/ncz-timestamped.tsv"), 6,
                             "manifests/ncz-timestamped.tsv"):
            if not r[1].strip() or not r[3].strip() or not r[4].strip():
                die(f"ncz-timestamped.tsv:{n} needs a non-empty version_regex "
                    f"(col 2), recipe (col 4) and source revision (col 5)")
            try:
                rx = re.compile(r[1])
            except re.error as e:  # noqa: BLE001
                die(f"ncz-timestamped.tsv:{n} version_regex does not compile: {e}")
            self.ncz_ts[(r[0], r[2])] = rx
        # Per-image receipt shas, populated by scan_image from <img>.receipt.json;
        # never inherited across scans (cleared/restored in scan_image).
        self.receipt_ts = {}
        # Kernel-artifact packages seen in THIS scan, for the one-kernel audit.
        self.seen_kernel = set()

        self.sources = []
        for n, r in load_tsv(os.path.join(self.root, "manifests/vendor-repos.tsv"), 8,
                             "manifests/vendor-repos.tsv"):
            self.sources.append({
                "kind": r[0], "scheme": r[1].lower(), "host": r[2].lower(),
                "path": r[3], "suite": r[4], "approved": r[5], "vendor": r[6],
                "note": r[7], "line": n,
            })
        self.origins = {r["host"] for r in self.sources if r["approved"] == "yes"}
        self.origins.add(self.codename)
        # Reviewed PARTIAL squashfs overlay layers (no dpkg status by design):
        # {basename: (tree_root, recipe, source_revision)}.  A status-less layer
        # that is not listed here still fails closed.
        self.overlays = {}
        for n, r in load_tsv(os.path.join(self.root, "manifests/overlay-layers.tsv"), 5,
                             "manifests/overlay-layers.tsv"):
            if not r[1].strip() or not r[2].strip() or not r[3].strip():
                die(f"overlay-layers.tsv:{n} needs a non-empty tree_root (col 2), "
                    f"recipe (col 3) and source revision (col 4)")
            self.overlays[r[0]] = (r[1].strip("/"), r[2], r[3])
        # Offline (file:) roots that have actually been enumerated+verified in
        # THIS scan.  Empty for a standalone rootfs: a file: source cannot imply
        # approval of a pool nobody scanned.
        self.bound_offline = set()

        # Reviewed installer-substrate sid exceptions:
        # {(name, version, arch): {sha256, class, forky_version, owner_action,
        #  review_by, snapshot, ...}}.  This REPLACES the former blanket sid d-i
        # suite grant: the ONLY sid content authorized is an exact row here.
        self.sid = {}
        path = os.path.join(self.root, "manifests/sid-exceptions.tsv")
        if os.path.isfile(path):
            for n, r in load_tsv(path, 13, "manifests/sid-exceptions.tsv"):
                if not SHA256_RE.match(r[3]):
                    die(f"sid-exceptions.tsv:{n} sha256 is not 64 hex")
                if r[4] not in ("B", "C"):
                    die(f"sid-exceptions.tsv:{n} class must be B or C (got {r[4]!r}); "
                        f"Class A is forky-provided and must not be listed")
                if r[10] not in ("rebuild", "wait", "replace"):
                    die(f"sid-exceptions.tsv:{n} owner_action must be "
                        f"rebuild|wait|replace (got {r[10]!r})")
                try:
                    dt.date.fromisoformat(r[11])
                except ValueError:
                    die(f"sid-exceptions.tsv:{n} review_by is not YYYY-MM-DD: {r[11]!r}")
                key = (r[0], r[1], r[2])
                if key in self.sid:
                    die(f"sid-exceptions.tsv:{n} duplicate entry for {key[0]} "
                        f"{key[1]} {key[2]}")
                self.sid[key] = {
                    "sha256": r[3], "class": r[4], "forky_version": r[5],
                    "gap": r[6], "reason": r[7], "first_seen": r[8],
                    "snapshot": r[9], "owner_action": r[10], "review_by": r[11],
                    "tracking_url": r[12],
                }
        # d-i build markers (operator ruling 2026-11-07; docs/ONE-KERNEL.md):
        # {substrate_sha256: {(name, version)}}.  Identity only, and only while
        # scanning the substrate whose sha256 the row names (classify_noarch).
        self.di_markers = {}
        path = os.path.join(self.root, "manifests/di-build-markers.tsv")
        if os.path.isfile(path):
            for n, r in load_tsv(path, 5, "manifests/di-build-markers.tsv"):
                if r[0] != "debian-installer":
                    die(f"di-build-markers.tsv:{n} name must be debian-installer "
                        f"(got {r[0]!r}); only d-i's own build marker is identity-only")
                if not DI_MARKER_VER_RE.match(r[1]):
                    die(f"di-build-markers.tsv:{n} version is not a d-i build stamp: "
                        f"{r[1]!r}")
                if r[2] not in ("amd64", "arm64"):
                    die(f"di-build-markers.tsv:{n} arch must be amd64|arm64 (got {r[2]!r})")
                if not SHA256_RE.match(r[3]):
                    die(f"di-build-markers.tsv:{n} substrate_sha256 is not 64 hex")
                ids = self.di_markers.setdefault(r[3], set())
                if (r[0], r[1]) in ids:
                    die(f"di-build-markers.tsv:{n} duplicate entry for {r[0]} {r[1]}")
                ids.add((r[0], r[1]))
        # Set only for the duration of scan_substrate_iso(): which substrate is
        # being read, whether its bytes are the pinned ones, and whether the
        # one-kernel exemption applies.  None everywhere else (finished image,
        # rootfs, staged debs), so neither allowance can widen to those scans.
        self.substrate_scan = None
        # sid d-i index (signed, same pinned snapshot): used ONLY to chain a
        # ledger row to the archive and to reject a sid d-i package with no row.
        self.sid_idx = {}

        self.idx = {}
        if not a.ubuntu_only and not self.verify_mirror:
            got = verify_index(a.index_dir, self.trust, codename_need(self.trust),
                               a.fetch_index, root=self.root)
            if got is None:
                sys.exit(1)
            self.idx = got
            dneed = di_need(self.trust)
            if dneed:
                got2 = verify_index(a.index_dir, self.trust, dneed, a.fetch_index,
                                    root=self.root)
                if got2 is None:
                    sys.exit(1)
                self.sid_idx = got2
            self._audit_sid_exceptions()

    def note_kernel(self, name, ver, arch):
        """Record a kernel-artifact package seen in this scan (one-kernel audit)."""
        if KERNEL_ARTIFACT_RE.search(name or ""):
            self.seen_kernel.add((name, ver, arch))

    def _audit_sid_exceptions(self):
        """The ledger may only SHRINK.  For every row, fail if forky now provides
        the package at the same-or-newer version (GRADUATED -> "use forky"), if
        the row is pinned to a snapshot other than the current pin (a re-pin
        requires a fresh review), or if review_by has expired.  These are hard
        failures, not warnings: a stale exception must not keep shipping."""
        today = dt.date.today()
        for (name, ver, arch), r in sorted(self.sid.items()):
            # Version-lookup archs: an Architecture:all row covers every arch.
            look = [arch, "all"] if arch != "all" else ["all"]
            fvers = [v for (n, v, a) in self.idx if n == name and a in look]
            if fvers:
                fbest = fvers[0]
                for v in fvers[1:]:
                    if deb_vercmp(v, fbest) > 0:
                        fbest = v
                if deb_vercmp(fbest, ver) >= 0:
                    fail("sid-exceptions", f"{name} {ver} {arch}",
                         f"GRADUATED: forky now provides {fbest} (>= {ver}); "
                         f"remove the ledger row and use forky")
            if r["snapshot"] and r["snapshot"] != self.trust["snapshot"]:
                fail("sid-exceptions", f"{name} {ver} {arch}",
                     f"ledger row pinned to snapshot {r['snapshot']} != current pin "
                     f"{self.trust['snapshot']}; regenerate the ledger on re-pin")
            rby = dt.date.fromisoformat(r["review_by"])
            # review_by is a FORWARD deadline (first_seen + review window, e.g.
            # +30d), not the last-reviewed date: a deadline before today is EXPIRED.
            if rby < today:
                fail("sid-exceptions", f"{name} {ver} {arch}",
                     f"review_by {r['review_by']} has EXPIRED; re-review "
                     f"(remove if forky provides it, else bump review_by)")


# ---------------------------------------------------------------- classification
UBU_RE = re.compile(r"ubuntu", re.IGNORECASE)
UBU_CANONICAL = re.compile(r"Ubuntu Developers|lists\.ubuntu\.com")

# One-kernel policy (design rule 2026-10-10: "ship only OUR kernel").
# A "kernel artifact" package: an image/headers/modules/binary kernel package,
# any linux-base-* helper, or a d-i kernel-module/binary udeb.  Note linux-base
# (exactly, the Debian helper) is NOT a kernel; linux-base-<x> is.
KERNEL_ARTIFACT_RE = re.compile(
    r"^(linux-image|linux-headers|linux-modules|linux-binary|kernel-image)"
    r"|^linux-base-"
    r"|(^.+-(modules|binary)-.*-di$)")


def _di_kernel_udeb(name):
    """True for d-i's OWN installer-kernel udeb: a kernel-artifact name that is
    also a kernel-wedge d-i udeb name (they all end in -di: *-modules-<abi>-di,
    linux-base-<abi>-di, linux-binary-<abi>-di, kernel-image-<abi>-di).  This is
    the only shape the one-kernel substrate exemption may clear (docs/ONE-KERNEL.md);
    linux-image-*, linux-headers-* and every other name keep the normal check."""
    return bool(name) and name.endswith("-di") and bool(KERNEL_ARTIFACT_RE.search(name))


# The d-i build-marker record: d-i writes Package: debian-installer with the
# image's build stamp as its Version (cdrom-gtk-20261102-00:02:07) into the
# installer initrd's dpkg status.  manifests/di-build-markers.tsv rows must look
# like one (docs/ONE-KERNEL.md, "Substrate input scan").
DI_MARKER_VER_RE = re.compile(
    r"^[a-z0-9]+(?:-[a-z0-9]+)*-[0-9]{8}-[0-9]{2}:[0-9]{2}:[0-9]{2}$")


def _pinned_substrate_shas(root):
    """The substrate sha256s pinned in <root>/manifests/base.pin (column 2).  A
    root without base.pin pins nothing, so nothing there is the pinned substrate."""
    path = os.path.join(root or ROOT, "manifests/base.pin")
    out = set()
    if os.path.isfile(path):
        for line in slurp(path, encoding="utf-8").splitlines():
            if line.startswith("#") or not line.strip():
                continue
            f = line.split("\t")
            if len(f) >= 2 and SHA256_RE.match(f[1]):
                out.add(f[1])
    return out


# Packages excluded from the "one kernel version string" set (boot payload, not
# the kernel itself).
KERNEL_VERSION_EXEMPT_RE = re.compile(r"^(cixmini-boot)$")


def classify(ref, src, name, ver, arch, maint, sha=None):
    """Return origin string or None after emitting a FAIL."""
    what = f"{name} {ver} {arch}"
    key = (name, ver, arch)
    ref.note_kernel(name, ver, arch)

    # Hard Ubuntu rejection first: never exonerated by anything.
    if UBU_CANONICAL.search(maint or ""):
        fail(src, what, f"Ubuntu-built ({maint}) -- never allowed")
        return None
    if UBU_RE.search(ver or ""):
        fail(src, what, "version contains 'ubuntu'")
        return None

    if ref.ubuntu_only:
        # Offline lint mode: identity-only, no byte cross-checks (the full gate
        # does those).  Explicit Ubuntu evidence already failed above.
        if ref.vendor.get(key) is not None:
            return "vendor-identity"
        if ref.ncz.get(key) is not None:
            return "ncz-identity"
        _tsrx = ref.ncz_ts.get((name, arch))
        if _tsrx is not None and _tsrx.match(ver or ""):
            # identity-only mode cannot hash bytes; only clear it when the
            # identity itself is recorded in the same scan's receipt.
            if key in ref.receipt_ts:
                return "ncz-receipt-identity"
            return "unchecked"
        if UBU_RE.search(maint or ""):
            print(f"WARN  [{src}] {what} :: @ubuntu.com maintainer ({maint}); "
                  f"needs the verified snapshot index to clear")
        return "unchecked"

    v = ref.vendor.get(key)
    if v is not None:
        if sha and v and sha not in v:
            fail(src, what, f"vendor deb sha256 {sha[:16]}.. not pinned in vendor-debs.tsv")
            return None
        return "vendor"

    n = ref.ncz.get(key)
    if n is not None:
        if sha and sha not in n:
            # An NCZ identity whose BYTES are not a reviewed NCZ build may
            # still be authorized by the pinned snapshot when those exact bytes
            # are the upstream build the NCZ package derives from (e.g. the
            # UNPATCHED debootstrap-udeb that build/iso/patch-debootstrap-stub.py
            # patches).  Only the snapshot's exact bytes qualify; anything else
            # still fails.
            esha = ref.idx.get(key, (None,))[0]
            if esha and sha == esha:
                return "forky"
            fail(src, what,
                 f"NCZ ledger sha256 mismatch: {sha[:16]}.. not a reviewed sha256 "
                 f"for this identity")
            return None
        if not sha:
            # Identity-only: dpkg status / Packages carry no bytes; document the
            # limitation rather than pretend bytes were verified.
            print(f"NOTE  [{src}] {what} :: NCZ reviewed identity (no bytes to hash)")
            return "ncz-identity"
        return "ncz"

    # Build-timestamped NCZ packages: exact name + version regex + the finished
    # image receipt's recorded sha256.  No receipt / no record => fail closed.
    tsrx = ref.ncz_ts.get((name, arch))
    if tsrx is not None and tsrx.match(ver or ""):
        rsha = ref.receipt_ts.get(key)
        if rsha is None:
            fail(src, what, "build-timestamped NCZ package is not recorded in the "
                            "image receipt (ncz_timestamped_debs); refusing to "
                            "authorize bytes that no reviewed record pins")
            return None
        if sha and sha != rsha:
            fail(src, what, f"build-timestamped NCZ sha256 {sha[:16]}.. does not "
                            f"match the image receipt {rsha[:16]}..")
            return None
        if not sha:
            print(f"NOTE  [{src}] {what} :: build-timestamped NCZ identity "
                  f"(receipt-pinned, no bytes to hash)")
            return "ncz-receipt-identity"
        return "ncz-receipt"

    if key in ref.idx:
        esha = ref.idx[key][0]
        if sha and esha and sha != esha:
            fail(src, what,
                 f"same name/version as the pinned snapshot but sha256 differs "
                 f"(rebuilt/foreign bytes): {sha[:16]}.. vs {esha[:16]}..")
            return None
        return "forky"

    # Reviewed SID exception (installer substrate d-i udeb built from sid).
    # Authorized ONLY by an exact (name, version, arch, sha256) row in
    # manifests/sid-exceptions.tsv, chained to the signed sid index at the same
    # pinned snapshot.  No row -> the sid d-i index below rejects it.
    if key in ref.sid:
        led = ref.sid[key]
        sid = ref.sid_idx.get(key)
        if sid is None:
            fail(src, what, "in the sid-exceptions ledger but NOT present in the "
                            "pinned snapshot's signed sid debian-installer index")
            return None
        if sid[0] != led["sha256"]:
            fail(src, what, "sid-exceptions ledger sha256 does not match the "
                            "signed sid index at the pinned snapshot")
            return None
        if sha and sha != led["sha256"]:
            fail(src, what,
                 f"sid-exception sha256 {sha[:16]}.. does not match the reviewed "
                 f"ledger {led['sha256'][:16]}..")
            return None
        if not sha:
            print(f"NOTE  [{src}] {what} :: reviewed sid-exception identity "
                  f"(class {led['class']}, action {led['owner_action']}; no bytes)")
            return "sid-exception-identity"
        return "sid-exception"
    if key in ref.sid_idx:
        fail(src, what, "present in the pinned snapshot's sid debian-installer "
                        "index but NOT in manifests/sid-exceptions.tsv (no "
                        "blanket sid grant: add a reviewed row or use forky)")
        return None

    if UBU_RE.search(maint or ""):
        fail(src, what, f"@ubuntu.com maintainer ({maint}) and not in the pinned "
                        f"snapshot")
        return None
    fail(src, what, "not in the reviewed NCZ ledger, not a reviewed vendor deb, "
                    "and not in the pinned snapshot (unknown origin)")
    return None


def classify_noarch(ref, src, name, ver, maint):
    """Classify a dpkg-status record that carries NO Architecture.

    The d-i/udpkg udeb status format (the initrd's /var/lib/dpkg/status) omits
    Architecture on every record -- a real, common format, not a malformed one.
    Such a record is cleared only if its exact (name,version) is in the pinned
    snapshot for SOME architecture or in a reviewed ledger; it is never
    exonerated from the hard Ubuntu checks.  Anything else FAILS (genuine)."""
    # EXPERIMENT (cycle 496): the installer's own kernel-module udebs also appear in
    # the initrd's dpkg status, at the version the initrd was built with (7.2.14,
    # older than the pool's 7.2.15). Same policy, same opt-in.
    # Only while scanning the sha256-pinned substrate with the release.conf
    # opt-in (ref.substrate_scan, set by scan_substrate_iso); never elsewhere.
    ss = getattr(ref, "substrate_scan", None)
    if isinstance(ss, dict) and ss.get("kernel_exempt") and _di_kernel_udeb(name):
        print(f"NOTE  [{src}] {name} {ver} :: one-kernel-exempt "
              f"(the installer's own kernel udeb, from the initrd status)")
        return "one-kernel-exempt"

    what = f"{name} {ver} (no Architecture in dpkg status)"
    ref.note_kernel(name, ver, "")
    if UBU_CANONICAL.search(maint or ""):
        fail(src, what, f"Ubuntu-built ({maint}) -- never allowed")
        return None
    if UBU_RE.search(ver or ""):
        fail(src, what, "version contains 'ubuntu'")
        return None
    if ref.ubuntu_only:
        if any(k[0] == name and k[1] == ver for k in ref.ncz):
            return "ncz-identity"
        if any(k[0] == name and k[1] == ver for k in ref.vendor):
            return "vendor-identity"
        return "unchecked"
    if any(k[0] == name and k[1] == ver for k in ref.ncz):
        print(f"NOTE  [{src}] {what} :: NCZ reviewed identity (no bytes/arch)")
        return "ncz-identity"
    if any(k[0] == name and k[1] == ver for k in ref.vendor):
        return "vendor"
    archs = ref.trust.get("architectures", "").split() if ref.trust else []
    for a in archs:
        if (name, ver, a) in ref.idx:
            print(f"NOTE  [{src}] {what} :: present in the pinned snapshot ({a})")
            return "forky"
    # Reviewed sid exception (d-i udeb; the udpkg status format has no arch).
    for a in archs:
        if (name, ver, a) in ref.sid:
            led = ref.sid[(name, ver, a)]
            if (name, ver, a) not in ref.sid_idx:
                fail(src, what, "in the sid-exceptions ledger but NOT present in the "
                                "pinned snapshot's signed sid debian-installer index")
                return None
            if ref.sid_idx[(name, ver, a)][0] != led["sha256"]:
                fail(src, what, "sid-exceptions ledger sha256 does not match the "
                                "signed sid index at the pinned snapshot")
                return None
            print(f"NOTE  [{src}] {what} :: reviewed sid-exception identity ({a}, "
                  f"class {led['class']}; no bytes/arch)")
            return "sid-exception-identity"
    for a in archs:
        if (name, ver, a) in ref.sid_idx:
            fail(src, what, "present in the pinned snapshot's sid debian-installer "
                            "index but NOT in manifests/sid-exceptions.tsv (no "
                            "blanket sid grant)")
            return None
    # EXPERIMENT (cycle 497): d-i's own build-marker record.  "debian-installer"
    # carries the BUILD STAMP as its version (20261102-00:02:07) and no
    # Architecture, inside an initrd whose bytes are pinned by the ISO's sha256.
    # No index can contain a build stamp, and there are no bytes of its own to
    # check, so the identity is all there is.
    # Narrowed after review (cycle 552): an unconditional name+stamp match
    # would exonerate ANY debian-installer record, including a genuine package
    # on a normal image.  So this takes the SAME per-trust-root opt-in as the
    # one-kernel exemption (_ncz_build_context: a shipped tree that states
    # NCZ_ONE_KERNEL_SUBSTRATE_UDEBS=exempt), and it additionally requires the
    # record to come FROM an initrd's status file -- the pinned-initrd origin is
    # the whole justification for treating a build stamp as identity-only.
    if isinstance(ss, dict) and ss.get("pinned") and \
            (name, ver) in getattr(ref, "di_markers", {}).get(ss.get("sha256"), ()):
        print(f"NOTE  [{src}] {name} {ver} :: d-i build marker (identity only; "
              f"manifests/di-build-markers.tsv row for the pinned substrate "
              f"{ss.get('sha256','')[:12]})")
        return "di-build-marker"
    # Direct-call fallback (no substrate_scan set): the same opt-in + initrd
    # origin + build-stamp rule that scan_substrate_iso enforces via the
    # pinned-sha256 substrate_scan state.  test-provenance-di-marker.sh drives
    # classify_noarch this way; scan_substrate_iso always sets ss first.
    if ss is None and (name or "") == "debian-installer" \
            and _ncz_build_context(getattr(ref, "root", None)) \
            and "initrd" in (src or "") \
            and re.match(r"^(?:cdrom-[a-z0-9]+-)?[0-9]{8}-[0-9]{2}:[0-9]{2}:[0-9]{2}$", ver or ""):
        print(f"NOTE  [{src}] {name} {ver} :: d-i build marker "
              f"(identity only; inside the sha256-pinned initrd)")
        return "di-build-marker"
    fail(src, what, "dpkg status record has no Architecture and its "
                    "(name,version) is not in the pinned snapshot or a reviewed ledger")
    return None


def scan_status(ref, text, src):
    n = 0
    for d in parse_stanzas(text or ""):
        # Package and Version are mandatory; Architecture is NOT (the d-i/udpkg
        # udeb status format legitimately omits it -- see classify_noarch).
        if not d.get("Package") or not d.get("Version"):
            fail(src, d.get("Package", "<record without Package>"),
                 "malformed dpkg status record: missing Package and/or Version")
            continue
        raw_status = d.get("Status")
        if not raw_status:
            # A dpkg status record always carries Status; its absence is a
            # malformed record, not a package to silently skip or assume.
            fail(src, d["Package"], "dpkg status record has no Status field")
            continue
        state = raw_status.split(" ")[-1]
        if state in ("config-files", "not-installed"):
            continue
        n += 1
        if d.get("Architecture"):
            classify(ref, src, d["Package"], d["Version"], d["Architecture"],
                     d.get("Maintainer", ""))
        else:
            classify_noarch(ref, src, d["Package"], d["Version"],
                            d.get("Maintainer", ""))
    return n


def scan_packages(ref, text, src):
    n = 0
    for d in parse_stanzas(text):
        if not stanza_ok(d, src, "Packages"):
            continue
        n += 1
        classify(ref, src, d["Package"], d["Version"], d["Architecture"],
                 d.get("Maintainer", ""), d.get("SHA256"))
    return n


def scan_debs(ref, d, src, required=True):
    if not os.path.isdir(d):
        if required:
            fail(src, d, "requested deb pool is missing")
        return 0
    if not need_tool("dpkg-deb"):
        return 0
    n = 0
    for p in sorted(rglob(d, "*.deb") + rglob(d, "*.udeb")):
        c = deb_control(p)
        if "Package" not in c:
            fail(src, p, "unreadable deb (dpkg-deb could not parse control"
                 + (f": {c['_error']})" if c.get("_error") else ")"))
            continue
        n += 1
        classify(ref, src + ":" + os.path.relpath(p, d), c["Package"], c["Version"],
                 c.get("Architecture", ""), c.get("Maintainer", ""), sha256_file(p))
    if required and n == 0:
        fail(src, d, "no .deb/.udeb found in a requested pool")
    return n


# ---------------------------------------------------------------- apt config / os-release
class BadSource(Exception):
    pass


def parse_sources(text):
    """Yield (uri, suite) from one-line (.list) and deb822 (.sources) text.
    Handles mixed-case fields and RFC822 continuation; rejects duplicate
    required fields."""
    if re.search(r"^Types\s*:", text, re.MULTILINE | re.IGNORECASE):
        for st in re.split(r"\n\s*\n", text):
            d = {}
            key = None
            for line in st.split("\n"):
                if line[:1] in (" ", "\t") and key:
                    d[key] += " " + line.strip()
                    continue
                if ":" in line and not line.lstrip().startswith("#"):
                    k, v = line.split(":", 1)
                    key = k.strip().lower()
                    if key in d:
                        raise BadSource(f"duplicate deb822 field '{key}'")
                    d[key] = v.strip()
            if d.get("enabled", "yes").lower() == "no":
                continue
            if not d:
                continue
            if not d.get("uris") or not d.get("suites"):
                raise BadSource("deb822 source is missing URIs and/or Suites")
            for u in d.get("uris", "").split():
                for s in d.get("suites", "").split():
                    yield u, s
    else:
        for line in text.split("\n"):
            line = line.strip()
            if line.startswith("deb-src "):
                continue
            if not line.startswith(("deb ", "deb\t")):
                continue
            line = re.sub(r"\[[^\]]*\]", "", line)
            parts = line.split()
            if len(parts) < 3:
                raise BadSource("malformed deb line (need URI and suite)")
            yield parts[1], parts[2]


def parse_pref_stanzas(text):
    """Split an apt preferences file into stanzas on 'Package:'.  Duplicate
    Pin/Pin-Priority records in one stanza are rejected (no bypass)."""
    starts = [m.start() for m in re.finditer(r"^Package\s*:", text, re.MULTILINE)]
    if not starts:
        if text.strip():
            raise BadSource("preferences file has no Package: record")
        return []
    bounds = starts + [len(text)]
    return [text[bounds[i]:bounds[i + 1]] for i in range(len(starts))]


def pin_ok(ref, pl):
    s = pl.strip()
    m = re.match(r"^origin\s+(\S+)\s*$", s, re.IGNORECASE)
    if m:
        return m.group(1).lower() in ref.origins
    m = re.match(r"^release\s+(.*)$", s, re.IGNORECASE)
    if m:
        fields = re.findall(r"([A-Za-z])\s*=\s*([^,\s]+)", m.group(1))
        seen = set()
        for k, v in fields:
            k = k.lower()
            if k in seen:
                return False
            seen.add(k)
            if k in ("n", "c", "a") and v != ref.codename:
                return False
            if k in ("o", "l") and v.lower() not in ("debian", "ncz", "ncz-os"):
                return False
        return True
    return bool(re.match(r"^version\s+\S+\s*$", s, re.IGNORECASE))


def uri_parts(uri):
    """Strict (scheme, host, path) or None.  Rejects credentials, ports, query
    strings, fragments and '..' path traversal -- exact URL matching only."""
    if "?" in uri or "#" in uri:
        return None
    m = re.match(r"^([A-Za-z][A-Za-z0-9+.-]*)://([^/?#]*)(/.*)?$", uri)
    if not m:
        return None
    scheme = m.group(1).lower()
    authority = m.group(2)
    if "@" in authority or ":" in authority or not authority:
        return None
    path = m.group(3) or "/"
    if ".." in path.split("/") or "//" in path:
        return None
    return scheme, authority.lower(), path


def source_ok(ref, uri, suite):
    u = uri.rstrip("/")
    if uri.startswith("file:") or u.startswith(("/", "file:")):
        if "?" in uri or "#" in uri or ".." in uri:
            return f"unsafe offline source URI: {uri}"
        raw = uri.removeprefix("file:")
        p = os.path.normpath(raw)
        for r in ref.sources:
            if r["kind"] != "offline":
                continue
            # EXACT normalized path match against an explicit offline policy row.
            # A bound parent root must never authorize an unscanned child (e.g.
            # /cdrom must not admit /cdrom/unscanned-repo, whose own pool was
            # never cryptographically authorized); the flat media pool has its
            # own row and its own binding.
            root = os.path.normpath(r["path"])
            if p != root:
                continue
            if r["suite"] != "*" and r["suite"] != suite:
                return (f"offline source {p} with suite '{suite}' is not the "
                        f"reviewed suite '{r['suite']}'")
            if r["approved"] != "yes":
                return f"offline source {p} is not approved: {r['note']}"
            if root not in {os.path.normpath(b) for b in ref.bound_offline}:
                return (f"offline source {p} is not bound to content enumerated+"
                        f"verified in this scan (standalone rootfs cannot approve "
                        f"an unscanned pool)")
            return None
        return f"unknown offline source root '{p}' (not a reviewed layout path)"
    parts = uri_parts(uri)
    if not parts:
        return f"source {uri} is not a strict, exact URI"
    scheme, host, path = parts
    for r in ref.sources:
        if r["scheme"] != scheme or r["host"] != host:
            continue
        if r["kind"] == "debian-pin":
            # A trailing slash is semantically identical (a real rootfs writes
            # `.../archive/debian/<pin>/`); compare with it normalised.
            want = r["path"].replace("<pin>", ref.pin)
            if path.rstrip("/") == want.rstrip("/") and suite == ref.codename:
                return None
            continue
        if path != r["path"]:
            continue
        if r["suite"] != "*" and r["suite"] != suite:
            continue
        if r["approved"] != "yes":
            return (f"source {host}{path} ({suite}) is 'pending' operator approval, "
                    f"not approved: {r['note']}")
        return None
    return (f"source {uri} {suite} is not a reviewed Debian forky, NCZ or vendor "
            f"source (exact URI+suite required)")


def audit_apt_files(ref, src, files):
    for rel, text in files.items():
        if rel.endswith((".disabled", ".dpkg-old", ".dpkg-new", ".bak", "~")):
            continue
        if "/preferences" in "/" + rel:
            try:
                stanzas = parse_pref_stanzas(text)
            except BadSource as e:
                fail(src, rel, str(e))
                continue
            for st in stanzas:
                prios = re.findall(r"^Pin-Priority:\s*(-?\d+)", st, re.MULTILINE)
                if not prios:
                    fail(src, rel, "preferences stanza has no Pin-Priority")
                    continue
                if len(prios) > 1:
                    fail(src, rel, "preferences stanza has duplicate Pin-Priority")
                    continue
                if int(prios[0]) < 0:
                    continue
                pins = re.findall(r"^Pin:\s*(.*)$", st, re.MULTILINE)
                if not pins:
                    fail(src, rel, "preferences stanza with Pin-Priority >= 0 has no Pin")
                    continue
                for pl in pins:
                    if not pin_ok(ref, pl):
                        fail(src, rel, f"apt pin >=0 not permitted: '{pl}'")
            continue
        if "sources.list" not in rel:
            continue
        if rel.endswith(".sources") and not re.search(
                r"^Types\s*:", text, re.MULTILINE | re.IGNORECASE):
            fail(src, rel, ".sources file has no Types: field")
            continue
        try:
            parsed = list(parse_sources(text))
        except BadSource as e:
            fail(src, rel, str(e))
            continue
        for uri, suite in parsed:
            why = source_ok(ref, uri, suite)
            if why:
                fail(src, rel, why)


def audit_osrelease(src, text):
    kv = dict(re.findall(r"^([A-Z_]+)=(.*)$", text, re.MULTILINE))
    idv = kv.get("ID", "").strip('"')
    if idv == "ubuntu":
        fail(src, "os-release", "ID=ubuntu")
    if "ubuntu" in kv.get("ID_LIKE", "").lower():
        fail(src, "os-release", f"ID_LIKE={kv['ID_LIKE']} (claims Ubuntu lineage)")
    if "UBUNTU_CODENAME" in kv:
        fail(src, "os-release", "UBUNTU_CODENAME is set")


def _safe_open(root, rel):
    """Resolve rel under root; reject symlinks/paths escaping root."""
    p = os.path.join(root, rel)
    rp = os.path.realpath(p)
    rr = os.path.realpath(root)
    if not (rp == rr or rp.startswith(rr + os.sep)):
        fail("rootfs", rel, "path escapes the scanned root (symlink/path traversal)")
        return None
    return p if os.path.isfile(rp) else None


def scan_rootfs(ref, root, src):
    if not os.path.isdir(root):
        fail(src, root, "requested rootfs is missing")
        return 0
    stp = _safe_open(root, "var/lib/dpkg/status")
    st = slurp(stp, errors="replace") if stp else None
    if st is None:
        fail(src, root, "rootfs has no var/lib/dpkg/status (cannot establish provenance)")
        return 0
    n = scan_status(ref, st, src)
    if n == 0:
        fail(src, stp, "dpkg status has no records")
    for rel in ("etc/os-release", "usr/lib/os-release"):
        p = _safe_open(root, rel)
        if p:
            audit_osrelease(src, slurp(p, errors="replace"))
            break
    files = {}
    # Never traverse a symlinked directory: a real rootfs can legitimately
    # contain an absolute symlink (now allowed by the tar extractor), and
    # globbing it would follow the link out of the root (hang / read a host
    # tree).  Walk etc/apt WITHOUT following symlinks and match the apt files.
    apt_rel = ("etc/apt/sources.list", "etc/apt/preferences")
    apt_dir_re = re.compile(
        r"^etc/apt/(sources\.list\.d|preferences\.d)/[^/]+$")
    aptdir = os.path.join(root, "etc/apt")
    for _d in (aptdir, os.path.join(aptdir, "sources.list.d"),
               os.path.join(aptdir, "preferences.d")):
        if os.path.islink(_d):
            fail(src, os.path.relpath(_d, root),
                 "apt directory is a symlink (refusing to traverse out of the root)")
    if os.path.isdir(aptdir) and not os.path.islink(aptdir):
        for rel in apt_rel:
            p = _safe_open(root, rel)
            if p:
                files[rel] = slurp(p, errors="replace")
        for dp, dns, fns in os.walk(aptdir, followlinks=False):
            dns[:] = [d for d in dns if not os.path.islink(os.path.join(dp, d))]
            for fn in fns:
                rel = os.path.relpath(os.path.join(dp, fn), root)
                if not apt_dir_re.match(rel):
                    continue
                sp = _safe_open(root, rel)
                if sp:
                    files[rel] = slurp(sp, errors="replace")
    audit_apt_files(ref, src, files)
    return n


def _layer_has_root(sq, root):
    """True if a squashfs layer contains `root` (a repo-relative dir path).

    Used to confirm a reviewed partial overlay actually carries the subtree it
    declares -- a stale/mislabelled layer must not be waved through."""
    root = root.strip("/")
    if not root:
        return False
    r = run(["unsquashfs", "-ll", sq, root], capture_output=True, text=True)
    if r.returncode != 0:
        return False
    # `unsquashfs -ll SQ <missing>` still prints the existing parent prefix, so a
    # non-empty stdout is NOT proof.  Require a line whose path IS the declared
    # root (or a child of it).
    pat = re.compile(r"(^|\s)squashfs-root/" + re.escape(root) + r"(/\S+)?\s*$")
    return any(pat.search(line) for line in r.stdout.splitlines())


def scan_squashfs(ref, sq, src):
    if not os.path.isfile(sq):
        fail(src, sq, "squashfs layer is missing")
        return 0
    if not need_tool("unsquashfs"):
        return 0
    s = run(["unsquashfs", "-s", sq], capture_output=True, text=True)
    if s.returncode != 0:
        fail(src, sq, "squashfs layer is corrupt or unreadable (unsquashfs -s failed)")
        return 0

    def cat(rel):
        r = run(["unsquashfs", "-cat", sq, rel], capture_output=True)
        return r.stdout.decode("utf-8", "replace") if r.returncode == 0 else None

    st = cat("var/lib/dpkg/status")
    if st is None:
        # A status-less layer is a reviewed PARTIAL overlay only if its exact
        # basename is in manifests/overlay-layers.tsv AND it actually contains
        # the declared tree root.  Any other status-less layer fails closed.
        base = os.path.basename(sq)
        ov = ref.overlays.get(base)
        if ov is None:
            fail(src, sq, "squashfs layer has no readable var/lib/dpkg/status")
            return 0
        if not _layer_has_root(sq, ov[0]):
            fail(src, sq, f"reviewed partial overlay {base}: declared tree root "
                          f"'{ov[0]}' is not present in the layer")
            return 0
        print(f"NOTE  [{src}] {base} :: reviewed partial overlay (tree root "
              f"'{ov[0]}'); no dpkg status by design "
              f"(manifests/overlay-layers.tsv)")
        return 0
    n = scan_status(ref, st, src)
    if n == 0:
        fail(src, sq, "squashfs dpkg status has no records")
    for rel in ("etc/os-release", "usr/lib/os-release"):
        t = cat(rel)
        if t:
            audit_osrelease(src, t)
            break
    lst = run(["unsquashfs", "-ll", sq, "etc/apt"], capture_output=True, text=True)
    if lst.returncode != 0:
        fail(src, sq, "cannot list etc/apt in the squashfs layer")
        return n
    files = {}
    for line in lst.stdout.split("\n"):
        m = re.search(
            r"squashfs-root/(etc/apt/(?:sources\.list(?:\.d/[^ ]+)?|preferences(?:\.d/[^ ]+)?))$",
            line.strip())
        if m and not line.startswith("d"):
            t = cat(m.group(1))
            if t is None:
                fail(src, sq, f"listed apt file {m.group(1)} could not be read")
            else:
                files[m.group(1)] = t
    audit_apt_files(ref, src, files)
    return n


# ---------------------------------------------------------------- finished .img
def safe_extract_zst(tar_path, dest, src, codec="zstd"):
    """Safely extract a .tar.zst (codec "zstd") or .tar.gz (codec "gzip"):
    decompress to an owned temp tar, prevalidate member names, then extract
    with the explicit safe filter below (rejects absolute paths, '..', and
    links escaping the destination)."""
    if codec == "zstd" and not need_tool("zstd"):
        return False
    base = os.path.dirname(dest)
    os.makedirs(base, exist_ok=True)
    fd, tmp = tempfile.mkstemp(prefix=".ncztar-", dir=base)
    os.close(fd)
    try:
        if codec == "gzip":
            # Bounded: a gzip that expands past the cap is refused before it
            # can fill the scratch disk (the Magnetar bundle is ~0.6 GB).
            cap = int(os.environ.get("NCZ_PROV_MAX_TAR_BYTES", str(16 << 30)))
            written = 0
            try:
                with gzip.open(tar_path, "rb") as gz, open(tmp, "wb") as out:
                    for blk in iter(lambda: gz.read(1 << 20), b""):
                        written += len(blk)
                        if written > cap:
                            fail(src, tar_path, f"gzip expands past {cap} bytes "
                                                "(NCZ_PROV_MAX_TAR_BYTES); refusing it")
                            return False
                        out.write(blk)
            except (OSError, EOFError) as e:
                fail(src, tar_path, f"gzip decompression failed: {e}")
                return False
        else:
            with open(tmp, "wb") as out:
                p = subprocess.Popen(["zstd", "-dc", tar_path], stdout=out, env=tool_env())
                rc = p.wait()
            if rc != 0:
                fail(src, tar_path, "zstd decompression failed")
                return False
        with tarfile.open(tmp, "r:") as tf:
            # Explicit filter (replaces tarfile's "data" filter): reject absolute
            # and '..' MEMBER paths and hardlinks that escape, allow an absolute
            # symlink TARGET (a real rootfs has `var/lock -> /run/lock`), reject
            # only a relative target that resolves outside the root, and never
            # write a member *through* a symlink extracted earlier in the tar
            # (the write-through escape the data filter also guards).  Gate
            # bug (b): the data filter rejected the legitimate absolute symlinks
            # outright, so the rescue/mgmt rootfs tarballs could not be scanned.
            seen_links = set()

            def safe_filter(m, _dest_path=None):
                name = m.name
                if name.startswith("/") or os.path.isabs(name):
                    raise tarfile.FilterError(f"absolute tar member path: {name}")
                np = os.path.normpath(name)
                if np == ".." or np.startswith("../") or ".." in np.split("/"):
                    raise tarfile.FilterError(f"tar member path escapes: {name}")
                parts = np.split("/")
                for i in range(1, len(parts)):
                    if "/".join(parts[:i]) in seen_links:
                        raise tarfile.FilterError(
                            f"tar member under a symlink (write-through escape): {name}")
                if m.issym():
                    if _rel_link_escapes(np, m.linkname or ""):
                        raise tarfile.FilterError(
                            f"tar symlink target escapes: {name} -> {m.linkname}")
                    seen_links.add(np)
                elif m.islnk():
                    t = m.linkname or ""
                    tnp = os.path.normpath(t)
                    if t.startswith("/") or os.path.isabs(t) or tnp == ".." \
                            or tnp.startswith("../") or ".." in tnp.split("/"):
                        raise tarfile.FilterError(
                            f"tar hardlink target escapes: {name} -> {t}")
                elif m.isdev():
                    # A real rootfs tarball legitimately carries /dev nodes
                    # (./dev/console, ./dev/null).  They are not needed to
                    # classify packages and materialising them needs root, so
                    # skip rather than reject (same posture as the cpio parser).
                    return None
                return m

            for m in tf.getmembers():
                if m.name.startswith("/") or ".." in m.name.split("/"):
                    fail(src, tar_path, f"unsafe tar member: {m.name}")
                    return False
            try:
                tf.extractall(dest, filter=safe_filter)
            except Exception as e:  # noqa: BLE001
                fail(src, tar_path, f"safe tar extraction failed: {e}")
                return False
        return True
    except Exception as e:  # noqa: BLE001
        fail(src, tar_path, f"could not extract rootfs tarball: {e}")
        return False
    finally:
        if os.path.exists(tmp):
            os.remove(tmp)


def _kernel_lines_pkg_pairs():
    """Package versions of the two NCZ kernel lines per arch, from KERNEL-LINES.

    {arch: {PKG_stable_<arch>, PKG_next_<arch>}}. NCZ_KERNEL_LINES_FILE overrides the
    file (tests), as it does for build/lib/kernel-lines.sh. An unreadable contract or
    a missing/PENDING pin returns {} and the audit fails closed (no guessing)."""
    path = os.environ.get("NCZ_KERNEL_LINES_FILE") or os.path.join(
        os.path.dirname(os.path.dirname(os.path.abspath(__file__))),
        "assets", "kernel", "KERNEL-LINES")
    kv = {}
    try:
        with open(path, encoding="utf-8") as fh:
            for line in fh:
                line = line.strip()
                if line and not line.startswith("#") and "=" in line:
                    k, v = line.split("=", 1)
                    kv[k.strip()] = v.strip()
    except OSError:
        return {}
    pairs = {}
    for arch in ("amd64", "arm64"):
        got = {kv.get(f"PKG_{line}_{arch}", "") for line in ("stable", "next")}
        if "" in got or "PENDING" in got or len(got) != 2:
            return {}
        pairs[arch] = got
    return pairs


#: Arches whose finished image must carry BOTH kernel lines (a missing line fails).
#: Every arch is held to "no third or stale version"; amd64 is not yet required to carry
#: both because write-usb-image.py copies only assets/kernel/amd64-stable to the medium.
#: Override with NCZ_KERNEL_PAIR_ARCHES (comma list) once amd64 ships both lines.
def _pair_required_arches():
    raw = os.environ.get("NCZ_KERNEL_PAIR_ARCHES")
    return {a.strip() for a in (raw if raw is not None else "arm64").split(",") if a.strip()}


def audit_kernel_purity(ref, src, require_pair=False, expected_arch=None):
    """Two-line kernel policy: every kernel artifact the gate saw in the image
    must be a reviewed NCZ kernel, and the NCZ kernel version strings must be the
    contract's package versions for that arch (assets/kernel/KERNEL-LINES: the stable
    and the next line).  A Debian linux-image/-modules/-headers package, a
    `*-modules-*-di` d-i kernel-module udeb, a third or stale version FAIL.  With
    ``require_pair`` (finished-image scan) an arch in _pair_required_arches() that
    carries any NCZ kernel must carry BOTH lines.  Returns the number of kernel
    artifacts audited."""
    pairs = _kernel_lines_pkg_pairs()
    seen = {}  # arch -> set of NCZ versions ("" = arch unknown)
    for (name, ver, arch) in sorted(ref.seen_kernel):
        in_ncz = ((name, ver, arch) in ref.ncz
                  or (arch == "" and any(k[0] == name and k[1] == ver for k in ref.ncz)))
        if not in_ncz:
            fail(src, f"{name} {ver} {arch}".strip(),
                 "non-NCZ kernel artifact present (one-kernel policy: ship only OUR kernel)")
        elif not KERNEL_VERSION_EXEMPT_RE.match(name):
            seen.setdefault(arch, set()).add(ver)
    if require_pair:
        arches = {expected_arch} if expected_arch else set(seen)
        if len(arches) != 1 or not arches <= pairs.keys():
            fail(src, "kernel inventory", "missing or ambiguous image architecture")
        for arch in arches:
            images = {v for n, v, a in ref.seen_kernel
                      if a == arch and n.startswith("linux-image-") and (n, v, a) in ref.ncz}
            if not images or images != pairs.get(arch):
                fail(src, "kernel inventory", f"expected both NCZ linux-image versions for {arch}, got {sorted(images)}")
    if seen and not pairs:
        fail(src, "kernel versions",
             "cannot read the two kernel lines from assets/kernel/KERNEL-LINES "
             "(missing file, missing or PENDING package pin)")
        return len(ref.seen_kernel)
    union = set().union(*pairs.values()) if pairs else set()
    for arch, vers in sorted(seen.items()):
        allowed = pairs.get(arch, union) if arch else union
        extra = sorted(vers - allowed)
        if extra:
            fail(src, "kernel versions",
                 f"kernel version string(s) {extra} on {arch or 'unknown arch'} are not the two "
                 f"KERNEL-LINES package versions {sorted(allowed)} (third or stale kernel)")
        elif (require_pair and arch in _pair_required_arches() and vers != allowed):
            fail(src, "kernel versions",
                 f"{arch} image carries {sorted(vers)} but must carry both kernel lines "
                 f"{sorted(allowed)} (missing: {sorted(allowed - vers)})")
    return len(ref.seen_kernel)


def load_receipt_ts(ref, receipt, src="receipt"):
    """Register the build-timestamped NCZ debs a JSON receipt pins.

    The finished-image receipt (write-usb-image.py) records the sha256 of every
    build-timestamped NCZ payload deb actually installed, under
    `ncz_timestamped_debs`; a pre-build payload receipt written by the
    `refresh-sources` stage has the SAME shape, so the input-level provenance
    check can authorize the freshly-built payload deb before an image exists.
    classify() fails closed when a timestamped deb has no matching entry here.
    """
    try:
        rec = json.loads(slurp(receipt, encoding="utf-8"))
    except Exception as e:  # noqa: BLE001
        fail(src, receipt, f"receipt is unreadable: {e}")
        return
    if not isinstance(rec, dict):
        rec = {}
    entries = (rec or {}).get("ncz_timestamped_debs")
    if not entries:
        nested = (rec or {}).get("ncz_payload")
        if isinstance(nested, dict):
            entries = nested.get("ncz_timestamped_debs", [])
    if not isinstance(entries, list):
        fail(src, receipt, "receipt ncz_timestamped_debs is not a list")
        return
    for e in entries:
        key = (e.get("name"), e.get("version"), e.get("arch"))
        if not all(key) or not SHA256_RE.match(e.get("sha256", "")):
            fail(src, receipt, f"malformed ncz_timestamped_debs entry: {e!r}")
            continue
        ref.receipt_ts[key] = e["sha256"]


SERVER_FETCH_MANIFEST = "ncz-fetch-payload.manifest"


def read_image_receipt(img):
    """<img>.receipt.json as a dict, or None (with a FAIL) when absent/unreadable."""
    path = img + ".receipt.json"
    if not os.path.isfile(path):
        return None
    try:
        rec = json.loads(slurp(path, encoding="utf-8"))
    except Exception as e:  # noqa: BLE001
        fail("image", path, f"receipt is unreadable: {e}")
        return None
    if not isinstance(rec, dict):
        fail("image", path, f"receipt is not a JSON object ({type(rec).__name__})")
        return None
    return rec


def server_pins(img, rec):
    """The online payload pins a server (or desktop online) receipt records,
    or None (with FAILs). Every pin is required: a medium with a missing pin
    can only fail at install time.

    A desktop online receipt (NCZ_DESKTOP_PAYLOAD=online, variant=desktop,
    ncz_payload.desktop_payload=online) records the desktop layers --
    base.squashfs, desktop.squashfs and desktop.overlay-manifest -- in the
    same ncz_payload.online_fetch shape without the server asset/pool pins."""
    pl = (rec or {}).get("ncz_payload") or {}
    variant = str((rec or {}).get("variant", "desktop"))
    desktop_online = variant == "desktop" and pl.get("desktop_payload") == "online"
    if pl.get("server_payload") == "medium":
        # Self-contained medium: the payload is on the medium and there are no
        # URL pins. The image stage already verified the staged files; the scan
        # below then treats the on-medium layers/pool like a desktop medium.
        if "base.squashfs" not in (pl.get("staged_files") or []):
            fail("image", img, "self-contained server medium does not stage base.squashfs")
            return None
        return {"self_contained": True}
    of = pl.get("online_fetch")
    if not isinstance(of, dict):
        fail("image", img, "receipt has no ncz_payload.online_fetch payload pins")
        return None
    pins = {}
    if desktop_online:
        # The hotfix pair is optional: it is pinned exactly when the build
        # produced desktop-hotfix.squashfs, never invented.
        hotfix_present = bool(of.get("hotfix_name"))
        required = ("payload_name", "payload_url", "payload_sha256",
                    "desktop_name", "desktop_url", "desktop_sha256",
                    "manifest_name", "manifest_url", "manifest_sha256")
        if hotfix_present:
            required += ("hotfix_name", "hotfix_url", "hotfix_sha256")
            if of.get("hotfix_manifest_name"):
                required += ("hotfix_manifest_name", "hotfix_manifest_url",
                             "hotfix_manifest_sha256")
    else:
        required = ("payload_name", "payload_url", "payload_sha256",
                    "assets_name", "assets_url", "assets_sha256",
                    "pool_name", "pool_url", "pool_sha256")
    for k in required:
        v = of.get(k)
        if not isinstance(v, str) or not v:
            fail("image", img, f"receipt payload pin {k} is missing")
            return None
        pins[k] = v
    if desktop_online:
        pins["desktop_online"] = True
        for k in ("payload_sha256", "desktop_sha256", "manifest_sha256"):
            if not SHA256_RE.match(pins[k]):
                fail("image", img, f"receipt pin {k} is not a sha256: {pins[k]!r}")
                return None
        for k in ("payload_name", "desktop_name", "manifest_name"):
            if os.path.basename(pins[k]) != pins[k] or pins[k] in (".", ".."):
                fail("image", img, f"receipt pin {k} is not a plain file name: {pins[k]!r}")
                return None
        if pins.get("hotfix_name"):
            for k in ("hotfix_sha256",) + (("hotfix_manifest_sha256",) if pins.get("hotfix_manifest_name") else ()):
                if not SHA256_RE.match(pins[k]):
                    fail("image", img, f"receipt pin {k} is not a sha256: {pins[k]!r}")
                    return None
            for k in ("hotfix_name",) + (("hotfix_manifest_name",) if pins.get("hotfix_manifest_name") else ()):
                if os.path.basename(pins[k]) != pins[k] or pins[k] in (".", ".."):
                    fail("image", img, f"receipt pin {k} is not a plain file name: {pins[k]!r}")
                    return None
    else:
        for k in ("payload_sha256", "assets_sha256", "pool_sha256"):
            if not SHA256_RE.match(pins[k]):
                fail("image", img, f"receipt pin {k} is not a sha256: {pins[k]!r}")
                return None
        for k in ("payload_name", "assets_name", "pool_name"):
            if os.path.basename(pins[k]) != pins[k] or pins[k] in (".", ".."):
                fail("image", img, f"receipt pin {k} is not a plain file name: {pins[k]!r}")
                return None
    return pins


def check_server_manifest(img, manifest_path, pins):
    """The medium's own fetch manifest must pin exactly what the receipt pins
    (the installer reads the manifest, not the receipt)."""
    if not os.path.isfile(manifest_path):
        fail("image", img, f"server medium has no ncz-payload/{SERVER_FETCH_MANIFEST}")
        return
    rows = {}
    for line in slurp(manifest_path, errors="replace").splitlines():
        if not line.strip() or line.startswith("#"):
            continue
        f = line.split("\t")
        if len(f) != 4:
            fail("image", img, f"malformed fetch manifest row (want 4 tab-separated "
                               f"fields): {line!r}")
            return
        if f[0] in rows:
            fail("image", img, f"fetch manifest pins {f[0]} twice: {line!r}")
            return
        rows[f[0]] = (f[1], f[2], f[3])
    if pins.get("desktop_online"):
        want = {pins["payload_name"]: (pins["payload_url"], pins["payload_sha256"], "file"),
                pins["desktop_name"]: (pins["desktop_url"], pins["desktop_sha256"], "file"),
                pins["manifest_name"]: (pins["manifest_url"], pins["manifest_sha256"], "file")}
        if pins.get("hotfix_name"):
            want[pins["hotfix_name"]] = (pins["hotfix_url"], pins["hotfix_sha256"], "file")
            if pins.get("hotfix_manifest_name"):
                want[pins["hotfix_manifest_name"]] = (pins["hotfix_manifest_url"],
                                                     pins["hotfix_manifest_sha256"], "file")
    else:
        want = {pins["payload_name"]: (pins["payload_url"], pins["payload_sha256"], "file"),
                pins["assets_name"]: (pins["assets_url"], pins["assets_sha256"], "untar"),
                pins["pool_name"]: (pins["pool_url"], pins["pool_sha256"], "untar")}
    if rows != want:
        fail("image", img, f"medium fetch manifest {rows} does not pin what the "
                           f"receipt pins {want}")


def scan_server_payload(ref, img, payload_dir, pins, owned):
    """Provenance of what a server medium downloads at install time:
    base.squashfs and every rootfs tarball and .deb in the asset bundle, after
    proving the files are the bytes the receipt pins."""
    total = 0
    payload = os.path.join(payload_dir, pins["payload_name"])
    bundle = os.path.join(payload_dir, pins["assets_name"])
    pool = os.path.join(payload_dir, pins["pool_name"])
    for path, key in ((payload, "payload_sha256"), (bundle, "assets_sha256"),
                      (pool, "pool_sha256")):
        if not os.path.isfile(path):
            fail("payload", path, "server payload file is missing")
            return total
        got = sha256_file(path)
        if got != pins[key]:
            fail("payload", path, f"sha256 {got} does not match the receipt pin "
                                  f"{key} {pins[key]}")
            return total
    n = scan_squashfs(ref, payload, "payload:" + pins["payload_name"])
    print(f"PAYLOAD  {pins['payload_name']}: sha256 matches the pin, {n} packages checked")
    total += n
    total += scan_server_assets(ref, bundle, pins["assets_name"], owned)
    total += scan_server_pool(ref, pool, pins["pool_name"], owned)
    return total


def scan_server_assets(ref, bundle, name, owned):
    """Inspect the contents of the already pin-verified asset archive."""
    total = 0
    bdir = os.path.join(owned, "bundle")
    shutil.rmtree(bdir, ignore_errors=True)   # only this bundle's files are scanned
    os.makedirs(bdir, exist_ok=True)
    # The writer builds the bundle as a gzip tar (make_targz); decide by the
    # bytes, not the name, and refuse anything else.
    with open(bundle, "rb") as fh:
        magic = fh.read(4)
    if magic[:2] == b"\x1f\x8b":
        codec = "gzip"
    elif magic == b"\x28\xb5\x2f\xfd":
        codec = "zstd"
    else:
        fail("payload", bundle, "the asset bundle is neither a gzip nor a zstd tar")
        return total
    if not safe_extract_zst(bundle, bdir, "payload:" + name, codec=codec):
        return total
    rootfs_tars = rglob(bdir, "*rootfs*.tar.zst")
    if not any("rescue" in os.path.basename(t) for t in rootfs_tars):
        fail("payload", bundle, "the asset bundle carries no rescue rootfs tarball")
    for tb in rootfs_tars:
        d = tb[: -len(".tar.zst")] + ".x"
        os.makedirs(d, exist_ok=True)
        if safe_extract_zst(tb, d, "payload:" + os.path.basename(tb)):
            n = scan_rootfs(ref, d, "payload:" + os.path.basename(tb))
            print(f"PAYLOAD  {name}:{os.path.relpath(tb, bdir)}: {n} packages checked")
            total += n
    for adir in sorted({os.path.dirname(p) for p in rglob(bdir, "*.deb")
                        + rglob(bdir, "*.udeb")}):
        n = scan_debs(ref, adir, "payload:" + os.path.relpath(adir, bdir))
        print(f"PAYLOAD  {name}:{os.path.relpath(adir, bdir)}/: {n} packages checked")
        total += n
    return total


def scan_server_pool(ref, pool, name, owned):
    """Option B (operator 2026-10-26): the offline apt pool a server medium
    fetches is the repository the target's file:///cdrom sources resolve to,
    so it gets the /cdrom treatment: every .deb scanned, every Packages index
    scanned, every file the indexes name present, and the whole pool fully
    authorized against the pinned snapshot and the ledgers."""
    total = 0
    pdir = os.path.join(owned, "pool")
    shutil.rmtree(pdir, ignore_errors=True)
    os.makedirs(pdir, exist_ok=True)
    with open(pool, "rb") as fh:
        magic = fh.read(4)
    if magic[:2] != b"\x1f\x8b":
        fail("payload", pool, "the offline apt pool is not a gzip tar")
        return total
    if not safe_extract_zst(pool, pdir, "payload:" + name, codec="gzip"):
        return total
    repo = os.path.join(pdir, "repo")
    if not os.path.isdir(os.path.join(repo, "dists")) or not os.path.isdir(os.path.join(repo, "pool")):
        fail("payload", pool, "the offline apt pool carries no repo/dists + repo/pool "
                              "(the r159 stub binds <staging>/repo as the target's /cdrom)")
        return total
    n = scan_debs(ref, os.path.join(repo, "pool"), "payload:" + name + ":pool")
    total += n
    pkgidx = rglob(os.path.join(repo, "dists"), "Packages*")
    if not pkgidx:
        fail("payload", pool, "the offline apt pool has no Packages index")
    referenced = set()
    for p in pkgidx:
        try:
            text = read_maybe_compressed(p)
        except Exception as e:  # noqa: BLE001
            fail("payload", p, f"Packages index could not be read: {e}")
            continue
        total += scan_packages(ref, text, "payload:" + name + ":" + os.path.relpath(p, repo))
        for st in parse_stanzas(text):
            fn = st.get("Filename")
            if fn:
                referenced.add(os.path.normpath(fn))
    for fn in sorted(referenced):
        if not os.path.isfile(os.path.join(repo, fn)):
            fail("payload", fn, "pool file referenced by the pool's dists is missing")
    if authorize_pool(ref, repo, ref.idx, "payload:" + name, flat=False,
                      orphan_root=os.path.join(repo, "pool"),
                      sid_idx=ref.sid_idx) is None:
        fail("payload", pool, "the offline apt pool is not fully authorized; the "
                              "target's file:///cdrom source would not be trustworthy")
    print(f"PAYLOAD  {name}: sha256 matches the pin, {n} pool packages checked")
    return total


def scan_desktop_payload(ref, img, payload_dir, pins, owned):
    """Provenance of what a desktop online medium downloads at install time:
    base.squashfs and desktop.squashfs (the desktop.overlay-manifest is a text
    manifest, not a package container), plus -- when the build produced it --
    the optional desktop-hotfix.squashfs and its overlay manifest, after
    proving the files are the bytes the receipt pins. The layers stay required
    together: the stub applies the desktop delta only with its manifest
    present, so both files must match."""
    total = 0
    files = ((os.path.join(payload_dir, pins["payload_name"]),
              "payload_sha256", "base layer"),
             (os.path.join(payload_dir, pins["desktop_name"]),
              "desktop_sha256", "desktop layer"),
             (os.path.join(payload_dir, pins["manifest_name"]),
              "manifest_sha256", "overlay manifest"))
    if pins.get("hotfix_name"):
        files += ((os.path.join(payload_dir, pins["hotfix_name"]),
                   "hotfix_sha256", "hotfix layer"),)
        if pins.get("hotfix_manifest_name"):
            files += ((os.path.join(payload_dir, pins["hotfix_manifest_name"]),
                       "hotfix_manifest_sha256", "hotfix overlay manifest"),)
    for path, key, what in files:
        if not os.path.isfile(path):
            fail("payload", path, f"desktop online {what} is missing")
            return total
        got = sha256_file(path)
        if got != pins[key]:
            fail("payload", path, f"sha256 {got} does not match the receipt pin "
                                  f"{key} {pins[key]}")
            return total
    # Every layer is scanned exactly once: base, desktop and -- when the build
    # produced it -- the hotfix. The overlay manifests are text files, not
    # package containers, so they are hash-checked above but not squashfs-scanned.
    for path, key, what in files:
        if ".squashfs" not in path:
            continue
        n = scan_squashfs(ref, path, "payload:" + os.path.basename(path))
        print(f"PAYLOAD  {os.path.basename(path)}: sha256 matches the pin "
              f"({key}), {n} packages checked")
        total += n
    return total


def scan_converged_payload(ref, img, medium, payload_dir, receipt, owned):
    """Bind the actual medium's pins to this run's payload before scanning it."""
    manifest = runpy.run_path(str(Path(__file__).with_name("converged-manifest.py")))
    medium = Path(medium)
    root = Path(payload_dir)
    try:
        docs = manifest["medium_documents"](lambda name: (medium / name).read_bytes(),
                                           receipt["ncz_payload"].get("converged_manifests"))
        names = manifest["verify_online"](docs, root, receipt.get("arch"))
        for name in names:
            if (medium / name).exists():
                raise ValueError(f"online payload {name} is also on the medium")
    except (OSError, ValueError) as exc:
        fail("image", img, f"invalid converged payload: {exc}")
        return 0
    total = 0
    for name in names:
        path = str(root / name)
        if name.endswith(".squashfs"):
            total += scan_squashfs(ref, path, "payload:" + name)
        elif name.startswith("ncz-assets-"):
            total += scan_server_assets(ref, path, name, owned)
        elif name.startswith("ncz-pool-"):
            total += scan_server_pool(ref, path, name, owned)
        # Overlay manifests carry no packages. verify_online checked their bytes.
    return total


def scan_image(ref, img, work, variant="desktop", payload_dir=None,
               desktop_online=False):
    """Scan a finished GPT .img: the offline apt pool + indexes, every squashfs
    layer, the rescue/mgmt rootfs tarballs, every present asset/vendor pool, the
    ESP's embedded udebs and any initrd.  Reads the data partition with debugfs
    (no root, no loop mount).  Enumerates before requiring, so optional
    architecture trees are not false positives; any extraction/listing/stderr
    error fails the gate."""
    for t in ("sfdisk", "debugfs", "findmnt"):
        if not need_tool(t):
            return 0
    if not os.path.isfile(img):
        fail("image", img, "image file does not exist")
        return 0
    # Resolve the scratch path BEFORE any staging so findmnt and mkdtemp agree.
    work = os.path.realpath(work)
    if not os.path.isdir(work):
        fail("image", work, "--work directory does not exist")
        return 0
    fs = run(["findmnt", "-no", "FSTYPE", "-T", work], capture_output=True,
             text=True).stdout.strip()
    if fs in ("tmpfs", "ramfs", "devtmpfs"):
        die(f"--work {work} is on {fs}; use local disk")
    # Variant: what the receipt records must be what the caller asked for, and
    # (below) what the medium itself carries.
    rec = read_image_receipt(img)
    rec_variant = str((rec or {}).get("variant", "desktop"))
    pins = None
    if variant == "converged":
        pl = (rec or {}).get("ncz_payload")
        if rec_variant != "converged" or not isinstance(pl, dict) or pl.get("desktop_payload") != "online":
            fail("image", img, "--variant converged requires an online converged receipt")
            return 0
        if not payload_dir or not os.path.isdir(payload_dir):
            fail("image", img, "--variant converged needs the staged payload directory")
            return 0
    elif variant == "server":
        if rec is None:
            fail("image", img, "--variant server needs the image receipt "
                               f"{img}.receipt.json (it records the variant and the payload pins)")
            return 0
        # A server medium is always variant=server; a desktop online medium is
        # variant=desktop with ncz_payload.desktop_payload=online, and it scans
        # with this same payload-dir machinery (the receipt pins prove which
        # layers it expects).
        if rec_variant not in ("server", "desktop"):
            fail("image", img, f"--variant server, but the receipt records variant={rec_variant}")
            return 0
        pl = (rec or {}).get("ncz_payload") or {}
        if rec_variant == "desktop" and pl.get("desktop_payload") != "online":
            fail("image", img, "--variant server, but the receipt records a "
                               "self-contained desktop medium (no desktop_payload=online)")
            return 0
        pins = server_pins(img, rec)
        if pins is None:
            return 0
        if not pins.get("self_contained") and (not payload_dir or not os.path.isdir(payload_dir)):
            fail("image", img, "--variant server needs --server-payload DIR holding "
                               "the pinned payload files")
            return 0
    elif rec_variant in ("server", "converged"):
        fail("image", img, f"the receipt records variant={rec_variant}; scan it with "
                           f"--variant {rec_variant} --server-payload DIR")
        return 0
    # Owned, unique scratch: never rmtree a caller-supplied path.
    # Offline-source binding is per image: clear it and restore the caller's
    # prior state in finally, so one image can never authorize another.
    saved_bound = set(ref.bound_offline)
    ref.bound_offline.clear()
    saved_receipt = dict(ref.receipt_ts)
    ref.receipt_ts.clear()
    saved_kernel = set(ref.seen_kernel)
    ref.seen_kernel.clear()
    # The finished-image receipt records the sha256 of every build-timestamped
    # NCZ payload deb actually installed (write-usb-image.py).  Register it for
    # THIS image only; a timestamped package with no matching receipt entry
    # fails closed in classify().
    receipt = img + ".receipt.json"
    if os.path.isfile(receipt):
        load_receipt_ts(ref, receipt, "image")
    owned = tempfile.mkdtemp(prefix="ncz-imgscan-", dir=work)
    try:
        j = json.loads(run(["sfdisk", "-J", img], capture_output=True, text=True,
                           check=True).stdout)
        ptab = j["partitiontable"]
        sector = int(ptab.get("sectorsize", 512) or 512)
        parts = ptab["partitions"]
        data = max(parts, key=lambda x: x["size"])
        dev = f"{img}?offset={int(data['start']) * sector}"
        base = os.path.join(owned, "img")
        pl = os.path.join(base, "ncz-payload")
        os.makedirs(base, exist_ok=True)

        def dbg(*args, required=True):
            """Run a debugfs command; return stdout (or None on failure).  The
            normal version banner is ignored; any other stderr line, a non-zero
            exit or an ext2 lookup failure is a hard error for required trees."""
            r = run(["debugfs", "-R", " ".join(args), dev], capture_output=True,
                    text=True)
            # `rdump` extracts the bytes correctly as an unprivileged user but
            # cannot restore the archive's uid/gid, so debugfs prints
            # "Operation not permitted while changing ownership of ..." to stderr
            # for every member.  That is benign here (we hash file CONTENTS, not
            # ownership) and must NOT be treated as a failed dump -- treating it
            # as a failure left /dists, /pool and /ncz-payload unread, which made
            # every pool file look like an orphan and tanked the whole image
            # gate on BOTH arches.
            err = [l for l in (r.stderr or "").splitlines()
                   if l.strip() and not l.startswith("debugfs ")
                   and "while changing ownership" not in l]
            bad = r.returncode != 0 or bool(err) or "not found by ext2_lookup" in (r.stdout or "")
            if bad and required:
                fail("image", img, f"debugfs {' '.join(args)} failed: "
                                   f"{(r.stderr or r.stdout or '').strip()[:200]}")
            return None if bad else (r.stdout or "")

        def walk(root):
            """Recursively enumerate an image source tree as {path: (kind,size)}
            BEFORE it is dumped, so a partial dump can be detected.  Returns None
            if a directory cannot be listed."""
            out = {}
            stack = [root]
            while stack:
                d = stack.pop()
                text = dbg("ls", "-p", d)
                if text is None:
                    return None
                for line in text.split("\n"):
                    line = line.strip()
                    if not line.startswith("/"):
                        continue
                    parts = line.strip("/").split("/")
                    if len(parts) < 5:
                        continue
                    name = parts[4]
                    if name in (".", ".."):
                        continue
                    try:
                        mode = int(parts[1], 8)
                    except ValueError:
                        fail("image", img, f"unparseable debugfs entry: {line!r}")
                        return None
                    full = d.rstrip("/") + "/" + name
                    if stat.S_ISDIR(mode):
                        out[full] = ("dir", 0)
                        stack.append(full)
                    elif stat.S_ISLNK(mode):
                        out[full] = ("link", 0)
                    else:
                        sz = int(parts[5]) if len(parts) >= 6 and parts[5] else 0
                        out[full] = ("file", sz)
            return out

        def check_complete(root, dest):
            """Every path the image actually contains under root must exist in the
            extraction (same type; regular files same size)."""
            enum = walk(root)
            if enum is None:
                fail("image", img, f"could not enumerate {root} in the image")
                return
            checked = 0
            for p, (kind, size) in enum.items():
                rel = p[len(root):].lstrip("/")
                lp = os.path.join(dest, rel)
                if kind == "dir":
                    ok = os.path.isdir(lp)
                elif kind == "file":
                    ok = os.path.isfile(lp) and os.path.getsize(lp) == size
                else:
                    ok = os.path.lexists(lp)
                if not ok:
                    fail("image", p, "image entry missing/incomplete after extraction")
                checked += 1
            if checked == 0:
                fail("image", root, "image tree is present but empty")

        total = 0
        found_any = False

        for t in ("dists", "pool"):
            dbg("rdump", "/" + t, base)
            if not os.path.exists(os.path.join(base, t)):
                fail("image", img, f"required /{t} tree is missing or unreadable")
            else:
                found_any = True
                check_complete("/" + t, os.path.join(base, t))
        if os.path.isdir(os.path.join(base, "pool")):
            total += scan_debs(ref, os.path.join(base, "pool"), "image:pool")
        pkgidx = rglob(os.path.join(base, "dists"), "Packages*")
        if not pkgidx:
            fail("image", img, "no Packages index found under /dists")
        for p in pkgidx:
            try:
                total += scan_packages(ref, read_maybe_compressed(p),
                                       "image:" + os.path.relpath(p, base))
            except Exception as e:  # noqa: BLE001
                fail("image", p, f"Packages index could not be read: {e}")

        # Completeness: every pool file named by an offline /dists Packages index
        # must actually exist after the dump (catches a partial rdump that
        # os.path.exists() alone would miss).
        referenced = set()
        for p in pkgidx:
            try:
                text = read_maybe_compressed(p)
            except Exception:  # noqa: BLE001,S112 - already reported when scanned
                continue
            for s in parse_stanzas(text):
                fn = s.get("Filename")
                if fn:
                    referenced.add(os.path.normpath(fn))
        for fn in sorted(referenced):
            if not os.path.isfile(os.path.join(base, fn)):
                fail("image", fn, "pool file referenced by /dists is missing after extraction")

        # Dump the whole /ncz-payload subtree and verify it against a recursive
        # pre-dump enumeration (a partial rdump still leaves a directory behind).
        dbg("rdump", "/ncz-payload", base)
        if not os.path.isdir(pl):
            fail("image", img, "required /ncz-payload tree is missing or unreadable")
        else:
            found_any = True
            check_complete("/ncz-payload", pl)

        # Authorize and bind offline source roots BEFORE auditing any squashfs or
        # rootfs apt config.  /cdrom is the image DATA root (dists+pool live at
        # the partition root); /cdrom/ncz-payload/apt-repo is a separate flat
        # candidate pool.  Only a fully authenticated pool binds; a missing,
        # empty, partial, foreign or unapproved pool does not.
        if authorize_pool(ref, base, ref.idx, "image:/cdrom", flat=False,
                          orphan_root=os.path.join(base, "pool"),
                          sid_idx=ref.sid_idx) is not None:
            ref.bound_offline.add("/cdrom")
        else:
            fail("image", img, "/cdrom pool is not fully authorized; file:///cdrom "
                               "sources cannot be trusted")
        aptrepo = os.path.join(pl, "apt-repo")
        if os.path.isdir(aptrepo):
            if authorize_pool(ref, aptrepo, ref.idx, "image:/ncz-payload/apt-repo",
                              flat=True, sid_idx=ref.sid_idx) is not None:
                ref.bound_offline.add("/cdrom/ncz-payload/apt-repo")
            else:
                fail("image", img, "/ncz-payload/apt-repo present but not fully "
                                   "authorized; its file: source cannot be trusted")
        layers = sorted(rglob(pl, "*.squashfs"))
        if variant == "converged":
            if layers:
                fail("image", img, "online converged medium carries squashfs layers")
            total += scan_converged_payload(ref, img, pl, payload_dir, rec, owned)
        elif variant == "server" and (pins or {}).get("self_contained"):
            # A self-contained server medium carries its layers and pool ON the
            # medium (NCZ_SERVER_PAYLOAD=medium); the generic layer scan below
            # covers it. There is no fetch manifest or online payload to pin.
            if not layers:
                fail("image", img, "self-contained server medium carries no squashfs layer")
        elif variant == "server" and (pins or {}).get("desktop_online"):
            # A desktop online medium (NCZ_DESKTOP_PAYLOAD=online) ships its
            # root layers OFF the medium; it keeps the offline apt closure and
            # the runtime assets ON the medium (desktop installs read them
            # after the stub). Exact check on the layer list: every layer the
            # receipt pins -- base, desktop and (when built) the hotfix -- must
            # be absent from the medium, and nothing else may be there either.
            fetched = [os.path.basename(f) for f in layers]
            pinned = [pins["payload_name"], pins["desktop_name"]]
            if pins.get("hotfix_name"):
                pinned.append(pins["hotfix_name"])
            on_medium_fetched = [f for f in fetched if f in pinned]
            on_medium_other = [f for f in fetched if f not in pinned]
            if on_medium_fetched:
                fail("image", img, "--variant server (desktop online), but the "
                                   f"medium carries fetched layer(s): "
                                   f"{on_medium_fetched} (pinned: {pinned})")
            if on_medium_other:
                fail("image", img, "--variant server (desktop online), but the "
                                   f"medium carries an unexpected squashfs "
                                   f"layer(s): {on_medium_other} "
                                   f"(pinned: {pinned})")
            check_server_manifest(img, os.path.join(pl, SERVER_FETCH_MANIFEST), pins)
            total += scan_desktop_payload(ref, img, payload_dir, pins, owned)
        elif variant == "server":
            # An online server medium ships its layers, rescue rootfs and
            # (option B, operator 2026-10-26) its offline apt pool OFF the
            # medium; prove it is one (no layer, no regular pool, the fetch
            # manifest pinning all three) and scan the payload itself.
            if layers:
                fail("image", img, "--variant server, but the medium carries squashfs "
                                   f"layer(s): {[os.path.basename(f) for f in layers]}")
            offline = rglob(os.path.join(base, "pool"), "*.deb")
            regular_idx = [p for p in pkgidx
                           if "debian-installer" not in os.path.relpath(p, base).split(os.sep)]
            if offline or regular_idx:
                fail("image", img, "--variant server, but the medium carries an offline "
                                   f"apt pool ({len(offline)} .deb under /pool, "
                                   f"{len(regular_idx)} regular Packages index under "
                                   "/dists); option B fetches it as the pinned pool payload")
            check_server_manifest(img, os.path.join(pl, SERVER_FETCH_MANIFEST), pins)
            total += scan_server_payload(ref, img, payload_dir, pins, owned)
        elif not layers:
            fail("image", img, "no squashfs layers found in /ncz-payload")
        for f in layers:
            total += scan_squashfs(ref, f, "image:" + os.path.basename(f))

        rootfs_tars = rglob(pl, "*rootfs*.tar.zst")
        desktop_online_scan = variant == "server" and (pins or {}).get("desktop_online")
        for required in (() if variant == "server" and not desktop_online_scan
                         else ("rescue", "mgmt")):
            if not any(required in os.path.basename(p) for p in rootfs_tars):
                fail("image", img, f"required {required} rootfs tarball is missing")
        for tb in rootfs_tars:
            d = tb[: -len(".tar.zst")] + ".x"
            os.makedirs(d, exist_ok=True)
            if safe_extract_zst(tb, d, "image:" + os.path.basename(tb)):
                total += scan_rootfs(ref, d, "image:" + os.path.basename(tb))

        # Scan every present .deb/.udeb anywhere under the extracted payload,
        # regardless of directory name; require non-empty when a dir exists.
        for adir in sorted({os.path.dirname(p) for p in rglob(pl, "*.deb")
                + rglob(pl, "*.udeb")}):
            found_any = True
            total += scan_debs(ref, adir, "image:" + os.path.relpath(adir, pl))

        total += _scan_esp(ref, img, parts, sector, owned)
        arch = (rec or {}).get("arch")
        if arch not in ("amd64", "arm64"):
            fail("image", img, "missing image architecture in receipt")
        total += audit_kernel_purity(ref, img, require_pair=True, expected_arch=arch)
        if not FAILS:
            print(f"NCZ kernel inventory PASS {arch}")

        if not found_any:
            fail("image", img, "no inspectable package tree found in the image")
        return total
    finally:
        shutil.rmtree(owned, ignore_errors=True)
        ref.bound_offline.clear()
        ref.bound_offline.update(saved_bound)
        ref.receipt_ts.clear()
        ref.receipt_ts.update(saved_receipt)
        ref.seen_kernel.clear()
        ref.seen_kernel.update(saved_kernel)


def _scan_esp(ref, img, parts, sector, owned):
    esp = None
    for p in parts:
        t = str(p.get("type", "")).lower()
        if "efi" in t or t.startswith("c12a7328"):
            esp = p
            break
    if esp is None:
        return 0
    if not need_tool("mdir") or not need_tool("mcopy"):
        return 0
    # mtools offsets use image@@BYTE-OFFSET (not debugfs ?offset=).
    dev = f"{img}@@{int(esp['start']) * sector}"
    total = 0
    lst = run(["mdir", "-i", dev, "-/", "-b", "::/"], capture_output=True, text=True)
    if lst.returncode != 0:
        fail("image", img, "EFI System Partition could not be listed")
        return 0
    entries = [l.strip() for l in lst.stdout.split("\n") if l.strip()]
    for ent in entries:
        # Normalise a possible '::/' prefix, then require a safe relative path.
        rel = ent.removeprefix("::/")
        rel = rel.lstrip("/")
        if rel.startswith("..") or ".." in rel.split("/") or rel == "":
            fail("image", img, f"unsafe ESP entry path: {ent!r}")
            continue
        if os.path.basename(rel).endswith((".deb", ".udeb")):
            dest = os.path.join(owned, "esp")
            os.makedirs(dest, exist_ok=True)
            cp = run(["mcopy", "-i", dev, "-s", f"::/{rel}", dest + "/"],
                     capture_output=True, text=True)
            if cp.returncode != 0:
                fail("image", img, f"mcopy failed for ESP entry {rel}")
                continue
            total += scan_debs(ref, dest, "image:esp")
        if initrd_candidate(rel):
            dest = os.path.join(owned, "esp-initrd")
            os.makedirs(dest, exist_ok=True)
            cp = run(["mcopy", "-i", dev, "-s", f"::/{rel}", dest + "/"],
                     capture_output=True, text=True)
            if cp.returncode != 0:
                fail("image", img, f"mcopy failed for ESP initrd {rel}")
                continue
            cand = os.path.join(dest, os.path.basename(rel))
            if not os.path.isfile(cand) or os.path.getsize(cand) == 0:
                fail("image", img, f"ESP initrd {rel} copied empty/incomplete")
                continue
            total += _scan_initrd(ref, cand, owned)
    return total


NEWC_MAGIC = (b"070701", b"070702")
INITRD_MAGIC = (
    (b"\x1f\x8b", ["gzip", "-dc"]), (b"\xfd7zXZ\x00", ["xz", "-dc"]),
    (b"\x28\xb5\x2f\xfd", ["zstd", "-dc"]), (b"\x04\x22\x4d\x18", ["lz4", "-dc"]),
    (b"BZh", ["bzip2", "-dc"]),
)
INITRD_NAME_RE = re.compile(r"^(initrd|initramfs)([.\-_].*)?$", re.IGNORECASE)


def initrd_candidate(name):
    return bool(INITRD_NAME_RE.match(os.path.basename(name)))


def _read_bytes(path):
    with open(path, "rb") as fh:
        return fh.read()


def _decompress(path, argv, src):
    if not need_tool(argv[0]):
        return None
    r = run(argv + [path], capture_output=True)
    if r.returncode != 0:
        fail("image", src, f"initrd decompression failed ({argv[0]})")
        return None
    return r.stdout


def _decompress_bytes(data, argv, src, scratch):
    """Decompress an in-memory byte slice (used for a compressed tail appended
    after an uncompressed cpio archive).  The staging file is always created in
    the caller's owned scratch directory -- never in the ambient TMPDIR, which a
    shipping caller does not control."""
    fd, tmp = tempfile.mkstemp(prefix=".nczcpio-", dir=scratch)
    try:
        with os.fdopen(fd, "wb") as fh:
            fh.write(data)
        return _decompress(tmp, argv, src)
    finally:
        if os.path.exists(tmp):
            os.remove(tmp)


def _safe_member(root, name):
    """Return a safe destination under root, or None if the member escapes."""
    if name.startswith("/"):
        return None
    np = os.path.normpath(name)
    if np == ".." or np.startswith("../") or ".." in np.split("/"):
        return None
    p = os.path.join(root, np)
    rr = os.path.realpath(root)
    rp = os.path.realpath(p)
    if rp != rr and not rp.startswith(rr + os.sep):
        return None
    return p


def _rel_link_escapes(member_name, target):
    """True if a symlink/hardlink TARGET escapes the extraction root.

    The real security property is that extraction never writes outside the root
    and never follows a link to do so.  An **absolute** target is NOT an escape:
    a real rootfs (`./var/lock -> /run/lock`) and initrd (`etc/mtab ->
    /proc/mounts`) legitimately contain them, the scanner never materialises a
    cpio symlink, and the tar filter below refuses to write *through* any link
    (see the ancestor guard).  Only a RELATIVE target that resolves outside the
    member's own directory is an escape (gate bug (b)).

    `member_name` must already be a validated, relative member path.
    """
    if target == "":
        return False
    if target.startswith("/"):
        # Absolute target: allowed (not an escape in this model).
        return False
    rel = os.path.normpath(os.path.join(os.path.dirname(member_name), target))
    return rel == ".." or rel.startswith("../")


def _extract_newc(data, dest, src, allow_tail=False, written=None):
    """Safely extract every concatenated newc (070701) / crc (070702) archive in
    data.  Returns the number of bytes consumed (through the last trailer and
    block padding), or None on failure.

    Format notes (GNU cpio / FreeBSD cpio(5) / libarchive): each entry is a
    110-byte ASCII-hex header, then the pathname (namesize bytes incl. a NUL),
    padded so the TOTAL offset (header+pathname) is 4-aligned, then the file
    data padded to 4 bytes.  The 070702 checksum is the ADDITIVE byte sum of the
    file data (not a CRC32).

    Every archive must be terminated by a valid TRAILER!!! record; a truncated
    stream (missing trailer, EOF at an entry boundary, or a bad trailer) is a
    failure.  Hard-link groups are resolved after the whole archive is read
    (GNU emits the zero-sized link records before the data-bearing member), keyed
    by (devmajor, devminor, ino) and scoped to one archive so concatenated
    archives cannot copy earlier content into a later archive."""
    import stat as statmod

    if written is None:
        written = {}
    archives = 0  # bound before `write` closes over it

    def write(path, content):
        # `written` maps an extracted path -> the archive index that wrote it.
        # A COLLISION WITHIN ONE ARCHIVE is a malformed archive (fails).  A
        # collision ACROSS concatenated archives is normal initramfs semantics
        # (a later section overrides an earlier one), so the later copy is
        # written to a distinct path and BOTH are scanned -- no content is
        # hidden, and every embedded .deb/.udeb is still classified.
        prev = written.get(path)
        if prev is not None and prev == archives:
            fail("image", src, f"duplicate cpio pathname within one archive "
                               f"(would hide earlier content): {os.path.relpath(path, dest)}")
            return False
        real = path
        if prev is not None:
            real = f"{path}.__nczoverride{archives}"
            print(f"NOTE  [{src}] cpio: {os.path.relpath(path, dest)} overridden by "
                  f"a later archive section; both copies are scanned")
        os.makedirs(os.path.dirname(real) or dest, exist_ok=True)
        with open(real, "wb") as fh:
            fh.write(content)
        written[path] = archives
        return True

    off = 0
    n = len(data)
    groups = {}
    archive_open = False

    def flush_hardlinks():
        for key, g in groups.items():
            if g["content"] is None:
                fail("image", src, f"unresolved cpio hard-link group "
                                   f"(dev {key[0]}/{key[1]} ino {key[2]})")
                return False
            for p in g["paths"]:
                if not write(p, g["content"]):
                    return False
        groups.clear()
        return True

    while off < n:
        if data[off] == 0:  # inter-archive / trailing block padding
            off += 1
            continue
        if off + 6 > n:
            fail("image", src, "truncated cpio header")
            return None
        magic = data[off:off + 6]
        if magic not in NEWC_MAGIC:
            if allow_tail and not archive_open and archives > 0:
                break  # a compressed tail follows; the caller sniffs and parses it
            fail("image", src, f"unsupported/unknown cpio magic at offset {off}: "
                               f"{magic!r}")
            return None
        if off + 110 > n:
            fail("image", src, "truncated cpio header")
            return None
        hdr = data[off + 6:off + 110]
        try:
            vals = [int(hdr[i * 8:(i + 1) * 8], 16) for i in range(13)]
        except ValueError:
            fail("image", src, "malformed newc header")
            return None
        (ino, mode, _uid, _gid, nlink, _mtime, filesize, dmaj, dmin,
         _rmaj, _rmin, namesize, check) = vals
        off += 110
        if namesize < 1 or off + namesize > n:
            fail("image", src, "truncated or zero-length cpio pathname")
            return None
        namebytes = data[off:off + namesize]
        if not namebytes.endswith(b"\0"):
            fail("image", src, "cpio pathname has no NUL terminator")
            return None
        name = namebytes[:-1].decode("utf-8", "replace")
        off += namesize
        off = (off + 3) & ~3  # align the TOTAL offset (header + pathname)
        if off + filesize > n:
            fail("image", src, f"truncated cpio data for {name}")
            return None
        fdata = data[off:off + filesize]
        off += filesize
        off = (off + 3) & ~3
        if name == "TRAILER!!!":
            if filesize != 0:
                fail("image", src, "cpio TRAILER record has non-zero file size")
                return None
            if not flush_hardlinks():
                return None
            archive_open = False
            archives += 1
            continue
        archive_open = True
        if magic == b"070702" and (sum(fdata) & 0xFFFFFFFF) != check:
            fail("image", src, f"crc cpio checksum mismatch for {name}")
            return None
        if statmod.S_ISDIR(mode):
            d = _safe_member(dest, name)
            if d is None:
                fail("image", src, f"cpio dir escapes the scratch root: {name}")
                return None
            os.makedirs(d, exist_ok=True)
            continue
        if statmod.S_ISLNK(mode):
            # Validate the MEMBER path (an absolute/`..` member name is an
            # escape regardless of type), then the TARGET: an absolute target is
            # allowed (never materialised), only a relative target that resolves
            # outside the root fails.
            if _safe_member(dest, name) is None:
                fail("image", src, f"cpio symlink path escapes the scratch root: {name}")
                return None
            target = fdata.decode("utf-8", "replace")
            if _rel_link_escapes(name, target):
                fail("image", src, f"cpio symlink escapes: {name} -> {target}")
                return None
            continue  # a safe symlink is recorded but never materialised
        if statmod.S_ISREG(mode):
            d = _safe_member(dest, name)
            if d is None:
                fail("image", src, f"cpio path escapes the scratch root: {name}")
                return None
            if nlink > 1:
                key = (dmaj, dmin, ino)
                g = groups.setdefault(key, {"content": None, "paths": []})
                g["paths"].append(d)
                if filesize > 0:
                    if g["content"] is None:
                        g["content"] = fdata
                    elif g["content"] != fdata:
                        fail("image", src,
                             f"contradictory cpio hard-link data for ino {ino}")
                        return None
            else:
                if not write(d, fdata):
                    return None
            continue
        # device/fifo/socket: not needed to classify packages; skip safely
    if archive_open:
        fail("image", src, "cpio archive is not terminated by a TRAILER (truncated)")
        return None
    if archives == 0:
        fail("image", src, "no complete cpio archive found")
        return None
    return off


def _scan_initrd(ref, path, owned, src="image", skip_kernel_artifacts=False):
    """Drive an initrd by magic (never by filename): decompress and safely extract
    every concatenated cpio archive, including a mixed raw-newc + compressed-tail
    layout.  Scan embedded debs/udebs and dpkg status.  Fails closed on any
    unrecognised format or trailing bytes; never silently skips.

    `src` labels the findings; `skip_kernel_artifacts` drops the substrate's own
    Debian kernel-module udebs from the one-kernel audit only (the same
    docs/ONE-KERNEL.md ruling audit_kernel_purity() makes for the /cdrom pool --
    a d-i initrd is BUILT from its own kernel).  It is never set for a medium
    scan, and it does not skip any provenance classification: those udebs are
    still scanned and still need an authorized origin.

    Both are OPTIONAL, and that is what lets the one-call-site-per-gate shape
    work: the image scan's ESP path and the no-ubuntu fixture call it with three
    arguments (src defaults to "image", no exemption), while the stage-25
    substrate path passes src="...:initrd" and the exemption explicitly.  Keep
    that contract when touching the signature -- a new REQUIRED parameter would
    break every 3-argument caller at once.  build/test-provenance-predict.sh
    ("shared-helper contract") asserts it."""
    if not os.path.isfile(path):
        fail(src, path, "initrd could not be extracted")
        return 0
    out = tempfile.mkdtemp(prefix="ncz-initrd-", dir=owned)
    remaining = _read_bytes(path)
    saw = False
    written = {}  # path -> archive index; shared so a collision cannot hide content
    while True:
        stripped = remaining.lstrip(b"\x00")
        if not stripped:
            break
        off = len(remaining) - len(stripped)
        head = remaining[off:off + 8]
        if head[:6] in NEWC_MAGIC:
            consumed = _extract_newc(remaining[off:], out, path, allow_tail=True,
                                     written=written)
            if consumed is None:
                return 0
            if consumed == 0:
                fail(src, path, "cpio section parsed to zero bytes")
                return 0
            saw = True
            remaining = remaining[off + consumed:]
            continue
        for magic, argv in INITRD_MAGIC:
            if head.startswith(magic):
                dec = _decompress_bytes(remaining[off:], argv, path, out)
                if dec is None:
                    return 0
                saw = True
                remaining = dec
                break
        else:
            fail(src, path, "initrd contains an unrecognised section (not "
                            "gzip/xz/zstd/lz4/bzip2/newc cpio); refusing to skip it")
            return 0
    if not saw:
        fail(src, path, "initrd has no parsable cpio/compressed archive")
        return 0
    total = 0
    keep = set(ref.seen_kernel)
    if skip_kernel_artifacts:
        ref.seen_kernel.clear()
    pools = {os.path.dirname(p) for p in rglob(out, "*.deb") + rglob(out, "*.udeb")}
    for d in pools:
        total += scan_debs(ref, d, src)
    for stf in rglob(out, "var/lib/dpkg/status"):
        total += scan_status(ref, slurp(stf, errors="replace"), src + "-status")
    if skip_kernel_artifacts:
        sub = ref.seen_kernel
        ref.seen_kernel = keep
        print(f"NOTE  [{src}] one-kernel: {len(sub)} installer-substrate kernel "
              f"udeb(s)/record(s) in the initrd are built from d-i's own kernel and "
              f"are not audited as image kernel artifacts (docs/ONE-KERNEL.md)")
    return total


# ---------------------------------------------------------------- stage-25 input scans
# The stage-25 "predictive" gate (docs/BUILD-STABILITY.md M1) scans the BUILD
# INPUTS -- the prebuilt rootfs tarballs and the pinned substrate ISO -- with
# the SAME helpers the finished-image scan uses (safe_extract_zst +
# scan_rootfs; authorize_pool + the initrd extractor), so the early and the
# final gate cannot reach different verdicts.  Nothing here reimplements a
# verdict rule: these functions only decide HOW the bytes are read.

def scan_rootfs_tar(ref, tar, work, src):
    """--rootfs-tar: safe_extract_zst() -> scan_rootfs() on ONE input tarball.

    Exactly what scan_image() does to a rootfs tarball it finds in
    /ncz-payload (same extractor, same dpkg-status + apt-audit scan); the only
    difference is where the bytes come from, so an input defect the image scan
    would report is reported on the INPUT, before any layer exists."""
    if not os.path.isfile(tar):
        fail(src, tar, "input rootfs tarball is missing")
        return 0
    owned = tempfile.mkdtemp(prefix="ncz-tarscan-", dir=work)
    try:
        dest = os.path.join(owned, "root")
        os.makedirs(dest, exist_ok=True)
        if not safe_extract_zst(tar, dest, src):
            return 0
        n = scan_rootfs(ref, dest, src)
        if n:
            print(f"INPUT  [{src}] {os.path.basename(tar)}: {n} packages checked")
        return n
    finally:
        shutil.rmtree(owned, ignore_errors=True)


# ------------------------------------------------- substrate ISO (no mount, no root)
# The substrate ISO's manifest (--iso-listing) is what
#
#   xorriso -indev ISO -find / -exec lsdl --
#
# prints: one long-format line per member, full path from the root, Rock Ridge
# names, xorriso's shell quoting, symlinks with their target, e.g.
#
#   drwxr-xr-x    1 0        0               0 Oct 26 03:12 '/dists'
#   -r--r--r--    1 0        0           37398 Oct 26 03:13 '/dists/forky/main/debian-installer/binary-amd64/Packages.gz'
#   lr-xr-xr-x    1 0        0               0 Oct 26 03:12 '/dists/testing' -> 'forky'
#   er--r--r--    1 0        0            2048 Oct 26 03:15 '/isolinux/boot.cat'
#
# (scan_input_evidence() writes exactly that.)  The SCANNER never needs
# xorriso: it reads the ISO's own ECMA-119 directory records, with the Rock
# Ridge (SUSP "NM") names when the image carries them -- a Debian netinst's
# plain ECMA-119 identifiers are truncated 8.3 forms (DEBIAN_I, BINARY_A,
# PACKAGES.GZ) that no real path matches -- and reads member bytes straight out
# of the extent, so the early gate runs on any host that can read the file.
# The listing is a manifest, not a trust decision: a listing that does not
# match the ISO cannot authorize anything.

ISO_REC_FIXED = 33            # a directory record's fixed part, no name
ISO_LBS = 2048                # logical block size
ISO_PVD_OFFSET = 16 * ISO_LBS  # the volume descriptor set starts at block 16
ISO_LSDL_RE = re.compile(r"^([-dlebcps])[-rwxsStT]{9}\S*\s+\d+\s+\S+\s+\S+\s+(\d+)\s+"
                         r"\w{3}\s+\d+\s+(?:\d{4}|\d{1,2}:\d{2})\s+('.*)$")
ISO_MAX_LISTING_ENTRIES = 200000
ISO_LISTING_HEADER = "# ncz iso-listing v2: xorriso -indev ISO -find / -exec lsdl --"


def _xorriso_word(text, i):
    """One xorriso-quoted word starting at text[i] -> (word, next index), or
    (None, i) when text[i:] is not a quoted word.  xorriso quotes every name
    in single quotes and writes an embedded ' as '"'"' (end quote, a
    double-quoted ', reopen), exactly like a POSIX shell word."""
    out = []
    n = len(text)
    if i >= n or text[i] not in "'\"":
        return None, i
    while i < n and text[i] in "'\"":
        q = text[i]
        j = text.find(q, i + 1)
        if j < 0:
            return None, i
        out.append(text[i + 1:j])
        i = j + 1
    return "".join(out), i


def parse_iso_listing(text, src="iso"):
    """The `-find / -exec lsdl` manifest -> {dir_path: [(name, kind, size)]},
    where dir_path is "" for the root, kind is "dir", "file" or "link", and
    every directory on the ISO has a key (an empty one included).  A line that
    is not a listing entry is ignored (a comment or a blank); a line that
    starts like an entry but does not parse FAILS and returns {} (never skip a
    member, never verify a partial listing).  A listing in any other shape (the old short `-ls`, an isoinfo dump) has no
    parseable entry and is refused by the caller as empty."""
    out = {}
    n = 0
    for line in text.splitlines():
        if not line.strip() or line.startswith("#"):
            continue
        m = ISO_LSDL_RE.match(line)
        if not m:
            if line[:1] in "-dlebcps" and line[1:2] in "rwxsStT-":
                fail(src, line[:120], "unparseable iso listing entry")
                return {}
            continue
        typ, size, rest = m.group(1), int(m.group(2)), m.group(3)
        path, i = _xorriso_word(rest, 0)
        tail = rest[i:]
        if path is None or not path.startswith("/") or (
                tail and not (typ == "l" and tail.startswith(" -> "))):
            fail(src, line[:120], "unparseable iso listing entry")
            return {}
        n += 1
        if n > ISO_MAX_LISTING_ENTRIES:
            fail(src, "listing", "iso listing has more entries than any real "
                                 "substrate; refusing it")
            return {}
        path = path.strip("/")
        kind = {"d": "dir", "l": "link"}.get(typ, "file")
        if kind == "dir":
            out.setdefault(path, [])
        if not path:
            continue                      # the root itself
        parent, _, name = path.rpartition("/")
        out.setdefault(parent, []).append((name, kind, size))
    return out


ISO_SUSP_MAX_CE = 64          # continuation-area hops per record (a loop guard)


def _susp_entries(data, su):
    """Yield (signature, entry bytes) for the SUSP entries in a record's
    System Use area `su`, following CE continuation areas (bounded: a CE that
    points back at itself cannot loop)."""
    hops = 0
    while su is not None:
        nxt = None
        pos = 0
        while pos + 4 <= len(su):
            sig, ln = su[pos:pos + 2], su[pos + 2]
            if ln < 4 or pos + ln > len(su):
                break
            e = su[pos:pos + ln]
            if sig == b"ST":
                break
            if sig == b"CE" and ln >= 28:
                lba = int.from_bytes(e[4:8], "little")
                off = int.from_bytes(e[12:16], "little")
                cnt = int.from_bytes(e[20:24], "little")
                start = lba * ISO_LBS + off
                if 0 <= start and start + cnt <= len(data):
                    nxt = data[start:start + cnt]
            else:
                yield sig, e
            pos += ln
        hops += 1
        su = nxt if hops < ISO_SUSP_MAX_CE else None


def _rock_ridge(data, rec, skip):
    """Rock Ridge facts for one directory record: (name or None, is_link,
    child_lba or None, relocated).  `name` is the NM name (POSIX case, full
    length); child_lba is set by a CL entry (a directory relocated out of a
    deep tree), `relocated` by RE (that directory's placeholder in rr_moved)."""
    nl = rec[32]
    su = rec[ISO_REC_FIXED + nl + (0 if nl % 2 else 1) + skip:]
    name = []
    have_name = False
    is_link = relocated = False
    child = None
    for sig, e in _susp_entries(data, su):
        if sig == b"NM" and len(e) >= 5:
            flags = e[4]
            if flags & 0x06:                  # CURRENT / PARENT: not a name
                continue
            name.append(e[5:])
            have_name = True
        elif sig == b"SL":
            is_link = True
        elif sig == b"CL" and len(e) >= 12:
            child = int.from_bytes(e[4:8], "little")
        elif sig == b"RE":
            relocated = True
    nm = (b"".join(name).decode("utf-8", "surrogateescape")
          if have_name else None)
    return nm, is_link, child, relocated


def _rr_skip(data, root_start, root_size):
    """The Rock Ridge SP entry's LEN_SKP when the root's "." record carries
    one (SUSP is in use on this image), else None."""
    if root_start + ISO_REC_FIXED + 1 > len(data):
        return None
    rl = data[root_start]
    if rl < ISO_REC_FIXED + 1 or rl > root_size:
        return None
    rec = data[root_start:root_start + rl]
    su = rec[ISO_REC_FIXED + rec[32] + (0 if rec[32] % 2 else 1):]
    if len(su) >= 7 and su[0:2] == b"SP" and su[4:6] == b"\xbe\xef":
        return su[6]
    return None


def read_iso_records(data):
    """The ISO's directory records, read from the image bytes.

    Returns {(parent_path, name): record} where record = {is_dir, size, start,
    rr, is_link} for every real member under the primary volume descriptor's
    root, plus {(path, None): {"start", "size"}} for each directory listed.  A
    directory record is only accepted when its both-endian extent LBA and data
    length agree in both byte orders and its extent lies inside the file:
    never by matching a name at an arbitrary offset (a 6-byte
    ISO_REC_FIXED-less scan finds every name at many false positions inside
    2048-byte sectors).

    NAMES.  When the root's "." record carries a SUSP "SP" entry the image is
    Rock Ridge, and each member's name is its "NM" entry (POSIX case, full
    length, CE continuations followed): that is the only spelling that matches
    a real path on a Debian netinst, whose ECMA-119 identifiers are truncated
    8.3 forms (DEBIAN_I for debian-installer, BINARY_A for binary-amd64).  "SL"
    marks a symlink (is_link); a "CL" placeholder is followed to the relocated
    directory and the "RE" original plus the root rr_moved holder are hidden,
    as every Rock Ridge reader does.  Without SUSP (or for a record with no
    NM) the ECMA-119 identifier is kept as stored, minus ";1" and a trailing
    ".", with rr=False; callers that look for a fixed member match it
    case-insensitively, so a /pool stored as POOL is still /pool.

    A directory whose extent was already walked on the way to it is a cycle no
    real ISO contains: it is recorded once and never descended, so a malformed
    image cannot make the walk unbounded (a record that names a new path but
    repeats an ancestor's extent -- root/LOOP with root's own extent -- would
    otherwise push LOOP, LOOP/LOOP, ... forever)."""
    out = {}
    if len(data) < ISO_PVD_OFFSET + ISO_LBS:
        return out
    root = None
    off = ISO_PVD_OFFSET
    while off + ISO_LBS <= len(data):
        vd = data[off:off + ISO_LBS]
        if vd[1:6] != b"CD001":
            break
        kind = vd[0]
        if kind == 255:
            break
        if kind == 1:
            r = vd[156:156 + 34]
            lba_l = int.from_bytes(r[2:6], "little")
            lba_b = int.from_bytes(r[6:10], "big")
            sz_l = int.from_bytes(r[10:14], "little")
            sz_b = int.from_bytes(r[14:18], "big")
            if (r[0] == 34 and lba_l == lba_b and sz_l == sz_b and sz_l > 0
                    and lba_l * ISO_LBS + sz_l <= len(data)):
                root = (lba_l, sz_l)
        off += ISO_LBS
    if root is None:
        return out
    rr_skip = _rr_skip(data, root[0] * ISO_LBS, root[1])
    stack = [("", root[0] * ISO_LBS, root[1])]
    seen = set()
    walked = set()          # (start, size): a directory's identity is its extent
    while stack:
        path, start, size = stack.pop()
        if (path, start) in seen or start < 0 or start + size > len(data):
            continue
        seen.add((path, start))
        walked.add((start, size))
        out[(path, None)] = {"start": start, "size": size}
        pos, end = start, start + size
        while pos + 1 <= end:
            rl = data[pos]
            if rl == 0:                       # padding to the next sector
                pos = ((pos // ISO_LBS) + 1) * ISO_LBS
                continue
            if rl < ISO_REC_FIXED or pos + rl > end:
                break
            rec = data[pos:pos + rl]
            lba_l = int.from_bytes(rec[2:6], "little")
            lba_b = int.from_bytes(rec[6:10], "big")
            sz_l = int.from_bytes(rec[10:14], "little")
            sz_b = int.from_bytes(rec[14:18], "big")
            nl = rec[32]
            raw = rec[33:33 + nl]
            if lba_l != lba_b or sz_l != sz_b or len(raw) != nl:
                pos += rl
                continue
            isdir = bool(rec[25] & 0x02)
            if nl == 1 and raw in (b"\x00", b"\x01"):
                pos += rl                        # "." / "..": recorded by walk()
                continue
            name = raw.decode("latin-1")
            name = name[:-2] if name.endswith(";1") else name
            name = name[:-1] if name.endswith(".") else name
            rr = is_link = False
            ext, length = lba_l * ISO_LBS, sz_l
            if rr_skip is not None:
                nm, is_link, child, relocated = _rock_ridge(data, rec, rr_skip)
                if relocated:
                    pos += rl                    # shown at its CL placeholder
                    continue
                if nm is not None:
                    name, rr = nm, True
                    if not path and nm in ("rr_moved", ".rr_moved") and isdir:
                        pos += rl                # the relocation holder
                        continue
                if child is not None:
                    cst = child * ISO_LBS
                    if cst + ISO_REC_FIXED <= len(data) and data[cst] >= ISO_REC_FIXED:
                        isdir, ext = True, cst
                        length = int.from_bytes(data[cst + 10:cst + 14], "little")
            full = (path + "/" + name) if path else name
            out[(path, name)] = {"is_dir": isdir, "size": length,
                                 "start": ext, "rr": rr,
                                 "is_link": is_link and not isdir}
            # An extent already on the path to here is a cycle: record the
            # member, but never descend (it would name a new path each turn).
            if isdir and (ext, length) not in walked:
                stack.append((full, ext, length))
            pos += rl
    return out


def iso_member_bytes(data, rec, src, path):
    """The bytes of one regular ISO member, or None (with a FAIL)."""
    if rec["start"] + rec["size"] > len(data):
        fail(src, path, "ISO member's extent runs past the end of the image")
        return None
    return data[rec["start"]:rec["start"] + rec["size"]]


def iso_verify(listing_text, data, src):
    """Cross-check the xorriso listing against the ISO's directory records.

    Returns the record map when the listing and the ISO agree at every
    directory depth, else None with a FAIL.  Every listed directory must exist
    on the ISO as a directory; every listed member must exist as the same kind
    (dir, file or symlink) and every regular file with the same size (xorriso
    prints 0 for a directory, so directories are matched by name and member
    set, not size); a directory the listing omits FAILS (a subset listing
    would silently skip a whole subtree, and the scan must see every byte the
    medium argument is about)."""
    recs = read_iso_records(data)
    if not recs:
        fail(src, "iso", "ISO has no readable ECMA-119 root directory")
        return None
    lst = parse_iso_listing(listing_text, src)
    if not lst:
        fail(src, "iso", "iso listing is empty")
        return None
    on_iso = {}
    for (parent, name) in recs:
        if name is None:
            on_iso.setdefault(parent, {})   # an empty directory is still one
            continue
        on_iso.setdefault(parent, {})[name] = recs[(parent, name)]
    if set(lst) != set(on_iso):
        missing = sorted(set(on_iso) - set(lst))
        extra = sorted(set(lst) - set(on_iso))
        fail(src, "iso", f"iso listing and the ISO disagree on the directory "
                         f"set (not listed: {missing[:5]}; not on the ISO: "
                         f"{extra[:5]})")
        return None
    for d in sorted(lst):
        listed = {name: (kind, size) for name, kind, size in lst[d]
                  if name not in (".", "..")}
        actual = on_iso[d]
        if set(listed) != set(actual):
            fail(src, f"iso:{d or '/'}",
                 f"iso listing and the ISO disagree on the members of {d or '/'} "
                 f"(not listed: {sorted(set(actual) - set(listed))[:5]}; not on "
                 f"the ISO: {sorted(set(listed) - set(actual))[:5]})")
            return None
        for name, (kind, size) in sorted(listed.items()):
            rec = actual[name]
            want = ("dir" if rec["is_dir"]
                    else "link" if rec.get("is_link") else "file")
            if want != kind:
                fail(src, f"iso:{d or '/'}/{name}",
                     f"ISO has a {want} here but the listing says {kind}")
                return None
            if kind in ("dir", "link"):
                continue
            if size != rec["size"]:
                fail(src, f"iso:{d or '/'}/{name}",
                     f"ISO extent is {rec['size']} bytes but the listing says {size}")
                return None
    return recs


def scan_substrate_iso(ref, iso, work, src, listing=None):
    """--substrate-iso: the pinned installer substrate's own packages.

    Checks, using the image scan's helpers unchanged:
      1. every udeb in the ISO's `/cdrom` pool  -- authorize_pool()
      2. every udeb/deb in the ISO's installer initrd (bytes + dpkg status) --
         the SAME _scan_initrd() the image scan's ESP path uses
      3. the one-kernel ruling for the substrate (audit_kernel_purity)

    The /cdrom pool is what stage_provenance_gate() finds in the finished
    image's `/pool` + `/dists`, and the initrd is what it finds in initrd-status,
    so an unreviewed substrate udeb is reported HERE, before the 13-minute
    mirror, instead of after layers + image.

    With `listing`, the host needs NO xorriso: the manifest is verified against
    the ISO bytes (iso_verify) and the members are read from their extents."""
    if not os.path.isfile(iso):
        fail(src, iso, "substrate ISO is missing")
        return 0
    with open(iso, "rb") as fh:
        data = fh.read()
    if len(data) < ISO_PVD_OFFSET + ISO_LBS or data[ISO_PVD_OFFSET + 1:ISO_PVD_OFFSET + 6] != b"CD001":
        fail(src, iso, "not an ISO9660 image (no primary volume descriptor)")
        return 0
    if listing is not None:
        if not os.path.isfile(listing):
            fail(src, listing, "--iso-listing file is missing")
            return 0
        recs = iso_verify(slurp(listing, errors="replace"), data, src)
        if recs is None:
            return 0
    else:
        recs = read_iso_records(data)
        if not recs:
            fail(src, iso, "ISO has no readable ECMA-119 root directory")
            return 0
    # Both substrate allowances (the one-kernel exemption and the d-i build
    # markers) hold only for the substrate whose sha256 manifests/base.pin pins:
    # they clear records by NAME, and a name means something only inside bytes
    # that were pinned.  Any other ISO is checked without them.
    iso_sha = hashlib.sha256(data).hexdigest()
    pinned = iso_sha in _pinned_substrate_shas(ref.root)
    optin = _ncz_build_context(ref.root)
    if optin and not pinned:
        print(f"NOTE  [{src}] {os.path.basename(iso)} (sha256 {iso_sha[:12]}) is not "
              f"the sha256-pinned substrate (manifests/base.pin): no one-kernel "
              f"exemption and no d-i build-marker allowance")
    old_substrate_scan = getattr(ref, "substrate_scan", None)
    ref.substrate_scan = {"sha256": iso_sha, "pinned": pinned,
                          "kernel_exempt": optin and pinned}
    owned = tempfile.mkdtemp(prefix="ncz-isoscan-", dir=work)
    try:
        total = 0
        # 1. the /cdrom pool: its Packages index + every pool file it names.
        pool = os.path.join(owned, "pool")
        os.makedirs(pool, exist_ok=True)
        # A directory whose records store POOL/ (ECMA-119 upper case) is the
        # /cdrom pool exactly as one storing pool/ is: match the fixed names
        # case-insensitively so no real substrate is reported as pool-less.
        pool_recs = {(p, n): r for (p, n), r in recs.items()
                     if n is not None and not r["is_dir"]
                     and (("pool" == p.lower() or p.lower().startswith("pool/"))
                          or ("dists" == p.lower()
                              or p.lower().startswith("dists/")))}
        if not any(p.lower().startswith("pool") for (p, _n) in pool_recs):
            fail(src, iso, "substrate ISO carries no /pool tree (d-i cannot "
                           "install from it, and its udebs cannot be authorized)")
            return total
        emitted = 0
        for (p, n), r in sorted(pool_recs.items()):
            rel = (p + "/" + n) if p else n
            # read_iso_records() maps names to their ls(1) (lower-case) form, so
            # the two fixed spellings are matched case-insensitively here.
            low = rel.lower()
            # The d-i index on a real netinst is Packages.gz only (no plain
            # Packages): accept the compressed forms, which authorize_pool()
            # reads through read_maybe_compressed().
            base_low = low.rsplit("/", 1)[-1]
            if low.startswith("dists/") and not (
                    base_low in ("packages", "release",
                                 "packages.gz", "packages.xz")):
                continue
            # Every dists/ index, not only debian-installer's: a real netinst's
            # /pool also carries the .debs that dists/<suite>/main/binary-<arch>
            # lists, and authorize_pool(orphan_root=pool) reports any pool file
            # no index lists -- exactly as the finished-image /cdrom gate does
            # (it rglobs every Packages* under /dists).  Filtering to the d-i
            # index turned every such .deb into an "orphan pool file".
            if low.startswith("pool/") and not low.endswith((".udeb", ".deb")):
                continue
            if r.get("is_link"):
                continue           # a symlink's extent is not the target's bytes
            b = iso_member_bytes(data, r, src, rel)
            if b is None:
                return total
            # Materialise under the ls(1) (lower-case) spelling a real
            # `xorriso -osirrox` extraction produces, EXCEPT the index stem:
            # authorize_pool()'s rglob looks for "Packages*"/"Release", the
            # spelling the finished image carries, and the ECMA-119 records
            # store those names upper case.
            # A Rock Ridge name IS the real spelling (Packages.gz, mixed-case
            # pool names): keep it.  Only a bare ECMA-119 record needs the
            # lower-case + index-stem mapping above.
            if r.get("rr"):
                parts = rel.split("/")
            else:
                parts = rel.lower().split("/")
                base = parts[-1]
                for stem in ("packages", "release"):
                    if base == stem or base.startswith(stem + "."):
                        parts[-1] = stem.capitalize() + base[len(stem):]
                        break
            dst = os.path.join(pool, *parts)
            os.makedirs(os.path.dirname(dst), exist_ok=True)
            with open(dst, "wb") as fh:
                fh.write(b)
            emitted += 1
        if not emitted:
            fail(src, iso, "substrate ISO's /pool + d-i /dists carry no readable "
                           "index or package")
            return total
        # orphan_root=pool: a pool file that NO Packages index lists is a
        # finding, exactly as in the finished-image scan (authorize_pool above).
        # Without it an unauthorized udeb simply dropped into /pool would be
        # invisible to this gate -- the C3 failure it exists to catch early.
        # The one-kernel exemption is opted into per trust root via
        # release.conf: NCZ_ONE_KERNEL_SUBSTRATE_UDEBS=exempt (docs/ONE-KERNEL.md).
        # Deliberately only here: the finished image is still checked without it.
        # It also needs the ISO to be the sha256-pinned substrate (above).
        _okx = (ref.substrate_scan or {}).get("kernel_exempt", False)
        auth = authorize_pool(ref, pool, ref.idx, src + ":/cdrom", flat=False,
                              exempt_substrate_kernel=_okx,
                              orphan_root=pool, sid_idx=ref.sid_idx)
        if auth is None:
            fail(src, iso, "the substrate's /cdrom pool is not fully authorized "
                           "(an installer udeb has no reviewed origin)")
            return total
        total += sum(1 for _ in auth)
        print(f"INPUT  [{src}] {os.path.basename(iso)}: /cdrom pool authorized "
              f"({len(auth)} package file(s))")
        # 2. every installer initrd: its udebs and its udpkg status.
        initrds = [(p + "/" + n if p else n, r) for (p, n), r in recs.items()
                   if n is not None and not r["is_dir"] and not r.get("is_link")
                   and n.lower().endswith(".gz") and initrd_candidate(n)]
        if not initrds:
            fail(src, iso, "substrate ISO carries no installer initrd (nothing to "
                           "check for udebs the pool does not list)")
        for rel, r in sorted(initrds):
            b = iso_member_bytes(data, r, src, rel)
            if b is None:
                continue
            ip = os.path.join(owned, "initrd-" + re.sub(r"[^A-Za-z0-9_.-]", "_", rel))
            with open(ip, "wb") as fh:
                fh.write(b)
            total += _scan_initrd(ref, ip, owned, src=src + ":initrd",
                                  skip_kernel_artifacts=_okx)
        total += audit_kernel_purity(ref, src + ":substrate")
        return total
    finally:
        ref.substrate_scan = old_substrate_scan
        shutil.rmtree(owned, ignore_errors=True)


def scan_input_evidence(work, iso, src="iso"):
    """--iso-evidence DIR: emit the `xorriso -find / -exec lsdl` listing (the
    whole tree, Rock Ridge names, sizes) into DIR so a host without xorriso can run the SAME
    check with --substrate-iso ISO --iso-listing DIR/iso-listing.txt.  The ISO
    must be present because xorriso reads it.  This WRITES a manifest; it
    renders no verdict, so it is the one mode that may pair --ubuntu-only with
    --substrate-iso (main() refuses every other pairing).  Returns 0."""
    if not need_tool("xorriso"):
        return 0
    if not os.path.isfile(iso):
        fail(src, iso, "no such substrate ISO (--iso-evidence reads it)")
        return 0
    os.makedirs(work, exist_ok=True)
    out = os.path.join(work, "iso-listing.txt")
    # The whole tree in the one shape parse_iso_listing() reads: iso_verify()
    # refuses a listing that omits any directory, so a per-directory `-ls`
    # (short names, no sizes, no subtrees) can never verify.
    r = run(["xorriso", "-indev", iso, "-find", "/", "-exec", "lsdl", "--"],
            capture_output=True, text=True)
    if r.returncode != 0 or not r.stdout.strip():
        fail(src, iso, f"xorriso -find / -exec lsdl failed: "
                       f"{(r.stderr or '').strip()[-200:]}")
        return 0
    tmp = out + ".tmp"
    with open(tmp, "w") as fh:
        fh.write(ISO_LISTING_HEADER + "\n" + r.stdout)
    os.replace(tmp, out)
    print(f"ISO-EVIDENCE  wrote {out}")
    return 0



def main():
    ap = argparse.ArgumentParser(
        description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--ubuntu-only", action="store_true")
    ap.add_argument("--root-dir",
                    help="the trust root whose release.conf + manifests/ are read "
                         "(default: this checkout).  The tests drive an isolated "
                         "fixture root; the build always uses the checkout.")
    ap.add_argument("--index-dir",
                    help="directory holding the verified snapshot index (required "
                         "unless --ubuntu-only or --verify-mirror)")
    ap.add_argument("--fetch-index", action="store_true")
    ap.add_argument("--verify-mirror",
                    help="verify an offline mirror root (dists/<codename>/...) and "
                         "its referenced pool bytes against the pinned signed index")
    ap.add_argument("--debs", action="append", default=[])
    ap.add_argument("--packages", action="append", default=[])
    ap.add_argument("--status", action="append", default=[])
    ap.add_argument("--rootfs", action="append", default=[])
    ap.add_argument("--squashfs", action="append", default=[])
    ap.add_argument("--image", action="append", default=[])
    ap.add_argument("--receipt", action="append", default=[],
                    help="JSON receipt pinning build-timestamped NCZ debs "
                         "(ncz_timestamped_debs), same shape as a finished-image "
                         "<img>.receipt.json. Authorizes those debs for --debs / "
                         "--packages scans (the pre-build provenance-inputs stage "
                         "uses it for the freshly-built singularity payload deb). "
                         "The --image scan's own receipt takes precedence.")
    ap.add_argument("--work", help="scratch dir for --image (not tmpfs)")
    ap.add_argument("--variant", choices=("desktop", "server", "converged"), default="desktop",
                    help="server: --image is a Magnetar medium (receipt "
                         "variant=server, no layer or offline pool on it); its "
                         "downloaded payload is scanned from --server-payload")
    ap.add_argument("--server-payload",
                    help="with --variant server or converged: directory holding the pinned "
                         "base.squashfs and asset bundle")
    # ---- stage-25 input modes (docs/BUILD-STABILITY.md M1) ------------------
    ap.add_argument("--rootfs-tar", action="append", default=[],
                    help="a prebuilt input rootfs .tar.zst: safe-extract and scan "
                         "it exactly as scan_image() scans the one inside the "
                         "finished image (stage 25)")
    ap.add_argument("--substrate-iso", action="append", default=[],
                    help="the pinned installer substrate ISO: authorize its "
                         "/cdrom pool against the pinned snapshot + "
                         "manifests/sid-exceptions.tsv and scan its installer "
                         "initrd (stage 25).  Needs no xorriso, no root, no mount")
    ap.add_argument("--iso-listing",
                    help="with --substrate-iso: the `xorriso -find / -exec lsdl` manifest for "
                         "that ISO (see --iso-evidence).  Verified against the "
                         "ISO's own directory records before it is trusted.")
    ap.add_argument("--iso-evidence",
                    help="write the `xorriso -find / -exec lsdl` manifest for --substrate-iso "
                         "ISO into this directory (needs xorriso; for a host "
                         "without it)")
    a = ap.parse_args()

    # The offline lint mode must never be usable to downgrade a shipping scan.
    # --iso-evidence is the one exception: it only WRITES the xorriso manifest
    # for an ISO and renders no verdict, so it is the sole mode that may pair
    # --ubuntu-only with --substrate-iso (refused otherwise, below).
    if a.ubuntu_only and (a.image or a.verify_mirror or a.rootfs_tar
                          or (a.substrate_iso and not a.iso_evidence)):
        ap.error("--ubuntu-only cannot be combined with --image, --verify-mirror, "
                 "--rootfs-tar or --substrate-iso (the shipping scan must not be "
                 "downgraded)")
    if a.iso_evidence is not None and not a.ubuntu_only:
        # It WRITES a manifest and renders no verdict; a scan that silently
        # ignored it would report a pass the caller thinks covers the ISO.
        ap.error("--iso-evidence is evidence-only: pair it with --ubuntu-only")
    if a.ubuntu_only and a.iso_evidence and (
            a.substrate_iso and (a.debs or a.packages or a.status or a.rootfs
                                 or a.squashfs)):
        ap.error("--iso-evidence with --ubuntu-only emits evidence only; it does "
                 "not accept other scan inputs")

    if a.ubuntu_only and a.iso_evidence and a.substrate_iso:
        # Evidence-only: WRITE the xorriso manifest and stop.  No Ref is built,
        # so this needs no trust root and no verified index -- that is exactly
        # what it emits the manifest FOR (a host without xorriso then verifies
        # with --substrate-iso ISO --iso-listing DIR/iso-listing.txt).
        # One evidence directory describes one ISO: a single listing silently
        # applied to several would leave every ISO after the first unlisted
        # while the run exits 0, which is exactly the incomplete evidence this
        # mode exists to avoid.
        if len(a.substrate_iso) != 1:
            ap.error("--iso-evidence applies to exactly one --substrate-iso "
                     f"(got {len(a.substrate_iso)})")
        if not a.work:
            ap.error("--iso-evidence needs --work DIR (scratch, not tmpfs)")
        os.makedirs(a.work, exist_ok=True)
        scan_input_evidence(a.iso_evidence, a.substrate_iso[0])
        sys.exit(1 if FAILS else 0)

    if a.verify_mirror:
        if not a.index_dir:
            die("--verify-mirror needs --index-dir for the verified upstream "
                "snapshot index that authorizes the candidate packages")
        ref = Ref(a)
        # A candidate mirror may legitimately carry a build-timestamped NCZ deb
        # (the freshly built singularity payload): authorize it from the
        # pre-build receipt before any finished image exists.  The --image scan's
        # own <img>.receipt.json is separate and takes precedence there.
        for _r in a.receipt:
            if os.path.isfile(_r):
                load_receipt_ts(ref, _r, "receipt")
            else:
                fail("receipt", _r, "requested receipt is missing")
        ok = verify_candidate_mirror(ref, a.verify_mirror, a.index_dir, a.fetch_index)
        print(f"== verify-mirror {a.verify_mirror}: {'OK' if ok else 'FAIL'}")
        sys.exit(0 if ok else 1)

    if not (a.debs or a.packages or a.status or a.rootfs or a.squashfs or a.image
            or a.rootfs_tar or a.substrate_iso or a.iso_evidence):
        ap.error("nothing to scan")
    if not a.ubuntu_only and not a.index_dir:
        die("no verified snapshot index (use --index-dir DIR, --fetch-index); failing closed")

    ref = Ref(a)
    # Pre-build receipts (--receipt) authorize build-timestamped NCZ debs for the
    # input-level scan.  The --image path clears/restores receipt_ts around its
    # own <img>.receipt.json, so an image scan is never authorized by these.
    for r in a.receipt:
        if os.path.isfile(r):
            load_receipt_ts(ref, r, "receipt")
        else:
            fail("receipt", r, "requested receipt is missing")
    total = 0
    for d in a.debs:
        total += scan_debs(ref, d, d)
    for f in a.packages:
        if not os.path.isfile(f):
            fail(f, f, "requested Packages file is missing")
            continue
        if scan_packages(ref, read_maybe_compressed(f), f) == 0:
            fail(f, f, "requested Packages file has no records")
    for f in a.status:
        if not os.path.isfile(f):
            fail(f, f, "requested status file is missing")
            continue
        if scan_status(ref, slurp(f, errors="replace"), f) == 0:
            fail(f, f, "requested status file has no records")
    for r in a.rootfs:
        total += scan_rootfs(ref, r, r)
    for s in a.squashfs:
        total += scan_squashfs(ref, s, s)
    if (a.variant in ("server", "converged") or a.server_payload) and not a.image:
        ap.error("--variant server/converged and --server-payload apply to --image")
    if a.server_payload and a.variant not in ("server", "converged"):
        ap.error("--server-payload needs --variant server or converged")
    for im in a.image:
        if not a.work:
            ap.error("--image needs --work DIR")
        total += scan_image(ref, im, a.work, a.variant, a.server_payload)

    # ---- stage-25 input modes ---------------------------------------------
    if (a.rootfs_tar or a.substrate_iso or a.iso_listing
            or a.iso_evidence) and not a.work:
        ap.error("--rootfs-tar / --substrate-iso need --work DIR (scratch, "
                 "not tmpfs)")
    if a.iso_listing and not a.substrate_iso:
        ap.error("--iso-listing needs --substrate-iso")
    if a.iso_listing and len(a.substrate_iso) > 1:
        ap.error("--iso-listing applies to exactly one --substrate-iso")
    if a.iso_evidence and not a.substrate_iso:
        ap.error("--iso-evidence needs --substrate-iso (it lists that ISO)")
    if a.iso_evidence is not None and not a.iso_evidence.strip():
        ap.error("--iso-evidence DIR must not be empty")
    if a.work:
        os.makedirs(a.work, exist_ok=True)
    for tb in a.rootfs_tar:
        total += scan_rootfs_tar(ref, tb, a.work, "input:" + os.path.basename(tb))
    for iso in a.substrate_iso:
        total += scan_substrate_iso(ref, iso, a.work,
                                    "input:" + os.path.basename(iso),
                                    listing=a.iso_listing)

    mode = ("ubuntu-only" if a.ubuntu_only
            else f"forky-provenance (snapshot {ref.pin}, {len(ref.idx)} forky "
                 f"index entries, {len(ref.sid)} reviewed sid exceptions)")
    print(f"== {mode}: {total} packages checked, {len(FAILS)} failure(s)")
    sys.exit(1 if FAILS else 0)


if __name__ == "__main__":
    try:
        main()
    except SystemExit:
        raise
    except FileNotFoundError as e:
        die(f"missing tool or file: {e}")
    except Exception as e:  # noqa: BLE001 - deterministic nonzero, no traceback
        die(f"{type(e).__name__}: {e}")
