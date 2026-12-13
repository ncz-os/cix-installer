"""The desktop payload mode is a pure build-time switch (NCZ_DESKTOP_PAYLOAD).

The default (medium) is byte-identical to the pre-online writer: every layer
stays on the medium and no manifest or URL is baked anywhere. Online pins
base.squashfs, desktop.squashfs and desktop.overlay-manifest in
ncz-fetch-payload.manifest with sha256 values read from the staged payload
node, refuses LAN URLs for every pin, and never invents a URL (missing URL
environment is a build-time refusal, not a runtime surprise).

Run: python3 -m pytest build/iso/tests/test_desktop_online_payload.py -q
"""

from __future__ import annotations

import importlib.util
import os
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[3]
WRITER = REPO_ROOT / "build" / "iso" / "write-usb-image.py"


def _load():
    spec = importlib.util.spec_from_file_location("write_usb_image_desktop", WRITER)
    assert spec and spec.loader, f"cannot load {WRITER}"
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


W = _load()

_OLD_VARIANT = os.environ.get("NCZ_VARIANT")
_OLD_DESKTOP = os.environ.get("NCZ_DESKTOP_PAYLOAD")


def setUpModule():
    os.environ["NCZ_VARIANT"] = "desktop"
    os.environ.pop("NCZ_DESKTOP_PAYLOAD", None)


def tearDownModule():
    if _OLD_VARIANT is None:
        os.environ.pop("NCZ_VARIANT", None)
    else:
        os.environ["NCZ_VARIANT"] = _OLD_VARIANT
    if _OLD_DESKTOP is None:
        os.environ.pop("NCZ_DESKTOP_PAYLOAD", None)
    else:
        os.environ["NCZ_DESKTOP_PAYLOAD"] = _OLD_DESKTOP


class DesktopPayloadMode(unittest.TestCase):
    def test_default_is_medium(self):
        os.environ.pop("NCZ_DESKTOP_PAYLOAD", None)
        self.assertEqual(W._desktop_payload_mode(), "medium")

    def test_online_is_accepted(self):
        os.environ["NCZ_DESKTOP_PAYLOAD"] = "online"
        try:
            self.assertEqual(W._desktop_payload_mode(), "online")
        finally:
            os.environ.pop("NCZ_DESKTOP_PAYLOAD", None)

    def test_bad_value_exits(self):
        os.environ["NCZ_DESKTOP_PAYLOAD"] = "disk"
        with self.assertRaises(SystemExit):
            W._desktop_payload_mode()


