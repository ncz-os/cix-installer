#!/bin/bash
# check-pin-coherence.sh -- cross-file pin agreement inside one commit
# (docs/BUILD-STABILITY.md, measure M3).  Offline: reads only the tree.
#
# Rules (each reported as "[pin-coherence] OK|FAIL|SKIP <rule>: ..."):
#   snapshot         base.pin amd64 + arm64 snapshot == release.conf
#                    NCZ_BASE_MIRROR_SNAPSHOT == forky-snapshot.tsv snapshot ==
#                    determinism.pin snapshot.  Always repo-wide: a half re-pin
#                    is wrong for every arch.
#   sid-exceptions   every manifests/sid-exceptions.tsv row's snapshot == the pin
#   rootfs-inputs    every prebuilt rootfs row in manifests/build-inputs.tsv
#                    records the snapshot it was built at, and it is the pin.
#                    Until M8 adds a snapshot column, the record is the note's
#                    "snapshot YYYYMMDDTHHMMSSZ".
#   kernel-revision  the +rNNN packaging revision == every assets/kernel-manifest.json
#                    kernel deb == every manifests/ncz-packages.tsv Sky1 kernel
#                    row, and each manifest deb has a ledger row with the same
#                    sha256.  The packaging revision is assets/kernel/mainline.deb-revision
#                    when that file exists (a repackaging of the staged release;
#                    never older than it), else the rNNN of assets/kernel/mainline.release.
#                    Two data models (docs/KERNEL-TWO-LINE-PLAN.md): one-kernel
#                    (linux-image-cixmini / linux-headers-cixmini / cixmini-boot
#                    from one BUILD_REV, all compared to the packaging revision)
#                    and two-line (versioned linux-image-<KVER> / linux-headers-<KVER>
#                    per line, each compared to its PKG_<line>_arm64 in
#                    assets/kernel/KERNEL-LINES; cixmini-boot keeps its own
#                    revision until repackaged, docs/ESP-REFRESH.md).
#                    arm64 only.
#   determinism-digests  every manifest_*_sha256 row of manifests/determinism.pin equals the
#                    sha256 of the manifest it pins (build-inputs, vendor-debs, ncz-packages,
#                    vendor-repos). A ledger or input change without a build/gen-base-pin.sh
#                    regeneration in the same commit passes every other rule here and fails
#                    stage 06 provenance-inputs (arm64 run 75a, 2026-11-23).
#   tracked-debs     every .deb tracked in git under assets/ has an exact
#                    (name, version, arch) row in manifests/ncz-packages.tsv or
#                    manifests/vendor-debs.tsv whose sha256 is the file's.
#
# Usage: build/check-pin-coherence.sh [--root DIR] [--arch amd64|arm64] [--phase pin|ledger]
#   --arch limits the per-arch rules (rootfs rows, sid rows, debs of that arch
#   or "all"; the kernel rule runs for arm64 only).  Default: every arch.
#   --phase pin checks kernel pins before debs exist; ledger (default) also
#   requires kernel deb manifest and ledger agreement. Other checks run in both.
# Exit: 0 coherent, 1 at least one FAIL, 2 usage error / not a repo tree.
set -uo pipefail
HERE="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
ROOT="$(cd "$HERE/.." && pwd)"
ARCH=""
PHASE=ledger
usage() { echo "usage: $0 [--root DIR] [--arch amd64|arm64] [--phase pin|ledger]" >&2; exit 2; }
while [ $# -gt 0 ]; do
    case "$1" in
        --root) [ $# -ge 2 ] || usage; ROOT="$2"; shift 2 ;;
        --arch) [ $# -ge 2 ] || usage; ARCH="$2"; shift 2 ;;
        --phase) [ $# -ge 2 ] || usage; PHASE="$2"; shift 2 ;;
        -h|--help) sed -n '2,25p' "$0"; exit 0 ;;
        *) echo "[pin-coherence] unknown argument: $1" >&2; usage ;;
    esac
