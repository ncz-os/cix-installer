"""Tests for build/check-layer-duplicates.py (layer duplicate-content gate).

Builds tiny fake lower/upper staging trees -- identical file, changed file,
whiteout, new file -- and asserts:
  * check mode output and exit code (PASS under the limit, FAIL over it,
    top-N report, whiteouts/overrides/new files never flagged);
  * the union comparison is nearest-lower-first (overlay semantics);
  * content-identical but metadata-different files are overrides;
  * --protect keeps duplicates under opaque-in-lower prefixes;
  * --prune keeps only changed/new files (plus whiteouts);
  * --manifest-out replaces the opaque scope with whiteouts for exactly the
    stale lower-union paths (never the pruned identical files), including
    dir <-> non-dir kind transitions;
  * intermediate symlinks in a lower are never followed (no host escape, no
    false duplicates), and a nearer whiteout hides farther lowers;
  * xattr differences make a content-identical file an override;
  * trailing/doubled slashes in --protect / --opaque-scope are rejected.

Run: python3 -m unittest tests.test_layer_dup_check -v
"""

import importlib.util
import os
import stat
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "build" / "check-layer-duplicates.py"


def run_dup(*args):
    return subprocess.run(
        [sys.executable, str(SCRIPT), *args],
        capture_output=True,
        text=True,
        timeout=120,
    )


def put(path, content, mode=0o644):
    path = Path(path)
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_bytes(content)
    path.chmod(mode)


def make_whiteout(path):
    """char device 0:0 -- the overlayfs whiteout marker. Needs CAP_MKNOD."""
    try:
        os.mknod(path, stat.S_IFCHR | 0o644, os.makedev(0, 0))
        return True
    except OSError:
        return False


def set_xattr(path, name, value):
    """Set an xattr; False when the filesystem does not support it."""
    try:
        os.setxattr(path, name, value)
        return True
    except OSError:
        return False


class DupCheckBase(unittest.TestCase):
    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory(prefix="ncz-dup-test-")
        self.addCleanup(self._tmp.cleanup)
        self.base = Path(self._tmp.name)
        self.lower = self.base / "lower"
        self.upper = self.base / "upper"
        self.lower.mkdir()
        self.upper.mkdir()

    def check(self, *extra):
        return run_dup("--upper", str(self.upper), "--lower", str(self.lower), *extra)


