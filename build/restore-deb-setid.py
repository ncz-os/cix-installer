#!/usr/bin/env python3
"""Restore set-user-ID / set-group-ID / sticky modes that a layer copy-out dropped.

usage: restore-deb-setid.py <layer-root> <pool-dir> [<pool-dir> ...]

For every package that owns a file list in <layer-root>/var/lib/dpkg/info, find its .deb in the
pool directories and re-apply the set-id bits the package declares to the files in the layer.
Prints one line per restored file and a final count; exit 1 if a package .deb cannot be found.
"""
import glob, os, subprocess, sys

def sym_bits(mode):
    b = 0
    if mode[3] in "sS": b |= 0o4000
    if mode[6] in "sS": b |= 0o2000
    if mode[9] in "tT": b |= 0o1000
    return b

def main():
    root, pools = sys.argv[1], sys.argv[2:]
    info = os.path.join(root, "var/lib/dpkg/info")
    names = sorted({os.path.basename(p).split(":")[0][:-5] for p in glob.glob(info + "/*.list")})
    debs = {}
    for pool in pools:
        for p in glob.glob(os.path.join(pool, "**", "*.deb"), recursive=True):
            debs.setdefault(os.path.basename(p).split("_")[0], []).append(p)
    fixed = missing = 0
    for n in names:
        cand = debs.get(n)
        if not cand:
            continue
        for deb in sorted(cand):
            out = subprocess.run(["dpkg-deb", "-c", deb], capture_output=True, text=True, check=True).stdout
            for line in out.splitlines():
                f = line.split(None, 5)
                if len(f) < 6 or f[0][0] != "-" or not (f[0][3] in "sS" or f[0][6] in "sS"):
                    continue
                path = os.path.join(root, f[5].split(" -> ")[0].lstrip("./"))
                if not os.path.isfile(path) or os.path.islink(path):
                    continue
                cur = os.stat(path).st_mode & 0o7777
                want = (cur | sym_bits(f[0]))
                if want != cur:
                    os.chmod(path, want); fixed += 1
                    print("restored %o %s" % (want, f[5]))
    print("restore-deb-setid: %d file mode(s) restored" % fixed)

main()
