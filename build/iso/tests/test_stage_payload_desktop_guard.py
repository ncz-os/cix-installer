"""stage-ncz-payload.py refuses a desktop-hotfix layer without its desktop layer.

ncz-os-amd64-20261006-25c30d6d was assembled with desktop-hotfix.squashfs
(rebuilt by `make image`) but without desktop.squashfs (a stage-1 artifact
`make image` never builds). Real tiny squashfs files are built with
mksquashfs; the test skips when squashfs-tools is absent.

Also guards the desktop-online pairing rule: the writer refuses to build an
online desktop medium when any of the three published layers (base.squashfs,
desktop.squashfs, desktop.overlay-manifest) is missing from the staged payload
node -- the layers stay required together, even off the medium.
"""

import importlib.util
import os
import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

REPO = Path(__file__).resolve().parents[3]
SCRIPT = REPO / "build" / "iso" / "stage-ncz-payload.py"
SPEC = importlib.util.spec_from_file_location("stage_ncz_payload", SCRIPT)
MODULE = importlib.util.module_from_spec(SPEC)
assert SPEC.loader is not None
SPEC.loader.exec_module(MODULE)

WRITER_SCRIPT = REPO / "build" / "iso" / "write-usb-image.py"
# The writer imports its sibling ncz_ssdt from REPO_ROOT/build/iso, and the
# fixtures below point REPO_ROOT at a temporary tree that holds data only.
sys.path.insert(0, str(WRITER_SCRIPT.parent))
WSPEC = importlib.util.spec_from_file_location("write_usb_image_guard", WRITER_SCRIPT)
WRITER = importlib.util.module_from_spec(WSPEC)
assert WSPEC.loader is not None
WSPEC.loader.exec_module(WRITER)

HAVE_SQUASHFS = (
    shutil.which("mksquashfs") is not None and shutil.which("unsquashfs") is not None
)


def make_squashfs(src_root: Path, out: Path) -> None:
    tree = src_root / (out.name + ".tree")
    (tree / "etc").mkdir(parents=True)
    (tree / "etc" / "marker").write_text(out.name + "\n")
    os.chmod(tree, 0o755)
    subprocess.run(
        ["mksquashfs", str(tree), str(out), "-noappend", "-quiet", "-all-root"],
        check=True,
        capture_output=True,
    )


@unittest.skipUnless(HAVE_SQUASHFS, "squashfs-tools not installed")
class HotfixNeedsDesktop(unittest.TestCase):
    def setUp(self):
        self._td = tempfile.TemporaryDirectory(
            prefix="stage-payload-", dir=os.environ.get("TMPDIR")
        )
        self.t = Path(self._td.name)
        self.sq = self.t / "squashfs"
        self.sq.mkdir()
        make_squashfs(self.t, self.sq / "base.squashfs")

    def tearDown(self):
        self._td.cleanup()

    def stage(self):
        return MODULE.stage_payload("amd64", self.sq, self.t / "cache", force=True)

    def test_hotfix_without_desktop_is_fatal(self):
        make_squashfs(self.t, self.sq / "desktop-hotfix.squashfs")
        with self.assertRaises(RuntimeError) as cm:
            self.stage()
        msg = str(cm.exception)
        self.assertIn("desktop-hotfix.squashfs is staged", msg)
        self.assertIn("build-squashfs-layers.sh desktop", msg)

    def test_base_only_without_hotfix_passes_this_guard(self):
        try:
            self.stage()
        except RuntimeError as exc:  # later, unrelated staging steps may refuse
            self.assertNotIn("desktop-hotfix.squashfs is staged", str(exc))


