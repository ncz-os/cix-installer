#!/usr/bin/env python3
"""check-kernel-lifecycle.py -- two-line lifecycle gate (schema 2).

Refuses a retired, too-old, unpromoted or drifting kernel pin under the
two-line matrix (operator 2026-11-20/21): every image ships the stable AND
the next line on both arches; the installer/recovery kernel follows
INSTALLER_LINE/RECOVERY_LINE (the stable line today), independent of the
flavour default.

assets/kernel/KERNEL-LIFECYCLE (KEY=value) records promotion STATE per
line/arch, MIN_VERSION, the RETIRED set and the last superseded PREVIOUS
build per arch. It deliberately does NOT restate the current kernels: those
are resolved from assets/kernel/KERNEL-LINES through build/lib/kernel-lines.sh
(the ONLY source of kernel versions and flavour defaults). Every committed
pin is checked against that contract:

  both   assets/kernel/default-kernel.json -- compatibility view of the
         DESKTOP default; kver/pkgversion and the matrix section must equal
         the KERNEL-LINES accessors, never drift from them
  amd64  assets/kernel/amd64-stable/KVER + PKGVERSION and
         assets/kernel/amd64-stable-manifest.json -- the STABLE line;
         assets/kernel/amd64-next/KVER + PKGVERSION and
         assets/kernel/amd64-next-manifest.json -- the NEXT line (the
         desktop default); both lines are checked identically
  arm64  assets/kernel/sky1-manifest.json -- BOTH lines (kernel_lines.stable +
         kernel_lines.next, each with kver/package_version/versioned package
         names/sha256); the legacy single-line shape (top-level kver = the
         DEFAULT/next line + identity.kernel_release) is still accepted.
         assets/kernel-manifest.json + assets/kernel/mainline.release --
         the staged Sky1 build, which must be a contract line or the
         recorded PREVIOUS build while the new lines are being staged
  both   manifests/ncz-packages.tsv kernel rows (retired never allowed;
         rows naming a RECORDED superseded build -- PREVIOUS_<arch> or
         PREVIOUS_STABLE_<arch> -- are transitional: WARN non-strict only,
         acceptable in strict/build mode because the versioned per-line
         packages replace them; the amd64-stable-manifest previous_build kver
         is audit-only history and is never used for that)

PENDING (a line whose package build does not exist yet) and transitional
pointers (staging pointers still naming PREVIOUS) WARN in non-strict mode and
FAIL closed in --strict (build) mode. A missing or malformed lifecycle/contract
fails closed in both modes.

Usage: check-kernel-lifecycle.py [--root <repo>] --arch amd64|arm64|all [--strict]
Exit: 0 pins agree with the lifecycle + contract, 1 violation, 2 misuse.
"""

from __future__ import annotations

import argparse
import json
import os
import re
import subprocess
import sys
from pathlib import Path

LIFECYCLE_REL = "assets/kernel/KERNEL-LIFECYCLE"
CONTRACT_REL = "assets/kernel/KERNEL-LINES"
LIB_REL = "build/lib/kernel-lines.sh"
SCHEMA = "2"
ARCHES = ("amd64", "arm64")
LINES = ("stable", "next")
FLAVOURS = ("desktop", "server")
# 7.3.1, 7.3.0-rc7, 7.4-rc1, 7.3.1-t2-ncz, 7.2.9-2-t2-ncz: release, optional rc.
VERSION_RE = re.compile(r"^(\d+)\.(\d+)(?:\.(\d+))?(?:-rc(\d+))?(?=$|[-+])")
SHA256_RE = re.compile(r"^[0-9a-f]{64}$")
SKY1_RELEASE_RE = re.compile(r"^r\d+-(.+-sky1-ncz)-\d{8}$")


def parse_version(text: str) -> tuple[int, int, int, int] | None:
    """Return a sortable key; a final release sorts above all of its -rcN."""
    m = VERSION_RE.match(text)
    if not m:
        return None
    major, minor, patch, rc = m.groups()
    rc_key = int(rc) if rc is not None else 1 << 30
    return (int(major), int(minor), int(patch or 0), rc_key)


def read_lifecycle(path: Path) -> dict[str, str]:
    values: dict[str, str] = {}
    for raw in path.read_text(encoding="utf-8").splitlines():
        line = raw.strip()
        if not line or line.startswith("#"):
            continue
        key, sep, value = line.partition("=")
        if not sep:
            raise ValueError(f"line without '=': {raw!r}")
        values[key.strip()] = value.split("#", 1)[0].strip()
    return values


def load_json(path: Path) -> dict:
    with path.open(encoding="utf-8") as fh:
        d = json.load(fh)
    if not isinstance(d, dict):
        raise TypeError("top level is not an object")
    return d


def as_dict(value: object) -> dict:
    return value if isinstance(value, dict) else {}


