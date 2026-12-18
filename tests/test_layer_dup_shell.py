"""Tests for the layer-dedup shell logic in build/build-squashfs-layers.sh.

The full script cannot be sourced in a test (its top level runs freshness
gates, scratch-filesystem checks and the stage dispatch), so these tests
extract the REAL code blocks from the script text and run them in a small
bash harness:

  * the build_layer dup_protect loop must probe the root-owned lower tree
    WITH sudo -- an unprivileged [ -e ] inside a mode-0700 directory fails
    with EACCES and silently drops the opaque prefix from protection;
  * hf_replay_desktop_manifest must apply the desktop overlay contract to
    the hotfix lower union (rm -rf base copies for opaque AND whiteout ops,
    remove whiteout markers from the desktop copy) and reject unsafe paths
    and invalid operations.

Both harnesses need passwordless sudo (the staging trees are root-owned);
the classes skip when it is unavailable.

Run: python3 -m unittest tests.test_layer_dup_shell -v
"""

import os
import subprocess
import tempfile
import shutil
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "build" / "build-squashfs-layers.sh"


def _have_sudo():
    if shutil.which("sudo") is None:
        return False
    try:
        probe = subprocess.run(["sudo", "-n", "true"], capture_output=True, timeout=30)
    except (OSError, subprocess.TimeoutExpired):
        return False
    return probe.returncode == 0


HAVE_SUDO = _have_sudo()


def script_text():
    return SCRIPT.read_text(encoding="utf-8")


def extract_function(name):
    """The real function body, from 'name(){' to its closing '}'."""
    text = script_text()
    start = text.index("%s(){" % name)
    end = text.index("\n}\n", start) + len("\n}\n")
    return text[start:end]


def extract_dup_protect_block():
    """The real dup_protect loop from build_layer (verbatim)."""
    text = script_text()
    start = text.index("  local -a dup_protect=()")
    end_marker = '  done < "$OUT/$role.overlay-manifest"'
    end = text.index(end_marker, start) + len(end_marker)
    return text[start:end]


def sudo(*args):
    return subprocess.run(
        ["sudo", "-n", *args], capture_output=True, text=True, timeout=120
    )


class ShellHarnessBase(unittest.TestCase):
    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory(prefix="ncz-dup-shell-test-")
        self.addCleanup(self._tmp.cleanup)
        self.base = Path(self._tmp.name)

    def write_harness(self, body, call):
        harness = self.base / "harness.sh"
        harness.write_text(
            "#!/bin/bash\nset -euo pipefail\n"
            "log() { printf 'LOG: %s\\n' \"$*\" >&2; }\n" + body + "\n" + call + "\n",
            encoding="utf-8",
        )
        return harness

    def run_harness(self, harness, *args):
        return subprocess.run(
            ["bash", str(harness), *map(str, args)],
            capture_output=True,
            text=True,
            timeout=300,
        )


@unittest.skipUnless(HAVE_SUDO, "passwordless sudo not available")
class TestDupProtectSudo(ShellHarnessBase):
    def harness(self):
        block = extract_dup_protect_block()
        body = (
            'run_block() {\n  local L="$1" OUT="$2" role="$3"\n'
            + block
            + "\n  printf '%s\\n' \"${dup_protect[@]}\"\n}"
        )
        return self.write_harness(body, 'run_block "$@"')

    def write_manifest(self, out, role, ops):
        out.mkdir(parents=True, exist_ok=True)
        (out / ("%s.overlay-manifest" % role)).write_text(
            "# NCZ overlay manifest v1\n"
            + "".join("%s\t%s\n" % (kind, rel) for kind, rel in ops),
            encoding="utf-8",
        )

    def test_root_only_opaque_dir_is_protected(self):
        lower = self.base / "lower"
        out = self.base / "out"
        # Root-only lower tree: an unprivileged [ -e ] on opt/app fails with
        # EACCES here -- exactly the regression the sudo probe closes.
        self.assertEqual(
            sudo(
                "install", "-d", "-o", "root", "-g", "root", "-m", "0700", str(lower)
            ).returncode,
            0,
        )
        self.addCleanup(lambda: sudo("rm", "-rf", str(lower)))
        self.assertEqual(
            sudo(
                "install",
                "-d",
                "-o",
                "root",
                "-g",
                "root",
                "-m",
                "0755",
                str(lower / "opt/app"),
            ).returncode,
            0,
        )
        self.write_manifest(
            out,
            "desktop",
            [
                ("opaque", "opt/app"),
                ("opaque", "opt/absent"),
                ("whiteout", "opt/gone"),
            ],
        )
        res = self.run_harness(self.harness(), lower, out, "desktop")
        self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
        # only the opaque dir that EXISTS in the lower is protected
        self.assertEqual(res.stdout.splitlines(), ["--protect", "opt/app"])

    def test_dangling_symlink_opaque_is_protected(self):
        lower = self.base / "lower"
        out = self.base / "out"
        (lower / "opt").mkdir(parents=True)
        os.symlink("/nonexistent-ncz-dup-target", lower / "opt/dangling")
        self.write_manifest(out, "desktop", [("opaque", "opt/dangling")])
        res = self.run_harness(self.harness(), lower, out, "desktop")
        self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
        self.assertEqual(res.stdout.splitlines(), ["--protect", "opt/dangling"])


