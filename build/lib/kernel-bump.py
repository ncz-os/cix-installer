#!/usr/bin/env python3
"""Validate and plan a kernel pin change without modifying package ledgers."""
import argparse
import difflib
import json
import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]


def _dpkg_order(ch):
    if ch == "~":
        return -1
    if ch.isdigit():
        return 0
    if ch.isalpha():
        return ord(ch)
    return ord(ch) + 256


def _verrevcmp(a, b):
    i = j = 0
    while i < len(a) or j < len(b):
        first = 0
        while (i < len(a) and not a[i].isdigit()) or (j < len(b) and not b[j].isdigit()):
            ac = _dpkg_order(a[i]) if i < len(a) else 0
            bc = _dpkg_order(b[j]) if j < len(b) else 0
            if ac != bc:
                return -1 if ac < bc else 1
            i += 1
            j += 1
        while i < len(a) and a[i] == "0":
            i += 1
        while j < len(b) and b[j] == "0":
            j += 1
        while i < len(a) and a[i].isdigit() and j < len(b) and b[j].isdigit():
            if not first:
                first = (ord(a[i]) > ord(b[j])) - (ord(a[i]) < ord(b[j]))
            i += 1
            j += 1
        if i < len(a) and a[i].isdigit():
            return 1
        if j < len(b) and b[j].isdigit():
            return -1
        if first:
            return first
    return 0


def dpkg_cmp(left, right):
    """dpkg version order without epochs (NCZ kernel versions carry none)."""
    def split(v):
        if "-" in v:
            up, rev = v.rsplit("-", 1)
        else:
            up, rev = v, ""
        return up, rev
    lu, lr = split(left)
    ru, rr = split(right)
    return _verrevcmp(lu, ru) or _verrevcmp(lr, rr)


def fail(message):
    raise ValueError(message)


def read(relative):
    path = ROOT / relative
    if path.is_symlink() or not path.is_file():
        fail(f"missing or symlinked pin file: {relative}")
    return path.read_text(encoding="utf-8")


