"""The medium's MEDIUM_VARIANT marker decides server vs desktop; the manifest is only a legacy hint.

A real KVM install of the online desktop image (2026-11-22) installed no desktop: the online
desktop medium carries ncz-fetch-payload.manifest, and three copies of the detection treated
"manifest present" as "server" before looking at the medium's own MEDIUM_VARIANT marker, so the
component dialog was skipped and the record fixed to the server's. This test runs the real
shell function against temporary medium directories.

Run: python3 -m pytest build/iso/tests/test_medium_variant_detection.py -q
"""

from __future__ import annotations

import subprocess
import tempfile
import unittest
from pathlib import Path

REPO = Path(__file__).resolve().parents[3]
BRAND = REPO / "post-install" / "lib" / "ncz-brand.sh"
UI = REPO / "preseed" / "ncz-ui.sh"
SELECTOR = REPO / "preseed" / "component-selector.sh"


def _medium(marker: str | None, manifest: bool) -> tempfile.TemporaryDirectory:
    t = tempfile.TemporaryDirectory()
    d = Path(t.name)
    if marker is not None:
        (d / "MEDIUM_VARIANT").write_text(marker + "\n")
    if manifest:
        (d / "ncz-fetch-payload.manifest").write_text("# manifest\n")
    return t


def _brand(dirpath: str) -> str:
    out = subprocess.run(
        ["sh", "-c", '. "$1"; ncz_brand_medium_variant "$2"', "sh", str(BRAND), dirpath],
        capture_output=True, text=True, check=True,
    )
    return out.stdout.strip()


class MediumVariantDetectionTest(unittest.TestCase):
    def test_online_desktop_medium_is_desktop(self) -> None:
        t = _medium("desktop", True)
        self.addCleanup(t.cleanup)
        self.assertEqual(_brand(t.name), "desktop")

    def test_online_server_medium_with_marker_is_server(self) -> None:
        t = _medium("server", True); self.addCleanup(t.cleanup)
        self.assertEqual(_brand(t.name), "server")

    def test_online_server_medium_without_marker_is_server_legacy(self) -> None:
        t = _medium(None, True); self.addCleanup(t.cleanup)
        self.assertEqual(_brand(t.name), "server")

    def test_self_contained_server_medium_is_server(self) -> None:
        t = _medium("server", False); self.addCleanup(t.cleanup)
        self.assertEqual(_brand(t.name), "server")

    def test_plain_desktop_and_unmarked_media_are_desktop(self) -> None:
        for marker in ("desktop", None):
            t = _medium(marker, False); self.addCleanup(t.cleanup)
            self.assertEqual(_brand(t.name), "desktop")

    def test_unknown_marker_falls_back_to_the_manifest_rule(self) -> None:
        t = _medium("weird", True); self.addCleanup(t.cleanup)
        self.assertEqual(_brand(t.name), "server")
        u = _medium("weird", False); self.addCleanup(u.cleanup)
        self.assertEqual(_brand(u.name), "desktop")

    def test_the_two_fallback_copies_check_the_marker_before_the_manifest(self) -> None:
        for path, manifest_hint in ((UI, 'ncz-fetch-payload.manifest" ] && { echo server'),
                                    (SELECTOR, 'ncz-fetch-payload.manifest" ] && { NCZ_COMP_VARIANT=server')):
            text = path.read_text()
            marker = text.index("desktop) ")
            manifest = text.index(manifest_hint)
            self.assertLess(marker, manifest, f"{path.name}: marker must be tested before the manifest")


if __name__ == "__main__":
    unittest.main()