done
case "$PHASE" in pin|ledger) ;; *) echo "[pin-coherence] bad --phase '$PHASE'" >&2; usage ;; esac
case "$ARCH" in ""|amd64|arm64) ;; *) echo "[pin-coherence] bad --arch '$ARCH'" >&2; usage ;; esac
[ -d "$ROOT/manifests" ] && [ -f "$ROOT/release.conf" ] \
    || { echo "[pin-coherence] $ROOT is not a repo tree (no manifests/ or release.conf)" >&2; exit 2; }
git -C "$ROOT" rev-parse --is-inside-work-tree >/dev/null 2>&1 \
    || { echo "[pin-coherence] $ROOT is not a git work tree (tracked-debs needs git)" >&2; exit 2; }
# Every tracked file under assets/, at any depth; the .deb filter is applied
# below, not by a pathspec glob: GIT_GLOB_PATHSPECS / GIT_LITERAL_PATHSPECS in
# the caller's environment would otherwise stop 'assets/*.deb' at the first
# '/' (or match nothing) and the rule would pass on zero debs.
# The tracked-file list is read inside python (a single argv string is capped at 128 KiB and the
# assets listing is now larger than that); the pathspec env vars are still unset for the call.
exec python3 -I - "$ROOT" "$ARCH" "$PHASE" <<'PY'
import hashlib, json, re, sys
from pathlib import Path
from urllib.parse import unquote

root, arch, phase = Path(sys.argv[1]), sys.argv[2], sys.argv[3]
import os, subprocess
_env = {k: v for k, v in os.environ.items() if k not in (
    "GIT_GLOB_PATHSPECS", "GIT_NOGLOB_PATHSPECS", "GIT_LITERAL_PATHSPECS", "GIT_ICASE_PATHSPECS")}
_ls = subprocess.run(["git", "-C", str(root), "ls-files", "--", "assets"], env=_env, capture_output=True, text=True)
if _ls.returncode != 0:
    print("[pin-coherence] git ls-files failed in %s" % root, file=sys.stderr)
    sys.exit(2)
tracked = _ls.stdout
STAMP = re.compile(r"^[0-9]{8}T[0-9]{6}Z$")
KERNEL_PKGS = ("linux-image-cixmini", "linux-headers-cixmini", "cixmini-boot")
fails = 0

def say(kind, rule, msg):
    print(f"[pin-coherence] {kind} {rule}: {msg}")

def fail(rule, msg):
    global fails
    fails += 1
    say("FAIL", rule, msg)

def rows(rel):
    p = root / rel
    if not p.is_file():
        return None
    out = []
    for n, line in enumerate(p.read_text(encoding="utf-8").splitlines(), 1):
        if line.strip() and not line.startswith("#"):
            out.append((n, line.split("\t")))
    return out

def kv(rel):
    r = rows(rel)
    return None if r is None else {c[0]: c[1] for _, c in r if len(c) >= 2}

def arch_ok(a):
    return not arch or a in (arch, "all")

def sha256(p):
    h = hashlib.sha256()
    with open(p, "rb") as f:
        for b in iter(lambda: f.read(1 << 20), b""):
            h.update(b)
    return h.hexdigest()

def split_deb(name):  # name_version_arch.deb -> (name, version, arch) | None
    m = re.match(r"^([^_]+)_([^_]+)_([^_]+)\.deb$", name)
    return (m.group(1), unquote(m.group(2)), m.group(3)) if m else None

def revision(version):
    m = re.search(r"\+(r[0-9]+)$", version)
    return m.group(1) if m else None

# --- snapshot ---------------------------------------------------------------
pin = None
seen = {}
rc_lines = [l for l in (root / "release.conf").read_text(encoding="utf-8").splitlines()
            if l.startswith("NCZ_BASE_MIRROR_SNAPSHOT=")]
if len(rc_lines) != 1:
    fail("snapshot", f"release.conf has {len(rc_lines)} NCZ_BASE_MIRROR_SNAPSHOT= lines (want exactly 1)")
else:
    v = rc_lines[0].split("=", 1)[1].strip().strip('"')
    if STAMP.match(v):
        pin = v
        seen["release.conf NCZ_BASE_MIRROR_SNAPSHOT"] = v
    else:
        fail("snapshot", f"release.conf NCZ_BASE_MIRROR_SNAPSHOT '{v}' is not YYYYMMDDTHHMMSSZ")
