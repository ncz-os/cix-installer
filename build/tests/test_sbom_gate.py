import json
import os
import pathlib
import subprocess
import tarfile
import tempfile
import unittest

ROOT = pathlib.Path(__file__).resolve().parents[2]
GATE = ROOT / "build/sbom-gate.sh"
FIXTURE = ROOT / "build/tests/fixtures/sbom-small.spdx.json"


class SbomGateTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory(dir=ROOT)
        self.addCleanup(self.tmp.cleanup)
        self.base = pathlib.Path(self.tmp.name)
        self.run = self.base / "run"
        self.layers = self.base / "layers"
        self.tools = self.base / "tools"
        self.run.mkdir(); self.layers.mkdir(); self.tools.mkdir()
        (self.layers / "base.squashfs").write_bytes(b"fixture")
        self.accepted = self.base / "accepted.tsv"
        self.accepted.write_text("package\tversion-glob\tvulnerability-id\treason\treview-by date\n")
        fixture = str(FIXTURE)
        self.tool("unsquashfs", "#!/bin/sh\nexit 0\n")
        self.tool("syft", f"#!/usr/bin/env python3\nimport pathlib,shutil,sys\nout=next(a.split('=',1)[1] for a in sys.argv if a.startswith('spdx-json='))\nshutil.copyfile({fixture!r},out)\n")
        status = json.dumps({"status": {"built": "2026-11-27T00:00:00Z"}})
        self.vulnerabilities = []
        self.tool("grype", "#!/usr/bin/env python3\nimport json,sys\n"
                  f"if sys.argv[1:3] == ['db','status']: print({status!r}); raise SystemExit(0)\n"
                  f"print(json.dumps({{'matches': []}}))\n")

    def tool(self, name, body):
        path = self.tools / name
        path.write_text(body); path.chmod(0o755)

    def run_gate(self, variant="server", **settings):
        env = dict(os.environ, NCZ_RUN_DIR=str(self.run), NCZ_LAYERS_DIR=str(self.layers),
                   NCZ_VARIANT=variant, NCZ_TARGET_ARCH="amd64", NCZ_SYFT=str(self.tools / "syft"),
                   NCZ_GRYPE=str(self.tools / "grype"), NCZ_UNSQUASHFS=str(self.tools / "unsquashfs"),
                   NCZ_SBOM_ACCEPTED_RISK=str(self.accepted), NCZ_SBOM_STORE="")
        # Gate configuration remains in-repo during normal runs; tests direct it at a fixture list.
        env.update(settings)
        return subprocess.run(["bash", str(GATE)], env=env, text=True, capture_output=True)

    def set_matches(self, severity="Critical"):
        result = {"matches": [{"artifact": {"name": "fixture-package", "version": "1.0",
                    "source": {"path": "/usr/bin/fixture"}},
                    "vulnerability": {"id": "FIXTURE-ID", "severity": severity,
                                      "fix": {"versions": ["1.1"]}}}]}
        self.tool("grype", "#!/usr/bin/env python3\nimport json,sys\n"
                  "if sys.argv[1:3] == ['db','status']: print('{\"status\":{\"built\":\"2026-11-27T00:00:00Z\"}}'); raise SystemExit(0)\n"
                  f"print(json.dumps({result!r}))\n")

    def test_critical_fails_and_receipt_shape(self):
        self.set_matches()
        p = self.run_gate()
        self.assertNotEqual(p.returncode, 0, p.stdout + p.stderr)
        receipt = json.loads((self.run / "sbom-gate.receipt.json").read_text())
        item = receipt["fixable_critical_high"][0]
        self.assertEqual((item["package"], item["installed_version"], item["fixed_version"], item["source_path"]),
                         ("fixture-package", "1.0", "1.1", "/usr/bin/fixture"))

    def test_accepted_match_passes(self):
        self.set_matches()
        self.accepted.write_text("package\tversion-glob\tvulnerability-id\treason\treview-by date\nfixture-package\t1.*\tFIXTURE-ID\tNo fixed build is available\t2099-01-01\n")
        self.assertEqual(self.run_gate().returncode, 0)

    def test_expired_entry_fails(self):
        self.set_matches()
        self.accepted.write_text("package\tversion-glob\tvulnerability-id\treason\treview-by date\nfixture-package\t1.*\tFIXTURE-ID\tNo fixed build is available\t2000-01-01\n")
        self.assertNotEqual(self.run_gate().returncode, 0)

    def test_medium_only_passes(self):
        self.set_matches("Medium")
        self.assertEqual(self.run_gate().returncode, 0)

    def test_converged_reviews_both_profile_inputs_and_honors_accepted_risk(self):
        for name in ["desktop.squashfs", "desktop.overlay-manifest"]:
            (self.layers / name).write_bytes(b"fixture")
        for archive in ["ncz-assets-amd64.tar.gz", "ncz-pool-amd64.tar.gz"]:
            with tarfile.open(self.layers / archive, "w:gz") as tar:
                tar.add(FIXTURE, arcname="packages.json")
        self.tool("syft", f"""#!/usr/bin/env python3
import json, pathlib, sys
out = pathlib.Path(next(arg.split('=', 1)[1] for arg in sys.argv if arg.startswith('spdx-json=')))
doc = json.loads(pathlib.Path({str(FIXTURE)!r}).read_text())
pkg = doc["packages"][0]
if out.name.startswith(("server-pool-", "desktop-layer-")):
    pkg["name"] = "ncz-singularity-desktop"
pkg["externalRefs"] = [{{"referenceType":"purl", "referenceLocator":"pkg:deb/ncz/" + pkg["name"] + "@1.0?arch=amd64"}}]
pkg["sourceInfo"] = "acquired package info from DPKG DB: /var/lib/dpkg/status"
if out.name.startswith("server-pool-"):
    pkg.pop("sourceInfo")  # even a purl alone has known repository provenance here
    doc["packages"].append(dict(pkg, name="fixture-package", versionInfo="2.0", SPDXID="SPDXRef-Package-pool2",
                                externalRefs=[{{"referenceType":"purl",
                                              "referenceLocator":"pkg:deb/ncz/fixture-package@2.0?arch=amd64"}}]))
out.write_text(json.dumps(doc))
""")
        self.tool("findmnt", "#!/bin/sh\necho ext4\n")
        settings = {"NCZ_WORK_DIR_GUARD_FINDMNT": str(self.tools / "findmnt"),
                    "NCZ_SBOM_STORE": str(self.base / "store")}
        self.set_matches()
        failed = self.run_gate("converged", **settings)
        self.assertNotEqual(failed.returncode, 0)
        receipt_path = self.run / "sbom-gate.receipt.json"
        receipt = json.loads(receipt_path.read_text())
        expected = {"base.spdx.json", "desktop-layer-1.spdx.json",
                    "server-asset-1.spdx.json", "server-pool-2.spdx.json"}
        self.assertEqual({f["component"] for f in receipt["fixable_critical_high"]}, expected)
        (self.layers / "desktop-hotfix.squashfs").write_bytes(b"fixture hotfix")
        partial = self.run_gate("converged", **settings)
        self.assertIn("incomplete desktop hotfix", partial.stderr)
        (self.layers / "desktop-hotfix.overlay-manifest").write_bytes(b"/foo\n")
        self.accepted.write_text("fixture-package\t1.*\tFIXTURE-ID\tReviewed fixture\t2099-01-01\n")
        passed = self.run_gate("converged", **settings)
        self.assertEqual(passed.returncode, 0, passed.stdout + passed.stderr)
        receipt = json.loads(receipt_path.read_text())
        self.assertEqual({f["component"] for f in receipt["accepted_risk_matches"]},
                         expected | {"desktop-layer-2.spdx.json"})
        for name in ["base", "desktop-layers", "server-layers", "installed-desktop-amd64",
                     "installed-server-amd64"]:
            self.assertEqual(json.loads((self.run / f"{name}.spdx.json").read_text())["spdxVersion"],
                             "SPDX-2.3")
        def versions(name):
            document = json.loads((self.run / f"{name}.spdx.json").read_text())
            return {p["name"]: p["versionInfo"] for p in document["packages"]}

        self.assertIn("ncz-singularity-desktop", versions("server-pool-2"))
        self.assertIn("ncz-singularity-desktop", versions("server-layers"))
        self.assertIn("ncz-singularity-desktop", versions("installed-desktop-amd64"))
        self.assertEqual(versions("installed-server-amd64"), {"fixture-package": "1.0"})
        self.assertFalse((self.base / "store").exists())

    def test_missing_tool_fails_closed(self):
        env = dict(os.environ, NCZ_RUN_DIR=str(self.run), NCZ_LAYERS_DIR=str(self.layers),
                   NCZ_SYFT=str(self.tools / "missing"))
        p = subprocess.run(["bash", str(GATE)], env=env, text=True, capture_output=True)
        self.assertNotEqual(p.returncode, 0)
        self.assertIn("syft is missing", p.stderr)

    def test_stage_order_is_advertised(self):
        p = subprocess.run(["bash", str(ROOT / "build/build-image.sh"), "--help"], text=True, capture_output=True)
        self.assertEqual(p.returncode, 0)
        self.assertIn("secret-scan  sbom-gate  kvm-gate", p.stdout)

    def test_archive_summary_requires_sbom_pass(self):
        for name, content in {
            "kvm-gate.result": "result=PASS\nui=PASS\n",
            "provenance.result": "result=PASS\none_kernel=PASS\n",
            "secret-scan.result": "result=PASS\n",
        }.items():
            (self.run / name).write_text(content)
        helper = ROOT / "build/receipt-gates.py"
        p = subprocess.run(["python3", str(helper), str(self.run), "--variant", "desktop"],
                           text=True, capture_output=True)
        self.assertFalse(json.loads(p.stdout)["all_required_passed"])
        (self.run / "sbom-gate.result").write_text("result=PASS\n")
        p = subprocess.run(["python3", str(helper), str(self.run), "--variant", "desktop"],
                           text=True, capture_output=True)
        self.assertTrue(json.loads(p.stdout)["all_required_passed"])


if __name__ == "__main__":
    unittest.main()