def kernel_key(kver, arch):
    suffix = "sky1" if arch == "arm64" else "t2"
    match = re.fullmatch(rf"(\d+(?:\.\d+)+)(?:-rc(\d+))?(?:-(\d+))?-{suffix}-ncz", kver)
    if not match:
        fail(f"unsupported {arch} KVER: {kver}")
    parts = tuple(int(p) for p in match.group(1).split("."))
    return parts + (0,) * (4 - len(parts)), int(match.group(3) or 0), (0, int(match.group(2))) if match.group(2) else (1, 0)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--line", required=True, choices=("stable", "next"))
    parser.add_argument("--arch", required=True, choices=("arm64", "amd64"))
    parser.add_argument("--kver", required=True)
    parser.add_argument("--rev", required=True)
    parser.add_argument("--epoch", type=int)
    parser.add_argument("--staging", type=Path)
    parser.add_argument("--legacy-revision", action="store_true", help="allow a legacy revision scheme")
    action = parser.add_mutually_exclusive_group()
    action.add_argument("--check", action="store_true")
    action.add_argument("--apply", action="store_true")
    args = parser.parse_args()
    if not re.fullmatch(r"r(?:0|[1-9][0-9]*)", args.rev):
        fail("--rev must be r followed by a nonnegative integer without leading zeroes")
    if args.epoch is not None and args.epoch < 0:
        fail("--epoch must be a nonnegative Unix timestamp")
    if args.arch == "arm64" and args.epoch is None:
        # Default policy (matches the frozen history in build-kernel-debs.sh): the
        # packaging epoch is the pinned Debian snapshot time of the tree being bumped.
        snap = None
        try:
            target_key = kernel_key(args.kver, args.arch)
            target_new = target_key[0] >= (7, 4, 0, 0) and target_key[2][0] == 1
            source = "manifests/base.pin" if target_new else "manifests/forky-snapshot.tsv"
            for row in (ROOT / source).read_text().splitlines():
                if target_new and row.startswith("arm64\t"):
                    snap = row.split("\t")[3].strip()
                elif not target_new and row.startswith("snapshot\t"):
                    snap = row.split("\t")[1].strip()
        except OSError:
            pass
        if not snap or not re.fullmatch(r"[0-9]{8}T[0-9]{6}Z", snap):
            fail("--epoch is required for arm64: no pinned snapshot to derive it from")
        import calendar, time
        args.epoch = calendar.timegm(time.strptime(snap, "%Y%m%dT%H%M%SZ"))
        print(f"kernel-bump: --epoch defaulted to the pinned snapshot {snap} = {args.epoch}", file=sys.stderr)
    if args.arch == "amd64" and args.epoch is not None:
        fail("--epoch applies only to arm64 packages")
    new_key = kernel_key(args.kver, args.arch)
    number = int(args.rev[1:])
    modern_final = (args.arch == "arm64" and new_key[0] >= (7, 4, 0, 0) and new_key[2][0] == 1)
    per_kver = modern_final and not args.legacy_revision
    stage = args.staging
    if stage is None and args.arch == "arm64":
        candidates = sorted((ROOT / "assets/kernel").glob(f"{args.rev}-{args.kver}-[0-9]" + "[0-9]" * 7))
        if len(candidates) != 1:
            fail("select the unique staged release with --staging")
        stage = candidates[0]
    elif stage is None:
        stage = ROOT / "assets/kernel" / f"amd64-{args.line}"
    if not stage.is_dir():
        fail(f"staging directory not found: {stage}")
    stage_kver = stage / "KVER"
    if not stage_kver.is_file() or stage_kver.read_text().strip() != args.kver:
        fail("staging KVER is missing or does not match --kver")

    lines_path = "assets/kernel/KERNEL-LINES"
    copy_path = "packaging/ncz-boot-refresh/KERNEL-LINES"
    lines = read(lines_path)
    if read(copy_path) != lines:
        fail("KERNEL-LINES copies differ; resolve the existing drift first")
    values = {}
    for row in lines.splitlines():
        if re.fullmatch(r"[A-Za-z_0-9]+=.*", row):
            key, value = row.split("=", 1)
            if key in values:
                fail(f"duplicate KERNEL-LINES key: {key}")
            values[key] = value
    kkey = f"KVER_{args.line}_{args.arch}"
    pkey = f"PKG_{args.line}_{args.arch}"
    old_kver = values.get(kkey, "")
    old_pkg = values.get(pkey, "")
    if new_key < kernel_key(old_kver, args.arch):
        fail("kernel version downgrade refused")
    if args.arch == "arm64":
        boot = values.get("BOOT_REV_arm64", "")
        if not re.fullmatch(r"r(?:0|[1-9][0-9]*)", boot):
            fail("invalid BOOT_REV_arm64")
        ledger_path = ROOT / "manifests/ncz-packages.tsv"
        if ledger_path.is_file():
            for row in ledger_path.read_text(encoding="utf-8").splitlines():
                fields = row.split("\t")
                if len(fields) >= 3 and fields[0] == "cixmini-boot" and fields[2] == "arm64":
                    match = re.fullmatch(r"1\.9\+r([0-9]+)", fields[1])
                    if match and int(match[1]) > int(boot[1:]):
                        fail("BOOT_REV_arm64 is older than a recorded boot package")
        if per_kver and old_kver != args.kver and number != 1:
            fail("a new final Sky1 KVER must start at r1; use --legacy-revision for the global sequence")
        pkg = f"{args.kver}+{args.rev}"
        old_match = re.fullmatch(re.escape(old_kver) + r"\+r([0-9]+)", old_pkg)
        if not old_match:
            fail(f"invalid current Sky1 package pin: {old_pkg}")
        release_name = stage.name
        if not re.fullmatch(re.escape(args.rev + "-" + args.kver) + r"-[0-9]{8}", release_name):
            fail("staging directory must be named rNNN-KVER-YYYYMMDD")
        for driver, names in (("mali", ("mali_kbase.ko", "memory_group_manager.ko", "protected_memory_allocator.ko")),
                              ("npu", ("aipu.ko",)), ("vpu", ("amvx.ko",))):
            for name in names:
                path = ROOT / "assets/kernel" / driver / args.kver / name
                if not path.is_file() or path.stat().st_size == 0:
                    fail(f"missing overlay for staged KVER: {path.relative_to(ROOT)}")
    else:
        sidecar = stage / "PKGVERSION"
        if not sidecar.is_file():
            fail("amd64 staging requires a PKGVERSION sidecar")
        pkg = sidecar.read_text().strip()
        old_base = old_kver.removesuffix("-t2-ncz")
        old_legacy = re.fullmatch(re.escape(old_base) + r"-([0-9]+)", old_pkg)
        old_match = old_legacy or re.fullmatch(re.escape(old_kver) + r"\+r([0-9]+)", old_pkg)
        if not old_match:
            fail(f"invalid current amd64 package pin: {old_pkg}")
        if pkg == f"{args.kver}+{args.rev}":
            pass
        elif pkg == f"{args.kver.removesuffix('-t2-ncz')}-{number}":
            if not args.legacy_revision or not old_legacy:
                fail("legacy amd64 PKGVERSION requires a legacy current pin and --legacy-revision")
        else:
            fail("amd64 PKGVERSION must match KVER and --rev as <KVER>+rN")
    old_number = int(old_match.group(1))
    same = old_kver == args.kver and old_pkg == pkg
    # Revision numbers restart only for amd64 or the new Sky1 final scheme.
    if (args.arch == "amd64" or per_kver) and old_kver != args.kver:
        pass
    elif number < old_number or (number == old_number and not same):
        fail("revision downgrade or reuse refused")
    if not same and dpkg_cmp(pkg, old_pkg) <= 0:
        fail(f"package version {pkg} does not sort above the pinned {old_pkg} under dpkg ordering; "
             "apt would treat it as a downgrade")

    updates = {}
    changed_lines = re.sub(rf"^{re.escape(kkey)}=.*$", f"{kkey}={args.kver}", lines, flags=re.M)
    changed_lines = re.sub(rf"^{re.escape(pkey)}=.*$", f"{pkey}={pkg}", changed_lines, flags=re.M)
    if args.arch == "arm64" and not same:
        changed_lines = re.sub(r"^BOOT_REV_arm64=.*$", f"BOOT_REV_arm64=r{int(boot[1:]) + 1}", changed_lines, flags=re.M)
    updates[lines_path] = changed_lines
    updates[copy_path] = changed_lines
    desktop = values.get("DEFAULT_LINE_desktop")
    if desktop not in ("stable", "next"):
        fail("invalid desktop default line")
    default_path = "assets/kernel/default-kernel.json"
    default = read(default_path)
    parsed = json.loads(default)
    # The historical note listed concrete revisions and became stale after bumps.
    default = re.sub(r"Both lines are staged with real package versions \(Sky1 next .*?strict \(build\) mode passes on the recorded data\.",
                     "Package versions are recorded in KERNEL-LINES; strict build mode requires matching ledger rows.", default)
    if args.line == desktop:
        # Retain the existing layout and prose, changing only this arch's two fields.
        pattern = rf'("{args.arch}"\s*:\s*\{{\s*"kver"\s*:\s*")[^"]*("\s*,\s*"pkgversion"\s*:\s*")[^"]*(")'
        default, count = re.subn(pattern, lambda m: m[1] + args.kver + m[2] + pkg + m[3], default, count=1)
        if count != 1:
            fail("cannot locate default-kernel.json arch view")
        parsed = json.loads(default)
        if parsed[args.arch] != {"kver": args.kver, "pkgversion": pkg}:
            fail("unexpected default-kernel.json arch view")
    updates[default_path] = default

    if args.arch == "arm64":
        epoch_path = "build/build-kernel-debs.sh"
        script = read(epoch_path)
        epoch_pattern = re.compile(r"^\s*\*\+r([0-9]+)\)\s+printf '%s\\n' ([0-9]+)\s*;;.*$", re.M)
        existing = [(int(m[1]), int(m[2])) for m in epoch_pattern.finditer(script)]
        matches = [epoch for rev, epoch in existing if rev == number]
        if modern_final:
            import calendar, time
            rows = (ROOT / "manifests/base.pin").read_text().splitlines()
            stamps = [row.split("\t")[3] for row in rows if row.startswith("arm64\t")]
            if len(stamps) != 1 or not re.fullmatch(r"[0-9]{8}T[0-9]{6}Z", stamps[0]):
                fail("missing arm64 snapshot in base.pin")
            snapshot_epoch = calendar.timegm(time.strptime(stamps[0], "%Y%m%dT%H%M%SZ"))
            if args.epoch != snapshot_epoch:
                fail("per-KVER epoch must equal the arm64 base.pin snapshot epoch")
        # Historical package identities are append-only; never assign their revision
        # to a new package even if an old revision lacks an epoch-table entry.
        historic = set()
        ledger = ROOT / "manifests/ncz-packages.tsv"
        if ledger.is_file():
            for row in ledger.read_text(encoding="utf-8").splitlines():
                fields = row.split("\t")
                if len(fields) >= 3 and fields[2] == "arm64" and fields[0].startswith(("linux-image-", "linux-headers-")):
                    match = re.fullmatch(r"(.+-sky1-ncz)\+r([0-9]+)", fields[1])
                    if match and int(match[2]) == number:
                        historic.add(match[1])
        for manifest in ("assets/sky1-manifest.json", "assets/kernel-manifest.json"):
            path = ROOT / manifest
            if path.is_file():
                for match in re.finditer(r"([0-9]+(?:\.[0-9]+)+(?:-[A-Za-z0-9.]+)*-sky1-ncz)\+r([0-9]+)(?![0-9])", path.read_text(encoding="utf-8")):
                    if int(match[2]) == number:
                        historic.add(match[1])
        if per_kver:
            historic = historic & {args.kver}
        if historic and (not same or historic != {args.kver}):
            fail("revision already recorded in a kernel ledger or manifest")
        other = "stable" if args.line == "next" else "next"
        other_match = re.search(r"\+r([0-9]+)$", values.get(f"PKG_{other}_arm64", ""))
        if not per_kver and other_match and int(other_match[1]) == number:
            fail("revision already used by the other Sky1 line")
        if modern_final:
            pass  # Uses the snapshot fallback, not the legacy global revision table.
        elif same:
            if matches != [args.epoch]:
                fail("current revision must have exactly the requested frozen epoch")
        elif matches:
            fail("revision already used in the frozen epoch table")
        else:
            marker = '        *) printf \'%s\\n\' "$_SNAPSHOT_EPOCH" ;;'
            if script.count(marker) != 1:
                fail("cannot find unique kernel epoch fallback")
            script = script.replace(marker, f"        *+{args.rev}) printf '%s\\n' {args.epoch} ;;   # frozen kernel package epoch\n" + marker)
        updates[epoch_path] = script
        relpath = "assets/kernel/mainline.release" if args.line == "next" else "assets/kernel/stable.release"
        previous = read(relpath)
        updates[relpath] = release_name + ("\n" if previous.endswith("\n") else "")
        debrev = ROOT / "assets/kernel/mainline.deb-revision"
        if args.line == "next" and debrev.exists():
            old = read("assets/kernel/mainline.deb-revision")
            if not re.fullmatch(r"r[0-9]+\s*", old):
                fail("invalid mainline.deb-revision")
            updates["assets/kernel/mainline.deb-revision"] = args.rev + ("\n" if old.endswith("\n") else "")

    old_contents = {path: read(path) for path in updates}
    if same and any(old_contents[p] != updates[p] for p in updates):
        fail("revision already pinned but derived files differ; refusing revision reuse")
    for path, new in updates.items():
        old = old_contents[path]
        if old == new:
            continue
        for row in difflib.unified_diff(old.splitlines(keepends=True), new.splitlines(keepends=True), fromfile="a/" + path, tofile="b/" + path):
            sys.stdout.write(row)
            if not row.endswith("\n"):
                sys.stdout.write("\n\\ No newline at end of file\n")
    if args.apply:
        for path, new in updates.items():
            if old_contents[path] != new:
                (ROOT / path).write_text(new, encoding="utf-8")
        print("kernel-bump: applied" if not same else "kernel-bump: already applied")
    elif all(old_contents[p] == updates[p] for p in updates):
        print("kernel-bump: no changes")


if __name__ == "__main__":
    try:
        main()
    except (ValueError, OSError, KeyError, json.JSONDecodeError) as exc:
        print(f"kernel-bump: {exc}", file=sys.stderr)
        sys.exit(1)
