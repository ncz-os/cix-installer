#!/usr/bin/env python3
"""Exercise the rEFInd icon gate with bounded execution."""

import os
import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
GATE = ROOT / "build/lib/refind-icon-gate.sh"


class IconGateTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(dir=ROOT)
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        self.slot = self.root / "ncz/a/menu.conf"
        self.slot.parent.mkdir(parents=True)
        (self.root / "refind.conf").write_text("include ncz/a/menu.conf\n")
        (self.root / "list").write_text("/EFI/BOOT/themes/cygnus/os_ncz.png\n")

    def gate(self, menu):
        return subprocess.run(
            [
                "bash",
                "-c",
                '. "$1"; ncz_refind_icon_misses "$2" "$3"',
                "gate",
                str(GATE),
                menu,
                str(self.root / "list"),
            ],
            cwd=self.root,
            env=dict(os.environ, TMPDIR=str(self.root)),
            capture_output=True,
            text=True,
            timeout=3,
            check=False,
        )

    def test_slot_and_multiple_diagnostics_terminate(self):
        self.slot.write_text('menuentry "One" {\n}\nmenuentry "Two" {\n}\n')
        result = self.gate(str(self.root / "refind.conf"))
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn('entry "One" has no icon line', result.stdout)
        self.assertIn('entry "Two" has no icon line', result.stdout)

    def test_bare_filename_follows_slot(self):
        self.slot.write_text('menuentry "Missing" {\n}\n')
        result = self.gate("refind.conf")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn('entry "Missing" has no icon line', result.stdout)

    def test_branded_slot_and_vacant_slot(self):
        self.slot.write_text(
            'menuentry "Valid" {\n    icon /EFI/BOOT/themes/cygnus/os_ncz.png\n}\n'
        )
        result = self.gate("refind.conf")
        self.assertEqual((result.returncode, result.stdout, result.stderr), (0, "", ""))
        self.slot.unlink()
        result = self.gate("refind.conf")
        self.assertEqual((result.returncode, result.stdout, result.stderr), (0, "", ""))

    def test_empty_slot_is_reported(self):
        self.slot.write_text("")
        result = self.gate(str(self.root / "refind.conf"))
        self.assertEqual(result.returncode, 2)
        self.assertIn("slot file is empty", result.stderr)


if __name__ == "__main__":
    unittest.main()
