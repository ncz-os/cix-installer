#!/usr/bin/env python3
"""Parity checks between the Sky1 kernel manifests and the NCZ ledger.

assets/kernel-manifest.json pins the exact deb files, cixmini-boot included.
assets/kernel/sky1-manifest.json records the two kernel lines only (image and
headers; build/check-kernel-lifecycle.py refuses any other deb there), so its
entries are compared with the ledger and with kernel-manifest.json.

Run from the repository root:

    python3 build/test-boot-manifest-parity.py

Optionally point at another checkout with ROOT=/path/to/repo.
"""

import json
import os
import re
import unittest

ROOT = os.environ.get(
    "ROOT", os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
)

KERNEL_MANIFEST = os.path.join(ROOT, "assets", "kernel-manifest.json")
SKY1_MANIFEST = os.path.join(ROOT, "assets", "kernel", "sky1-manifest.json")
LEDGER = os.path.join(ROOT, "manifests", "ncz-packages.tsv")

BOOT_NAME = "cixmini-boot"
BOOT_ARCH = "arm64"


def load_json(path):
    with open(path, "r", encoding="utf-8") as handle:
        return json.load(handle)


def load_ledger(path):
    rows = {}
    with open(path, "r", encoding="utf-8") as handle:
        for line in handle:
            line = line.rstrip("\n")
            if not line or line.startswith("#"):
                continue
            fields = line.split("\t")
            if len(fields) < 4:
                continue
            rows[fields[0]] = {
                "name": fields[0],
                "version": fields[1],
                "arch": fields[2],
                "sha256": fields[3],
            }
    return rows


def load_ledger_pins(path):
    """Every (name, version, arch) -> sha256 row; a package may have several."""
    pins = {}
    with open(path, "r", encoding="utf-8") as handle:
        for line in handle:
            fields = line.rstrip("\n").split("\t")
            if line.startswith("#") or len(fields) < 4:
                continue
            pins[tuple(fields[:3])] = fields[3]
    return pins


def boot_entry_from_kernel_manifest(manifest):
    for entry in manifest["kernel_debs"]:
        if os.path.basename(entry["file"]).startswith(BOOT_NAME + "_"):
            return entry
    raise AssertionError(f"no {BOOT_NAME} entry in kernel manifest")


def version_from_deb_path(path):
    """Extract the version encoded in a deb filename like name_VER_arch.deb."""
    base = os.path.basename(path)
    match = re.match(r"^[^_]+_(.+)_[^_]+\.deb$", base)
    if not match:
        raise AssertionError(f"cannot parse version from deb path {path!r}")
    return match.group(1)


def check_kernel_boot_entry(entry, version, sha256, path):
    """Kernel-manifest entries carry only file+sha256; version lives in the path."""
    if entry.get("file") != path:
        raise AssertionError("boot path {!r} != {!r}".format(entry.get("file"), path))
    if version_from_deb_path(entry["file"]) != version:
        raise AssertionError(
            "boot path version {!r} != {!r}".format(
                version_from_deb_path(entry["file"]), version
            )
        )
    if entry.get("sha256") != sha256:
        raise AssertionError(
            "boot sha256 {!r} != {!r}".format(entry.get("sha256"), sha256)
        )


def check_sky1_debs(debs, pins, kernel_debs):
    """Each sky1-manifest deb must be the ledger's and kernel-manifest's deb."""
    if not debs:
        raise AssertionError("sky1 manifest lists no debs")
    if BOOT_NAME in debs:
        raise AssertionError(f"{BOOT_NAME} is pinned in kernel-manifest.json only")
    for name, entry in debs.items():
        version, sha256 = entry.get("version"), entry.get("sha256")
        ledger = pins.get((name, version, BOOT_ARCH))
        if not sha256 or ledger != sha256:
            raise AssertionError(
                f"{name} {version}: sha256 {sha256!r} != ledger {ledger!r}"
            )
        path = f"build/kernel-debs/{name}_{version}_{BOOT_ARCH}.deb"
        if kernel_debs.get(path) != sha256:
            raise AssertionError(
                f"{path}: sha256 {sha256!r} != kernel manifest {kernel_debs.get(path)!r}"
            )
    # ... and kernel-manifest.json has no kernel deb that sky1-manifest omits.
    listed = {os.path.basename(p).split("_")[0] for p in kernel_debs} - {BOOT_NAME}
    if listed != set(debs):
        raise AssertionError(f"kernel debs differ: {sorted(listed ^ set(debs))}")


class BootManifestParityTest(unittest.TestCase):
    def setUp(self):
        self.ledger = load_ledger(LEDGER)
        self.assertIn(BOOT_NAME, self.ledger)
        self.row = self.ledger[BOOT_NAME]
        self.version = self.row["version"]
        self.sha256 = self.row["sha256"]
        self.arch = self.row["arch"]
        self.path = f"build/kernel-debs/{BOOT_NAME}_{self.version}_{self.arch}.deb"

    def test_ledger_row_is_consistent(self):
        self.assertEqual(self.row["arch"], BOOT_ARCH)
        self.assertTrue(self.version)
        self.assertTrue(self.sha256)

    def test_kernel_manifest_matches_ledger(self):
        manifest = load_json(KERNEL_MANIFEST)
        entry = boot_entry_from_kernel_manifest(manifest)
        self.assertNotIn("version", entry)
        check_kernel_boot_entry(entry, self.version, self.sha256, self.path)

    def sky1_inputs(self):
        debs = load_json(SKY1_MANIFEST)["debs"]
        kernel_debs = {
            e["file"]: e["sha256"] for e in load_json(KERNEL_MANIFEST)["kernel_debs"]
        }
        return debs, load_ledger_pins(LEDGER), kernel_debs

    def test_sky1_manifest_matches_ledger(self):
        check_sky1_debs(*self.sky1_inputs())

    def test_kernel_manifest_mutations_are_rejected(self):
        manifest = load_json(KERNEL_MANIFEST)
        entry = boot_entry_from_kernel_manifest(manifest)
        check_kernel_boot_entry(entry, self.version, self.sha256, self.path)

        bad_hash = dict(entry)
        bad_hash["sha256"] = "0" * 64
        with self.assertRaises(AssertionError):
            check_kernel_boot_entry(bad_hash, self.version, self.sha256, self.path)

        bad_path = dict(entry)
        bad_path["file"] = f"build/kernel-debs/{BOOT_NAME}_0.0+r0_{self.arch}.deb"
        with self.assertRaises(AssertionError):
            check_kernel_boot_entry(bad_path, self.version, self.sha256, self.path)

        # Version encoded in the path must match the ledger version.
        with self.assertRaises(AssertionError):
            check_kernel_boot_entry(entry, "0.0+r0", self.sha256, self.path)

    def test_sky1_manifest_mutations_are_rejected(self):
        debs, pins, kernel_debs = self.sky1_inputs()
        for name in debs:
            for key, value in (("version", "0.0+r0"), ("sha256", "0" * 64)):
                bad = {**debs, name: {**debs[name], key: value}}
                with (
                    self.subTest(name=name, key=key),
                    self.assertRaises(AssertionError),
                ):
                    check_sky1_debs(bad, pins, kernel_debs)
            missing = {k: v for k, v in debs.items() if k != name}
            with self.subTest(missing=name), self.assertRaises(AssertionError):
                check_sky1_debs(missing, pins, kernel_debs)
        boot = {**debs, BOOT_NAME: {"version": self.version, "sha256": self.sha256}}
        with self.assertRaises(AssertionError):
            check_sky1_debs(boot, pins, kernel_debs)


if __name__ == "__main__":
    unittest.main()
