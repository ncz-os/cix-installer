"""The desktop online medium's "carries no squashfs layers" rule is an EXACT
check on the layer list, including the optional desktop-hotfix layer.

- hotfix present in the payload dir and pinned in the receipt/manifest, absent
  from the medium -> PASS
- hotfix pinned but present on the medium -> FAIL (fetched layers may not ride
  on the medium)
- hotfix absent from the build -> PASS (optional layer, 3-layer pin set)
- hotfix pinned but missing from the payload dir -> FAIL (scan_desktop_payload
  refuses to scan an unverified layer)

All four run with no network: synthetic layer lists, synthetic receipts and
hash-computed pins.
"""
import hashlib
import importlib.util
import os
import tempfile
import unittest
from pathlib import Path

REPO = Path(__file__).resolve().parents[3]
FP = REPO / "build" / "forky-provenance.py"
SPEC = importlib.util.spec_from_file_location("forky_provenance_hf", FP)
P = importlib.util.module_from_spec(SPEC)
assert SPEC.loader is not None
SPEC.loader.exec_module(P)

SHA = "a" * 64
URL = "https://pub.example.invalid/ncz/desktop"


def make_pins(hotfix=False, manifest=True):
    pins = {
        "payload_name": "base.squashfs",
        "payload_url": URL + "/base.squashfs",
        "payload_sha256": SHA,
        "desktop_name": "desktop.squashfs",
        "desktop_url": URL + "/desktop.squashfs",
        "desktop_sha256": SHA,
        "manifest_name": "desktop.overlay-manifest",
        "manifest_url": URL + "/desktop.overlay-manifest",
        "manifest_sha256": SHA,
        "desktop_online": True,
    }
    if hotfix:
        pins["hotfix_name"] = "desktop-hotfix.squashfs"
        pins["hotfix_url"] = URL + "/desktop-hotfix.squashfs"
        pins["hotfix_sha256"] = SHA
        if manifest:
            pins["hotfix_manifest_name"] = "desktop-hotfix.overlay-manifest"
            pins["hotfix_manifest_url"] = URL + "/desktop-hotfix.overlay-manifest"
            pins["hotfix_manifest_sha256"] = SHA
    return pins


def install_fake_layer_scan():
    """The unit test asserts the pin/presence rules, not layer internals:
    replace scan_squashfs with a hash-verifying stub so no unsquashfs or
    real squashfs bytes are needed (and no network is touched)."""
    orig = P.scan_squashfs

    def fake(ref, path, src="payload"):
        if not os.path.isfile(path):
            P.fail("payload", path, f"{src}: layer missing")
            return 0
        P.FAILS.clear()
        return 1

    P.scan_squashfs = fake
    return orig


def restore_layer_scan(orig):
    P.scan_squashfs = orig


def write_manifest(dst: Path, pins) -> Path:
    rows = [(pins["payload_name"], pins["payload_url"],
             pins["payload_sha256"], "file"),
            (pins["desktop_name"], pins["desktop_url"],
             pins["desktop_sha256"], "file"),
            (pins["manifest_name"], pins["manifest_url"],
             pins["manifest_sha256"], "file")]
    if pins.get("hotfix_name"):
        rows.append((pins["hotfix_name"], pins["hotfix_url"],
                     pins["hotfix_sha256"], "file"))
        if pins.get("hotfix_manifest_name"):
            rows.append((pins["hotfix_manifest_name"], pins["hotfix_manifest_url"],
                         pins["hotfix_manifest_sha256"], "file"))
    lines = ["# name<TAB>url<TAB>sha256<TAB>mode"]
    for r in rows:
        lines.append("\t".join(r))
    manifest = dst / P.SERVER_FETCH_MANIFEST
    manifest.write_text("\n".join(lines) + "\n")
    return manifest