bp = rows("manifests/base.pin")
if bp is None:
    fail("snapshot", "manifests/base.pin is missing")
else:
    archs = {}
    for n, c in bp:
        if len(c) < 4:
            fail("snapshot", f"manifests/base.pin:{n}: fewer than 4 columns")
            continue
        archs[c[0]] = c[3]
        seen[f"base.pin {c[0]}"] = c[3]
    for a in ("amd64", "arm64"):
        if a not in archs:
            fail("snapshot", f"manifests/base.pin has no {a} row")
for rel in ("manifests/forky-snapshot.tsv", "manifests/determinism.pin"):
    d = kv(rel)
    if d is None or "snapshot" not in d:
        fail("snapshot", f"{rel} has no snapshot row")
    else:
        seen[f"{Path(rel).name} snapshot"] = d["snapshot"]
if pin is None and seen:
    pin = next(iter(seen.values()))
if len(set(seen.values())) > 1:
    fail("snapshot", "pins disagree: " + ", ".join(f"{k}={v}" for k, v in seen.items()))
elif pin:
    say("OK", "snapshot", f"{pin} in " + ", ".join(seen))

# --- sid-exceptions ---------------------------------------------------------
sid = rows("manifests/sid-exceptions.tsv") or []
bad = 0
for n, c in sid:
    if len(c) < 10:
        fail("sid-exceptions", f"manifests/sid-exceptions.tsv:{n}: fewer than 10 columns"); bad += 1
    elif arch_ok(c[2]) and c[9] != pin:
        fail("sid-exceptions", f"manifests/sid-exceptions.tsv:{n}: {c[0]} {c[1]} {c[2]} reviewed at snapshot {c[9]}, pin is {pin}"); bad += 1
if not bad:
    say("OK", "sid-exceptions", f"{len(sid)} row(s) at the pin")

# --- sid-target-pins --------------------------------------------------------
bad = count = 0
for n, c in rows("manifests/vendor-debs.tsv") or []:
    if len(c) >= 6 and c[3] == "Debian sid" and arch_ok(c[2]):
        count += 1
        if f"/archive/debian/{pin}/pool/" not in c[4]:
            fail("sid-target-pins", f"manifests/vendor-debs.tsv:{n}: {c[0]} {c[1]} {c[2]} is not from the pinned snapshot {pin}; re-review or drop the row"); bad += 1
if not bad:
    say("OK", "sid-target-pins", f"{count} row(s) at the pin")

# --- rootfs-inputs ----------------------------------------------------------
bi = rows("manifests/build-inputs.tsv") or []
bad = checked = 0
for n, c in bi:
    if len(c) < 5 or not re.search(r"rootfs[^/]*\.tar(\.[a-z0-9]+)?$", c[1]) or not arch_ok(c[0]):
        continue
    checked += 1
    m = re.findall(r"snapshot ([0-9]{8}T[0-9]{6}Z)", c[4])
    if not m:
        fail("rootfs-inputs", f"manifests/build-inputs.tsv:{n}: {c[0]} {c[1]} records no build snapshot"); bad += 1
    elif any(s != pin for s in m):
        fail("rootfs-inputs", f"manifests/build-inputs.tsv:{n}: {c[0]} {c[1]} built at snapshot {','.join(m)}, pin is {pin}"); bad += 1
if not bad:
    say("OK", "rootfs-inputs", f"{checked} rootfs row(s) built at the pin")