class Contract:
    """KERNEL-LINES accessor bridge -- always through build/lib/kernel-lines.sh.

    The helper defines functions only, so it is sourced and the requested
    accessor is invoked as "$@" -- func and args are passed as DISTINCT
    positional parameters, never interpolated into the command string. Both
    are additionally validated against a fixed allowlist / character set so
    no caller can smuggle shell syntax through this bridge.
    """

    ALLOWED_FUNCS = frozenset({
        "ncz_kl_kver", "ncz_kl_pkg", "ncz_kl_default_line", "ncz_kl_extra_line",
        "ncz_kl_extra_label", "ncz_kl_default_kver", "ncz_kl_extra_kver",
        "ncz_kl_installer_kver", "ncz_kl_recovery_kver", "ncz_kl_all_kvers",
        "ncz_kl_get", "ncz_kl_validate",
    })
    ARG_RE = re.compile(r"^[A-Za-z0-9._=-]+$")

    def __init__(self, root: Path, strict: bool):
        self.root = root
        self.strict = strict
        self.lib = root / LIB_REL
        self.file = root / CONTRACT_REL

    def ok(self) -> bool:
        return self.lib.is_file() and self.file.is_file()

    def call(self, func: str, *args: str, strict: bool | None = None) -> tuple[int, str]:
        if func not in self.ALLOWED_FUNCS:
            raise ValueError(f"accessor '{func}' is not a kernel-lines accessor")
        for a in args:
            if not self.ARG_RE.match(a):
                raise ValueError(f"accessor argument '{a}' has disallowed characters")
        env = dict(os.environ)
        env["NCZ_KERNEL_LINES_FILE"] = str(self.file)
        eff = self.strict if strict is None else strict
        env["NCZ_KL_STRICT"] = "1" if eff else "0"
        proc = subprocess.run(
            ["bash", "-c", '. "$1"; shift; "$@"', "_", str(self.lib), func, *args],
            capture_output=True, text=True, env=env, check=False,
        )
        return proc.returncode, proc.stdout.strip()

    def kver(self, line: str, arch: str) -> str | None:
        rc, out = self.call("ncz_kl_kver", line, arch)
        return out if rc == 0 and out else None

    def pkg(self, line: str, arch: str) -> tuple[str | None, bool]:
        """(value, pending). PENDING is returned non-strict; strict refuses it.

        A strict refusal (ncz_kl_pkg exits 3 with empty stdout on PENDING) is
        re-read non-strict so PENDING is diagnosed as PENDING -- never as an
        unreadable key -- and the gate's pending() decides the verdict.
        """
        rc, out = self.call("ncz_kl_pkg", line, arch)
        if rc == 0 and out:
            return out, out == "PENDING"
        if self.strict:
            rc, out = self.call("ncz_kl_pkg", line, arch, strict=False)
            if rc == 0 and out == "PENDING":
                return out, True
        return None, True

    def installer_kver(self, arch: str) -> str | None:
        """The installer kernel, resolved from INSTALLER_LINE (never hardcoded)."""
        rc, out = self.call("ncz_kl_installer_kver", arch)
        return out if rc == 0 and out else None

    def recovery_kver(self, arch: str) -> str | None:
        """The recovery kernel, resolved from RECOVERY_LINE (never hardcoded)."""
        rc, out = self.call("ncz_kl_recovery_kver", arch)
        return out if rc == 0 and out else None

    def default_line(self, flavour: str) -> str | None:
        rc, out = self.call("ncz_kl_default_line", flavour)
        return out if rc == 0 and out else None

    def get(self, key: str) -> str | None:
        rc, out = self.call("ncz_kl_get", key)
        return out if rc == 0 and out else None


def ledger_kernel_rows(root: Path, arch: str) -> list[tuple[str, str, str]]:
    """(name, version, kver) of every kernel image/headers row for arch."""
    rows = []
    ledger = root / "manifests/ncz-packages.tsv"
    if not ledger.is_file():
        return rows
    for raw in ledger.read_text(encoding="utf-8").splitlines():
        if not raw or raw.startswith("#"):
            continue
        cols = raw.split("\t")
        if len(cols) < 3 or cols[2] != arch:
            continue
        name, version = cols[0], cols[1]
        if name in ("linux-image-cixmini", "linux-headers-cixmini"):
            rows.append((name, version, version.split("+", 1)[0]))
        elif name.startswith(("linux-image-", "linux-headers-")) and not name.endswith(
            "-dbg"
        ):
            kver = name.split("-", 2)[2]
            if parse_version(kver):
                rows.append((name, version, kver))
    return rows


