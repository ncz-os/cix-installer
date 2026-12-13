"""The shipped-secret scan exempts exactly one pinned upstream kernel selftest key.

The first arm64 image failed secret-scan on tools/testing/selftests/sgx/sign_key.pem inside
the reviewed headers-cixmini.tar.zst (the upstream Linux selftest key, byte-identical to
torvalds/linux). The exemption is path-suffix AND whole-file sha256, nothing broader.
The key itself is never stored here: the tests use a synthetic PEM and pin its digest.

Run: python3 -m pytest build/iso/tests/test_scan_upstream_test_key.py -q
"""
import base64
import hashlib
import importlib.util
import os
from pathlib import Path

import pytest

REPO = Path(__file__).resolve().parents[3]
SPEC = importlib.util.spec_from_file_location("ssc", REPO / "build" / "scan-shipped-secrets.py")
S = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(S)


def pem(seed: bytes) -> bytes:
    body = base64.b64encode(hashlib.sha512(seed).digest() * 3)
    lines = [body[i:i + 64] for i in range(0, len(body), 64)]
    return b"-----BEGIN RSA " + b"PRIVATE KEY-----\n" + b"\n".join(lines) + b"\n-----END RSA " + b"PRIVATE KEY-----\n"


PATH = "/ncz-payload/assets/kernel/mainline/headers-cixmini.tar.zst/lib/modules/7.4.0/build/tools/testing/selftests/sgx/sign_key.pem"
SUFFIX = "/tools/testing/selftests/sgx/sign_key.pem"


@pytest.fixture
def scanner(monkeypatch):
    key = pem(b"upstream-test-key")
    monkeypatch.setattr(S, "UPSTREAM_TEST_KEY_PINS", {SUFFIX: hashlib.sha256(key).hexdigest()}, raising=False)
    return S.Scanner(S.HashSet(), shapes=True), key


def shapes(sc, data, path):
    return [h for h in sc.scan_shapes(data, path) if h["shape"] == "pem-private-key"]


def test_pinned_key_at_pinned_path_is_exempt(scanner):
    sc, key = scanner
    assert shapes(sc, key, PATH) == []


def test_same_path_different_content_fires(scanner):
    sc, _ = scanner
    assert shapes(sc, pem(b"someone-elses-key"), PATH)


def test_same_content_elsewhere_fires(scanner):
    sc, key = scanner
    assert shapes(sc, key, "/etc/ssl/private/sign_key.pem")
    assert shapes(sc, key, "/ncz-payload/assets/sign_key.pem")


def test_other_pem_in_selftests_fires(scanner):
    sc, key = scanner
    assert shapes(sc, key, PATH.replace("sign_key.pem", "other.pem"))


def test_key_with_appended_data_fires(scanner):
    sc, key = scanner
    assert shapes(sc, key + b"\nextra\n", PATH)