# --- kernel-revision --------------------------------------------------------
ledger = rows("manifests/ncz-packages.tsv") or []
# AMD64 debs live in separate per-line manifests, not kernel-manifest.json.
# A legacy fixture without the contract keeps its historical behavior.
if phase == "ledger" and arch != "arm64" and (root / "assets/kernel/KERNEL-LINES").is_file():
    before = fails
    try:
        entries = {}
        for line in (root / "assets/kernel/KERNEL-LINES").read_text(encoding="utf-8").splitlines():
            if line and not line.startswith("#"):
                key, value = line.split("=", 1)
                entries[key] = value
        for ln in ("stable", "next"):
            kver, version = entries.get(f"KVER_{ln}_amd64"), entries.get(f"PKG_{ln}_amd64")
            if not kver or not version or version == "PENDING":
                fail("kernel-revision", f"KERNEL-LINES {ln} amd64 package is missing or PENDING")
                continue
            manifest = json.loads((root / f"assets/kernel/amd64-{ln}-manifest.json").read_text(encoding="utf-8"))
            if manifest.get("kver") != kver or manifest.get("package_revision") != version:
                fail("kernel-revision", f"amd64-{ln}-manifest.json does not match KERNEL-LINES")
            artifacts = manifest.get("artifacts") or {}
            for kind in ("image", "headers"):
                name = f"linux-{kind}-{kver}"
                filename = f"{name}_{version}_amd64.deb"
                artifact = artifacts.get(filename) or {}
                sha = artifact.get("sha256")
                matches = [c[3] for _, c in ledger if len(c) >= 4 and c[:3] == [name, version, "amd64"]]
                if not sha or not re.fullmatch(r"[0-9a-f]{64}", sha):
                    fail("kernel-revision", f"amd64-{ln}-manifest.json lacks a valid sha256 for {filename}")
                elif sha not in matches:
                    fail("kernel-revision", f"manifests/ncz-packages.tsv lacks {name} {version} amd64 with manifest sha256")
    except (OSError, ValueError, UnicodeError, TypeError, AttributeError) as e:
        fail("kernel-revision", f"cannot validate amd64 kernel ledger: {e}")
    if fails == before:
        say("OK", "kernel-revision", "amd64 current kernel pairs match their manifests and ledger")
if phase == "pin":
    bad_before = fails
    kp = root / "assets/kernel/KERNEL-LINES"
    copy = root / "packaging/ncz-boot-refresh/KERNEL-LINES"
    try:
        raw = kp.read_bytes()
        if copy.read_bytes() != raw:
            fail("kernel-revision", "KERNEL-LINES copies differ")
        entries = {}
        for line in raw.decode("utf-8").splitlines():
            if line and not line.startswith("#"):
                key, value = line.split("=", 1)
                if key in entries:
                    fail("kernel-revision", f"duplicate KERNEL-LINES key {key}")
                entries[key] = value
        lib = root / "build/lib/kernel-lines.sh"
        env = dict(os.environ, NCZ_KERNEL_LINES_FILE=str(kp))
        check = subprocess.run(["bash", "-c", '. "$1" && ncz_kl_validate --strict', "_", str(lib)],
                               env=env, capture_output=True, text=True)
        if check.returncode:
            fail("kernel-revision", f"KERNEL-LINES validation failed: {check.stderr.strip()}")
        default = entries.get("DEFAULT_LINE_desktop", "")
        view = json.loads((root / "assets/kernel/default-kernel.json").read_text(encoding="utf-8"))
        for a in ("amd64", "arm64"):
            for key, prefix in (("kver", "KVER"), ("pkgversion", "PKG")):
                expected = entries.get(f"{prefix}_{default}_{a}")
                if not expected or view.get(a, {}).get(key) != expected:
                    fail("kernel-revision", f"default-kernel.json {a}.{key} does not match KERNEL-LINES")
        if arch != "amd64":
            for line, filename in (("stable", "stable.release"), ("next", "mainline.release")):
                kver = entries.get(f"KVER_{line}_arm64", "")
                pkg = entries.get(f"PKG_{line}_arm64", "")
                pm = re.fullmatch(re.escape(kver) + r"\+(r[0-9]+)", pkg) if kver else None
                release = (root / "assets/kernel" / filename).read_text(encoding="utf-8").strip()
                rm = re.fullmatch(r"(r[0-9]+)-" + re.escape(kver) + r"-[0-9]{8}", release) if kver else None
                if not pm or not rm:
                    fail("kernel-revision", f"{line} arm64 package or {filename} does not match KERNEL-LINES")
                elif int(pm.group(1)[1:]) < int(rm.group(1)[1:]):
                    fail("kernel-revision", f"{line} package revision is older than staged release")
                if line == "next":
                    deb_revision = root / "assets/kernel/mainline.deb-revision"
                    if deb_revision.exists():
                        values = [v.split("#", 1)[0].strip() for v in
                                  deb_revision.read_text(encoding="utf-8").splitlines()]
                        values = [v for v in values if v]
                        if not pm or values != [pm.group(1)]:
                            fail("kernel-revision", "mainline.deb-revision does not match next arm64 package revision")
    except (OSError, ValueError, UnicodeError, TypeError, AttributeError) as e:
        fail("kernel-revision", f"cannot validate kernel pins: {e}")
    if fails == bad_before:
        say("OK", "kernel-revision", "kernel pins agree; deb manifest and ledger deferred to ledger phase")
