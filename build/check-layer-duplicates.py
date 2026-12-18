#!/usr/bin/env python3
"""check-layer-duplicates.py -- duplicate-content gate for layered squashfs.

An overlay delta layer must carry only what it CHANGES.  When an upper layer
re-ships a file whose path AND content already exist in a lower layer, the
squashfs grows for no installed-system benefit (measured 2026-12: the hotfix
layer re-shipped ~340 MB of desktop files byte-identical to desktop.squashfs).

This tool walks an upper staging tree and compares every entry against the
UNION of the lower staging trees, nearest lower first (overlay semantics: the
nearest lower that holds a path supplies its effective content).  An entry is
a DUPLICATE when the effective lower copy has the same kind, the same content
hash (sha256 for regular files, link target for symlinks) AND the same mode /
uid / gid / extended attributes.  The metadata condition keeps the gate
honest about what "unchanged" means: a content-identical file with different
permissions, ownership or xattrs (e.g. security.capability) is a real change
and must keep shipping.

Lower paths are resolved component-by-component WITHOUT following symlinks:
an intermediate symlink in a lower staging tree would otherwise resolve onto
the build host (absolute target) or onto another lower path the upper replaces
with a real directory (relative target), producing false duplicates.

Not duplicates (all fine, never flagged):
  * whiteouts -- char device 0:0 markers, skipped entirely;
  * overrides -- same path, different content or metadata;
  * new files -- path absent from every lower;
  * directories -- compared by their contents, never themselves.

Modes:
  check (default)  report duplicates + total bytes, list the top --top files
                   by size, exit 1 when total bytes exceed --limit-bytes
                   (default 1 MiB), else 0.
  --prune          delete the duplicate files from the upper tree so the layer
                   carries only changed/new files; exit 0 on success.
  --manifest-out FILE --opaque-scope REL   (requires --prune)
                   Replace the "opaque REL" overlay-manifest operation with
                   per-path whiteouts for every lower-union path under REL
                   that the upper payload does not carry (computed BEFORE
                   pruning: pruned duplicates are kept lower files, not
                   stale paths), plus an "opaque" op for each path whose
                   kind flips between a directory and a non-directory (the
                   installer removes those before extraction only, so the new
                   kind the delta supplies survives; whiteout paths are
                   removed again after extraction).
                   The installer rm -rf's each manifest path before extracting
                   the delta (preseed/extract-rootfs.sh), so an opaque wipe plus a
                   pruned delta would DELETE the unchanged files instead of
                   keeping them; the whiteout form removes exactly the stale
                   paths and leaves the identical lower files in place.

Usage:
  build/check-layer-duplicates.py --upper DIR [--lower DIR ...]
      [--limit-bytes N] [--top N] [--prune] [--protect PREFIX ...]
      [--manifest-out FILE --opaque-scope REL]

Exit: 0 pass / pruned, 1 duplicate bytes over limit (check mode), 2 usage or
I/O error.  Lower dirs are optional: with none, nothing can be duplicated.
"""

import argparse
import errno
import hashlib
import os
import stat
import sys

DEFAULT_LIMIT_BYTES = 1048576  # 1 MiB

# Xattr classes the layer archives never carry -- build/build-squashfs-layers.sh
# excludes them at mksquashfs time (NCZ_LAYER_XATTRS_EXCLUDE): overlayfs
# internals (opaque/metacopy/origin/uuid) and the build host's SELinux labels.
# A difference in these is build-host/overlay state, not a payload change, so it
# must not make a content-identical file an "override" and block pruning.
_NO_XATTR_ERRNOS = tuple(
    e for e in (getattr(errno, n, None) for n in ("ENOTSUP", "EOPNOTSUPP")) if e
)
IGNORED_XATTR_PREFIXES = ("trusted.overlay.", "user.overlay.", "security.selinux")