class TestCheckMode(DupCheckBase):
    def test_identical_flagged_changed_new_whiteout_ignored(self):
        put(self.lower / "opt/app/same.bin", b"identical-content")
        put(self.upper / "opt/app/same.bin", b"identical-content")
        put(self.lower / "opt/app/changed.bin", b"old")
        put(self.upper / "opt/app/changed.bin", b"new-content")
        put(self.upper / "opt/app/new.bin", b"brand-new")
        # Guard ONLY the whiteout assertion when mknod is unavailable -- the
        # duplicate/override/new coverage must run on every host.
        have_whiteout = make_whiteout(self.upper / "opt/app/removed")
        if have_whiteout:
            put(self.lower / "opt/app/removed", b"was-here")

        res = self.check()
        self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
        self.assertIn("duplicates: 1 file(s), 17 bytes", res.stdout)
        self.assertIn("opt/app/same.bin", res.stdout)
        self.assertIn("-> PASS", res.stdout)
        if have_whiteout:
            self.assertIn("1 whiteout", res.stdout)
        else:
            self.assertIn("0 whiteout", res.stdout)
        self.assertNotIn("opt/app/changed.bin", res.stdout)
        self.assertNotIn("opt/app/new.bin", res.stdout)

    def test_fail_over_limit(self):
        put(self.lower / "a.bin", b"x" * 4096)
        put(self.upper / "a.bin", b"x" * 4096)
        res = self.check("--limit-bytes", "1024")
        self.assertEqual(res.returncode, 1)
        self.assertIn("duplicates: 1 file(s), 4096 bytes", res.stdout)
        self.assertIn("-> FAIL", res.stdout)

    def test_pass_at_exact_limit(self):
        put(self.lower / "a.bin", b"x" * 1024)
        put(self.upper / "a.bin", b"x" * 1024)
        res = self.check("--limit-bytes", "1024")
        self.assertEqual(res.returncode, 0)
        self.assertIn("-> PASS", res.stdout)

    def test_default_limit_is_one_mib(self):
        put(self.lower / "a.bin", b"x" * 1048576)
        put(self.upper / "a.bin", b"x" * 1048576)
        res = self.check()
        self.assertEqual(res.returncode, 0)  # exactly 1 MiB is not "exceed"
        put(self.upper / "b.bin", b"y")
        put(self.lower / "b.bin", b"y")
        res = self.check()
        self.assertEqual(res.returncode, 1)

    def test_top_20_report(self):
        for i in range(25):
            put(self.lower / ("f%02d" % i), b"x" * (i + 1))
            put(self.upper / ("f%02d" % i), b"x" * (i + 1))
        res = self.check()
        self.assertEqual(res.returncode, 0)
        self.assertIn("top 20 duplicates by size:", res.stdout)
        listed = [
            ln for ln in res.stdout.splitlines() if ln.startswith("  ") and "f" in ln
        ]
        self.assertEqual(len(listed), 20)
        sizes = [int(ln.split()[0]) for ln in listed]
        self.assertEqual(sizes, sorted(sizes, reverse=True))
        self.assertIn("f24", listed[0])  # largest first
        self.assertNotIn("f00", res.stdout)  # smallest five not listed

    def test_no_lowers_means_no_duplicates(self):
        put(self.upper / "a.bin", b"x")
        res = run_dup("--upper", str(self.upper))
        self.assertEqual(res.returncode, 0)
        self.assertIn("duplicates: 0 file(s), 0 bytes", res.stdout)

    def test_symlink_duplicates(self):
        put(self.lower / "target", b"data")
        put(self.upper / "target", b"data")
        os.symlink("target", self.lower / "link")
        os.symlink("target", self.upper / "link")
        os.symlink("other", self.upper / "changed-link")
        os.symlink("target", self.lower / "changed-link")
        res = self.check()
        self.assertEqual(res.returncode, 0)
        self.assertIn("duplicates: 2 file(s)", res.stdout)  # target + link
        self.assertIn("link", res.stdout)


class TestUnionSemantics(DupCheckBase):
    def test_nearest_lower_wins(self):
        near = self.base / "near"
        far = self.base / "far"
        near.mkdir()
        far.mkdir()
        # upper matches FAR but differs from NEAR -> override, not duplicate.
        put(far / "a.bin", b"same")
        put(near / "a.bin", b"different")
        put(self.upper / "a.bin", b"same")
        # upper matches FAR and NEAR lacks the path -> duplicate.
        put(far / "b.bin", b"same-b")
        put(self.upper / "b.bin", b"same-b")
        res = run_dup(
            "--upper", str(self.upper), "--lower", str(near), "--lower", str(far)
        )
        self.assertEqual(res.returncode, 0)
        self.assertIn("duplicates: 1 file(s)", res.stdout)
        self.assertIn("b.bin", res.stdout)
        self.assertIn("overrides (changed content/metadata): 1", res.stdout)

    def test_metadata_difference_is_override(self):
        put(self.lower / "a.bin", b"same", mode=0o644)
        put(self.upper / "a.bin", b"same", mode=0o755)
        res = self.check()
        self.assertEqual(res.returncode, 0)
        self.assertIn("duplicates: 0 file(s)", res.stdout)
        self.assertIn("overrides (changed content/metadata): 1", res.stdout)

    def test_protect_prefix_keeps_duplicates(self):
        put(self.lower / "opt/app/a.bin", b"same")
        put(self.upper / "opt/app/a.bin", b"same")
        put(self.lower / "etc/b.bin", b"same-b")
        put(self.upper / "etc/b.bin", b"same-b")
        res = self.check("--protect", "opt/app")
        self.assertEqual(res.returncode, 0)
        self.assertIn("duplicates: 1 file(s)", res.stdout)
        self.assertIn("protected: 1", res.stdout)
        self.assertIn("etc/b.bin", res.stdout)
        # prune must keep the protected file and drop the other
        res = self.check("--protect", "opt/app", "--prune")
        self.assertEqual(res.returncode, 0)
        self.assertTrue((self.upper / "opt/app/a.bin").exists())
        self.assertFalse((self.upper / "etc/b.bin").exists())