elif arch == "amd64":
    say("SKIP", "kernel-revision", "Sky1 kernel checks are arm64-only")
else:
    bad = 0
    rel_p = root / "assets/kernel/mainline.release"
    rel = rel_p.read_text(encoding="utf-8").strip() if rel_p.is_file() else ""
    m = re.match(r"^(r[0-9]+)-", rel)
    staged = m.group(1) if m else None
    if not staged:
        fail("kernel-revision", f"assets/kernel/mainline.release '{rel}' has no rNNN- revision"); bad += 1
    # The packaging revision the debs carry: assets/kernel/mainline.deb-revision
    # when present (a repackaging of the staged release, e.g. r293 over r292),
    # else the staged release's own revision.  Never older than the staged one.
    want, src = staged, f"mainline.release ({rel})"
    dr_p = root / "assets/kernel/mainline.deb-revision"
    if dr_p.is_file():
        vals = [l.split("#", 1)[0].strip() for l in dr_p.read_text(encoding="utf-8").splitlines()]
        vals = [v for v in vals if v]
        if len(vals) != 1 or not re.fullmatch(r"r[0-9]+", vals[0]):
            fail("kernel-revision", f"assets/kernel/mainline.deb-revision must hold exactly one rNNN value, has {vals}"); bad += 1
            want = None
        else:
            want, src = vals[0], f"mainline.deb-revision over staged {rel}"
            if staged and int(want[1:]) < int(staged[1:]):
                fail("kernel-revision", f"assets/kernel/mainline.deb-revision {want} is older than the staged release {rel}"); bad += 1
                want = None
    try:
        debs = json.loads((root / "assets/kernel-manifest.json").read_text(encoding="utf-8"))["kernel_debs"]
    except (OSError, ValueError, KeyError, TypeError) as e:
        fail("kernel-revision", f"assets/kernel-manifest.json unreadable: {e}"); bad += 1; debs = []
    if not debs and not bad:
        fail("kernel-revision", "assets/kernel-manifest.json pins no kernel_debs"); bad += 1
    # Two-line model (docs/KERNEL-TWO-LINE-PLAN.md): KERNEL-LINES carries a
    # package version per line; the versioned per-line packages replace the
    # one-kernel linux-image-cixmini / linux-headers-cixmini pair.  Detected
    # when KERNEL-LINES declares per-line packages; one-kernel trees without
    # that contract keep the single-BUILD_REV rule.
    kl = {}
    kl_p = root / "assets/kernel/KERNEL-LINES"
    if kl_p.is_file():
        for line in kl_p.read_text(encoding="utf-8").splitlines():
            line = line.split("#", 1)[0].strip()
            if "=" in line:
                k, v = line.split("=", 1)
                kl[k.strip()] = v.strip()
    line_pkgs = {}
    line_staged = {}   # package name -> (rNNN, release) staged for ITS line
    for ln in ("stable", "next"):
        kver, pkg = kl.get(f"KVER_{ln}_arm64", ""), kl.get(f"PKG_{ln}_arm64", "")
        if kl_p.is_file() and (not kver or not pkg or pkg == "PENDING"):
            fail("kernel-revision", f"KERNEL-LINES {ln} arm64 package is missing or PENDING"); bad += 1
        if kver and pkg and pkg != "PENDING":
            line_pkgs[f"linux-image-{kver}"] = pkg
            line_pkgs[f"linux-headers-{kver}"] = pkg
            # Each line is compared with ITS OWN staged release: next with
            # mainline.release, stable with stable.release.  Comparing the stable
            # line with the next line's release refused any pair whose stable
            # revision is lower than next's (r306 stable vs r307 next).
            lp = root / ("assets/kernel/mainline.release" if ln == "next" else f"assets/kernel/{ln}.release")
            lrel = lp.read_text(encoding="utf-8").strip() if lp.is_file() else ""
            lm = re.match(r"^(r[0-9]+)-", lrel)
            line_staged[f"linux-image-{kver}"] = line_staged[f"linux-headers-{kver}"] = (lm.group(1) if lm else None, lrel)
    # A populated two-line contract requires both current package pairs,
    # even if no new-version ledger or manifest entries have been written yet.
    # Trees without a two-line contract retain the legacy one-kernel rule.
    two_line = bool(line_pkgs)
    if two_line:
        manifest_packages = {split_deb(Path(str(d.get("file", ""))).name) for d in debs}
        ledger_packages = {(c[0], c[1], c[2]) for _, c in ledger if len(c) >= 4}
        required_pkgs = dict(line_pkgs)
        required_pkgs["cixmini-boot"] = "1.9+" + kl.get("BOOT_REV_arm64", "")
        for name, version in required_pkgs.items():
            expected = (name, version, "arm64")
            if expected not in ledger_packages:
                fail("kernel-revision", f"manifests/ncz-packages.tsv lacks current {name} {version} arm64"); bad += 1
            if expected not in manifest_packages:
                fail("kernel-revision", f"assets/kernel-manifest.json lacks current {name} {version} arm64"); bad += 1
    lrows = {}
    for n, c in ledger:
        if len(c) >= 4 and (c[0] in KERNEL_PKGS or (two_line and c[0] in line_pkgs)):
            lrows.setdefault((c[0], c[1], c[2]), []).append(c[3])
            r = revision(c[1])
            if r is None:
                fail("kernel-revision", f"manifests/ncz-packages.tsv:{n}: {c[0]} version has no +rNNN revision ({c[1]})"); bad += 1
            elif two_line and c[0] in line_pkgs:
                if c[1] != line_pkgs[c[0]]:
                    fail("kernel-revision", f"manifests/ncz-packages.tsv:{n}: {c[0]} {c[1]} != "
                         f"KERNEL-LINES {line_pkgs[c[0]]} for this line"); bad += 1
                elif line_staged[c[0]][0] and int(r[1:]) < int(line_staged[c[0]][0][1:]):
                    fail("kernel-revision", f"manifests/ncz-packages.tsv:{n}: {c[0]} {c[1]} is revision {r}, "
                         f"older than the staged release {line_staged[c[0]][1]}"); bad += 1
            elif two_line and c[0] == "cixmini-boot":
                pass  # boot helper: own revision until repackaged (docs/ESP-REFRESH.md), not a kernel line
            elif want and r != want:
                fail("kernel-revision", f"manifests/ncz-packages.tsv:{n}: {c[0]} {c[1]} is revision {r}, "
                     f"packaging revision is {want} ({src})"); bad += 1
    for d in debs:
        f = Path(str(d.get("file", ""))).name
        p = split_deb(f)
        if not p:
            fail("kernel-revision", f"assets/kernel-manifest.json: unparseable deb name '{f}'"); bad += 1; continue
        r = revision(p[1])
        if r is None:
            fail("kernel-revision", f"assets/kernel-manifest.json pins {f}: version has no +rNNN revision ({p[1]})"); bad += 1
        elif two_line and p[0] in line_pkgs:
            if p[1] != line_pkgs[p[0]]:
                fail("kernel-revision", f"assets/kernel-manifest.json pins {f} (version {p[1]}), "
                     f"KERNEL-LINES {p[0]} is {line_pkgs[p[0]]}"); bad += 1
            elif line_staged[p[0]][0] and int(r[1:]) < int(line_staged[p[0]][0][1:]):
                fail("kernel-revision", f"assets/kernel-manifest.json pins {f} (revision {r}), "
                     f"older than the staged release {line_staged[p[0]][1]}"); bad += 1
        elif two_line and p[0] == "cixmini-boot":
            pass  # boot helper revision is independent of the kernel lines
        elif want and r != want:
            fail("kernel-revision", f"assets/kernel-manifest.json pins {f} (revision {r}), "
                 f"packaging revision is {want} ({src})"); bad += 1
        shas = lrows.get(p)
        if not shas:
            fail("kernel-revision", f"assets/kernel-manifest.json pins {f}; manifests/ncz-packages.tsv has no {p[0]} {p[1]} {p[2]} row"); bad += 1
        elif d.get("sha256") not in shas:
            fail("kernel-revision", f"{f}: kernel-manifest sha256 {d.get('sha256')} != ncz-packages.tsv {','.join(shas)}"); bad += 1
    if not bad:
        if two_line:
            desc = ", ".join(f"{n} {v}" for n, v in sorted(line_pkgs.items()))
            say("OK", "kernel-revision", f"two-line ({desc}) in kernel-manifest.json ({len(debs)} debs) and ncz-packages.tsv; staged {rel}")
        else:
            say("OK", "kernel-revision", f"{want} ({src}) in kernel-manifest.json ({len(debs)} debs) and ncz-packages.tsv")

