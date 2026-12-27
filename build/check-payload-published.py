#!/usr/bin/env python3
"""Fail unless an online payload is already live at its published base URL.

An online image fetches base.squashfs and the layer archives from a public
base URL at install time. If that payload is not uploaded, the install fails at
the base fetch even though every local gate passed. This check is the
precondition of the KVM gate: every regular file in the staged payload
directory must answer 200 at <base-url>/<name> with a Content-Length equal to
the local size. Every response body must match the staged SHA-256 digest.

usage: check-payload-published.py --payload-dir DIR --base-url URL [--timeout S]
exit 0 = all live, 1 = something missing or wrong, 2 = bad usage.
"""

import argparse
import hashlib
import http.client
import sys
import urllib.error
import urllib.request
from pathlib import Path

# Cloudflare answers 403 to the default Python-urllib agent; send a plain one.
HEADERS = {"User-Agent": "ncz-payload-check/1"}


def head(url: str, timeout: float) -> tuple[int, int | None]:
    request = urllib.request.Request(url, method="HEAD", headers=HEADERS)
    try:
        with urllib.request.urlopen(request, timeout=timeout) as response:
            length = response.headers.get("Content-Length")
            return response.status, int(length) if length is not None else None
    except urllib.error.HTTPError as error:
        return error.code, None
    except (urllib.error.URLError, OSError, ValueError) as error:
        raise RuntimeError(f"{url}: {error}") from error


def check(payload_dir: Path, base_url: str, timeout: float = 60.0) -> list[str]:
    """Return one problem string per file that is not live; empty = published."""
    if not base_url.startswith(("https://", "http://")):
        raise ValueError(f"base URL must be http(s): {base_url!r}")
    base = base_url.rstrip("/")
    files = sorted(
        p for p in payload_dir.iterdir() if p.is_file() and not p.is_symlink()
    )
    if not files:
        raise ValueError(f"no payload files in {payload_dir}")
    problems = []
    for path in files:
        url = f"{base}/{path.name}"
        want = path.stat().st_size
        try:
            status, got = head(url, timeout)
        except RuntimeError as error:
            problems.append(f"{path.name}: unreachable ({error})")
            continue
        if status != 200:
            problems.append(f"{path.name}: HTTP {status} at {url}")
        elif got != want:
            problems.append(f"{path.name}: size {got} published, {want} staged")
        else:
            try:
                request = urllib.request.Request(url, headers=HEADERS)
                with urllib.request.urlopen(request, timeout=timeout) as response, path.open("rb") as staged:
                    if (response.status != 200 or hashlib.file_digest(response, "sha256").digest()
                            != hashlib.file_digest(staged, "sha256").digest()):
                        kind = "sidecar differs" if path.name.endswith(".sha256") else "published bytes differ"
                        problems.append(f"{path.name}: {kind} from staged payload")
            except (OSError, http.client.HTTPException) as error:
                problems.append(f"{path.name}: fetch failed ({error})")
    return problems


def main(argv: list[str]) -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--payload-dir", type=Path, required=True)
    parser.add_argument("--base-url", required=True)
    parser.add_argument("--timeout", type=float, default=60.0)
    args = parser.parse_args(argv)
    try:
        problems = check(args.payload_dir, args.base_url, args.timeout)
    except (ValueError, OSError) as error:
        print(f"check-payload-published: {error}", file=sys.stderr)
        return 2
    if problems:
        print(
            f"check-payload-published: FAIL, payload is not live at {args.base_url}",
            file=sys.stderr,
        )
        for line in problems:
            print(f"  {line}", file=sys.stderr)
        return 1
    count = sum(1 for p in args.payload_dir.iterdir() if p.is_file())
    print(f"check-payload-published: OK, {count} files live at {args.base_url}")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
