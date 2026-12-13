"""tools/slowproxy.py serves one file and injects the faults it claims to."""

import hashlib
import http.client
import importlib.util
import json
import os
import signal
import subprocess
import sys
import unittest
from pathlib import Path
from tempfile import TemporaryDirectory
from unittest import mock

SCRIPT = Path(__file__).resolve().parents[1] / "slowproxy.py"
SPEC = importlib.util.spec_from_file_location("slowproxy", SCRIPT)
MODULE = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(MODULE)

SIZE = 3 * 65536 + 123


class Proxy:
    """One slowproxy process serving a deterministic file."""

    def __init__(self, tmp, *args):
        self.data = (
            b"".join(hashlib.sha256(bytes([i])).digest() for i in range(256)) * 25
        )
        self.data = self.data[:SIZE]
        path = Path(tmp) / "served.bin"
        path.write_bytes(self.data)
        self.proc = subprocess.Popen(
            [
                sys.executable,
                "-I",
                str(SCRIPT),
                "--file",
                str(path),
                "--port",
                "0",
                *args,
            ],
            stdout=subprocess.PIPE,
            text=True,
        )
        self.port = json.loads(self.proc.stdout.readline())["listening"]

    def get(self, headers=None, method="GET"):
        cx = http.client.HTTPConnection("127.0.0.1", self.port, timeout=10)
        try:
            cx.request(method, "/any/name", headers=headers or {})
            r = cx.getresponse()
            try:
                body = r.read()
            except (http.client.IncompleteRead, ConnectionResetError) as exc:
                body = getattr(exc, "partial", b"")
                return r.status, dict(r.getheaders()), body, False
            return r.status, dict(r.getheaders()), body, True
        finally:
            cx.close()

    def stop(self):
        self.proc.send_signal(signal.SIGTERM)
        out = self.proc.communicate(timeout=10)[0]
        return [json.loads(line) for line in out.splitlines()]