class TestExitCodes(DupCheckBase):
    @unittest.skipIf(os.geteuid() == 0, "root reads mode-0 directories")
    def test_unreadable_upper_is_an_io_error(self):
        locked = self.upper / "locked"
        locked.mkdir()
        locked.chmod(0)
        self.addCleanup(locked.chmod, 0o755)
        res = self.check()
        self.assertEqual(res.returncode, 2)
        self.assertIn("cannot read", res.stderr)

    def test_prune_mode_prints_no_pre_prune_verdict(self):
        put(self.lower / "a.bin", b"x" * 4096)
        put(self.upper / "a.bin", b"x" * 4096)
        res = self.check("--limit-bytes", "1024", "--prune")
        self.assertEqual(res.returncode, 0)
        self.assertNotIn("-> FAIL", res.stdout)
        self.assertFalse((self.upper / "a.bin").exists())


class TestPrune(DupCheckBase):
    def test_prune_keeps_only_changed_new_and_whiteout(self):
        put(self.lower / "opt/app/same.bin", b"identical")
        put(self.upper / "opt/app/same.bin", b"identical")
        put(self.lower / "opt/app/changed.bin", b"old")
        put(self.upper / "opt/app/changed.bin", b"new-content")
        put(self.upper / "opt/app/new.bin", b"brand-new")
        have_whiteout = make_whiteout(self.upper / "opt/app/removed")
        if not have_whiteout:
            put(self.lower / "opt/app/removed", b"was-here")

        res = self.check("--prune")
        self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
        self.assertIn("pruned: 1 file(s), 9 bytes", res.stdout)
        self.assertFalse((self.upper / "opt/app/same.bin").exists())
        self.assertEqual(
            (self.upper / "opt/app/changed.bin").read_bytes(), b"new-content"
        )
        self.assertEqual((self.upper / "opt/app/new.bin").read_bytes(), b"brand-new")
        if have_whiteout:
            st = os.lstat(self.upper / "opt/app/removed")
            self.assertTrue(stat.S_ISCHR(st.st_mode))
        # after pruning, the gate passes with zero duplicates
        res = self.check()
        self.assertEqual(res.returncode, 0)
        self.assertIn("duplicates: 0 file(s), 0 bytes", res.stdout)

    def test_manifest_whiteouts_cover_only_stale_paths(self):
        # lower carries: identical file, changed file, stale file, stale dir
        put(self.lower / "opt/app/same.bin", b"identical")
        put(self.lower / "opt/app/changed.bin", b"old")
        put(self.lower / "opt/app/stale.bin", b"gone")
        put(self.lower / "opt/app/staledir/sub/deep.bin", b"gone-too")
        # upper payload: identical, changed, new -- no stale paths
        put(self.upper / "opt/app/same.bin", b"identical")
        put(self.upper / "opt/app/changed.bin", b"new")
        put(self.upper / "opt/app/new.bin", b"new")
        manifest = self.base / "hotfix.overlay-manifest"

        res = self.check(
            "--prune", "--manifest-out", str(manifest), "--opaque-scope", "opt/app"
        )
        self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
        lines = manifest.read_text().splitlines()
        self.assertEqual(lines[0], "# NCZ overlay manifest v1")
        ops = sorted(ln for ln in lines[1:] if ln)
        # stale dir collapses to one whiteout; pruned identical file is NOT
        # whiteouted (it stays installed from the lower layer)
        self.assertEqual(
            ops, ["whiteout\topt/app/stale.bin", "whiteout\topt/app/staledir"]
        )
        self.assertFalse((self.upper / "opt/app/same.bin").exists())
        self.assertTrue((self.upper / "opt/app/changed.bin").exists())
        self.assertTrue((self.upper / "opt/app/new.bin").exists())

    def test_manifest_scope_absent_from_upper(self):
        put(self.lower / "opt/app/old.bin", b"old")
        put(self.upper / "etc/other.conf", b"x")
        manifest = self.base / "m"
        res = self.check(
            "--prune", "--manifest-out", str(manifest), "--opaque-scope", "opt/app"
        )
        self.assertEqual(res.returncode, 0)
        self.assertIn("whiteout\topt/app", manifest.read_text().splitlines())

    def test_usage_errors(self):
        res = self.check("--manifest-out", str(self.base / "m"))
        self.assertEqual(res.returncode, 2)  # requires --prune
        res = self.check("--prune", "--manifest-out", str(self.base / "m"))
        self.assertEqual(res.returncode, 2)  # requires --opaque-scope
        res = run_dup("--upper", str(self.base / "does-not-exist"))
        self.assertEqual(res.returncode, 2)


