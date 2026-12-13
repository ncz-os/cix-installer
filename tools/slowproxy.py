#!/usr/bin/env python3
"""Fault-injecting HTTP server for download-client tests (stdlib only, no root).

Serves ONE file on http://127.0.0.1:PORT/<any path>, from either

  --file PATH      a local file (offline tests), or
  --upstream URL   the first --size bytes of an https URL (link measurements),

and injects the faults a slow or unreliable link produces:

  --rate MBIT        total bandwidth shared by all connections
  --conn-rate MBIT   per-connection cap (latency-bound TCP on long paths)
  --latency MS       delay before every response (RTT)
  --resets N         abruptly close the first N responses after
                     --reset-after bytes each
  --stall-after B --stall-s S
                     one stall of S seconds after B bytes (once per run)
  --no-range         ignore Range requests (200 with the full body)
  --corrupt-ranges N flip the bytes of the first N ranged (206) responses
  --status CODE --status-first N
                     answer the first N requests with HTTP CODE (429, 503)
                     and a small HTML error body instead of file data

With --upstream, an upstream answer other than 200/206 is never forwarded as
file bytes: the client connection is closed and the request is logged as
UPSTREAM-<status>.

Prints one JSON line per request and a summary line on SIGTERM/SIGINT.
"""

import argparse
import http.client
import json
import os
import signal
import socket
import sys
import threading
import time
import urllib.parse
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

CHUNK = 65536
ERROR_BODY = b"<html><body><h1>error page, not file data</h1></body></html>\n"


def parse_args(argv=None):
    p = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    src = p.add_mutually_exclusive_group(required=True)
    src.add_argument("--file")
    src.add_argument("--upstream")
    p.add_argument("--port", type=int, required=True)
    p.add_argument(
        "--size",
        type=int,
        default=0,
        help="bytes served (required with --upstream; default: the whole --file)",
    )
    p.add_argument("--rate", type=float, default=0)
    p.add_argument("--conn-rate", type=float, default=0)
    p.add_argument("--latency", type=float, default=0)
    p.add_argument("--resets", type=int, default=0)
    p.add_argument("--reset-after", type=int, default=8 * 1024 * 1024)
    p.add_argument("--stall-after", type=int, default=0)
    p.add_argument("--stall-s", type=float, default=0)
    p.add_argument("--no-range", action="store_true")
    p.add_argument("--corrupt-ranges", type=int, default=0)
    p.add_argument("--status", type=int, default=0)
    p.add_argument("--status-first", type=int, default=0)
    a = p.parse_args(argv)
    if a.file:
        full = os.path.getsize(a.file)
        a.size = min(a.size, full) if a.size else full
    elif a.size <= 0:
        p.error("--upstream needs --size")
    return a


class State:
    def __init__(self, args):
        self.a = args
        self.lock = threading.Lock()
        self.sent = 0
        self.requests = 0
        self.resets_done = 0
        self.corrupt_done = 0
        self.status_done = 0
        self.stalled = False
        self.tokens = 0.0
        self.stamp = time.monotonic()

    def global_wait(self, n):
        """Shared token bucket for --rate."""
        if not self.a.rate:
            return
        bps = self.a.rate * 1e6 / 8
        while True:
            with self.lock:
                now = time.monotonic()
                self.tokens = min(
                    max(bps * 0.25, 70000), self.tokens + (now - self.stamp) * bps
                )
                self.stamp = now
                if self.tokens >= n:
                    self.tokens -= n
                    return
                need = (n - self.tokens) / bps
            time.sleep(min(need, 0.05))

    def summary(self):
        return {
            "sent": self.sent,
            "requests": self.requests,
            "resets_done": self.resets_done,
            "corrupt_done": self.corrupt_done,
            "status_done": self.status_done,
        }


class UpstreamRefused(Exception):
    def __init__(self, status):
        super().__init__(status)
        self.status = status


def parse_range(spec, size):
    """Return (lo, hi) for a single `bytes=a-b` / `bytes=a-` / `bytes=-n`.

    `spec` is the text after `bytes=`. Returns None when the range is
    malformed or unsatisfiable, so the caller can fall back to a 200 with the
    whole body instead of raising on a header a client should not send.
    """
    if "-" not in spec:
        return None
    s, e = spec.split("-", 1)
    try:
        if s and e:
            lo, hi = int(s), int(e)
        elif s:
            lo, hi = int(s), size - 1
        elif e:
            lo, hi = size - int(e), size - 1
        else:
            return None
    except ValueError:
        return None
    hi = min(hi, size - 1)
    return lo, hi


def source_chunks(a, lo, hi):
    """Yield the bytes lo..hi of the served file."""
    n = hi - lo + 1
    if a.file:
        with open(a.file, "rb") as f:
            f.seek(lo)
            while n > 0:
                chunk = f.read(min(CHUNK, n))
                if not chunk:
                    return
                n -= len(chunk)
                yield chunk
        return
    u = urllib.parse.urlsplit(a.upstream)
    cx = http.client.HTTPSConnection(u.netloc, timeout=60)
    try:
        cx.request("GET", u.path, headers={"Range": f"bytes={lo}-{hi}"})
        r = cx.getresponse()
        if r.status not in (200, 206):
            # rate limit / error page: never forward its body as file bytes
            raise UpstreamRefused(r.status)
        while n > 0:
            chunk = r.read(min(CHUNK, n))
            if not chunk:
                return
            n -= len(chunk)
            yield chunk
    finally:
        cx.close()


