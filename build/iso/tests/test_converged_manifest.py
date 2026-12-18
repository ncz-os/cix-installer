"""Validate ordered layer pins and profile boundaries for converged media."""
import importlib.util
import json
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

SCRIPT = Path(__file__).resolve().parents[2] / "converged-manifest.py"
SPEC = importlib.util.spec_from_file_location("converged_manifest", SCRIPT)
M = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(M)


class ManifestTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.root = Path(self.tmp.name)
        for name in ("base.squashfs", "desktop.squashfs", "desktop.overlay-manifest",
                     "desktop-hotfix.squashfs", "ncz-assets-amd64.tar.gz",
                     "ncz-pool-amd64.tar.gz"):
            (self.root / name).write_bytes(name.encode())

    def tearDown(self):
        self.tmp.cleanup()

    def test_writes_index_and_ordered_profile_manifests(self):
        output = self.root / "manifests"
        M.generate(self.root, output, "base.squashfs",
                   ["desktop.squashfs", "desktop.overlay-manifest",
                    "desktop-hotfix.squashfs"],
                   ["ncz-assets-amd64.tar.gz", "ncz-pool-amd64.tar.gz"],
                   {"desktop.squashfs": "https://payload.invalid/desktop.squashfs"})
        index = json.loads((output / "medium.manifest.json").read_text())
        desktop = json.loads((output / "desktop.manifest.json").read_text())
        server = json.loads((output / "server.manifest.json").read_text())
        self.assertEqual(index["profiles"]["desktop"], "desktop.manifest.json")
        self.assertEqual([x["path"] for x in desktop["layers"]],
                         ["desktop.squashfs", "desktop.overlay-manifest",
                          "desktop-hotfix.squashfs"])
        self.assertEqual(desktop["layers"][0]["url"],
                         "https://payload.invalid/desktop.squashfs")
        self.assertEqual(desktop["base"], server["base"])
        self.assertTrue(all("sha256" in p and "size" in p
                            for p in [index["base"], *desktop["layers"], *server["layers"]]))

    def test_rejects_desktop_layer_in_server_profile(self):
        base = {"path": "base.squashfs", "sha256": "a" * 64, "size": 1}
        profiles = {name: {"format_id": M.FORMAT_ID, "profile": name,
                           "base": base, "layers": [{"path": "desktop.squashfs",
                           "sha256": "b" * 64, "size": 1}]}
                    for name in M.PROFILES}
        index = {"format_id": M.FORMAT_ID, "base": base,
                 "profiles": {name: name + ".json" for name in M.PROFILES}}
        with self.assertRaisesRegex(ValueError, "server manifest cannot list desktop"):
            M.validate(index, profiles)

    def test_rejects_profile_base_mismatch(self):
        base = {"path": "base.squashfs", "sha256": "a" * 64, "size": 1}
        profiles = {name: {"format_id": M.FORMAT_ID, "profile": name,
                           "base": dict(base), "layers": [{"path": "layer",
                           "sha256": "b" * 64, "size": 1}]}
                    for name in M.PROFILES}
        profiles["server"]["base"]["sha256"] = "c" * 64
        index = {"format_id": M.FORMAT_ID, "base": base,
                 "profiles": {name: name + ".json" for name in M.PROFILES}}
        with self.assertRaisesRegex(ValueError, "identical across profiles"):
            M.validate(index, profiles)


class OnlineScanTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.payload = Path(self.tmp.name) / "payload"
        self.payload.mkdir()
        self.medium = Path(self.tmp.name) / "medium"
        self.desktop = ["desktop.squashfs", "desktop.overlay-manifest"]
        self.server = ["ncz-assets-amd64.tar.gz", "ncz-pool-amd64.tar.gz"]
        self.names = ["base.squashfs", *self.desktop, *self.server]
        prefix = "https://release.example.org/ncz"
        for name in self.names:
            (self.payload / name).write_bytes(name.encode())
        M.generate(self.payload, self.medium, "base.squashfs", self.desktop, self.server,
                   {name: f"{prefix}/{name}" for name in self.names})
        self.docs = {name: json.loads((self.medium / f"{name}.manifest.json").read_text())
                     for name in ("medium", "desktop", "server")}
        (self.medium / "MEDIUM_VARIANT").write_text("converged\n")
        for name in M.PROFILES:
            (self.medium / f"profile-{name}.tsv").write_text(M.profile_tsv(self.docs[name]))
        self.receipt = {"variant": "converged", "arch": "amd64", "ncz_payload": {
            "desktop_payload": "online", "converged_manifests": self.docs}}
        self.img = Path(self.tmp.name) / "fixture.img"
        self.img.touch()
        self.img.with_suffix(".img.receipt.json").write_text(json.dumps(self.receipt))

    def test_verified_inputs_include_both_archives_and_manifests(self):
        self.assertEqual(self.names, M.verify_online(self.docs, self.payload, "amd64"))
        for name in self.names:
            with self.subTest(name=name):
                path = self.payload / name
                path.write_bytes(b"x" * len(name))
                with self.assertRaisesRegex(ValueError, "sha256"):
                    M.verify_online(self.docs, self.payload, "amd64")
                path.write_bytes(name.encode())
        with self.assertRaisesRegex(ValueError, "URL"):
            M.verify_online(self.docs, self.payload, "amd64", "https://other.example.org")
        with self.assertRaisesRegex(ValueError, "server layer pins"):
            M.verify_online(self.docs, self.payload, "arm64")

    def test_provenance_scans_both_archives_and_layers_and_checks_installer_tsv(self):
        spec = importlib.util.spec_from_file_location("provenance", SCRIPT.with_name("forky-provenance.py"))
        provenance = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(provenance)
        with (patch.object(provenance, "scan_squashfs", return_value=1) as squash,
              patch.object(provenance, "scan_server_assets", return_value=1) as assets,
              patch.object(provenance, "scan_server_pool", return_value=1) as pool):
            args = (None, str(self.img), self.medium, self.payload, self.receipt, self.payload)
            self.assertEqual(provenance.scan_converged_payload(*args), 4)
            self.assertEqual([Path(c.args[1]).name for c in squash.call_args_list],
                             ["base.squashfs", "desktop.squashfs"])
            self.assertEqual([Path(c.call_args.args[1]).name for c in [assets, pool]], self.server)
            (self.medium / "profile-server.tsv").write_text("base.squashfs\n")
            self.assertEqual(provenance.scan_converged_payload(*args), 0)
            self.assertIn("installer server TSV differs", str(provenance.FAILS))

    def test_local_payload_server_only_exposes_the_verified_files(self):
        spare = self.payload / "old.tar.gz"
        spare.write_bytes(b"unverified")
        with self.assertRaisesRegex(ValueError, "unexpected entry"):
            M.verify_online(self.docs, self.payload, "amd64")
        spare.unlink()
        report = self.payload / "ncz-pool-amd64.tar.gz.closure.json"
        report.write_text("{}\n")
        sidecar = self.payload / "base.squashfs.sha256"
        sidecar.write_text(f"{self.docs['medium']['base']['sha256']}  base.squashfs\n")
        self.assertEqual(self.names, M.verify_online(self.docs, self.payload, "amd64"))
        sidecar.unlink()
        report.unlink()
        sidecar = self.payload / "base.squashfs.sha256"
        sidecar.write_text("stale checksum\n")
        with self.assertRaisesRegex(ValueError, "checksum sidecar"):
            M.verify_online(self.docs, self.payload, "amd64")
        sidecar.write_text(f"{self.docs['medium']['base']['sha256']}  base.squashfs\n")
        self.assertEqual(self.names, M.verify_online(self.docs, self.payload, "amd64"))

    def test_credential_scan_requires_actual_medium_pins_and_no_payload(self):
        spec = importlib.util.spec_from_file_location("secret_scan", SCRIPT.with_name("scan-shipped-secrets.py"))
        scan = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(scan)

        def files(*_):
            return [{"path": f"/ncz-payload/{f.name}", "bytes": f.read_bytes()} for f in self.medium.iterdir()]

        def walk():
            return scan.walk_image(str(self.img), scan.Scanner(scan.HashSet()), str(self.payload),
                                   False, 1, "converged")

        with (patch.object(scan, "parse_gpt", return_value=[{"kind": "ext4", "index": 2}]),
              patch.object(scan, "ext4_walk", side_effect=files),
              patch.object(scan, "which_all", return_value=[("unsquashfs", "stub"), ("zstd", "stub")])):
            self.assertGreater(walk().counts["files_scanned"], 0)
            extra = self.medium / self.server[0]
            extra.touch()
            with self.assertRaisesRegex(scan.Unreadable, "also on the medium"):
                walk()
            extra.unlink()
            (self.medium / "profile-server.tsv").unlink()
            with self.assertRaisesRegex(scan.Unreadable, "profile-server.tsv"):
                walk()

if __name__ == "__main__":
    unittest.main()