class SlowProxyTest(unittest.TestCase):
    def setUp(self):
        self.tmp = TemporaryDirectory(dir=os.environ.get("TMPDIR"))
        self.addCleanup(self.tmp.cleanup)
        self.proxy = None

    def start(self, *args):
        self.proxy = Proxy(self.tmp.name, *args)
        self.addCleanup(
            lambda: self.proxy.proc.poll() is None and self.proxy.proc.kill()
        )
        return self.proxy

    def test_whole_file_and_ranges(self):
        p = self.start()
        status, headers, body, whole = p.get()
        self.assertEqual((status, body, whole), (200, p.data, True))
        self.assertEqual(headers["Accept-Ranges"], "bytes")
        status, headers, body, _ = p.get({"Range": "bytes=1000-1999"})
        self.assertEqual((status, body), (206, p.data[1000:2000]))
        self.assertEqual(headers["Content-Range"], f"bytes 1000-1999/{SIZE}")
        status, _, body, _ = p.get({"Range": "bytes=70000-"})
        self.assertEqual((status, body), (206, p.data[70000:]))
        status, _, body, _ = p.get({"Range": f"bytes={SIZE}-"})
        self.assertEqual((status, body), (416, b""))
        status, headers, body, _ = p.get(method="HEAD")
        self.assertEqual(
            (status, headers["Content-Length"], body), (200, str(SIZE), b"")
        )
        summary = p.stop()[-1]["summary"]
        self.assertEqual(summary["requests"], 5)

    def test_no_range_serves_the_whole_file(self):
        p = self.start("--no-range")
        status, headers, body, _ = p.get({"Range": "bytes=1000-1999"})
        self.assertEqual(
            (status, body, headers["Accept-Ranges"]), (200, p.data, "none")
        )

    def test_malformed_range_serves_the_whole_file(self):
        p = self.start()
        for spec in ("bytes=500", "bytes=", "bytes=abc"):
            with self.subTest(spec=spec):
                status, headers, body, _ = p.get({"Range": spec})
                self.assertEqual(
                    (status, body), (200, p.data), "served the whole file, no crash"
                )
                self.assertEqual(headers["Content-Length"], str(SIZE))

    def test_resets_cut_the_first_responses_only(self):
        p = self.start("--resets", "1", "--reset-after", "65536")
        _, headers, body, whole = p.get()
        self.assertFalse(whole)
        self.assertEqual(headers["Content-Length"], str(SIZE))
        self.assertLessEqual(len(body), 65536)
        self.assertEqual(body, p.data[: len(body)])
        self.assertEqual(p.get()[2], p.data)
        lines = p.stop()
        self.assertEqual([row["end"] for row in lines if "end" in row], ["RESET", "complete"])
        self.assertEqual(lines[-1]["summary"]["resets_done"], 1)

    def test_corrupt_ranges_damage_ranged_responses_only(self):
        p = self.start("--corrupt-ranges", "1")
        self.assertEqual(p.get()[2], p.data)
        status, _, body, _ = p.get({"Range": "bytes=0-999"})
        self.assertEqual(status, 206)
        self.assertEqual(len(body), 1000)
        self.assertNotEqual(body, p.data[:1000])
        self.assertEqual(p.get({"Range": "bytes=0-999"})[2], p.data[:1000])

    def test_status_answers_with_an_error_page_then_the_file(self):
        p = self.start("--status", "429", "--status-first", "2")
        for _ in range(2):
            status, headers, body, _ = p.get()
            self.assertEqual((status, headers["Content-Type"]), (429, "text/html"))
            self.assertNotIn(body, p.data)
        self.assertEqual(p.get()[:1] + p.get()[2:3], (200, p.data))
        self.assertEqual(p.stop()[-1]["summary"]["status_done"], 2)

    def test_stall_happens_once(self):
        p = self.start("--stall-after", "65536", "--stall-s", "0.6")
        import time

        t0 = time.monotonic()
        self.assertEqual(p.get()[2], p.data)
        first = time.monotonic() - t0
        t0 = time.monotonic()
        self.assertEqual(p.get()[2], p.data)
        self.assertGreaterEqual(first, 0.6)
        self.assertLess(time.monotonic() - t0, 0.5)

    def test_upstream_error_status_is_never_forwarded_as_file_bytes(self):
        class Response:
            status = 429

            def read(self, *_):
                return b"<html>rate limited</html>"

        class Connection:
            def __init__(self, *_, **__):
                pass

            def request(self, *_, **__):
                pass

            def getresponse(self):
                return Response()

            def close(self):
                pass

        args = MODULE.parse_args(
            [
                "--upstream",
                "https://payload.example.org/f",
                "--port",
                "0",
                "--size",
                "1000",
            ]
        )
        with mock.patch.object(MODULE.http.client, "HTTPSConnection", Connection):
            chunks = MODULE.source_chunks(args, 0, 999)
            with self.assertRaises(MODULE.UpstreamRefused) as raised:
                next(chunks)
        self.assertEqual(raised.exception.status, 429)

    def test_upstream_needs_a_size(self):
        with self.assertRaises(SystemExit), mock.patch.object(sys, "stderr"):
            MODULE.parse_args(
                ["--upstream", "https://payload.example.org/f", "--port", "0"]
            )


class ParseRangeTest(unittest.TestCase):
    """A malformed Range header never raises; it falls back to the whole body."""

    def test_closed_range(self):
        self.assertEqual(MODULE.parse_range("1000-1999", SIZE), (1000, 1999))

    def test_open_ended_range(self):
        self.assertEqual(MODULE.parse_range("1000-", SIZE), (1000, SIZE - 1))

    def test_suffix_range(self):
        self.assertEqual(MODULE.parse_range("-500", SIZE), (SIZE - 500, SIZE - 1))

    def test_end_beyond_size_is_clamped(self):
        self.assertEqual(MODULE.parse_range(f"0-{SIZE * 2}", SIZE), (0, SIZE - 1))

    def test_missing_hyphen_is_malformed(self):
        for spec in ("500", "", "abc", "1-2-3"):
            with self.subTest(spec=spec):
                self.assertIsNone(MODULE.parse_range(spec, SIZE))

    def test_non_numeric_bounds_are_malformed(self):
        for spec in ("x-10", "10-x", "x-y"):
            with self.subTest(spec=spec):
                self.assertIsNone(MODULE.parse_range(spec, SIZE))


if __name__ == "__main__":
    unittest.main()