@unittest.skipUnless(HAVE_SUDO, "passwordless sudo not available")
class TestHotfixManifestReplay(ShellHarnessBase):
    def harness(self):
        func = extract_function("hf_replay_desktop_manifest") + extract_function(
            "hf_replay_rm"
        )
        return self.write_harness(func, 'hf_replay_desktop_manifest "$1" "$2"')

    def stage_union(self):
        """Root-owned hf_lower with base/desktop copies, as build_hotfix stages."""
        hf = self.base / "hotfix-lower"
        for rel in (
            "base/opt/app/wiped.bin",
            "base/opt/other/gone.bin",
            "base/etc/keep.conf",
            "desktop/opt/app/keep.bin",
            "desktop/opt/other/marker",
        ):
            p = hf / rel
            p.parent.mkdir(parents=True, exist_ok=True)
            p.write_bytes(b"x")
        self.assertEqual(sudo("chown", "-R", "root:root", str(hf)).returncode, 0)
        self.assertEqual(sudo("chmod", "0700", str(hf)).returncode, 0)
        self.addCleanup(lambda: sudo("rm", "-rf", str(hf)))
        return hf

    def write_manifest(self, ops):
        m = self.base / "desktop.overlay-manifest"
        m.write_text(
            "# NCZ overlay manifest v1\n"
            + "".join("%s\t%s\n" % (kind, rel) for kind, rel in ops),
            encoding="utf-8",
        )
        return m

    def sudo_exists(self, path):
        return sudo("test", "-e", str(path)).returncode == 0

    def test_replay_applies_opaque_and_whiteout(self):
        hf = self.stage_union()
        m = self.write_manifest([("opaque", "opt/app"), ("whiteout", "opt/other")])
        res = self.run_harness(self.harness(), hf, m)
        self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
        # opaque wipe removes the base copy, keeps the desktop dir content
        self.assertFalse(self.sudo_exists(hf / "base/opt/app"))
        self.assertTrue(self.sudo_exists(hf / "desktop/opt/app/keep.bin"))
        # whiteout removes the base copy AND the desktop marker node
        self.assertFalse(self.sudo_exists(hf / "base/opt/other"))
        self.assertFalse(self.sudo_exists(hf / "desktop/opt/other"))
        # untouched paths survive
        self.assertTrue(self.sudo_exists(hf / "base/etc/keep.conf"))

    def test_unsafe_path_rejected(self):
        hf = self.stage_union()
        m = self.write_manifest([("opaque", "../escape")])
        res = self.run_harness(self.harness(), hf, m)
        self.assertNotEqual(res.returncode, 0)
        self.assertIn("unsafe desktop overlay path", res.stderr)
        self.assertTrue(self.sudo_exists(hf / "base/etc/keep.conf"))

    def test_dot_components_rejected(self):
        hf = self.stage_union()
        for rel in ("..", ".", "./etc", "etc/.", "etc/./x", "etc/.."):
            m = self.write_manifest([("opaque", rel)])
            res = self.run_harness(self.harness(), hf, m)
            self.assertNotEqual(res.returncode, 0, rel)
            self.assertIn("unsafe desktop overlay path", res.stderr, rel)
            self.assertTrue(self.sudo_exists(hf / "base/etc/keep.conf"), rel)

    def test_symlinked_parent_is_not_followed(self):
        hf = self.stage_union()
        outside = self.base / "outside"
        (outside / "victim").mkdir(parents=True)
        (outside / "victim/keep.bin").write_bytes(b"keep")
        self.assertEqual(
            sudo("ln", "-s", str(outside), str(hf / "base/linked")).returncode, 0
        )
        m = self.write_manifest([("opaque", "linked/victim")])
        res = self.run_harness(self.harness(), hf, m)
        self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
        self.assertTrue((outside / "victim/keep.bin").exists())
        self.assertTrue(self.sudo_exists(hf / "base/linked"))

    def test_invalid_operation_rejected(self):
        hf = self.stage_union()
        m = self.write_manifest([("frobnicate", "opt/app")])
        res = self.run_harness(self.harness(), hf, m)
        self.assertNotEqual(res.returncode, 0)
        self.assertIn("invalid desktop overlay operation", res.stderr)
        self.assertTrue(self.sudo_exists(hf / "base/opt/app/wiped.bin"))


if __name__ == "__main__":
    unittest.main()