class Gate:
    def __init__(self, root: Path, strict: bool):
        self.root = root
        self.strict = strict
        self.errors: list[str] = []
        self.warns: list[str] = []
        self.kl = Contract(root, strict)

    def fail(self, msg: str) -> None:
        self.errors.append(msg)

    def pending(self, msg: str) -> None:
        """PENDING / transitional: fail closed in strict (build) mode, WARN otherwise."""
        if self.strict:
            self.errors.append(f"{msg} (PENDING fails closed in strict/build mode)")
        else:
            self.warns.append(msg)

    def judge(self, arch: str, kver: str, where: str, retired: set[str],
              min_key: tuple | None, min_text: str) -> None:
        key = parse_version(kver)
        if key is None:
            self.fail(f"{arch}: cannot parse a kernel version from '{kver}' ({where})")
            return
        if kver in retired:
            self.fail(f"{arch}: '{kver}' ({where}) is retired (RETIRED in {LIFECYCLE_REL})")
        if min_key is not None and key < min_key:
            self.fail(f"{arch}: '{kver}' ({where}) is below MIN_VERSION {min_text}")

    def require_sha(self, entry: object, where: str) -> None:
        sha = as_dict(entry).get("sha256", "")
        if not SHA256_RE.match(str(sha)):
            self.fail(f"{where}: no valid sha256 recorded (hashes are never invented)")

    # -- contract + lifecycle ------------------------------------------------
    def check_contract(self, lc: dict[str, str]) -> dict:
        """Resolve the matrix from KERNEL-LINES; judge every line kernel."""
        matrix: dict = {"kver": {}, "pkg": {}, "pending": []}
        retired = {k.strip() for k in lc.get("RETIRED", "").split(",") if k.strip()}
        min_text = lc.get("MIN_VERSION", "")
        min_key = parse_version(min_text)
        if not self.kl.ok():
            self.fail(f"{CONTRACT_REL} or {LIB_REL} missing -- the two-line contract "
                      "is the only source of kernel versions; fail closed")
            return matrix
        rc, _ = self.kl.call("ncz_kl_validate")
        if rc != 0:
            self.fail(f"{CONTRACT_REL} fails ncz_kl_validate (inconsistent matrix)")
        for arch in ARCHES:
            for line in LINES:
                state = lc.get(f"STATE_{line}_{arch}", "")
                if state != "current":
                    self.fail(f"STATE_{line}_{arch}='{state}' -- both lines must be "
                              "current on every arch under the two-line matrix")
                k = self.kl.kver(line, arch)
                if not k:
                    self.fail(f"KERNEL-LINES has no KVER_{line}_{arch}")
                    continue
                matrix["kver"][(line, arch)] = k
                self.judge(arch, k, f"KVER_{line}_{arch}", retired, min_key, min_text)
                pkg, pend = self.kl.pkg(line, arch)
                if pkg is None:
                    self.fail(f"KERNEL-LINES PKG_{line}_{arch} unreadable")
                elif pend:
                    matrix["pending"].append((line, arch))
                    self.pending(f"PKG_{line}_{arch} is PENDING -- no real package "
                                 "build exists yet; stage it before a strict build")
                matrix["pkg"][(line, arch)] = pkg
            # PREVIOUS_<arch> and PREVIOUS_STABLE_<arch> are audit-only records
            # of superseded builds: the respin supersedes one stable and one
            # next build per arch, but PREVIOUS_ alone holds only one.
            #   PREVIOUS_   -- the gate target for transitional staging
            #                 pointers (mainline.release / kernel-manifest);
            #                 must not be retired.
            #   PREVIOUS_STABLE_ -- the other superseded build of the respin;
            #                 appended-only ledger rows may name it, so it is
            #                 fed to the ledger gate. It MAY name a kernel that
            #                 is now in RETIRED (the 2026-11-29 respin
            #                 supersedes 7.3.5-t2-ncz and retires it as the
            #                 shipping stable kernel) -- retired is enforced
            #                 on every *pin*, never on this audit record.
            for prev_key, mkey in (("PREVIOUS_", "previous"),
                                   ("PREVIOUS_STABLE_", "previous_stable")):
                prev_all = lc.get(f"{prev_key}{arch}", "")
                if not prev_all:
                    continue
                # PREVIOUS_STABLE_<arch> may list every superseded stable build,
                # newest first, comma separated: the ledger is append-only, so rows of
                # an older superseded build must stay recordable after the next
                # promotion. The first entry is the one reported as THE previous build.
                prevs = [x for x in prev_all.split(",") if x]
                if prev_key != "PREVIOUS_STABLE_" and len(prevs) != 1:
                    self.fail(f"{prev_key}{arch}='{prev_all}' must name exactly one build")
                    continue
                for extra in prevs[1:]:
                    if parse_version(extra) is None:
                        self.fail(f"{prev_key}{arch} entry '{extra}' is not a kernel version")
                    elif any(extra == k for k in (matrix["kver"].get(("stable", arch)),
                                                  matrix["kver"].get(("next", arch))) if k):
                        self.fail(f"{prev_key}{arch} entry '{extra}' equals a current line kernel")
                    matrix.setdefault("superseded_extra", {}).setdefault(arch, set()).add(extra)
                prev = prevs[0]
                current_kvers = [matrix["kver"].get(("stable", arch)),
                                 matrix["kver"].get(("next", arch))]
                if parse_version(prev) is None:
                    self.fail(f"{prev_key}{arch}='{prev}' is not a kernel version")
                elif any(prev == k for k in current_kvers if k is not None):
                    self.fail(f"{prev_key}{arch}='{prev}' equals a current line kernel")
                elif prev in retired:
                    if prev_key == "PREVIOUS_STABLE_":
                        pass  # audit-only superseded record (see loop comment)
                    else:
                        self.fail(f"{prev_key}{arch}='{prev}' is retired; PREVIOUS must "
                                  "be superseded, not retired")
                matrix.setdefault(mkey, {})[arch] = prev
        # The retired set may never swallow a shipping line or the previous build.
        for (line, arch), k in matrix["kver"].items():
            if k in retired:
                self.fail(f"RETIRED contains the shipping KVER_{line}_{arch} '{k}'")
        return matrix

    # -- committed pins -------------------------------------------------------
    def check_default_kernel_view(self, matrix: dict) -> None:
        path = self.root / "assets/kernel/default-kernel.json"
        if not path.is_file():
            self.fail("assets/kernel/default-kernel.json missing (compatibility view "
                      "of the KERNEL-LINES desktop default)")
            return
        try:
            d = load_json(path)
        except (OSError, ValueError, TypeError) as exc:
            self.fail(f"default-kernel.json is not valid JSON ({exc})")
            return
        if str(d.get("schema")) != "2" or d.get("view") != "desktop-default" \
           or d.get("source") != CONTRACT_REL:
            self.fail("default-kernel.json must be schema 2, view=desktop-default, "
                      f"source={CONTRACT_REL} (a checked compatibility view, never a "
                      "second source of truth)")
        dline = self.kl.default_line("desktop")
        if dline not in LINES:
            self.fail(f"KERNEL-LINES DEFAULT_LINE_desktop='{dline}' is not a line")
            return
        for arch in ARCHES:
            want = matrix["kver"].get((dline, arch))
            got = as_dict(d.get(arch)).get("kver", "")
            if want and got != want:
                self.fail(f"default-kernel.json {arch}.kver '{got}' != KERNEL-LINES "
                          f"desktop default '{want}'")
            wpkg = matrix["pkg"].get((dline, arch))
            gpkg = as_dict(d.get(arch)).get("pkgversion", "")
            if wpkg is not None and gpkg != wpkg:
                self.fail(f"default-kernel.json {arch}.pkgversion '{gpkg}' != "
                          f"KERNEL-LINES PKG_{dline}_{arch} '{wpkg}'")
        m = as_dict(d.get("matrix"))
        for flavour in FLAVOURS:
            fm = as_dict(m.get(flavour))
            for key, func in (("default_line", "ncz_kl_default_line"),
                              ("extra_line", "ncz_kl_extra_line"),
                              ("extra_label", "ncz_kl_extra_label")):
                rc, want = self.kl.call(func, flavour)
                if rc == 0 and fm.get(key) != want:
                    self.fail(f"default-kernel.json matrix.{flavour}.{key} "
                              f"'{fm.get(key)}' != KERNEL-LINES '{want}'")
        for key in ("installer_line", "recovery_line"):
            want = self.kl.get(key.upper())
            if want and m.get(key) != want:
                self.fail(f"default-kernel.json matrix.{key} '{m.get(key)}' != "
                          f"KERNEL-LINES '{want}'")

    def check_amd64_pins(self, matrix: dict) -> None:
        # Validate BOTH committed amd64 lines -- stable (the server default) AND
        # next (the desktop default) -- in strict and non-strict modes alike.
        # For each line we check the KVER/PKGVERSION pointers and the per-line
        # manifest (kver, package_revision, image+headers .deb presence, sha256)
        # against KERNEL-LINES. Skipping the next line would let desktop-default
        # drift pass undetected, so the loop must cover every line in LINES.
        for line in LINES:  # ("stable", "next")
            want = matrix["kver"].get((line, "amd64"))
            wpkg = matrix["pkg"].get((line, "amd64"))
            if not want:
                continue
            side = self.root / f"assets/kernel/amd64-{line}"
            for name, expect in (("KVER", want), ("PKGVERSION", wpkg)):
                f = side / name
                got = f.read_text(encoding="utf-8").strip() if f.is_file() else ""
                if expect is not None and got != expect:
                    self.fail(f"assets/kernel/amd64-{line}/{name} '{got}' != KERNEL-LINES "
                              f"{line} amd64 '{expect}'")
            man = self.root / f"assets/kernel/amd64-{line}-manifest.json"
            if not man.is_file():
                self.fail(f"assets/kernel/amd64-{line}-manifest.json missing")
                continue
            try:
                d = load_json(man)
            except (OSError, ValueError, TypeError) as exc:
                self.fail(f"amd64-{line}-manifest.json is not valid JSON ({exc})")
                continue
            if d.get("kver") != want:
                self.fail(f"amd64-{line}-manifest.json kver '{d.get('kver')}' != {line} "
                          f"amd64 '{want}'")
            artifacts = as_dict(d.get("artifacts"))
            if d.get("artifacts_status") == "pending" or not artifacts:
                if artifacts:
                    self.fail(f"amd64-{line}-manifest.json marks itself pending but records "
                              "artifacts -- hashes must come from a real staged build")
                # A pending build has no staged artifacts, so its package_revision
                # is provisional: it must be the "PENDING" placeholder or the
                # expected contract revision (pre-filled). The exact-revision match
                # below applies only to staged builds, but a pending status must not
                # mask a garbage revision -- fail closed on anything else. Strict
                # mode still fails closed on the pending state itself.
                rev = d.get("package_revision")
                if wpkg is not None and rev not in ("PENDING", wpkg):
                    self.fail(f"amd64-{line}-manifest.json pending package_revision "
                              f"'{rev}' is neither 'PENDING' nor the expected '{wpkg}'")
                self.pending(f"amd64 {line} line: no staged build recorded yet "
                             "(artifacts{} empty)")
            else:
                if wpkg is not None and d.get("package_revision") != wpkg:
                    self.fail(f"amd64-{line}-manifest.json package_revision "
                              f"'{d.get('package_revision')}' != '{wpkg}'")
                for kind in ("linux-image", "linux-headers"):
                    name = f"{kind}-{want}_{wpkg}_amd64.deb"
                    if name not in artifacts:
                        self.fail(f"amd64-{line}-manifest.json artifacts missing {name}")
                    else:
                        self.require_sha(artifacts[name], f"amd64-{line}-manifest.json {name}")

    def check_arm64_pins(self, matrix: dict) -> None:
        sky = self.root / "assets/kernel/sky1-manifest.json"
        if not sky.is_file():
            self.fail("assets/kernel/sky1-manifest.json missing")
        else:
            d: dict | None = None
            try:
                d = load_json(sky)
            except (OSError, ValueError, TypeError) as exc:
                self.fail(f"sky1-manifest.json is not valid JSON ({exc})")
            # Fail closed on a missing kernel record. `not d` covers both a parse
            # error (d is None -- already failed above) and a valid but EMPTY
            # object {} (d == {}). An empty manifest must never silently skip
            # validation, in strict or non-strict mode; report it directly rather
            # than relying on downstream kver/identity mismatches to catch it.
            if not d:
                if d is not None:
                    self.fail("sky1-manifest.json is an empty object {} -- no kernel "
                              "record; fail closed")
            else:
                klines = as_dict(d.get("kernel_lines"))
                if klines:
                    # Two-line shape (P3b payload): both lines are recorded
                    # independently; the top-level kver is the joined summary.
                    self.check_arm64_two_line_manifest(d, klines, matrix)
                else:
                    # Legacy single-line shape: the DEFAULT (next) line only.
                    dline = self.kl.default_line("desktop")
                    if dline not in LINES:
                        self.fail(f"KERNEL-LINES DEFAULT_LINE_desktop='{dline}' is not a line")
                        return
                    want = matrix["kver"].get((dline, "arm64"))
                    if not want:
                        # The contract pin is required to validate the manifest;
                        # fail closed rather than skip the kver/identity coherence
                        # check (the debs sha256 validation below still runs).
                        self.fail(f"cannot resolve KERNEL-LINES KVER_{dline}_arm64 -- "
                                  "the sky1-manifest default line pin is required")
                    if want:
                        if d.get("kver") != want:
                            self.fail(f"sky1-manifest.json kver '{d.get('kver')}' != the "
                                      f"arm64 default ({dline}) line '{want}'")
                        ident = as_dict(d.get("identity"))
                        if ident.get("kernel_release") != want:
                            self.fail(f"sky1-manifest.json identity.kernel_release "
                                      f"'{ident.get('kernel_release')}' != '{want}'")
                    debs = as_dict(d.get("debs"))
                    if d.get("artifacts_status") == "pending" or not debs:
                        if debs:
                            self.fail("sky1-manifest.json marks itself pending but records "
                                      "debs -- hashes must come from a real staged build")
                        self.pending("arm64 default line: no staged build recorded yet "
                                     "(debs{} empty)")
                    else:
                        for name, entry in debs.items():
                            self.require_sha(entry, f"sky1-manifest.json debs.{name}")
        # The staged Sky1 build (kernel-manifest + mainline.release) must be a
        # contract line, or the recorded PREVIOUS build while the new lines land.
        allowed = {matrix["kver"].get(("stable", "arm64")),
                   matrix["kver"].get(("next", "arm64"))}
        prev = matrix.get("previous", {}).get("arm64", "")
        for where, kver in self.arm64_staged_kvers():
            if kver in allowed:
                continue
            if prev and kver == prev:
                self.pending(f"{where} still names the previous Sky1 build '{kver}'; "
                             "repoint it at a KERNEL-LINES arm64 line when staged")
            else:
                self.fail(f"{where} names '{kver}', which is neither a KERNEL-LINES "
                          f"arm64 line nor PREVIOUS_arm64 '{prev}'")

    def check_arm64_two_line_manifest(self, d: dict, klines: dict, matrix: dict) -> None:
        """The P3b two-line sky1 manifest: every line's kver, package revision,
        versioned package names and sha256 must equal KERNEL-LINES / the staged
        record. Both lines are required; a missing line fails closed."""
        joined: list[str] = []
        expected_debs: dict[str, tuple] = {}
        missing_line = False
        for line in LINES:
            k = matrix["kver"].get((line, "arm64"))
            pkg = matrix["pkg"].get((line, "arm64"))
            entry = as_dict(klines.get(line))
            if not entry:
                self.fail(f"sky1-manifest.json kernel_lines.{line} missing -- both "
                          "kernel lines are staged and must be recorded")
                missing_line = True
                continue
            if not k:
                # The contract kver is required to validate the line; without it
                # the versioned package names / expected-debs set cannot be
                # built. Fail closed rather than skip the line silently.
                self.fail(f"cannot resolve KERNEL-LINES KVER_{line}_arm64 -- the "
                          f"{line} line pin is required for the two-line manifest")
                missing_line = True
                continue
            if entry.get("kver") != k:
                self.fail(f"sky1-manifest.json kernel_lines.{line}.kver "
                          f"'{entry.get('kver')}' != KERNEL-LINES {line} arm64 '{k}'")
            if pkg is not None and pkg != "PENDING":
                if entry.get("package_version") != pkg:
                    self.fail(f"sky1-manifest.json kernel_lines.{line}.package_version "
                              f"'{entry.get('package_version')}' != KERNEL-LINES "
                              f"PKG_{line}_arm64 '{pkg}'")
            elif pkg == "PENDING":
                self.pending(f"PKG_{line}_arm64 is PENDING but sky1-manifest.json "
                             "records a staged build for the line")
            for kind in ("image", "headers"):
                pname = f"linux-{kind}-{k}"
                if entry.get(f"{kind}_package") != pname:
                    self.fail(f"sky1-manifest.json kernel_lines.{line}.{kind}_package "
                              f"'{entry.get(f'{kind}_package')}' != '{pname}' "
                              "(packages are versioned and co-installable)")
                sha = entry.get(f"{kind}_sha256", "")
                self.require_sha({"sha256": sha},
                                 f"sky1-manifest.json kernel_lines.{line}.{kind}_sha256")
                expected_debs[pname] = (pkg, sha)
            joined.append(k)
        want_joined = " + ".join(joined)
        if d.get("kver") != want_joined:
            self.fail(f"sky1-manifest.json kver '{d.get('kver')}' != the two-line "
                      f"summary '{want_joined}'")
        debs = as_dict(d.get("debs"))
        if missing_line:
            # A required line is absent: fail closed outright rather than compare
            # against a partial expected set (the missing-line error above already
            # forces a non-zero exit; this keeps the debs verdict unambiguous).
            self.fail("sky1-manifest.json debs cannot be validated: a required "
                      "kernel line is missing from kernel_lines")
        elif set(debs) != set(expected_debs):
            self.fail("sky1-manifest.json debs must hold exactly one image + one "
                      f"headers deb per line ({sorted(expected_debs)}); found "
                      f"{sorted(debs)}")
        for name, (pkg, sha) in expected_debs.items():
            e = as_dict(debs.get(name))
            if pkg is not None and pkg != "PENDING" and e.get("version") != pkg:
                self.fail(f"sky1-manifest.json debs.{name}.version '{e.get('version')}' "
                          f"!= '{pkg}'")
            self.require_sha(e, f"sky1-manifest.json debs.{name}")
            if sha and e.get("sha256") != sha:
                self.fail(f"sky1-manifest.json debs.{name}.sha256 disagrees with the "
                          "kernel_lines record")
        # Identity: installer/recovery follow INSTALLER_LINE / RECOVERY_LINE
        # from KERNEL-LINES (the accessors are the source of truth, never a
        # hardcoded line); the flavour defaults follow KERNEL-LINES too.
        ident = as_dict(d.get("identity"))
        installer_k = self.kl.installer_kver("arm64")
        recovery_k = self.kl.recovery_kver("arm64")
        dline = self.kl.default_line("desktop")
        sline = self.kl.default_line("server")
        default_k = matrix["kver"].get((dline, "arm64")) if dline in LINES else None
        server_k = matrix["kver"].get((sline, "arm64")) if sline in LINES else None
        for key, want in (("installer_kernel", installer_k),
                          ("recovery_kernel", recovery_k),
                          ("desktop_default", default_k),
                          ("server_default", server_k)):
            got = str(ident.get(key, ""))
            if want and not got.startswith(want):
                self.fail(f"sky1-manifest.json identity.{key} '{got}' does not name "
                          f"'{want}'")

    def arm64_staged_kvers(self) -> list[tuple[str, str]]:
        out: list[tuple[str, str]] = []
        man = self.root / "assets/kernel-manifest.json"
        if man.is_file():
            try:
                d = load_json(man)
                kver = as_dict(as_dict(d.get("variants")).get("mainline")).get("kver")
                if kver:
                    out.append(("assets/kernel-manifest.json variants.mainline.kver",
                                str(kver)))
            except (OSError, ValueError, TypeError) as exc:
                self.fail(f"assets/kernel-manifest.json is not valid JSON ({exc})")
        rel = self.root / "assets/kernel/mainline.release"
        if rel.is_file():
            name = rel.read_text(encoding="utf-8").split("#", 1)[0].strip()
            m = SKY1_RELEASE_RE.match(name)
            if m:
                out.append(("assets/kernel/mainline.release", m.group(1)))
            elif name:
                self.fail(f"mainline.release '{name}' is not rNNN-<kver>-sky1-ncz-<date>")
            else:
                self.fail("mainline.release is empty -- it must name the staged "
                          "rNNN-<kver>-sky1-ncz-<date> Sky1 release (fail closed)")
        return out

    def check_installer_recovery_pins(self, matrix: dict, arch: str) -> None:
        policy = self.root / "assets/kernel/KERNEL-POLICY"
        paths = {"installer": "assets/kernel/installer/KVER",
                 "recovery": "assets/kernel/recovery/KVER"}
        if policy.is_file():
            for raw in policy.read_text(encoding="utf-8").splitlines():
                for kind in paths:
                    key = f"{kind.upper()}_KVER_FILE="
                    if raw.startswith(key):
                        paths[kind] = raw[len(key):].split("#", 1)[0].strip()
        for kind, rel in paths.items():
            # Resolve the line from KERNEL-LINES (INSTALLER_LINE / RECOVERY_LINE)
            # through the accessors -- never hardcode "stable": the contract is
            # the single source of truth if either line ever changes.
            want = (self.kl.installer_kver(arch) if kind == "installer"
                    else self.kl.recovery_kver(arch))
            if want is None:
                self.fail(f"cannot resolve the {kind} kernel from KERNEL-LINES "
                          f"({kind.upper()}_LINE); fail closed")
                continue
            if not rel:
                self.fail(f"{kind.upper()}_KVER_FILE in KERNEL-POLICY is empty")
                continue
            # Per-arch builds: a KVER.<arch> sibling overrides the shared pin
            # file (the stable KVER differs between t2 and sky1).
            f = self.root / f"{rel}.{arch}"
            shown = f"{rel}.{arch}"
            if not f.is_file():
                f = self.root / rel
                shown = rel
            if not f.is_file():
                self.pending(f"{kind} kernel pin {rel} absent -- the {kind} kernel "
                             f"must be the KERNEL-LINES {kind} line ({want}); "
                             "P2 writes this pin")
                continue
            got = f.read_text(encoding="utf-8").strip()
            if got != want:
                self.fail(f"{kind} kernel pin {shown} '{got}' != the KERNEL-LINES "
                          f"{kind} line '{want}' (installer/recovery follow "
                          "INSTALLER_LINE/RECOVERY_LINE, independent of the flavour "
                          "default)")

    def check_ledger(self, matrix: dict, arch: str, retired: set[str]) -> None:
        # Shipping rows must name a contract line. A row naming a RECORDED
        # superseded build -- PREVIOUS_<arch> (the previously pinned build) or
        # PREVIOUS_STABLE_<arch> (the respin supersedes one stable and one next
        # build per arch, and PREVIOUS_ alone records only one) -- is
        # TRANSITIONAL: the append-only ledger keeps it for audit while the
        # versioned per-line packages replace it, so it is ACCEPTABLE in strict
        # (build) mode too -- it WARNs in non-strict mode only, rather than
        # failing closed like every other transitional state (a missing build,
        # or a staging pointer still naming PREVIOUS). Retired is still refused
        # unless the build is recorded superseded (the 2026-11-29 respin retires
        # 7.3.5-t2-ncz as the shipping stable kernel while its old ledger rows
        # stay for audit); anything naming a retired or unknown kernel is a
        # hard error in both modes. The amd64-stable-manifest previous_build
        # kver is read-only audit history -- it is never consulted here.
        allowed = {matrix["kver"].get((line, arch)) for line in LINES}
        allowed.discard(None)
        superseded = {matrix.get("previous", {}).get(arch, ""),
                      matrix.get("previous_stable", {}).get(arch, "")}
        superseded |= matrix.get("superseded_extra", {}).get(arch, set())
        superseded.discard(None)
        superseded.discard("")
        for name, version, kver in ledger_kernel_rows(self.root, arch):
            if kver in retired and kver not in superseded:
                self.fail(f"manifests/ncz-packages.tsv row {name} {version} is a "
                          f"retired kernel ({kver})")
            elif kver not in allowed:
                if kver in superseded:
                    self.warns.append(f"ledger row {name} {version} is the superseded "
                                      f"kernel ({kver}); versioned per-line packages "
                                      "replace it")
                else:
                    self.fail(f"ledger row {name} {version} names '{kver}', which is "
                              "not a KERNEL-LINES kernel for this arch")