def make_handler(st):
    a = st.a

    class Handler(BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.1"

        def log_message(self, *_):
            pass

        def do_HEAD(self):
            self.do_GET(head=True)

        def _drop(self, hard=False):
            if hard:
                self.connection.setsockopt(
                    socket.SOL_SOCKET,
                    socket.SO_LINGER,
                    b"\x01\x00\x00\x00\x00\x00\x00\x00",
                )
            try:
                self.connection.shutdown(socket.SHUT_RDWR)
            except OSError:
                pass
            self.connection.close()
            self.close_connection = True

        def do_GET(self, head=False):
            time.sleep(a.latency / 1000.0)
            with st.lock:
                st.requests += 1
                refuse = (not head) and a.status and st.status_done < a.status_first
                if refuse:
                    st.status_done += 1
            if refuse:
                self.send_response(a.status)
                self.send_header("Content-Type", "text/html")
                self.send_header("Content-Length", str(len(ERROR_BODY)))
                self.end_headers()
                self.wfile.write(ERROR_BODY)
                print(
                    json.dumps({"req": None, "wrote": 0, "end": f"STATUS-{a.status}"}),
                    flush=True,
                )
                return
            rng = self.headers.get("Range")
            lo, hi, partial = 0, a.size - 1, False
            if rng and not a.no_range and rng.startswith("bytes="):
                span = parse_range(rng[6:], a.size)
                if span is None:
                    # A Range we cannot parse is answered with the whole body,
                    # as RFC 7233 allows a server to ignore it. Never crash the
                    # handler over a malformed header.
                    lo, hi, partial = 0, a.size - 1, False
                else:
                    lo, hi = span
                    partial = True
            if partial and lo > hi:
                self.send_response(416)
                self.send_header("Content-Range", f"bytes */{a.size}")
                self.send_header("Content-Length", "0")
                self.end_headers()
                print(
                    json.dumps({"req": [lo, hi, True], "wrote": 0, "end": "416"}),
                    flush=True,
                )
                return
            n = hi - lo + 1
            self.send_response(206 if partial else 200)
            self.send_header("Content-Length", str(n))
            self.send_header("Accept-Ranges", "none" if a.no_range else "bytes")
            self.send_header("Content-Type", "application/octet-stream")
            if partial:
                self.send_header("Content-Range", f"bytes {lo}-{hi}/{a.size}")
            self.end_headers()
            if head:
                return
            with st.lock:
                do_reset = st.resets_done < a.resets
                if do_reset:
                    st.resets_done += 1
                do_corrupt = partial and st.corrupt_done < a.corrupt_ranges
                if do_corrupt:
                    st.corrupt_done += 1
            sent = 0
            end = "complete"
            t0 = time.monotonic()
            try:
                for chunk in source_chunks(a, lo, hi):
                    if do_corrupt:
                        chunk = bytes(b ^ 0x5A for b in chunk)
                    if do_reset and sent + len(chunk) > a.reset_after:
                        chunk = chunk[: max(0, a.reset_after - sent)]
                        self.wfile.write(chunk)
                        self.wfile.flush()
                        sent += len(chunk)
                        with st.lock:
                            st.sent += len(chunk)
                        end = "RESET"
                        self._drop(hard=True)
                        return
                    if a.stall_s and a.stall_after and (lo + sent) >= a.stall_after:
                        with st.lock:
                            go = not st.stalled
                            st.stalled = True
                        if go:
                            time.sleep(a.stall_s)
                    st.global_wait(len(chunk))
                    if a.conn_rate:
                        due = t0 + (sent + len(chunk)) / (a.conn_rate * 1e6 / 8)
                        delay = due - time.monotonic()
                        if delay > 0:
                            time.sleep(delay)
                    self.wfile.write(chunk)
                    sent += len(chunk)
                    with st.lock:
                        st.sent += len(chunk)
                self.wfile.flush()
                if do_corrupt:
                    end = "CORRUPT"
            except UpstreamRefused as exc:
                end = f"UPSTREAM-{exc.status}"
                self._drop()
            except (BrokenPipeError, ConnectionResetError, TimeoutError):
                end = "CLIENT-GONE"
                self.close_connection = True
            finally:
                print(
                    json.dumps({"req": [lo, hi, partial], "wrote": sent, "end": end}),
                    flush=True,
                )

    return Handler


def main(argv=None):
    a = parse_args(argv)
    st = State(a)
    srv = ThreadingHTTPServer(("127.0.0.1", a.port), make_handler(st))
    srv.daemon_threads = True

    def done(*_):
        print(json.dumps({"summary": st.summary()}), flush=True)
        sys.exit(0)

    signal.signal(signal.SIGTERM, done)
    signal.signal(signal.SIGINT, done)
    print(json.dumps({"listening": srv.server_address[1], "size": a.size}), flush=True)
    srv.serve_forever()


if __name__ == "__main__":
    main()