class DesktopOnlineFetchPlan(unittest.TestCase):
    def setUp(self):
        import tempfile
        self._td = tempfile.TemporaryDirectory(
            prefix="desktop-online-plan-", dir=os.environ.get("TMPDIR"))
        self.t = Path(self._td.name)
        self.payload = self.t / "payload"
        self.payload.mkdir()
        for name in ("base.squashfs", "desktop.squashfs",
                     "desktop.overlay-manifest"):
            (self.payload / name).write_bytes(
                name.encode() * 64 + b"\x00" * 16)

    def tearDown(self):
        self._td.cleanup()

    def test_plan_pins_all_three_layers_with_sha256(self):
        base = "https://pub.example.invalid/ncz/desktop"
        os.environ["NCZ_DESKTOP_PAYLOAD_BASE_URL"] = base
        try:
            plan = W.desktop_online_fetch_plan("amd64", self.payload)
        finally:
            os.environ.pop("NCZ_DESKTOP_PAYLOAD_BASE_URL", None)
        for name, url_key, sha_key in (
                ("base.squashfs", "payload_url", "payload_sha256"),
                ("desktop.squashfs", "desktop_url", "desktop_sha256"),
                ("desktop.overlay-manifest", "manifest_url",
                 "manifest_sha256")):
            self.assertEqual(plan[url_key], f"{base}/{name}")
            self.assertEqual(plan[sha_key],
                             W.sha256_file(self.payload / name))
        self.assertEqual(plan["payload_name"], "base.squashfs")
        self.assertEqual(plan["desktop_name"], "desktop.squashfs")
        self.assertEqual(plan["manifest_name"], "desktop.overlay-manifest")

    def test_missing_url_environment_refuses(self):
        for key in ("NCZ_DESKTOP_PAYLOAD_BASE_URL", "NCZ_BASE_URL",
                    "NCZ_DESKTOP_URL", "NCZ_DESKTOP_MANIFEST_URL"):
            os.environ.pop(key, None)
        with self.assertRaises(RuntimeError) as cm:
            W.desktop_online_fetch_plan("amd64", self.payload)
        self.assertIn("NCZ_DESKTOP_PAYLOAD_BASE_URL", str(cm.exception))

    def test_lan_url_is_refused(self):
        os.environ["NCZ_DESKTOP_PAYLOAD_BASE_URL"] = "http://10.0.2.2"
        try:
            with self.assertRaises(RuntimeError) as cm:
                W.desktop_online_fetch_plan("amd64", self.payload)
            self.assertIn("LAN/loopback", str(cm.exception))
        finally:
            os.environ.pop("NCZ_DESKTOP_PAYLOAD_BASE_URL", None)

    def test_missing_layer_refuses(self):
        (self.payload / "desktop.squashfs").unlink()
        os.environ["NCZ_DESKTOP_PAYLOAD_BASE_URL"] = "https://pub.example.invalid/x"
        try:
            with self.assertRaises(RuntimeError) as cm:
                W.desktop_online_fetch_plan("amd64", self.payload)
            self.assertIn("desktop.squashfs", str(cm.exception))
        finally:
            os.environ.pop("NCZ_DESKTOP_PAYLOAD_BASE_URL", None)

    def test_hotfix_absent_leaves_plan_at_three_layers(self):
        base = "https://pub.example.invalid/ncz/desktop"
        os.environ["NCZ_DESKTOP_PAYLOAD_BASE_URL"] = base
        try:
            plan = W.desktop_online_fetch_plan("amd64", self.payload)
        finally:
            os.environ.pop("NCZ_DESKTOP_PAYLOAD_BASE_URL", None)
        self.assertNotIn("hotfix_name", plan)
        self.assertNotIn("hotfix_url", plan)
        self.assertNotIn("hotfix_sha256", plan)
        self.assertNotIn("hotfix_manifest_name", plan)

    def test_hotfix_present_is_pinned_with_sha256(self):
        (self.payload / "desktop-hotfix.squashfs").write_bytes(
            b"hotfix-layer-bytes" * 32)
        (self.payload / "desktop-hotfix.overlay-manifest").write_bytes(
            b"whiteout\tetc/old\n")
        base = "https://pub.example.invalid/ncz/desktop"
        os.environ["NCZ_DESKTOP_PAYLOAD_BASE_URL"] = base
        try:
            plan = W.desktop_online_fetch_plan("amd64", self.payload)
        finally:
            os.environ.pop("NCZ_DESKTOP_PAYLOAD_BASE_URL", None)
        self.assertEqual(plan["hotfix_name"], "desktop-hotfix.squashfs")
        self.assertEqual(plan["hotfix_url"], f"{base}/desktop-hotfix.squashfs")
        self.assertEqual(plan["hotfix_sha256"],
                         W.sha256_file(self.payload / "desktop-hotfix.squashfs"))
        self.assertEqual(plan["hotfix_manifest_name"],
                         "desktop-hotfix.overlay-manifest")
        self.assertEqual(plan["hotfix_manifest_url"],
                         f"{base}/desktop-hotfix.overlay-manifest")
        self.assertEqual(plan["hotfix_manifest_sha256"],
                         W.sha256_file(
                             self.payload / "desktop-hotfix.overlay-manifest"))

    def test_hotfix_manifest_missing_still_pins_the_layer(self):
        # The layer is present without its manifest: it is still published
        # (the build warns and applies it as a plain overlay), and the stub
        # FATALs on the missing manifest at install time, not at build time.
        (self.payload / "desktop-hotfix.squashfs").write_bytes(
            b"hotfix-layer-bytes" * 32)
        base = "https://pub.example.invalid/ncz/desktop"
        os.environ["NCZ_DESKTOP_PAYLOAD_BASE_URL"] = base
        try:
            plan = W.desktop_online_fetch_plan("amd64", self.payload)
        finally:
            os.environ.pop("NCZ_DESKTOP_PAYLOAD_BASE_URL", None)
        self.assertEqual(plan["hotfix_name"], "desktop-hotfix.squashfs")
        self.assertNotIn("hotfix_manifest_name", plan)

    def test_hotfix_lan_url_is_refused(self):
        (self.payload / "desktop-hotfix.squashfs").write_bytes(b"hotfix")
        os.environ["NCZ_DESKTOP_PAYLOAD_BASE_URL"] = "https://pub.example.invalid/x"
        os.environ["NCZ_DESKTOP_HOTFIX_URL"] = "http://10.0.2.2/h.squashfs"
        try:
            with self.assertRaises(RuntimeError) as cm:
                W.desktop_online_fetch_plan("amd64", self.payload)
            self.assertIn("LAN/loopback", str(cm.exception))
        finally:
            os.environ.pop("NCZ_DESKTOP_PAYLOAD_BASE_URL", None)
            os.environ.pop("NCZ_DESKTOP_HOTFIX_URL", None)


