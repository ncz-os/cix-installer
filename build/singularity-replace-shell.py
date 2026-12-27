#!/usr/bin/env python3
"""singularity-replace-shell.py SHIPPED.deb NEW-singularity-opt.tgz OUT.tgz [MEMBER ...]

Writes a payload tarball that is the tree of an earlier payload deb with only
bin/singularity-desktop taken from a new build. For a late shell-only fix: the
wlroots wrap in labwc follows a branch, so a full rebuild also moves the
compositor. Use it only when both builds have the same pins and the same
libsingularity bytes. Wrap the result with build-singularity-deb.sh.

MEMBER names the files to take from the new build instead, for a fix that is
not in the shell (opt/singularity/libexec/xdg-desktop-portal-singularity).
"""

import hashlib
import io
import subprocess
import sys
import tarfile

deb, newtgz, out, *members = sys.argv[1:]
members = [m.removeprefix("./") for m in members]
members = members or ["opt/singularity/bin/singularity-desktop"]
new = {}
with tarfile.open(newtgz) as n:
    for m in n:
        name = m.name.removeprefix("./")
        if name in members:
            assert name not in new, ("twice in the new build", name)
            new[name] = (m, n.extractfile(m).read())
assert sorted(new) == sorted(members), ("not in the new build", members, list(new))
p = subprocess.Popen(["dpkg-deb", "--fsys-tarfile", deb], stdout=subprocess.PIPE)
done = []
k = 0
with (
    tarfile.open(fileobj=p.stdout, mode="r|") as s,
    tarfile.open(out, "w:gz", format=tarfile.GNU_FORMAT) as o,
):
    for x in s:
        nme = x.name.removeprefix("./")
        if not (nme == "opt" or nme.startswith("opt/singularity")):
            print("skip", x.name)
            continue
        x.name = nme
        if x.islnk() and x.linkname.startswith("./"):
            x.linkname = x.linkname[2:]
        k += 1
        if nme in new:
            nm, data = new[nme]
            assert x.isreg() and x.mode == nm.mode, (oct(x.mode), oct(nm.mode))
            x.size = len(data)
            x.mtime = nm.mtime
            o.addfile(x, io.BytesIO(data))
            done.append(nme)
        else:
            o.addfile(x, s.extractfile(x) if x.isreg() else None)
assert sorted(done) == sorted(members) and p.wait() == 0
for nme in members:
    print(nme, "sha256", hashlib.sha256(new[nme][1]).hexdigest())
print("members", k)