def human(n):
    for unit in ("B", "KiB", "MiB", "GiB", "TiB"):
        if n < 1024 or unit == "TiB":
            return "%.1f %s" % (n, unit) if unit != "B" else "%d B" % n
        n /= 1024.0


def sha256_file(path):
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(1024 * 1024), b""):
            h.update(chunk)
    return h.hexdigest()


def entry_kind(st):
    """Classify an lstat result: whiteout / symlink / file / dir / other."""
    if (
        stat.S_ISCHR(st.st_mode)
        and os.major(st.st_rdev) == 0
        and os.minor(st.st_rdev) == 0
    ):
        return "whiteout"
    if stat.S_ISLNK(st.st_mode):
        return "symlink"
    if stat.S_ISREG(st.st_mode):
        return "file"
    if stat.S_ISDIR(st.st_mode):
        return "dir"
    return "other"


def walk_entries(root):
    """Yield (relpath, lstat) for every NON-directory entry under root.

    Symlinks (including symlinks to directories) are yielded as entries and
    never followed.  Deterministic order.
    """
    stack = [""]
    while stack:
        rel = stack.pop()
        try:
            with os.scandir(os.path.join(root, rel)) as it:
                entries = sorted(it, key=lambda e: e.name)
        except OSError as exc:
            sys.stderr.write(
                "dup-check: cannot read %s: %s\n" % (os.path.join(root, rel), exc)
            )
            raise SystemExit(2)
        for e in entries:
            r = "%s/%s" % (rel, e.name) if rel else e.name
            st = e.stat(follow_symlinks=False)
            if stat.S_ISDIR(st.st_mode):
                stack.append(r)
            else:
                yield r, st


def walk_all_paths(root, scope=""):
    """Map every path (dirs included) under root/scope to its entry kind.

    Paths are relative to root.  Symlinks are never followed -- not even when
    scope itself is one -- so the walk stays inside the staging tree.  The
    scope path itself is not included; callers add it separately.
    """
    paths = {}
    if not lower_real_dir(root, scope):
        return paths
    stack = [scope]
    while stack:
        rel = stack.pop()
        d = os.path.join(root, rel) if rel else root
        try:
            with os.scandir(d) as it:
                entries = list(it)
        except OSError as exc:
            sys.stderr.write("dup-check: cannot read %s: %s\n" % (d, exc))
            raise SystemExit(2)
        for e in entries:
            r = "%s/%s" % (rel, e.name) if rel else e.name
            st = e.stat(follow_symlinks=False)
            kind = entry_kind(st)
            paths[r] = kind
            if kind == "dir":
                stack.append(r)
    return paths


_ABSENT_ERRNOS = (errno.ENOENT, errno.ENOTDIR)


def lstat_or_none(path):
    """lstat(path), or None when the path does not exist.

    Only a missing path (or a missing directory component) counts as absent.
    Any other failure (permission, I/O) stops the run: treating an unreadable
    nearer lower as absent would compare the upper with a farther copy and
    could prune a file the nearer layer overrides.
    """
    try:
        return os.lstat(path)
    except OSError as exc:
        if exc.errno in _ABSENT_ERRNOS:
            return None
        sys.stderr.write("dup-check: cannot inspect %s: %s\n" % (path, exc))
        raise SystemExit(2)


def lower_real_dir(root, rel):
    """True when root/rel is a directory reachable through real directories.

    Every component of rel (and root itself) must lstat as a directory;
    symlinks are never followed, so an absolute intermediate symlink cannot
    escape onto the build host and a relative one cannot alias another path.
    """
    cur = root
    parts = rel.split("/") if rel else []
    for part in [None] + parts:
        if part is not None:
            cur = os.path.join(cur, part)
        st = lstat_or_none(cur)
        if st is None:
            return False
        if not stat.S_ISDIR(st.st_mode):
            return False
    return True


def content_id(path, kind):
    if kind == "file":
        return sha256_file(path)
    if kind == "symlink":
        return os.readlink(path)
    return None


