"""A dpkg-deb that fails is reported as that, not as a deb/Packages identity mismatch.

The first rebuilt desktop mirror (2026-11-24) failed the provenance-inputs gate with 74 x
"deb control identity does not match its Packages record" although every deb matched its
record minutes later: deb_control() swallowed a failing dpkg-deb into an empty dict.

Run: python3 -m pytest build/iso/tests/test_forky_provenance_deb_control.py -q
"""
import hashlib
import importlib.util
import subprocess
from pathlib import Path

import pytest

REPO = Path(__file__).resolve().parents[3]
SPEC = importlib.util.spec_from_file_location("fp_deb_control", REPO / "build" / "forky-provenance.py")
P = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(P)


def cp(rc=0, out="", err=""):
    return subprocess.CompletedProcess(["dpkg-deb"], rc, out, err)


GOOD = "Package: libc6\nVersion: 2.43-7\nArchitecture: amd64\nMaintainer: x\n"


@pytest.fixture(autouse=True)
def _fast(monkeypatch):
    monkeypatch.setattr(P.time, "sleep", lambda *_: None)
    P.FAILS.clear()


def test_success(monkeypatch):
    monkeypatch.setattr(P, "run", lambda *a, **k: cp(0, GOOD))
    assert P.deb_control("x.deb")["Version"] == "2.43-7"


def test_failure_is_named_and_retried(monkeypatch):
    calls = []
    monkeypatch.setattr(P, "run", lambda *a, **k: calls.append(1) or cp(2, "", "dpkg-deb: error: cannot fork"))
    c = P.deb_control("x.deb")
    assert len(calls) == 2
    assert "exited 2" in c["_error"] and "cannot fork" in c["_error"]


def test_transient_failure_recovers_on_retry(monkeypatch):
    seq = iter([cp(1, "", "boom"), cp(0, GOOD)])
    monkeypatch.setattr(P, "run", lambda *a, **k: next(seq))
    assert P.deb_control("x.deb")["Package"] == "libc6"


def test_oserror_is_named(monkeypatch):
    def boom(*a, **k):
        raise OSError(24, "Too many open files")
    monkeypatch.setattr(P, "run", boom)
    assert "Too many open files" in P.deb_control("x.deb")["_error"]


def _scan(tmp_path, monkeypatch, run):
    pool = tmp_path / "pool"
    pool.mkdir()
    deb = pool / "libc6_2.43-7_amd64.deb"
    deb.write_bytes(b"not a real deb")
    sha = hashlib.sha256(deb.read_bytes()).hexdigest()
    key = ("libc6", "2.43-7", "amd64")

    class Ref:
        vendor = {}
        ncz = {key: {sha}}
        sid = {}
        receipt_ts = {}

        def note_kernel(self, *a):
            pass

    rec = {"Package": key[0], "Version": key[1], "Architecture": key[2],
           "Filename": "pool/libc6_2.43-7_amd64.deb", "SHA256": sha, "Size": str(deb.stat().st_size)}
    monkeypatch.setattr(P, "run", run)
    P.FAILS.clear()
    P.authorize_records(Ref(), [rec], str(tmp_path), {}, "mirror")
    return [str(f) for f in P.FAILS]


def test_dpkg_deb_failure_is_not_reported_as_identity_mismatch(tmp_path, monkeypatch):
    fails = _scan(tmp_path, monkeypatch, lambda *a, **k: cp(2, "", "dpkg-deb: error: boom"))
    joined = "\n".join(fails)
    assert "cannot read the deb control record" in joined and "boom" in joined
    assert "identity does not match" not in joined


def test_real_mismatch_still_reported_with_both_sides(tmp_path, monkeypatch):
    fails = _scan(tmp_path, monkeypatch,
                  lambda *a, **k: cp(0, "Package: libc6\nVersion: 9.9\nArchitecture: amd64\nMaintainer: x\n"))
    joined = "\n".join(fails)
    assert "identity does not match" in joined and "9.9" in joined and "2.43-7" in joined
