"""The KVM gate must refuse a payload that is not live at its base URL."""

import functools
import http.server
import importlib.util
import tempfile
import threading
import unittest
from pathlib import Path

SCRIPT = Path(__file__).resolve().parents[2] / "check-payload-published.py"
SPEC = importlib.util.spec_from_file_location("check_payload_published", SCRIPT)
C = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(C)


class QuietHandler(http.server.SimpleHTTPRequestHandler):
    def log_message(self, *args):
        pass


class PublishedTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        root = Path(self.tmp.name)
        self.local = root / "local"
        self.remote = root / "remote"
        self.local.mkdir()
        self.remote.mkdir()
        for name, data in (
            ("base.squashfs", b"b" * 4096),
            ("base.squashfs.sha256", b"abc  base.squashfs\n"),
            ("ncz-pool-amd64.tar.gz", b"p" * 100),
        ):
            (self.local / name).write_bytes(data)
            (self.remote / name).write_bytes(data)
        handler = functools.partial(QuietHandler, directory=str(self.remote))
        self.server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), handler)
        threading.Thread(target=self.server.serve_forever, daemon=True).start()
        self.url = f"http://127.0.0.1:{self.server.server_address[1]}"

    def tearDown(self):
        self.server.shutdown()
        self.server.server_close()
        self.tmp.cleanup()

    def test_live_payload_passes(self):
        self.assertEqual(C.check(self.local, self.url), [])

    def test_missing_object_fails(self):
        (self.remote / "ncz-pool-amd64.tar.gz").unlink()
        problems = C.check(self.local, self.url)
        self.assertEqual(len(problems), 1)
        self.assertIn("ncz-pool-amd64.tar.gz: HTTP 404", problems[0])

    def test_wrong_size_fails(self):
        (self.remote / "base.squashfs").write_bytes(b"short")
        problems = C.check(self.local, self.url)
        self.assertTrue(
            any("base.squashfs: size 5 published, 4096 staged" in p for p in problems)
        )

    def test_sidecar_content_mismatch_fails(self):
        (self.remote / "base.squashfs.sha256").write_bytes(b"xyz  base.squashfs\n")
        problems = C.check(self.local, self.url)
        self.assertTrue(any("sidecar differs" in p for p in problems))

    def test_nothing_published_fails_every_file(self):
        for path in self.remote.iterdir():
            path.unlink()
        self.assertEqual(len(C.check(self.local, self.url)), 3)

    def test_unreachable_host_fails_not_passes(self):
        self.server.shutdown()
        self.server.server_close()
        problems = C.check(self.local, self.url, timeout=2)
        self.assertEqual(len(problems), 3)
        self.assertTrue(all("unreachable" in p for p in problems))
        # tearDown shuts down again: make that a no-op
        self.server.shutdown = lambda: None
        self.server.server_close = lambda: None

    def test_cli_exit_codes(self):
        self.assertEqual(
            C.main(["--payload-dir", str(self.local), "--base-url", self.url]), 0
        )
        (self.remote / "base.squashfs").unlink()
        self.assertEqual(
            C.main(["--payload-dir", str(self.local), "--base-url", self.url]), 1
        )
        self.assertEqual(
            C.main(["--payload-dir", str(self.local), "--base-url", "ftp://x"]), 2
        )


if __name__ == "__main__":
    unittest.main()