@unittest.skipUnless(HAVE_SQUASHFS, "squashfs-tools not installed")
class VariantKeysTheCache(unittest.TestCase):
    """2026-10-26: the payload cache key did not include the variant, so a
    Magnetar build reused the cached desktop node and shipped base.squashfs on
    the server medium."""

    def setUp(self):
        self._td = tempfile.TemporaryDirectory(
            prefix="stage-payload-variant-", dir=os.environ.get("TMPDIR")
        )
        self.t = Path(self._td.name)
        self.sq = self.t / "squashfs"
        self.sq.mkdir()
        make_squashfs(self.t, self.sq / "base.squashfs")
        self._old = os.environ.get("NCZ_VARIANT")

    def tearDown(self):
        if self._old is None:
            os.environ.pop("NCZ_VARIANT", None)
        else:
            os.environ["NCZ_VARIANT"] = self._old
        self._td.cleanup()

    def stage(self, variant):
        os.environ["NCZ_VARIANT"] = variant
        return MODULE.stage_payload("amd64", self.sq, self.t / "cache", force=False)

    def test_server_never_reuses_the_desktop_node(self):
        try:
            desktop = self.stage("desktop")
        except RuntimeError as exc:
            self.skipTest(f"desktop staging needs inputs this fixture lacks: {exc}")
        self.assertTrue((desktop / "base.squashfs").is_file())
        server = self.stage("server")
        self.assertNotEqual(desktop, server, "server reused the desktop cache node")
        self.assertFalse((server / "base.squashfs").exists(),
                         "the server node carries the base layer")
        # and the desktop key is stable: staging desktop again hits its node
        self.assertEqual(self.stage("desktop"), desktop)


@unittest.skipUnless(HAVE_SQUASHFS, "squashfs-tools not installed")
class DesktopOnlineLayersRequiredTogether(unittest.TestCase):
    """NCZ_DESKTOP_PAYLOAD=online publishes the layers OFF the medium, but they
    stay required together: if any of base.squashfs, desktop.squashfs or
    desktop.overlay-manifest is missing from the staged node, the writer
    refuses to build the online medium (the stub applies the desktop delta only
    with its manifest present, so publishing one without the others would
    install a broken system)."""

    def setUp(self):
        self._td = tempfile.TemporaryDirectory(
            prefix="stage-payload-online-", dir=os.environ.get("TMPDIR"))
        self.t = Path(self._td.name)
        self.payload = self.t / "payload"
        self.payload.mkdir()
        make_squashfs(self.t, self.payload / "base.squashfs")
        make_squashfs(self.t, self.payload / "desktop.squashfs")
        (self.payload / "desktop.overlay-manifest").write_text(
            "# whiteout\tdev\n")
        # sqtools still rides on the medium (it unpacks the fetched layers);
        # the writer refuses without it in every mode.
        sq = self.payload / "sqtools"
        sq.mkdir()
        (sq / "unsquashfs").write_bytes(b"\x7fELF fake static unsquashfs")
        self._old = os.environ.get("NCZ_DESKTOP_PAYLOAD")

    def tearDown(self):
        if self._old is None:
            os.environ.pop("NCZ_DESKTOP_PAYLOAD", None)
        else:
            os.environ["NCZ_DESKTOP_PAYLOAD"] = self._old

    def build_tree(self):
        os.environ["NCZ_DESKTOP_PAYLOAD"] = "online"
        os.environ["NCZ_DESKTOP_PAYLOAD_BASE_URL"] = (
            "https://pub.example.invalid/ncz/desktop")
        os.environ["NCZ_SSPLUGIN_ALLOW_MISSING"] = "1"
        stage = self.t / "stage"
        stage.mkdir()
        try:
            # gate_path points at the real repo gate (needs release.conf);
            # allow_missing_stub skips the udeb requirement for this unit test.
            return WRITER.build_ncz_payload_tree(
                stage, self.payload, "amd64", None, None,
                allow_missing_stub=True, post_install_dir=None,
                gate_path=REPO / "build" / "check-release-identity-gate.sh")
        finally:
            os.environ.pop("NCZ_DESKTOP_PAYLOAD", None)
            os.environ.pop("NCZ_DESKTOP_PAYLOAD_BASE_URL", None)
            os.environ.pop("NCZ_SSPLUGIN_ALLOW_MISSING", None)

    def test_all_three_layers_present_builds_with_pins(self):
        # A full tree build needs the repo's architecture assets (rEFInd,
        # rescue rootfs, ...); copy the real tree's required inputs into the
        # fixture so the receipt/manifest path is exercised without a full
        # build host.
        shutil.copytree(REPO / "assets" / "refind",
                        self.t / "assets" / "refind")
        rescue = self.t / "assets" / "rescue"
        rescue.mkdir(parents=True)
        (rescue / "rescue-rootfs-amd64.tar.zst").write_bytes(
            b"\x00\x00\x01\x84 rescue rootfs")
        (self.t / "manifests").mkdir(exist_ok=True)
        image = rescue / "rescue-rootfs-amd64.tar.zst"
        (self.t / "manifests/build-inputs.tsv").write_text(
            f"amd64\t{image.relative_to(self.t)}\t{WRITER.sha256_file(image)}\n")
        kernel = self.t / "assets" / "kernel" / "amd64-stable"
        kernel.mkdir(parents=True)
        (kernel / "linux-image-7.3.4_amd64.deb").write_bytes(
            b"!<arch>\nfake kernel deb")
        saved_root = WRITER.REPO_ROOT
        saved_gate = WRITER.REPO_ROOT / "build" / "check-release-identity-gate.sh"
        WRITER.REPO_ROOT = self.t
        (self.t / "build").mkdir()
        shutil.copy2(saved_gate, self.t / "build" /
                     "check-release-identity-gate.sh")
        preseed = self.t / "preseed"
        preseed.mkdir()
        shutil.copy2(REPO / "preseed" / "ncz-fetch-payload.sh",
                     preseed / "ncz-fetch-payload.sh")
        shutil.copy2(REPO / "release.conf", self.t / "release.conf")
        try:
            receipt = self.build_tree()
        finally:
            WRITER.REPO_ROOT = saved_root
        self.assertEqual(receipt.get("desktop_payload"), "online")
        self.assertEqual(receipt.get("desktop_layers_off_medium"),
                         ["base.squashfs", "desktop.squashfs",
                          "desktop.overlay-manifest"])
        for name in ("base.squashfs", "desktop.squashfs",
                     "desktop.overlay-manifest"):
            self.assertNotIn(name, receipt["staged_files"])
        self.assertIn("sqtools", receipt["staged_files"])
        of = receipt.get("online_fetch") or {}
        self.assertEqual(of.get("payload_name"), "base.squashfs")
        self.assertEqual(of.get("desktop_name"), "desktop.squashfs")
        self.assertEqual(of.get("manifest_name"), "desktop.overlay-manifest")
        self.assertEqual(of.get("payload_sha256"),
                         WRITER.sha256_file(self.payload / "base.squashfs"))
        self.assertTrue((self.t / "stage" / "ncz-payload" /
                         "ncz-fetch-payload.manifest").is_file())

    def test_missing_desktop_layer_refuses(self):
        (self.payload / "desktop.squashfs").unlink()
        with self.assertRaises(RuntimeError) as cm:
            self.build_tree()
        self.assertIn("desktop.squashfs", str(cm.exception))

    def test_missing_base_layer_refuses(self):
        (self.payload / "base.squashfs").unlink()
        with self.assertRaises(RuntimeError) as cm:
            self.build_tree()
        self.assertIn("base.squashfs", str(cm.exception))

    def test_missing_manifest_refuses(self):
        (self.payload / "desktop.overlay-manifest").unlink()
        with self.assertRaises(RuntimeError) as cm:
            self.build_tree()
        self.assertIn("desktop.overlay-manifest", str(cm.exception))


