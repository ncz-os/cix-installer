#!/usr/bin/env python3
"""Exercise boot release ordering and compare it with dpkg package ordering."""
import importlib.machinery
import importlib.util
from pathlib import Path
import subprocess
import unittest

path = Path(__file__).resolve().parents[1] / "packaging/ncz-boot-refresh/refresh"
loader = importlib.machinery.SourceFileLoader("refresh", str(path))
spec = importlib.util.spec_from_loader(loader.name, loader)
refresh = importlib.util.module_from_spec(spec)
loader.exec_module(refresh)


class Ordering(unittest.TestCase):
    def test_package_forms(self):
        for newer, older in (
            ("7.4.0-t2-ncz+r1", "7.4.0-rc7-1"),
            ("7.4.0-t2-ncz+r1", "7.4.0-rc7-t2-ncz+r1"),
            ("7.4.0-t2-ncz+r2", "7.4.0-t2-ncz+r1"),
            ("7.4.1-t2-ncz+r1", "7.4.0-t2-ncz+r9"),
            ("7.4.0-sky1-ncz+r2", "7.4.0-rc7-sky1-ncz+r321"),
            ("7.4.0-rc7-2", "7.4.0-rc7-1"),
        ):
            with self.subTest(newer=newer, older=older):
                self.assertEqual(refresh.compare(newer, older), 1)
                self.assertEqual(subprocess.run(["dpkg", "--compare-versions", newer, "gt", older]).returncode, 0)

    def test_legacy_final_differs_from_dpkg(self):
        # compare orders Linux releases; dpkg treats the last hyphen as revision.
        self.assertEqual(refresh.compare("7.4.0-1", "7.4.0-rc7-1"), 1)
        self.assertNotEqual(subprocess.run(["dpkg", "--compare-versions", "7.4.0-1", "gt", "7.4.0-rc7-1"]).returncode, 0)
        self.assertEqual(refresh.compare("7.4.0-t2-ncz", "7.4.0-rc7-t2-ncz"), 1)


if __name__ == "__main__":
    unittest.main()