def main(argv: list[str]) -> int:
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("--root", default=str(Path(__file__).resolve().parent.parent))
    ap.add_argument("--arch", required=True)
    ap.add_argument("--strict", action="store_true",
                    help="build mode: PENDING and transitional pointers fail closed")
    args = ap.parse_args(argv)
    arch = {"aarch64": "arm64", "x86_64": "amd64"}.get(args.arch, args.arch)
    if arch not in (*ARCHES, "all"):
        print(f"[kernel-lifecycle] ERROR: unsupported --arch '{args.arch}'",
              file=sys.stderr)
        return 2
    root = Path(args.root)
    if not root.is_dir():
        print(f"[kernel-lifecycle] ERROR: --root '{root}' is not a directory",
              file=sys.stderr)
        return 2

    gate = Gate(root, args.strict)
    path = root / LIFECYCLE_REL
    lc: dict[str, str] = {}
    if not path.is_file():
        gate.fail(f"{LIFECYCLE_REL} is missing (kernel lifecycle unknown; fail closed)")
    else:
        try:
            lc = read_lifecycle(path)
        except (OSError, ValueError, TypeError) as exc:
            gate.fail(f"{LIFECYCLE_REL} is malformed: {exc}")
    # Fail closed on any lifecycle we cannot trust. An empty or comment-only file
    # parses to {}: record an explicit failure here rather than silently skipping
    # every check below (which would otherwise exit 0 or KeyError on MIN_VERSION).
    # Missing/malformed already recorded their own failure above, so only add the
    # empty-record failure when no error has been recorded yet.
    if not lc and not gate.errors:
        gate.fail(f"{LIFECYCLE_REL} is empty (no lifecycle keys; kernel "
                  "lifecycle unknown; fail closed)")
    matrix: dict = {}
    if lc:
        if lc.get("LIFECYCLE_SCHEMA") != SCHEMA:
            gate.fail(f"{LIFECYCLE_REL}: LIFECYCLE_SCHEMA "
                      f"'{lc.get('LIFECYCLE_SCHEMA', '')}' is not {SCHEMA} "
                      "(the one-kernel schema 1 is rescinded; migrate to the "
                      "two-line schema)")
        if parse_version(lc.get("MIN_VERSION", "")) is None:
            gate.fail(f"{LIFECYCLE_REL}: MIN_VERSION missing or unparseable")
        if not gate.errors:
            matrix = gate.check_contract(lc)
            gate.check_default_kernel_view(matrix)
            for a in ARCHES if arch == "all" else (arch,):
                if a == "amd64":
                    gate.check_amd64_pins(matrix)
                else:
                    gate.check_arm64_pins(matrix)
                gate.check_installer_recovery_pins(matrix, a)
                gate.check_ledger(matrix, a,
                                  {k.strip() for k in lc.get("RETIRED", "").split(",")
                                   if k.strip()})

    for w in gate.warns:
        print(f"[kernel-lifecycle] WARN: {w}", file=sys.stderr)
    for e in gate.errors:
        print(f"[kernel-lifecycle] FAIL: {e}", file=sys.stderr)
    if gate.errors:
        return 1
    print(f"[kernel-lifecycle] OK -- arch={arch} two-line pins match KERNEL-LINES "
          f"(MIN_VERSION {lc.get('MIN_VERSION', '?')}, {len(gate.warns)} pending/transitional "
          "warning(s))")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))