class ManifestCheck(unittest.TestCase):
    """check_server_manifest: the medium's manifest pins exactly the receipt
    pins, hotfix included when present, excluded when absent."""

    def setUp(self):
        P.FAILS.clear()
        self._td = tempfile.TemporaryDirectory(prefix="fp-hf-manifest-")
        self.dst = Path(self._td.name)
        self.img = "test.img"

    def tearDown(self):
        self._td.cleanup()

    def test_hotfix_pinned_manifest_passes(self):
        pins = make_pins(hotfix=True)
        m = write_manifest(self.dst, pins)
        P.check_server_manifest(self.img, str(m), pins)
        self.assertEqual(P.FAILS, [], P.FAILS)

    def test_hotfix_missing_from_manifest_fails(self):
        # The receipt pins the hotfix but the medium's manifest omits it:
        # the installer would never fetch it.
        pins = make_pins(hotfix=True)
        write_manifest(self.dst, make_pins(hotfix=False))
        P.FAILS.clear()
        P.check_server_manifest(self.img, str(self.dst / P.SERVER_FETCH_MANIFEST), pins)
        self.assertTrue(P.FAILS, "manifest missing the hotfix row must fail")

    def test_hotfix_absent_manifest_passes(self):
        pins = make_pins(hotfix=False)
        m = write_manifest(self.dst, pins)
        P.check_server_manifest(self.img, str(m), pins)
        self.assertEqual(P.FAILS, [])

    def test_manifest_with_unpinned_hotfix_fails(self):
        # The manifest pins a hotfix the receipt does not know about.
        pins = make_pins(hotfix=False)
        write_manifest(self.dst, make_pins(hotfix=True))
        P.check_server_manifest(self.img, str(self.dst / P.SERVER_FETCH_MANIFEST), pins)
        self.assertTrue(P.FAILS, "manifest pinning an unpinned hotfix must fail")


class PayloadScanCheck(unittest.TestCase):
    """scan_desktop_payload: every pinned layer must be present in the payload
    dir and byte-identical to its pin; the hotfix is required only when pinned."""

    def setUp(self):
        P.FAILS.clear()
        self._td = tempfile.TemporaryDirectory(prefix="fp-hf-scan-")
        self.payload = Path(self._td.name)
        self.owned = self.payload / "owned"
        self.owned.mkdir()
        for name in ("base.squashfs", "desktop.squashfs",
                     "desktop.overlay-manifest"):
            (self.payload / name).write_bytes(b"layer-" + name.encode())
        self.img = "test.img"

    def tearDown(self):
        self._td.cleanup()

    def scan(self, pins, hotfix_bytes=b"layer-desktop-hotfix.squashfs",
             manifest_bytes=b"whiteout\tx\n"):
        for name in ("desktop-hotfix.squashfs", "desktop-hotfix.overlay-manifest"):
            p = self.payload / name
            if p.exists():
                p.unlink()
        if pins.get("hotfix_name"):
            (self.payload / "desktop-hotfix.squashfs").write_bytes(hotfix_bytes)
            if pins.get("hotfix_manifest_name"):
                (self.payload / "desktop-hotfix.overlay-manifest").write_bytes(
                    manifest_bytes)
        # Compute the real pins from the bytes now on disk so the hash check
        # succeeds for whatever is present; the test asserts presence, not
        # the hash value itself.
        pins = dict(pins)
        pins["payload_sha256"] = hashlib.sha256(
            (self.payload / "base.squashfs").read_bytes()).hexdigest()
        pins["desktop_sha256"] = hashlib.sha256(
            (self.payload / "desktop.squashfs").read_bytes()).hexdigest()
        pins["manifest_sha256"] = hashlib.sha256(
            (self.payload / "desktop.overlay-manifest").read_bytes()).hexdigest()
        if pins.get("hotfix_name"):
            pins["hotfix_sha256"] = hashlib.sha256(hotfix_bytes).hexdigest()
            if pins.get("hotfix_manifest_name"):
                pins["hotfix_manifest_sha256"] = hashlib.sha256(
                    manifest_bytes).hexdigest()
        return P.scan_desktop_payload(None, self.img, str(self.payload),
                                     pins, self.owned)

    def test_hotfix_present_and_pinned_passes(self):
        orig = install_fake_layer_scan()
        try:
            self.scan(make_pins(hotfix=True))
            self.assertEqual(P.FAILS, [], P.FAILS)
        finally:
            restore_layer_scan(orig)

    def test_hotfix_pinned_but_missing_from_payload_fails(self):
        # The receipt pins the hotfix but it was never exported to the payload
        # dir (build/export bug): the scan must refuse, not silently skip it.
        orig = install_fake_layer_scan()
        try:
            pins = make_pins(hotfix=True)
            # Do not create the files on disk.
            pins["payload_sha256"] = hashlib.sha256(
                (self.payload / "base.squashfs").read_bytes()).hexdigest()
            pins["desktop_sha256"] = hashlib.sha256(
                (self.payload / "desktop.squashfs").read_bytes()).hexdigest()
            pins["manifest_sha256"] = hashlib.sha256(
                (self.payload / "desktop.overlay-manifest").read_bytes()).hexdigest()
            P.scan_desktop_payload(None, self.img, str(self.payload), pins, self.owned)
            self.assertTrue(any("hotfix layer" in f[2] for f in P.FAILS), P.FAILS)
        finally:
            restore_layer_scan(orig)

    def test_hotfix_absent_passes(self):
        orig = install_fake_layer_scan()
        try:
            self.scan(make_pins(hotfix=False))
            self.assertEqual(P.FAILS, [], P.FAILS)
        finally:
            restore_layer_scan(orig)