class TestKindTransitions(DupCheckBase):
    """stale_whiteouts must emit a whiteout for dir <-> non-dir flips.

    Without it the lower directory (or file) stays on disk and install-time
    unsquashfs cannot extract the new kind over it.
    """

    def manifest_ops(self, scope="opt/app"):
        manifest = self.base / "m"
        res = self.check(
            "--prune", "--manifest-out", str(manifest), "--opaque-scope", scope
        )
        self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
        lines = manifest.read_text().splitlines()
        self.assertEqual(lines[0], "# NCZ overlay manifest v1")
        return sorted(ln for ln in lines[1:] if ln)

    def test_lower_dir_upper_file_is_opaque(self):
        put(self.lower / "opt/app/flip/sub/deep.bin", b"old")
        put(self.upper / "opt/app/flip", b"now-a-file")
        ops = self.manifest_ops()
        # the path ITSELF needs an opaque op (rm -rf the lower dir), not just
        # its children -- otherwise unsquashfs extracts a file over a dir.
        self.assertEqual(ops, ["opaque\topt/app/flip"])
        self.assertTrue((self.upper / "opt/app/flip").exists())

    def test_lower_file_upper_dir_is_opaque(self):
        put(self.lower / "opt/app/flip", b"was-a-file")
        put(self.upper / "opt/app/flip/new.bin", b"new")
        ops = self.manifest_ops()
        self.assertEqual(ops, ["opaque\topt/app/flip"])
        self.assertTrue((self.upper / "opt/app/flip/new.bin").exists())

    def test_lower_symlink_upper_dir_is_opaque(self):
        put(self.lower / "opt/app/flip/target.bin", b"old")
        os.symlink("flip/target.bin", self.lower / "opt/app/link")
        (self.upper / "opt/app/link").mkdir(parents=True)
        put(self.upper / "opt/app/link/new.bin", b"new")
        ops = self.manifest_ops()
        self.assertIn("opaque\topt/app/link", ops)

    def test_scope_symlink_in_lower_not_followed(self):
        # scope itself is a symlink in the lower: its target's children must
        # NOT be walked (they are not under the scope in the layer), and the
        # scope flips to a real dir in the upper -> one opaque op for the scope
        # (removed before extraction only; the delta supplies the directory).
        put(self.lower / "elsewhere/secret.bin", b"hidden")
        (self.lower / "opt").mkdir()
        os.symlink("../elsewhere", self.lower / "opt/app")
        put(self.upper / "opt/app/new.bin", b"new")
        ops = self.manifest_ops()
        self.assertEqual(ops, ["opaque\topt/app"])
        self.assertNotIn("elsewhere", "\n".join(ops))
        self.assertNotIn("secret.bin", "\n".join(ops))

    def test_upper_whiteout_needs_no_manifest_op(self):
        (self.lower / "opt/app/gone").mkdir(parents=True)
        put(self.lower / "opt/app/gone/old.bin", b"old")
        (self.upper / "opt/app").mkdir(parents=True)
        if not make_whiteout(self.upper / "opt/app/gone"):
            self.skipTest("mknod not permitted on this host")
        # the delta's own whiteout marker deletes the path at install time;
        # the manifest must not add a redundant op for it.
        ops = self.manifest_ops()
        self.assertEqual(ops, [])


