"""Exercise the built maintainer scripts under disposable roots."""
import hashlib
import os
from pathlib import Path
import re
import subprocess
import sys
import tarfile

repo, work = map(Path, sys.argv[1:])


def command(*args, **kwargs):
    return subprocess.run(args, check=True, cwd=repo, **kwargs)


def digest(data):
    return hashlib.sha256(data).hexdigest()


def legacy_payload(checksum, path, refs):
    if refs[0] == "link":
        target = refs[1]
        assert digest(target.encode()) == checksum
        return target
    with tarfile.open(repo / "build/testdata/ncz-fixes/legacy-payloads.tar.gz") as archive:
        data = archive.extractfile("legacy/" + checksum).read()
    assert digest(data) == checksum
    return data


def place(path, data):
    path.parent.mkdir(parents=True, exist_ok=True)
    if isinstance(data, str):
        path.symlink_to(data)
    else:
        path.write_bytes(data)


def configure(root, maintainer):
    command("sh", maintainer, "configure", env={**os.environ, "DPKG_ROOT": str(root)})


count = 0
for deb in sorted((work / "debs").glob("*.deb")):
    package = deb.name.split("_")[0]
    root = work / package
    control = root / "control"
    command("dpkg-deb", "-x", deb, root)
    command("dpkg-deb", "-e", deb, control)
    assert not (root / "etc/systemd").exists()
    if package == "ncz-apt-policy":
        assert "Depends: apt, bash\n" in (control / "control").read_text()
        continue
    if package == "ncz-fixes":
        version = (repo / "packaging/ncz-boot-fixes/version").read_text().strip()
        assert f"Depends: ncz-boot-fixes (= {version})\n" in (control / "control").read_text()
        continue

    note = root / "var/lib/ncz" / (package + "-drift")
    maintainer = control / "postinst"
    configure(root, maintainer)
    assert not note.exists()
    assert not (root / "etc/ncz/enable-fixes").exists()
    for active_path in ("usr/lib/modprobe.d", "usr/lib/udev/rules.d",
                        "usr/lib/systemd/nspawn", "usr/share/pipewire"):
        assert not (root / active_path).exists()
    if package == "ncz-boot-fixes":
        guards = {
            "cix-detect-display.service": "detect-primary-display",
            "ncz-backlight-default.service": "ncz-backlight-default",
            "ncz-console-font-autosize.service": "ncz-console-font-autosize",
            "ncz-firstboot-report.service": "ncz-firstboot-report",
            "ncz-perf-activity.service": "ncz-perf-activity",
            "ncz-performance-mode.service": "ncz-performance-mode",
            "ncz-recovery-init.service": "ncz-recovery-init",
            "ncz-recovery-netparent.service": "ncz-recovery-netparent",
            "ncz-recovery-start.service": "ncz-recovery-selected",
            "ncz-recovery-start.timer": "ncz-recovery-selected",
            "ncz-usb-gpt-autofix@.service": "ncz-usb-gpt-autofix.sh",
            "ncz-usb2-rescan.service": "ncz-usb2-rescan",
            "ncz-vpu-governor.service": "ncz-vpu-governor-performance",
            "singularity-boot-splash.service": "ncz-boot-splash",
            "ncz-issue-refresh.service": "ncz-issue-refresh",
            "ncz-repair-efi-entry.service": "repair-efi-entry",
        }
        units = list(root.glob("usr/lib/systemd/system/*.service")) + list(root.glob("usr/lib/systemd/system/*.timer"))
        assert {unit.name for unit in units} == set(guards)
        for unit in units:
            text = unit.read_text()
            assert "ConditionPathExists=/etc/ncz/enable-fixes\n" in text
            assert "ConditionPathExists=!/etc/ncz/no-auto-fixes\n" in text
            assert f"ConditionPathExists=/usr/lib/ncz/{guards[unit.name]}\n" in text

    if package == "ncz-usb-recovery":
        old = root / "etc/systemd/system/ncz-usb2-rescan.service"
        place(old, b"custom unit\n")
        env = {**os.environ, "DPKG_ROOT": str(root)}
        command("sh", control / "preinst", "upgrade", "1.3", env=env)
        old.unlink()  # dpkg removes obsolete files at unpack
        configure(root, maintainer)
        assert old.read_bytes() == b"custom unit\n"
        assert not note.exists()
        continue

    table = root / "usr/share" / package / "legacy.sha256"
    legacy_paths = set()
    for line in table.read_text().splitlines():
        if line.startswith("#") or not line:
            continue
        checksum, path, *refs = line.split()
        legacy_paths.add(path)
        if checksum == "-":
            continue
        data = legacy_payload(checksum, path, refs)
        assert digest(data.encode() if isinstance(data, str) else data) == checksum
        old = root / path.lstrip("/")
        place(old, data)
        switch = root / "etc/ncz/no-auto-fixes"
        configure(root, maintainer)
        assert os.path.lexists(old) and not note.exists()
        switch.parent.mkdir(parents=True, exist_ok=True)
        enable = switch.with_name("enable-fixes")
        enable.touch()
        place(switch, b"")
        configure(root, maintainer)
        assert os.path.lexists(old) and not note.exists()
        switch.unlink()
        adopt = root / "usr/lib/ncz-boot-fixes/adopt"
        command("sh", adopt, table, package + "-drift",
                env={**os.environ, "DPKG_ROOT": str(root)})
        enable.unlink()
        assert not os.path.lexists(old) and not note.exists()
        count += 1
    for path in sorted(legacy_paths):
        place(root / path.lstrip("/"), b"local edit\n")
    enable.touch()
    configure(root, maintainer)
    recorded = note.read_bytes()
    assert set(note.read_text().splitlines()) == legacy_paths
    configure(root, maintainer)
    assert note.read_bytes() == recorded
    for path in legacy_paths:
        assert (root / path.lstrip("/")).read_bytes() == b"local edit\n"

print(f"PASS fresh package trees and {count} recorded legacy variants")
print("PASS edited files retained, drift reported once, off-switch honored")
print("PASS vendor unit paths, exact transition dependency and independent apt policy")