def xattr_id(path):
    """Sorted (name, value) extended attributes of path, without following it.

    mksquashfs preserves xattrs (security.capability, user.*, ...), so a file
    whose content and mode/uid/gid are unchanged but whose xattrs differ is a
    real change, not a duplicate.  A filesystem or entry without xattr support
    contributes an empty tuple.  Any other read failure yields a value unique
    to this path, so the entry never compares equal and is kept.
    """
    try:
        names = os.listxattr(path, follow_symlinks=False)
    except OSError as exc:
        if exc.errno in _NO_XATTR_ERRNOS:
            return ()
        return (("<unreadable>", path),)
    out = []
    for name in sorted(names):
        if name.startswith(IGNORED_XATTR_PREFIXES):
            continue  # never shipped; not a payload change
        try:
            out.append((name, os.getxattr(path, name, follow_symlinks=False)))
        except OSError as exc:
            if exc.errno == getattr(errno, "ENODATA", None):
                continue  # removed between list and get
            return (("<unreadable>", path),)
    return tuple(out)


def meta_id(path, st):
    return (st.st_mode & 0o7777, st.st_uid, st.st_gid, xattr_id(path))


def effective_lower(rel, lowers):
    """(kind, lstat, path) of the nearest lower holding rel, or None.

    Intermediate components of rel must be real directories inside the lower:
    symlinks are never followed (an absolute one resolves onto the build host,
    a relative one onto another lower path the upper may replace with a real
    directory).  A lower whose intermediate component is missing or replaced
    by a non-directory cannot supply rel; a WHITEOUT there hides rel from all
    farther lowers (overlay delete semantics), and so does any other
    non-directory (symlink, file): a nearer non-directory component ends the
    merge, so farther lowers cannot supply rel either.
    """
    parts = rel.split("/")
    for lower in lowers:
        cur = lower
        reachable = True
        for part in parts[:-1]:
            cur = os.path.join(cur, part)
            cst = lstat_or_none(cur)
            if cst is None:
                reachable = False
                break
            if stat.S_ISDIR(cst.st_mode):
                continue
            # whiteout, symlink or file: the nearer non-directory hides this
            # component (and everything below it) from every farther lower
            return None
        if not reachable:
            continue
        p = os.path.join(lower, rel)
        st = lstat_or_none(p)
        if st is None:
            continue
        return entry_kind(st), st, p
    return None


def under_prefix(rel, prefixes):
    return any(rel == p or rel.startswith(p + "/") for p in prefixes)


def find_duplicates(upper, lowers, protected=()):
    """Return (dups, counts).  dups: list of (relpath, size, kind).

    Paths under a protected prefix are never duplicates: the caller uses
    this for opaque directories that exist in a lower, where the installer
    wipes the whole directory before extracting the delta -- dropping an
    identical file there would lose it instead of keeping the lower copy.
    """
    dups = []
    counts = {
        "file": 0,
        "symlink": 0,
        "whiteout": 0,
        "other": 0,
        "override": 0,
        "new": 0,
        "protected": 0,
    }
    for rel, st in walk_entries(upper):
        kind = entry_kind(st)
        if kind == "whiteout":
            counts["whiteout"] += 1
            continue
        if kind not in ("file", "symlink"):
            counts["other"] += 1
            continue
        counts[kind] += 1
        low = effective_lower(rel, lowers)
        if low is None:
            counts["new"] += 1
            continue
        lkind, lst, lpath = low
        if lkind != kind:
            counts["override"] += 1
            continue
        upath = os.path.join(upper, rel)
        if content_id(upath, kind) != content_id(lpath, lkind) or meta_id(
            upath, st
        ) != meta_id(lpath, lst):
            counts["override"] += 1
            continue
        if under_prefix(rel, protected):
            counts["protected"] += 1
            continue
        dups.append((rel, st.st_size, kind))
    return dups, counts