class TestLowerSymlinks(DupCheckBase):
    """effective_lower must never follow intermediate symlinks in a lower."""

    def test_absolute_intermediate_symlink_not_followed(self):
        # lower/opt is an ABSOLUTE symlink onto a build-host dir holding a
        # byte-identical file. Following it would flag a false duplicate (and
        # read host content); the upper file is genuinely new content.
        host = self.base / "host"
        put(host / "payload.bin", b"same-content")
        os.symlink(str(host), self.lower / "opt")
        put(self.upper / "opt/payload.bin", b"same-content")
        res = self.check()
        self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
        self.assertIn("duplicates: 0 file(s)", res.stdout)
        self.assertIn("new (no lower path): 1", res.stdout)

    def test_relative_intermediate_symlink_not_followed(self):
        put(self.lower / "realdir/payload.bin", b"same-content")
        os.symlink("realdir", self.lower / "opt")
        put(self.upper / "opt/payload.bin", b"same-content")
        res = self.check()
        self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
        self.assertIn("duplicates: 0 file(s)", res.stdout)
        self.assertIn("new (no lower path): 1", res.stdout)

    def test_symlinked_nearer_lower_hides_farther(self):
        near = self.base / "near"
        far = self.base / "far"
        near.mkdir()
        far.mkdir()
        os.symlink("elsewhere", near / "opt")
        put(far / "opt/payload.bin", b"same-content")
        put(self.upper / "opt/payload.bin", b"same-content")
        res = run_dup(
            "--upper", str(self.upper), "--lower", str(near), "--lower", str(far)
        )
        self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
        # a nearer non-directory ends the merge: the farther copy is hidden,
        # so the upper file is new, not a duplicate
        self.assertIn("duplicates: 0 file(s)", res.stdout)

    def test_intermediate_whiteout_hides_farther_lower(self):
        near = self.base / "near"
        far = self.base / "far"
        near.mkdir()
        far.mkdir()
        if not make_whiteout(near / "opt"):
            self.skipTest("mknod not permitted on this host")
        put(far / "opt/payload.bin", b"same-content")
        put(self.upper / "opt/payload.bin", b"same-content")
        res = run_dup(
            "--upper", str(self.upper), "--lower", str(near), "--lower", str(far)
        )
        self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
        # the nearer whiteout deletes opt, so the farther copy is invisible:
        # the upper file is new content, not a duplicate.
        self.assertIn("duplicates: 0 file(s)", res.stdout)
        self.assertIn("new (no lower path): 1", res.stdout)


class TestXattrMetadata(DupCheckBase):
    def test_xattr_difference_is_override(self):
        put(self.lower / "a.bin", b"same")
        put(self.upper / "a.bin", b"same")
        if not set_xattr(self.upper / "a.bin", "user.ncz-cap", b"v1"):
            self.skipTest("xattrs not supported on this filesystem")
        res = self.check()
        self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
        self.assertIn("duplicates: 0 file(s)", res.stdout)
        self.assertIn("overrides (changed content/metadata): 1", res.stdout)

    def test_identical_xattrs_still_duplicate(self):
        put(self.lower / "a.bin", b"same")
        put(self.upper / "a.bin", b"same")
        if not set_xattr(self.upper / "a.bin", "user.ncz-cap", b"v1"):
            self.skipTest("xattrs not supported on this filesystem")
        if not set_xattr(self.lower / "a.bin", "user.ncz-cap", b"v1"):
            self.skipTest("xattrs not supported on this filesystem")
        res = self.check()
        self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
        self.assertIn("duplicates: 1 file(s)", res.stdout)

    def test_lower_only_xattr_is_override(self):
        put(self.lower / "a.bin", b"same")
        put(self.upper / "a.bin", b"same")
        if not set_xattr(self.lower / "a.bin", "user.ncz-cap", b"v1"):
            self.skipTest("xattrs not supported on this filesystem")
        res = self.check()
        self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
        self.assertIn("duplicates: 0 file(s)", res.stdout)


