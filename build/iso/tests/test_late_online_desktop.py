"""late.sh must not demand a server asset bundle from a desktop online medium.

A real KVM install of the online desktop image (2026-11-22) got through the base
system, kernel and extra packages and then died in late.sh with "the online
payload ... has no assets/": the online block was written for the Magnetar
server, whose fetched payload carries an asset bundle. A desktop online medium
fetches only its squashfs layers and keeps assets/ on the medium. This test pins
the contract on the script text: the desktop case is recognised from the
medium's own MEDIUM_VARIANT marker, the server keeps its hard failure, and a
desktop medium that carries a fetch manifest is not stamped as a server.

Run: python3 -m pytest build/iso/tests/test_late_online_desktop.py -q
"""

from __future__ import annotations

import re
import unittest
from pathlib import Path

LATE = Path(__file__).resolve().parents[3] / "preseed" / "late.sh"


class LateOnlineDesktopTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.text = LATE.read_text()

    def test_desktop_online_is_decided_from_the_medium_marker(self) -> None:
        self.assertIn('_ncz_medium_variant="$(tr -d', self.text)
        self.assertRegex(
            self.text,
            r'\[ "\$_ncz_medium_variant" = desktop \] && \[ -n "\$SRC" \] && '
            r'\[ -f "\$SRC/ncz-fetch-payload\.manifest" \] && _ncz_online_desktop=1',
        )

    def test_variant_is_read_before_the_online_block_uses_it(self) -> None:
        read = self.text.index("_ncz_online_desktop=0")
        use = self.text.index('elif [ "$_ncz_online_desktop" = 1 ]')
        block = self.text.index("NCZ_ONLINE=/target/ncz-online/ncz-payload")
        self.assertLess(read, block)
        self.assertLess(block, use)

    def test_assets_requirement_is_skipped_only_for_desktop(self) -> None:
        m = re.search(
            r'elif \[ "\$_ncz_online_desktop" = 1 \]; then\n(?P<body>.*?)\n    else\n'
            r'(?P<other>.*?)\n    fi\n',
            self.text,
            re.S,
        )
        self.assertIsNotNone(m, "desktop branch not found in the online block")
        self.assertIn("nothing to overlay", m.group("body"))
        self.assertNotIn("exit 1", m.group("body"))
        # the server keeps the hard failure
        self.assertIn("has no assets/", m.group("other"))
        self.assertIn("exit 1", m.group("other"))

    def test_server_still_requires_base_and_assets(self) -> None:
        self.assertIn("online payload staging root has no base.squashfs", self.text)
        self.assertIn("online payload did not deliver $need", self.text)

    def test_desktop_manifest_medium_is_not_stamped_server(self) -> None:
        self.assertIn(
            '[ -f "$SRC/ncz-fetch-payload.manifest" ] && [ "$_ncz_online_desktop" != 1 ] && _ncz_srv_medium=1',
            self.text,
        )
        # the self-contained server marker still works
        self.assertIn('= server ] && _ncz_srv_medium=1', self.text)


if __name__ == "__main__":
    unittest.main()