def validate_rel(rel):
    if rel in ("", ".") or rel.startswith("/") or "\t" in rel or "\n" in rel:
        sys.stderr.write("dup-check: unsafe manifest path: %r\n" % rel)
        raise SystemExit(2)
    parts = rel.split("/")
    # Empty and "." components (trailing or doubled slashes, "./etc") never
    # match a walked path, so they would silently disable a protect prefix or
    # an opaque scope; ".." escapes the staging tree.
    if ".." in parts or "." in parts or "" in parts:
        sys.stderr.write("dup-check: unsafe manifest path: %r\n" % rel)
        raise SystemExit(2)


def stale_whiteouts(upper, lowers, scope):
    """Topmost lower-union paths under scope that the upper does not carry.

    Call BEFORE pruning: pruned duplicates are identical lower files that
    stay installed, so they must not become whiteouts.  A directory absent
    from the upper is emitted once (it covers everything below it); paths
    below an already-emitted directory are skipped.

    Returns (operation, path) pairs.  A path absent from the upper is a
    "whiteout" (removed before extraction and again after it, so it stays
    absent).  A kind transition (directory in the lower union, file/symlink
    in the upper, or the reverse) is an "opaque": the installer removes it
    before extraction only, and the delta then supplies the new kind.  A
    whiteout in the upper already deletes the path, so it needs no op.
    """
    upper_kinds = walk_all_paths(upper)
    # Effective lower-union kinds, nearest lower first.  A whiteout in a
    # nearer lower hides the path (and everything under it) from farther ones.
    lower_kinds = {}
    for lower in lowers:
        if scope and lower_real_dir(lower, os.path.dirname(scope)):
            sp = os.path.join(lower, scope)
            sst = lstat_or_none(sp)
            if sst is not None and scope not in lower_kinds:
                lower_kinds[scope] = entry_kind(sst)
        for p, k in walk_all_paths(lower, scope).items():
            if p not in lower_kinds:
                lower_kinds[p] = k
    hidden = tuple(p + "/" for p, k in lower_kinds.items() if k == "whiteout")
    # A whiteout in the UPPER already deletes the path and everything under it
    # at install time, so lower paths beneath it need no manifest op either.
    upper_hidden = tuple(p + "/" for p, k in upper_kinds.items() if k == "whiteout")
    stale = {}
    for p, k in lower_kinds.items():
        if k == "whiteout" or p.startswith(hidden) or p.startswith(upper_hidden):
            continue  # already deleted in the union; nothing to remove
        uk = upper_kinds.get(p)
        if uk is None:
            stale[p] = "whiteout"  # absent from the upper payload
        elif uk != "whiteout" and (k == "dir") != (uk == "dir"):
            stale[p] = "opaque"  # dir <-> non-dir: rm -rf the old kind first
    emitted = set()
    out = []
    for p in sorted(stale, key=lambda x: (x.count("/"), x)):
        parts = p.split("/")
        if any("/".join(parts[:i]) in emitted for i in range(1, len(parts))):
            continue
        validate_rel(p)
        emitted.add(p)
        out.append((stale[p], p))
    return out


def report(dups, counts, upper, lowers, limit, top, stream, prune=False):
    total = sum(size for _, size, _ in dups)
    stream.write("dup-check: upper=%s lowers=%d\n" % (upper, len(lowers)))
    stream.write(
        "upper entries: %d regular, %d symlink, %d whiteout, %d other\n"
        % (counts["file"], counts["symlink"], counts["whiteout"], counts["other"])
    )
    stream.write(
        "new (no lower path): %d; overrides (changed content/metadata): %d; protected: %d\n"
        % (counts["new"], counts["override"], counts["protected"])
    )
    stream.write(
        "duplicates: %d file(s), %d bytes (%s)\n" % (len(dups), total, human(total))
    )
    if dups:
        stream.write("top %d duplicates by size:\n" % min(top, len(dups)))
        for rel, size, _ in sorted(dups, key=lambda d: (-d[1], d[0]))[:top]:
            stream.write("  %12d  %s\n" % (size, rel))
    if prune:
        stream.write(
            "limit: %d bytes (%s); pruning, so the verdict follows the post-prune check\n"
            % (limit, human(limit))
        )
    else:
        verdict = "FAIL" if total > limit else "PASS"
        stream.write("limit: %d bytes (%s) -> %s\n" % (limit, human(limit), verdict))
    return total