class TestInspectionFailures(DupCheckBase):
    @unittest.skipIf(os.geteuid() == 0, "root reads mode-0 directories")
    def test_unreadable_nearer_lower_stops_the_run(self):
        near = self.base / "near"
        put(near / "opt/locked/keep", b"x")
        put(self.lower / "opt/locked/payload.bin", b"same")
        put(self.upper / "opt/locked/payload.bin", b"same")
        (near / "opt/locked").chmod(0)
        self.addCleanup((near / "opt/locked").chmod, 0o755)
        res = run_dup(
            "--upper", str(self.upper), "--lower", str(near), "--lower", str(self.lower)
        )
        self.assertEqual(res.returncode, 2, res.stdout + res.stderr)
        self.assertIn("cannot inspect", res.stderr)

    def test_unreadable_xattrs_never_compare_equal(self):
        import importlib.util

        spec = importlib.util.spec_from_file_location("dupcheck", SCRIPT)
        mod = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(mod)
        put(self.lower / "a.bin", b"same")
        put(self.upper / "a.bin", b"same")
        err = OSError(13, "Permission denied")
        with mock.patch.object(mod.os, "listxattr", side_effect=err):
            a = mod.xattr_id(str(self.lower / "a.bin"))
            b = mod.xattr_id(str(self.upper / "a.bin"))
        self.assertNotEqual(a, b)
        unsupported = OSError(mod.errno.EOPNOTSUPP, "Operation not supported")
        with mock.patch.object(mod.os, "listxattr", side_effect=unsupported):
            self.assertEqual(mod.xattr_id(str(self.lower / "a.bin")), ())


class TestManifestOperations(DupCheckBase):
    def test_absent_is_whiteout_and_kind_change_is_opaque(self):
        put(self.lower / "opt/app/gone.bin", b"old")
        put(self.lower / "opt/app/flip", b"was-a-file")
        put(self.upper / "opt/app/flip/new.bin", b"now-a-dir")
        manifest = self.base / "m"
        res = self.check(
            "--prune", "--manifest-out", str(manifest), "--opaque-scope", "opt/app"
        )
        self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
        ops = sorted(ln for ln in manifest.read_text().splitlines()[1:] if ln)
        # whiteout: removed before AND after extraction; opaque: before only,
        # so the replacement the delta supplies survives
        self.assertEqual(ops, ["opaque\topt/app/flip", "whiteout\topt/app/gone.bin"])


class TestValidateRel(DupCheckBase):
    def test_trailing_slash_protect_rejected(self):
        res = self.check("--protect", "opt/app/")
        self.assertEqual(res.returncode, 2)
        self.assertIn("unsafe manifest path", res.stderr)

    def test_trailing_slash_opaque_scope_rejected(self):
        res = self.check(
            "--prune",
            "--manifest-out",
            str(self.base / "m"),
            "--opaque-scope",
            "opt/app/",
        )
        self.assertEqual(res.returncode, 2)
        self.assertIn("unsafe manifest path", res.stderr)

    def test_double_slash_protect_rejected(self):
        res = self.check("--protect", "opt//app")
        self.assertEqual(res.returncode, 2)
        self.assertIn("unsafe manifest path", res.stderr)

    def test_dot_components_rejected(self):
        for rel in ("./etc", "etc/.", "etc/./x"):
            res = self.check("--prune", "--protect", rel)
            self.assertEqual(res.returncode, 2, rel)
            self.assertIn("unsafe manifest path", res.stderr, rel)


class TestXattrFiltering(unittest.TestCase):
    """xattr_id compares payload xattrs but ignores never-shipped classes."""

    def load_module(self):
        spec = importlib.util.spec_from_file_location("cld_under_test", SCRIPT)
        mod = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(mod)
        return mod

    def test_ignored_prefixes_dropped_payload_kept(self):
        mod = self.load_module()
        attrs = {
            "security.selinux": b"host-label",
            "trusted.overlay.opaque": b"y",
            "user.overlay.metacopy": b"y",
            "security.capability": b"cap",
            "user.ncz": b"v",
        }
        with (
            mock.patch.object(mod.os, "listxattr", return_value=list(attrs)),
            mock.patch.object(
                mod.os,
                "getxattr",
                side_effect=lambda p, n, follow_symlinks=True: attrs[n],
            ),
        ):
            got = mod.xattr_id("/fake")
        self.assertEqual([n for n, _ in got], ["security.capability", "user.ncz"])


if __name__ == "__main__":
    unittest.main()
