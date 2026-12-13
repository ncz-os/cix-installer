#!/usr/bin/env python3
"""Print adoption checksums from the locally available Preview 4 image history."""
import hashlib
import re
import subprocess


def git(*args):
    return subprocess.check_output(["git", *args])


refs = [ref for ref in git("for-each-ref", "--format=%(refname)", "refs/remotes/origin/img").decode().splitlines()
        if re.search(r"/r2[a-h]-202611", ref)]
paths = {
    "post-install/11-fix-cixmini-boot.sh": [
        ("/usr/local/sbin/.ncz-cixmini-update-bootloader", "WRAPEOF"),
        ("/etc/apt/apt.conf.d/91-ncz-fix-cixmini-boot", "HOOKEOF"),
    ],
    "post-install/58-boot-hygiene.sh": [
        ("/etc/initramfs/post-update.d/90-ncz-refind-esp-sync", "ESPSYNC"),
        ("/usr/local/sbin/ncz-sync-initrd-to-esp", "ESPSYNCSH"),
        ("/etc/kernel/postinst.d/zz-ncz-refind-esp-sync", "KPESPSYNC"),
        ("/etc/systemd/system/ncz-esp-initrd-sync.service", "ESPUNIT"),
        ("/etc/systemd/system/ncz-esp-initrd-sync.path", "ESPPATH"),
    ],
    "assets/refind/ncz-refind-refresh.sh": [
        ("/usr/local/sbin/ncz-refind-refresh", None),
        ("/usr/lib/cixmini/ncz-refind-refresh", None),
    ],
    "assets/refind/ncz-refind-refresh-amd64.sh": [
        ("/usr/local/sbin/ncz-refind-refresh-amd64", None),
    ],
    "assets/refind/zz1-ncz-refind-refresh-amd64": [
        ("/etc/kernel/postinst.d/zz1-ncz-refind-refresh-amd64", None),
    ],
    "assets/refind/zz2-ncz-refind-promote-guard": [
        ("/etc/kernel/postinst.d/zz2-ncz-refind-promote-guard", None),
    ],
    "build/build-kernel-debs.sh": [
        ("/usr/lib/cixmini/cixmini-update-bootloader", "HELPER"),
        ("/etc/kernel/postinst.d/zz-cixmini-bootloader", "EOF"),
        ("/etc/kernel/postrm.d/zz-cixmini-bootloader", "EOF"),
    ],
}


def heredoc(data, marker):
    match = re.search(rb"<<'?" + marker.encode() + rb"'?\s*\n(.*?)^" + marker.encode() + rb"$",
                      data, re.M | re.S)
    return match[1] if match else None


rows = {}
for source, targets in paths.items():
    revisions = git("log", "--since=2026-11-01", "--format=%H", *refs, "--", source).decode().splitlines()
    for revision in dict.fromkeys(refs + revisions + ["ceae9800"]):
        try:
            data = subprocess.check_output(["git", "show", f"{revision}:{source}"], stderr=subprocess.DEVNULL)
        except subprocess.CalledProcessError:
            continue
        for path, marker in targets:
            snippet = data
            if marker == "HELPER":
                snippet = heredoc(data.split(b"write_bootloader_helper() {", 1)[-1], "HELPER")
            elif marker == "EOF":
                name = path.split("/etc/", 1)[1]
                snippet = heredoc(data.split(f'/etc/{name}"'.encode(), 1)[-1], marker) if name.encode() in data else None
            elif marker:
                snippet = heredoc(data, marker)
            if not snippet:
                continue
            if marker == "HOOKEOF":
                snippet = snippet.replace(b"$WRAPPER_STABLE", b"/usr/local/sbin/.ncz-cixmini-update-bootloader")
                snippet = snippet.replace(b"$WRAPPER_DST", b"/usr/lib/cixmini/cixmini-update-bootloader")
            checksum = hashlib.sha256(snippet).hexdigest()
            rows.setdefault((path, checksum), git("rev-parse", "--short=12", revision).decode().strip())
            if marker == "WRAPEOF":
                rows.setdefault(("/usr/lib/cixmini/cixmini-update-bootloader", checksum), rows[path, checksum])

print("# path sha256 representative-revision")
for (path, checksum), revision in sorted(rows.items()):
    print(path, checksum, revision)
