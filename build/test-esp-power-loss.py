#!/usr/bin/env python3
"""Kill the ESP writer at Python audit boundaries and model lost writes."""
import hashlib
import importlib.util
import os
from pathlib import Path
import re
import shutil
import signal
import sys
import tempfile

HERE = Path(__file__).resolve().parent
spec = importlib.util.spec_from_file_location("esp_fixture", HERE / "test-esp-refresh.py")
fixture = importlib.util.module_from_spec(spec)
spec.loader.exec_module(fixture)
refresh = fixture.refresh
refresh.log = lambda message: None

MUTATIONS = {"os.mkdir", "os.rename", "os.remove", "os.rmdir", "shutil.copyfile", "open", "ncz.esp.sync"}
MODELS = ("all applied", "unsynced data lost", "last sync", "FAT overwrite window")


def snapshot(esp):
    files = {}
    dirs = []
    for path in esp.rglob("*"):
        if path.is_file():
            files[path.relative_to(esp)] = (path.stat().st_ino, path.read_bytes())
        else:
            dirs.append(path.relative_to(esp))
    return dirs, files


def restore(esp, state):
    dirs, files = state
    shutil.rmtree(esp)
    esp.mkdir()
    for directory in sorted(dirs, key=lambda path: len(path.parts)):
        (esp / directory).mkdir()
    for path, (_, data) in files.items():
        (esp / path).write_bytes(data)


def run(f, trace, cut=None, model=None, torn=None):
    # Only the child installs the permanent audit hook.
    pid = os.fork()
    if pid == 0:
        baseline = snapshot(f.esp)
        previous_sync = False
        events = []
        handling = False

        def audit(event, args):
            nonlocal baseline, previous_sync, handling
            if handling or event not in MUTATIONS:
                return
            if event == "open" and (not isinstance(args[0], (str, bytes, os.PathLike))
                                    or not args[2] & (os.O_WRONLY | os.O_RDWR | os.O_CREAT)):
                return
            paths = [Path(os.fsdecode(arg)) for arg in args[:2 if event in
                     {"os.rename", "shutil.copyfile"} else 1]]
            if not any(path.is_relative_to(f.esp) for path in paths):
                return
            handling = True
            try:
                if previous_sync:
                    baseline = snapshot(f.esp)
                previous_sync = event == "ncz.esp.sync"
                if len(events) == cut:
                    if torn is not None:
                        source, dest = paths
                        data = source.read_bytes()
                        dest.write_bytes(data[:len(data) // 2] if torn == "half" else b"")
                    if model == "unsynced data lost":
                        durable = set(baseline[1].values())
                        for name, (inode, data) in snapshot(f.esp)[1].items():
                            if (inode, data) not in durable:
                                (f.esp / name).write_bytes(b"")
                    elif model == "last sync":
                        restore(f.esp, baseline)
                    elif model == "FAT overwrite window" and event == "os.rename":
                        paths[1].unlink(missing_ok=True)
                    os.kill(os.getpid(), signal.SIGKILL)
                if event == "os.rename":
                    assert not paths[1].exists(), f"rename would overwrite {paths[1]}"
                events.append(event)
            finally:
                handling = False

        sys.addaudithook(audit)
        try:
            f.run()
            trace.write_text("\n".join(events))
        except Exception:
            import traceback
            traceback.print_exc()
            os._exit(1)
        os._exit(0)
    status = os.waitstatus_to_exitcode(os.waitpid(pid, 0)[1])
    assert status == (0 if cut is None else -signal.SIGKILL), (cut, model, torn, status)


def bootable(f):
    tool = f.tool()
    assert tool.config.read_text() == tool.pointer
    menus = [tool.menu(slot) for slot in tool.slots if refresh.entries(tool.slot_config(slot))]
    assert menus, "no visible menu"
    for path in menus:
        config = path.read_text()
        default, pairs = fixture.config_pairs(tool, path)
        assert default[0] in (b"initial", b"second", b"third")
        required = {"Previous kernel", "NCZ-OS Rescue", "NCZ-OS Rescue Partition"}
        assert required <= pairs.keys()
        required.add(re.search(r'^default_selection "([^"]+)"$', config, re.M)[1])
        for entry in refresh.entries(config):
            for name, index in (("loader", -2), ("initrd", -1)):
                reference = f.esp / refresh.field(entry, name).lstrip("/")
                tagged = reference.parent.parent == f.esp / "ncz"
                if entry[1] in required:
                    assert tagged, (entry[1], reference)
                if tagged:
                    data = reference.read_bytes()
                    assert data and hashlib.sha256(data).hexdigest() == reference.parent.name.split("-")[index]
    return len(menus)


def check_direction(root, arch, start_in_b):
    version = "7.4.0-sky1-ncz" if arch == "arm64" else "7.4.0-t2-ncz"
    baseline = fixture.Fixture(root / "baseline", arch)
    baseline.kernel(version, b"initial")
    baseline.run(initialize=True)
    if start_in_b:
        baseline.kernel(version, b"second")
        baseline.run()
    payload = b"third" if start_in_b else b"second"
    baseline.kernel(version, payload)
    hashes = [hashlib.sha256(data).hexdigest() for data in (payload, payload + b" initrd")]
    pending = baseline.esp / "ncz" / "-".join((version, *hashes))
    pending.mkdir()
    (pending / "vmlinuz").write_bytes(b"")
    (pending / "initrd").write_bytes(b"half")
    (pending / ".initrd.ncz-stage").write_bytes(b"stale")
    orphan = baseline.esp / "ncz" / ("orphan-" + "a" * 64 + "-" + "b" * 64)
    orphan.mkdir()
    (orphan / ".vmlinuz.ncz-stage").write_bytes(b"stale")

    def make_trial():
        trial = fixture.Fixture(root / "trial", arch)
        shutil.copytree(baseline.esp, trial.esp, dirs_exist_ok=True)
        trial.kernel(version, payload)
        return trial

    trace = root / "trace"
    trial = make_trial()
    run(trial, trace)
    events = trace.read_text().splitlines()
    assert MUTATIONS <= set(events), set(events)
    shutil.rmtree(trial.root)
    count = 0
    for index, event in enumerate(events):
        for model in MODELS:
            for torn in ((None, "empty", "half") if event == "shutil.copyfile" else (None,)):
                trial = make_trial()
                run(trial, trace, index, model, torn)
                bootable(trial)
                trial.run()
                assert bootable(trial) == 1
                assert fixture.parse_refind(trial.tool().config)[1] == []
                assert fixture.config_pairs(trial.tool())[0][0] == payload
                assert not (trial.esp / orphan.relative_to(baseline.esp)).exists()
                shutil.rmtree(trial.root)
                count += 1
    direction = "B to A" if start_in_b else "A to B"
    print(f"PASS {arch} {direction}: {count} audit-cut cases bootable and converged")


if __name__ == "__main__":
    with tempfile.TemporaryDirectory(dir=fixture.REPO) as work:
        for arch in ("arm64", "amd64"):
            for start_in_b in (False, True):
                check_direction(Path(work) / f"{arch}-{start_in_b}", arch, start_in_b)