def main(argv=None):
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("--upper", required=True, help="upper layer staging dir")
    ap.add_argument(
        "--lower",
        action="append",
        default=[],
        help="lower layer staging dir (repeat, nearest first)",
    )
    ap.add_argument(
        "--limit-bytes",
        type=int,
        default=DEFAULT_LIMIT_BYTES,
        help="fail above this many duplicate bytes (default 1 MiB)",
    )
    ap.add_argument("--top", type=int, default=20, help="list the N largest duplicates")
    ap.add_argument(
        "--prune",
        action="store_true",
        help="delete duplicate files from the upper tree",
    )
    ap.add_argument(
        "--protect",
        action="append",
        default=[],
        metavar="PREFIX",
        help="never flag/prune duplicates under this path (repeat); "
        "use for opaque dirs present in a lower",
    )
    ap.add_argument(
        "--manifest-out", help="write an overlay manifest of stale-path whiteouts"
    )
    ap.add_argument(
        "--opaque-scope", help="scope dir whose opaque op the manifest replaces"
    )
    args = ap.parse_args(argv)

    if args.limit_bytes < 0 or args.top < 1:
        ap.error("--limit-bytes must be >= 0 and --top >= 1")
    if args.manifest_out and not args.prune:
        ap.error("--manifest-out requires --prune")
    if args.manifest_out and not args.opaque_scope:
        ap.error("--manifest-out requires --opaque-scope")
    if args.opaque_scope and not args.manifest_out:
        ap.error("--opaque-scope requires --manifest-out")
    if not os.path.isdir(args.upper):
        ap.error("--upper %s is not a directory" % args.upper)
    for lower in args.lower:
        if not os.path.isdir(lower):
            ap.error("--lower %s is not a directory" % lower)
    if args.opaque_scope:
        validate_rel(args.opaque_scope)
    for prefix in args.protect:
        validate_rel(prefix)

    dups, counts = find_duplicates(args.upper, args.lower, args.protect)
    total = report(
        dups,
        counts,
        args.upper,
        args.lower,
        args.limit_bytes,
        args.top,
        sys.stdout,
        prune=args.prune,
    )

    if not args.prune:
        return 1 if total > args.limit_bytes else 0

    # Compute the stale-path whiteouts BEFORE pruning: a pruned duplicate is
    # a file the payload DID carry (identical to the lower copy, which stays
    # installed), not a stale path.  Only paths absent from the ORIGINAL upper
    # may be whiteouted, or the installer would rm -rf the kept lower files.
    whiteouts = None
    if args.manifest_out:
        whiteouts = stale_whiteouts(args.upper, args.lower, args.opaque_scope)

    for rel, _, _ in dups:
        os.unlink(os.path.join(args.upper, rel))
    print(
        "pruned: %d file(s), %d bytes (%s) removed from upper"
        % (len(dups), total, human(total))
    )

    if args.manifest_out:
        with open(args.manifest_out, "w", encoding="utf-8") as f:
            f.write("# NCZ overlay manifest v1\n")
            for op, rel in whiteouts:
                f.write("%s\t%s\n" % (op, rel))
        print(
            "manifest: wrote %d operation(s) to %s (replaces opaque %s)"
            % (len(whiteouts), args.manifest_out, args.opaque_scope)
        )
    return 0


if __name__ == "__main__":
    sys.exit(main())