# --- tracked-debs -----------------------------------------------------------
known = {}
for n, c in ledger:
    if len(c) >= 4:
        known.setdefault((c[0], c[1], c[2]), []).append(("manifests/ncz-packages.tsv", c[3]))
for n, c in rows("manifests/vendor-debs.tsv") or []:
    if len(c) >= 6:
        known.setdefault((c[0], c[1], c[2]), []).append(("manifests/vendor-debs.tsv", c[5]))
bad = checked = 0
for rel in sorted(l for l in tracked.splitlines() if l.endswith(".deb")):
    p = split_deb(Path(rel).name)
    if not p:
        fail("tracked-debs", f"{rel}: not a name_version_arch.deb file name"); bad += 1; continue
    if not arch_ok(p[2]):
        continue
    checked += 1
    hits = known.get(p)
    if not hits:
        fail("tracked-debs", f"{rel}: no {p[0]} {p[1]} {p[2]} row in manifests/ncz-packages.tsv or manifests/vendor-debs.tsv"); bad += 1
        continue
    fp = root / rel
    if not fp.is_file():
        fail("tracked-debs", f"{rel}: tracked but missing from the work tree"); bad += 1; continue
    h = sha256(fp)
    if h not in {s for _, s in hits}:
        fail("tracked-debs", f"{rel}: sha256 {h} != " + ", ".join(f"{l} {s}" for l, s in hits)); bad += 1