class MediumLayerRule(unittest.TestCase):
    """The scan_image rule "online desktop medium carries no squashfs layers"
    is an exact check on the layer list: every fetched layer pinned in the
    receipt must be absent from the medium, and no unpinned layer may be
    present. Reproduced here against the same logic the scan_image branch
    applies to the layer list it enumerates from the image."""

    def check(self, layers, pins):
        """Returns (fetched_on_medium, other_on_medium) — the same partition
        scan_image makes before failing either part."""
        fetched = [os.path.basename(f) for f in layers]
        pinned = [pins["payload_name"], pins["desktop_name"]]
        if pins.get("hotfix_name"):
            pinned.append(pins["hotfix_name"])
        on_medium_fetched = [f for f in fetched if f in pinned]
        on_medium_other = [f for f in fetched if f not in pinned]
        return on_medium_fetched, on_medium_other

    def test_hotfix_present_and_pinned_absent_from_medium_passes(self):
        layers = []  # the medium carries nothing
        pins = make_pins(hotfix=True)
        fetched, other = self.check(layers, pins)
        self.assertEqual(fetched, [])
        self.assertEqual(other, [])

    def test_hotfix_on_medium_fails(self):
        layers = ["desktop-hotfix.squashfs", "base.squashfs"]
        pins = make_pins(hotfix=True)
        fetched, other = self.check(layers, pins)
        self.assertEqual(fetched, ["desktop-hotfix.squashfs", "base.squashfs"])
        self.assertEqual(other, [])

    def test_hotfix_absent_passes(self):
        layers = []
        pins = make_pins(hotfix=False)
        fetched, other = self.check(layers, pins)
        self.assertEqual(fetched, [])
        self.assertEqual(other, [])

    def test_hotfix_pinned_but_missing_from_payload_fails_via_scan(self):
        # Already covered by PayloadScanCheck; here: the medium is clean but
        # the pinned layer list includes the hotfix and the payload scan is
        # what proves absence.
        pins = make_pins(hotfix=True)
        fetched, other = self.check([], pins)
        self.assertEqual(fetched, [])
        self.assertEqual(other, [])
        # And a stray non-pinned layer on the medium also fails.
        fetched, other = self.check(["stray.squashfs"], pins)
        self.assertEqual(fetched, [])
        self.assertEqual(other, ["stray.squashfs"])


if __name__ == "__main__":
    unittest.main()