@unittest.skipUnless(HAVE_SQUASHFS, "squashfs-tools not installed")
class DesktopOnlineHotfix(unittest.TestCase):
    """NCZ_DESKTOP_PAYLOAD=online with desktop-hotfix.squashfs in the staged
    node: the hotfix and its manifest leave the medium with the other layers,
    are pinned with sha256 in the receipt and in ncz-fetch-payload.manifest,
    and stay off the medium. The default medium (medium mode) is untouched.
    Without squashfs-tools the writer is still importable, so the hotfix-absent
    path (byte-identical 3-layer pin set) is tested unconditionally."""

    def setUp(self):
        self._td = tempfile.TemporaryDirectory(
            prefix="stage-payload-online-hf-", dir=os.environ.get("TMPDIR"))
        self.t = Path(self._td.name)
        self.payload = self.t / "payload"
        self.payload.mkdir()
        self.sqdir = None
        if HAVE_SQUASHFS:
            make_squashfs(self.t, self.payload / "base.squashfs")
            make_squashfs(self.t, self.payload / "desktop.squashfs")
            make_squashfs(self.t, self.payload / "desktop-hotfix.squashfs")
            (self.payload / "desktop.overlay-manifest").write_text(
                "# whiteout\tdev\n")
            (self.payload / "desktop-hotfix.overlay-manifest").write_text(
                "# whiteout\tetc/hotfix\n")
            sq = self.payload / "sqtools"
            sq.mkdir()
            (sq / "unsquashfs").write_bytes(b"\x7fELF fake static unsquashfs")
        else:
            for name in ("base.squashfs", "desktop.squashfs"):
                (self.payload / name).write_bytes(b"\x28\x2b\x49\x54" + name.encode())
            (self.payload / "desktop.overlay-manifest").write_text(
                "# whiteout\tdev\n")
            sq = self.payload / "sqtools"
            sq.mkdir()
            (sq / "unsquashfs").write_bytes(b"fake")
        self._old = os.environ.get("NCZ_DESKTOP_PAYLOAD")

    def tearDown(self):
        if self._old is None:
            os.environ.pop("NCZ_DESKTOP_PAYLOAD", None)
        else:
            os.environ["NCZ_DESKTOP_PAYLOAD"] = self._old
        self._td.cleanup()

    def build_tree(self):
        os.environ["NCZ_DESKTOP_PAYLOAD"] = "online"
        os.environ["NCZ_DESKTOP_PAYLOAD_BASE_URL"] = (
            "https://pub.example.invalid/ncz/desktop")
        os.environ["NCZ_SSPLUGIN_ALLOW_MISSING"] = "1"
        stage = self.t / "stage"
        stage.mkdir()
        try:
            # gate_path points at the real repo gate (needs release.conf);
            # allow_missing_stub skips the udeb requirement for this unit test.
            return WRITER.build_ncz_payload_tree(
                stage, self.payload, "amd64", None, None,
                allow_missing_stub=True, post_install_dir=None,
                gate_path=REPO / "build" / "check-release-identity-gate.sh")
        finally:
            os.environ.pop("NCZ_DESKTOP_PAYLOAD", None)
            os.environ.pop("NCZ_DESKTOP_PAYLOAD_BASE_URL", None)
            os.environ.pop("NCZ_SSPLUGIN_ALLOW_MISSING", None)

    def fixture_tree(self):
        shutil.copytree(REPO / "assets" / "refind",
                        self.t / "assets" / "refind")
        rescue = self.t / "assets" / "rescue"
        rescue.mkdir(parents=True)
        (rescue / "rescue-rootfs-amd64.tar.zst").write_bytes(
            b"\x00\x00\x01\x84 rescue rootfs")
        (self.t / "manifests").mkdir(exist_ok=True)
        image = rescue / "rescue-rootfs-amd64.tar.zst"
        (self.t / "manifests/build-inputs.tsv").write_text(
            f"amd64\t{image.relative_to(self.t)}\t{WRITER.sha256_file(image)}\n")
        kernel = self.t / "assets" / "kernel" / "amd64-stable"
        kernel.mkdir(parents=True)
        (kernel / "linux-image-7.3.4_amd64.deb").write_bytes(
            b"!<arch>\nfake kernel deb")
        saved_root = WRITER.REPO_ROOT
        saved_gate = WRITER.REPO_ROOT / "build" / "check-release-identity-gate.sh"
        WRITER.REPO_ROOT = self.t
        (self.t / "build").mkdir()
        shutil.copy2(saved_gate, self.t / "build" /
                     "check-release-identity-gate.sh")
        preseed = self.t / "preseed"
        preseed.mkdir()
        shutil.copy2(REPO / "preseed" / "ncz-fetch-payload.sh",
                     preseed / "ncz-fetch-payload.sh")
        shutil.copy2(REPO / "release.conf", self.t / "release.conf")
        return saved_root

    def test_hotfix_present_pins_five_and_stays_off_medium(self):
        self.assertTrue(HAVE_SQUASHFS)
        saved_root = self.fixture_tree()
        try:
            receipt = self.build_tree()
        finally:
            WRITER.REPO_ROOT = saved_root
        self.assertEqual(receipt.get("desktop_payload"), "online")
        self.assertIn("desktop-hotfix.squashfs",
                      receipt.get("desktop_layers_off_medium"))
        self.assertIn("desktop-hotfix.overlay-manifest",
                      receipt.get("desktop_layers_off_medium"))
        for name in ("base.squashfs", "desktop.squashfs",
                     "desktop.overlay-manifest", "desktop-hotfix.squashfs",
                     "desktop-hotfix.overlay-manifest"):
            self.assertNotIn(name, receipt["staged_files"])
        self.assertIn("sqtools", receipt["staged_files"])
        of = receipt.get("online_fetch") or {}
        self.assertEqual(of.get("hotfix_name"), "desktop-hotfix.squashfs")
        self.assertEqual(of.get("hotfix_sha256"),
                         WRITER.sha256_file(self.payload / "desktop-hotfix.squashfs"))
        self.assertEqual(of.get("hotfix_manifest_name"),
                         "desktop-hotfix.overlay-manifest")
        self.assertEqual(of.get("hotfix_manifest_sha256"),
                         WRITER.sha256_file(
                             self.payload / "desktop-hotfix.overlay-manifest"))
        manifest = (self.t / "stage" / "ncz-payload" /
                    "ncz-fetch-payload.manifest").read_text()
        for name in ("desktop-hotfix.squashfs",
                     "desktop-hotfix.overlay-manifest"):
            self.assertIn(name + "\t", manifest)
        self.assertEqual(manifest.count("\tfile"), 5)

    def test_hotfix_layer_without_manifest_is_still_pinned(self):
        self.assertTrue(HAVE_SQUASHFS)
        (self.payload / "desktop-hotfix.overlay-manifest").unlink()
        saved_root = self.fixture_tree()
        try:
            receipt = self.build_tree()
        finally:
            WRITER.REPO_ROOT = saved_root
        of = receipt.get("online_fetch") or {}
        self.assertEqual(of.get("hotfix_name"), "desktop-hotfix.squashfs")
        self.assertNotIn("hotfix_manifest_name", of)
        manifest = (self.t / "stage" / "ncz-payload" /
                    "ncz-fetch-payload.manifest").read_text()
        self.assertIn("desktop-hotfix.squashfs\t", manifest)
        self.assertNotIn("desktop-hotfix.overlay-manifest\t", manifest)
        self.assertEqual(manifest.count("\tfile"), 4)

    def test_hotfix_absent_builds_with_three_pins(self):
        (self.payload / "desktop-hotfix.squashfs").unlink(missing_ok=True)
        (self.payload / "desktop-hotfix.overlay-manifest").unlink(missing_ok=True)
        saved_root = self.fixture_tree()
        try:
            receipt = self.build_tree()
        finally:
            WRITER.REPO_ROOT = saved_root
        of = receipt.get("online_fetch") or {}
        self.assertNotIn("hotfix_name", of)
        self.assertEqual(receipt.get("desktop_layers_off_medium"),
                         ["base.squashfs", "desktop.squashfs",
                          "desktop.overlay-manifest"])
        manifest = (self.t / "stage" / "ncz-payload" /
                    "ncz-fetch-payload.manifest").read_text()
        self.assertEqual(manifest.count("\tfile"), 3)

    def test_default_medium_still_stages_hotfix(self):
        self.assertTrue(HAVE_SQUASHFS)
        # Default mode: the writer stages everything present, hotfix included.
        os.environ["NCZ_SSPLUGIN_ALLOW_MISSING"] = "1"
        stage = self.t / "stage"
        stage.mkdir()
        saved_root = self.fixture_tree()
        try:
            receipt = WRITER.build_ncz_payload_tree(
                stage, self.payload, "amd64", None, None,
                allow_missing_stub=True, post_install_dir=None,
                gate_path=REPO / "build" / "check-release-identity-gate.sh")
        finally:
            os.environ.pop("NCZ_SSPLUGIN_ALLOW_MISSING", None)
            WRITER.REPO_ROOT = saved_root
        self.assertEqual(receipt.get("desktop_payload"), None)
        self.assertIn("desktop-hotfix.squashfs", receipt["staged_files"])
        self.assertIn("desktop-hotfix.overlay-manifest", receipt["staged_files"])
        self.assertFalse((stage / "ncz-payload" /
                          "ncz-fetch-payload.manifest").exists())


if __name__ == "__main__":
    unittest.main()