if not bad:
    say("OK", "tracked-debs", f"{checked} tracked deb(s) under assets/ match a ledger row")

# --- determinism-digests -----------------------------------------------------
DIGESTS = {
    "manifest_build_inputs_sha256": "manifests/build-inputs.tsv",
    "manifest_vendor_debs_sha256": "manifests/vendor-debs.tsv",
    "manifest_ncz_packages_sha256": "manifests/ncz-packages.tsv",
    "manifest_vendor_repos_sha256": "manifests/vendor-repos.tsv",
}
pin = kv("manifests/determinism.pin")
if pin is None:
    say("SKIP", "determinism-digests", "no manifests/determinism.pin")
else:
    checked = bad = 0
    for key, rel in DIGESTS.items():
        want = pin.get(key)
        if want is None:
            continue
        checked += 1
        fp = root / rel
        if not fp.is_file():
            fail("determinism-digests", f"determinism.pin pins {key} but {rel} is missing"); bad += 1; continue
        have = sha256(fp)
        if have != want:
            fail("determinism-digests", f"{key} {want} != sha256 of {rel} {have}: run build/gen-base-pin.sh and commit manifests/determinism.pin"); bad += 1
    if not bad:
        say("OK", "determinism-digests", f"{checked} manifest digest(s) in determinism.pin match their files")

print(f"[pin-coherence] {'FAILED' if fails else 'OK'}: {fails} finding(s)")
sys.exit(1 if fails else 0)
PY
