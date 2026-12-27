#!/usr/bin/env python3
"""Tests for tools/ncz-hw-check.sh: release pins, boot menu parsing, read-only rules."""

import os
import re
import subprocess
import tempfile
import unittest
from pathlib import Path

REPO = Path(__file__).resolve().parents[2]
SCRIPT = REPO / "tools/ncz-hw-check.sh"
NEW, OLD = "7.4.0-t2-ncz", "7.3.10-t2-ncz"
HASHES = "a" * 64 + "-" + "b" * 64


def stanza(title, kver, extra=""):
    base = f"/ncz/{kver}-{HASHES}"
    return (
        f'menuentry "{title}" {{\n    loader {base}/vmlinuz\n    initrd {base}/initrd\n'
        f'    options "root=PARTUUID=x"\n{extra}}}\n'
    )


GOOD = [
    (f"NCZ-OS {NEW} (Default) [A]", NEW),
    (f"NCZ-OS {OLD} (Stable)", OLD),
    ("Previous kernel", NEW),
    ("NCZ-OS Console", NEW),
    ("NCZ-OS Rescue", OLD),
    ("NCZ-OS Rescue Partition", OLD),
]


class HwCheck(unittest.TestCase):
    def run_check(
        self,
        rows=GOOD,
        default=GOOD[0][0],
        payload=(NEW, OLD),
        extra="",
        variant="desktop",
    ):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp, "root")
            stubs = Path(tmp, "bin")
            stubs.mkdir()
            uname = stubs / "uname"
            uname.write_text(
                f'#!/bin/sh\ncase "$1" in -m) echo x86_64;; -r) echo {NEW};; *) echo box;; esac\n'
            )
            uname.chmod(0o755)
            boot = root / "boot/efi/EFI/BOOT"
            (boot / "ncz/a").mkdir(parents=True)
            (boot / "ncz/b").mkdir()
            (boot / "refind.conf").write_text(
                "include ncz/a/menu.conf\ninclude ncz/b/menu.conf\n"
            )
            (boot / "ncz/b/menu.conf").write_text("# vacant\n")
            menu = "timeout 10\n" + (
                f'default_selection "{default}"\n' if default else ""
            )
            menu += "".join(stanza(t, k, extra) for t, k in rows)
            (boot / "ncz/a/menu.conf").write_text(menu)
            for kver in payload:
                d = root / f"boot/efi/ncz/{kver}-{HASHES}"
                d.mkdir(parents=True)
                (d / "vmlinuz").write_text("x")
                (d / "initrd").write_text("x")
            meta = root / "usr/local/lib/cix-installer"
            meta.mkdir(parents=True)
            (meta / "RESCUE_READY").write_text(f"PARTUUID=ABCD\nKVER={OLD}\n")
            (meta / "BUILD_VARIANT").write_text(variant + "\n")
            report = Path(tmp, "report.txt")
            env = dict(
                os.environ, NCZ_HWC_ROOT=str(root), PATH=f"{stubs}:{os.environ['PATH']}"
            )
            done = subprocess.run(  # exit 1 only means a FAIL line
                ["bash", str(SCRIPT), "--report", str(report)],
                env=env,
                capture_output=True,
                text=True,
                timeout=120,
                check=False,
            )
            self.assertEqual(done.stdout, report.read_text())
            return done.stdout

    def line(self, text, needle):
        for row in text.splitlines():
            if needle in row and re.match(r"  (PASS|FAIL|CHECK-BY-HAND) ", row):
                return row.split()[0]
        self.fail(f"no result line with {needle!r} in:\n{text}")

    def test_good_menu(self):
        out = self.run_check()
        for needle in (
            "default entry",
            f"{OLD} entry:",
            "rescue entry:",
            "rescue partition entry",
        ):
            self.assertEqual(self.line(out, needle), "PASS")

    def test_wrong_default(self):
        out = self.run_check(default=f"NCZ-OS {OLD} (Stable)")
        self.assertEqual(self.line(out, "default entry"), "FAIL")

    def test_no_default(self):
        self.assertEqual(
            self.line(self.run_check(default=""), "names no default"), "FAIL"
        )

    def test_missing_stable_entry(self):
        out = self.run_check(rows=[r for r in GOOD if "Stable" not in r[0]])
        self.assertEqual(self.line(out, f"{OLD} entry is missing"), "FAIL")

    def test_missing_rescue_entry(self):
        out = self.run_check(rows=[r for r in GOOD if r[0] != "NCZ-OS Rescue"])
        self.assertEqual(self.line(out, "rescue entry is missing"), "FAIL")

    def test_rescue_on_default_kernel(self):
        rows = [(t, NEW if t == "NCZ-OS Rescue" else k) for t, k in GOOD]
        self.assertEqual(
            self.line(self.run_check(rows=rows), "rescue entry 'NCZ-OS Rescue'"), "FAIL"
        )

    def test_disabled_entries_do_not_count(self):
        out = self.run_check(extra="    disabled\n")
        self.assertEqual(self.line(out, "default entry is missing"), "FAIL")

    def test_missing_payload(self):
        out = self.run_check(payload=(NEW,))
        self.assertEqual(self.line(out, "default entry"), "PASS")
        self.assertEqual(self.line(out, "rescue entry 'NCZ-OS Rescue'"), "FAIL")

    def test_pins_match_the_release(self):
        text = SCRIPT.read_text()
        lines = dict(
            row.split("=", 1)
            for row in (REPO / "assets/kernel/KERNEL-LINES").read_text().splitlines()
            if "=" in row and not row.startswith("#")
        )
        for arch, suffix in (("amd64", "-t2-ncz"), ("arm64", "-sky1-ncz")):
            for line, env, var in (
                ("next", "DEFAULT", "K_DEF"),
                ("stable", "STABLE", "K_OLD"),
            ):
                version = lines[f"KVER_{line}_{arch}"].removesuffix(suffix)
                self.assertIn(f"NCZ_EXPECT_{env}:-{version}}}$SUFFIX", text)
                self.assertIn(
                    f'pkg_min "linux-image-${var}" {lines[f"PKG_{line}_{arch}"]}\n',
                    text,
                )
        for row in (REPO / "manifests/components.tsv").read_text().splitlines():
            cols = row.split("\t")
            if (
                cols[0] in ("ncz-screensavers", "ncz-screensavers-plugin")
                and cols[1] == "staged-deb"
            ):
                self.assertRegex(text, rf"pkg_min {cols[0]} {re.escape(cols[6])}\n")

    def test_desktop_pins_match_the_payload(self):
        text = SCRIPT.read_text()
        rows = (REPO / "manifests/singularity-payload.tsv").read_text().splitlines()
        found = [
            re.fullmatch(
                r"ncz-singularity-desktop_(.+)_(amd64|arm64)\.deb", row.split("\t")[2]
            )
            for row in rows
            if row.count("\t") >= 2
        ]
        pins = {m[2]: m[1] for m in found if m}
        self.assertEqual(set(pins), {"amd64", "arm64"})
        for version in pins.values():
            self.assertIn(f"pkg_min ncz-singularity-desktop {version}", text)

    def test_server_defaults_to_the_stable_kernel(self):
        rows = [
            (f"NCZ-OS {OLD} Console (Magnetar Server) [A]", OLD),
            (f"NCZ-OS {NEW} (Edge) (Magnetar Server)", NEW),
            ("NCZ-OS Rescue (Magnetar Server)", OLD),
            ("NCZ-OS Rescue Partition (Magnetar Server)", OLD),
        ]
        out = self.run_check(rows=rows, default=rows[0][0], variant="server")
        self.assertEqual(self.line(out, "default entry"), "PASS")
        self.assertEqual(self.line(out, f"{NEW} entry:"), "PASS")
        self.assertEqual(self.line(out, "rescue entry:"), "PASS")

    def test_never_changes_the_machine(self):
        code = "\n".join(
            row
            for row in SCRIPT.read_text().splitlines()
            if not row.lstrip().startswith("#")
        )
        self.assertNotIn("debugfs", code)
        self.assertNotIn("/sys/kernel/debug", code)
        self.assertNotRegex(
            code, r"\b(lspci|modprobe|rmmod|glxinfo|eglinfo|vulkaninfo)\b"
        )
        self.assertNotRegex(
            code, r"systemctl (--user )?(start|stop|restart|enable|disable|mask)\b"
        )
        for command in re.findall(r"\bsudo (?!was\b)(?:-n )?([\w-]+)", code):
            self.assertIn(command, ("cat", "stat", "timeout", "-v", "to"))


if __name__ == "__main__":
    unittest.main()