class ManifestWriter(unittest.TestCase):
    def setUp(self):
        import tempfile
        self._td = tempfile.TemporaryDirectory(
            prefix="desktop-online-mani-", dir=os.environ.get("TMPDIR"))
        self.t = Path(self._td.name)
        self.payload = self.t / "payload"
        self.payload.mkdir()
        for name in ("base.squashfs", "desktop.squashfs",
                     "desktop.overlay-manifest"):
            (self.payload / name).write_bytes(name.encode() * 32)
        self.dst = self.t / "medium"
        self.dst.mkdir()

    def tearDown(self):
        self._td.cleanup()

    def plan(self, base):
        os.environ["NCZ_DESKTOP_PAYLOAD_BASE_URL"] = base
        try:
            return W.desktop_online_fetch_plan("amd64", self.payload)
        finally:
            os.environ.pop("NCZ_DESKTOP_PAYLOAD_BASE_URL", None)

    def test_manifest_rows_and_helper(self):
        base = "https://pub.example.invalid/ncz/desktop"
        plan = self.plan(base)
        W.write_desktop_online_manifest(self.dst, plan)
        manifest = self.dst / "ncz-fetch-payload.manifest"
        self.assertTrue(manifest.is_file())
        rows = {}
        for line in manifest.read_text().splitlines():
            if line.startswith("#") or not line.strip():
                continue
            parts = line.split("\t")
            self.assertEqual(len(parts), 4, line)
            rows[parts[0]] = parts
        self.assertEqual(set(rows), {"base.squashfs", "desktop.squashfs",
                                     "desktop.overlay-manifest"})
        for name in rows:
            parts = rows[name]
            self.assertEqual(parts[1], f"{base}/{name}")
            self.assertEqual(parts[3], "file")
            self.assertEqual(parts[2], W.sha256_file(self.payload / name))
        # the fetch helper must ride on the medium beside the manifest
        helper = self.dst / "ncz-fetch-payload.sh"
        self.assertTrue(helper.is_file())
        self.assertTrue(os.access(str(helper), os.X_OK))

    def test_manifest_is_deterministic(self):
        plan_a = self.plan("https://pub.example.invalid/a")
        plan_b = self.plan("https://pub.example.invalid/a")
        (self.dst / "a").mkdir()
        (self.dst / "b").mkdir()
        W.write_desktop_online_manifest(self.dst / "a", plan_a)
        W.write_desktop_online_manifest(self.dst / "b", plan_b)
        self.assertEqual((self.dst / "a" / "ncz-fetch-payload.manifest").read_bytes(),
                         (self.dst / "b" / "ncz-fetch-payload.manifest").read_bytes())

    def test_manifest_with_hotfix_pins_five_rows(self):
        (self.payload / "desktop-hotfix.squashfs").write_bytes(b"hotfix")
        (self.payload / "desktop-hotfix.overlay-manifest").write_bytes(
            b"whiteout\tetc/old\n")
        base = "https://pub.example.invalid/ncz/desktop"
        plan = self.plan(base)
        W.write_desktop_online_manifest(self.dst, plan)
        rows = {}
        for line in (self.dst / "ncz-fetch-payload.manifest").read_text().splitlines():
            if line.startswith("#") or not line.strip():
                continue
            parts = line.split("\t")
            self.assertEqual(len(parts), 4, line)
            rows[parts[0]] = parts
        self.assertEqual(set(rows), {
            "base.squashfs", "desktop.squashfs", "desktop.overlay-manifest",
            "desktop-hotfix.squashfs", "desktop-hotfix.overlay-manifest"})
        for name in rows:
            parts = rows[name]
            self.assertEqual(parts[1], f"{base}/{name}")
            self.assertEqual(parts[3], "file")
            self.assertEqual(parts[2], W.sha256_file(self.payload / name))

    def test_manifest_without_hotfix_stays_at_three_rows(self):
        plan = self.plan("https://pub.example.invalid/ncz/desktop")
        W.write_desktop_online_manifest(self.dst, plan)
        rows = []
        for line in (self.dst / "ncz-fetch-payload.manifest").read_text().splitlines():
            if line.startswith("#") or not line.strip():
                continue
            rows.append(line.split("\t")[0])
        self.assertEqual(rows, ["base.squashfs", "desktop.squashfs",
                                "desktop.overlay-manifest"])


if __name__ == "__main__":
    unittest.main()
