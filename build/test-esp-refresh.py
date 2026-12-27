#!/usr/bin/env python3
"""Exercise the packaged ESP refresh on a workspace filesystem."""
import contextlib
import hashlib
import importlib.machinery
import importlib.util
import io
import os
from pathlib import Path
import re
import shlex
import shutil
import signal
import subprocess
import tempfile
import unittest
from unittest.mock import patch

REPO = Path(__file__).resolve().parents[1]
SOURCE = REPO / "packaging/ncz-boot-refresh"
LOADER = importlib.machinery.SourceFileLoader("refresh", str(SOURCE / "refresh"))
SPEC = importlib.util.spec_from_loader(LOADER.name, LOADER)
refresh = importlib.util.module_from_spec(SPEC)
LOADER.exec_module(refresh)
KL_LIB = REPO / "build" / "lib" / "kernel-lines.sh"
REAL_LINES = REPO / "assets" / "kernel" / "KERNEL-LINES"

# build/testdata/preview4-refind-refresh.sh stands in for the shipped
# /usr/local/sbin/ncz-refind-refresh. Adoption removes a file only on an exact
# SHA-256 match against pr4.sha256, so this fixture must stay byte-identical to
# the shipped Preview 4 revision it models -- a1a471eb..., revision ceae9800ad0e.
# Any edit (even a comment) drifts it off the table and breaks the adoption
# test; the explicit pin below makes that a clear, one-line failure instead.
FIXTURE_REFRESH = REPO / "build/testdata/preview4-refind-refresh.sh"
FIXTURE_REFRESH_SHA256 = "a1a471eb1e55857c79559e63ba71401ad4702bdc054cd7f979cc83e9a20048a8"


_KL_CACHE = {}


def kl_value(func, *args):
    """Query the real kernel-lines contract exactly as the refresh tool does
    (through NCZ_KERNEL_LINES_FILE pointing at the committed file)."""
    key = (func, args)
    if key not in _KL_CACHE:
        env = dict(os.environ, NCZ_KERNEL_LINES_FILE=str(REAL_LINES))
        result = subprocess.run(
            ["bash", "-c", f'set -e\n. "$0" && {func} "$@"', str(KL_LIB), *args],
            capture_output=True, text=True, check=False, env=env)
        assert result.returncode == 0, (func, args, result.stderr)
        _KL_CACHE[key] = result.stdout.strip()
    return _KL_CACHE[key]


def default_versions_for(arch):
    return {
        (line, other): kl_value("ncz_kl_kver", line, other)
        for line in ("stable", "next")
        for other in ("amd64", "arm64")
    }


def parse_refind(pointer):
    titles, messages = [], []

    def parse(path, top_level):
        if not path.is_file():
            messages.append(f"Configuration file '{path.name}' missing!")
            return
        for line in path.read_text().splitlines():
            if match := re.match(r'^menuentry "([^"]+)"', line):
                titles.append(match[1])
            elif top_level and (match := re.fullmatch(r"include (\S+)", line)):
                parse(pointer.parent / match[1], False)

    parse(pointer, True)
    return titles, messages


def config_pairs(tool, path=None):
    config = (path or tool.active_menu()).read_text()
    default = re.search(r'^default_selection "([^"]+)"$', config, re.M)[1]
    pairs = {}
    for title, block in re.findall(r'^menuentry "([^"]+)" \{\n([^}]+)\}', config, re.M):
        paths = [re.search(rf"^\s*{key}\s+/([^\s]+)$", block, re.M)[1] for key in ("loader", "initrd")]
        esp = tool.esp
        pairs[title] = tuple((esp / name).read_bytes() for name in paths)
        assert all(pairs[title]), title
    return pairs[default], pairs


class Fixture:
    def __init__(self, root, arch, flavour="desktop"):
        self.default_versions = default_versions_for(arch)
        self.flavour_env = flavour
        self.root = root
        self.boot, self.esp, self.info = [root / name for name in ("boot", "esp", "dpkg")]
        self.tools, self.assets, self.efivars = [root / name for name in ("bin", "refind", "efivars")]
        for folder in (self.boot, self.esp, self.info, self.tools, self.assets, self.efivars):
            folder.mkdir(parents=True)
        self.arch = arch
        self.binary = {"arm64": "refind_aa64.efi", "amd64": "refind_x64.efi"}[arch]
        (self.assets / self.binary).write_bytes(b"refind")
        self.log = root / "efi-log"
        self.stub("efibootmgr", f'''
if [ "$1" = -v ]; then
    if [ -r '{self.log}' ]; then cat '{self.log}'; fi
else
    printf '%s\\n' 'Boot0001 NCZ-OS HD(1,GPT,abcd-1234) File(\\EFI\\BOOT\\BOOTAA64.EFI)' > '{self.log}'
fi
'''.replace("BOOTAA64.EFI", "BOOTX64.EFI" if arch == "amd64" else "BOOTAA64.EFI"))
        self.stub("findmnt", '''
case "$2" in SOURCE) echo /dev/fake1 ;; FSTYPE) echo btrfs ;; FSROOT) echo /@ ;; esac
''')
        self.stub("blkid", "echo abcd-0001")
        (root / "RESCUE_READY").write_text("PARTUUID=aaaaaaaa-bbbb-cccc-dddd-000000000002\n")
        self.stub("lsblk", f'''
case "$2" in
    PARTUUID,FSTYPE,LABEL) echo 'aaaaaaaa-bbbb-cccc-dddd-000000000002 ext4 NCZRESCUE' ;;
    PKNAME) echo fake ;;
    PARTN) echo 1 ;;
    PARTUUID) echo abcd-1234 ;;
esac
''')
        self.stub("dpkg-query", "echo installed")
        self.stub("logger", "exit 0")
        self.dkms_ready(True)
        self.rescue = self.esp / "vmlinuz-known-rescue"
        self.rescue.write_bytes(b"staged Rescue kernel")
        (self.esp / "initrd.img-known-rescue").write_bytes(b"staged Rescue initrd")

    def stub(self, name, code):
        path = self.tools / name
        path.write_text("#!/bin/sh\n" + code + "\n")
        path.chmod(0o755)

    def dkms_ready(self, ready):
        self.stub("dkms", f'''
if [ "$#" = 1 ]; then
    echo 'display/1, previous, {self.arch}: installed'
else
    echo 'display/1, current, {self.arch}: {"installed" if ready else "built"}'
fi
''')

    def kernel(self, release, contents):
        kernel = self.boot / f"vmlinuz-{release}"
        kernel.write_bytes(contents)
        (self.boot / f"initrd.img-{release}").write_bytes(contents + b" initrd")
        package = "linux-image-cixmini" if self.arch == "arm64" else f"linux-image-{release}"
        listing = self.info / f"{package}.list"
        row = f"/boot/{kernel.name}\n"
        if self.arch == "arm64":
            # One cixmini package carries every Sky1 kernel: installing another
            # release keeps the earlier kernels listed, and an in-place update
            # appends a new checksum row (the last row for a KVER wins).
            previous = listing.read_text() if listing.exists() else ""
            if row not in previous.splitlines(keepends=True):
                listing.write_text(previous + row)
            manifest, algorithm = self.root / "kernel-sha256", "sha256"
            previous = manifest.read_text() if manifest.exists() else ""
            manifest.write_text(previous + f"{refresh.digest(kernel, algorithm)}  boot/{kernel.name}\n")
        else:
            listing.write_text(row)
            manifest, algorithm = self.info / f"{package}.md5sums", "md5"
            manifest.write_text(f"{refresh.digest(kernel, algorithm)}  boot/{kernel.name}\n")

    def lines_file(self):
        """Write the fixture KERNEL-LINES file from the real contract values
        (queried through the accessor library, never hardcoded here)."""
        path = self.root / "kernel-lines"
        rows = ["LINES_SCHEMA=1"]
        for line in ("stable", "next"):
            for arch in ("amd64", "arm64"):
                rows.append(f"KVER_{line}_{arch}={self.default_versions[(line, arch)]}")
                rows.append(f"PKG_{line}_{arch}=1")
        rows += [
            "DEFAULT_LINE_desktop=next", "EXTRA_LINE_desktop=stable", "EXTRA_LABEL_desktop=Stable",
            "DEFAULT_LINE_server=stable", "EXTRA_LINE_server=next", "EXTRA_LABEL_server=Edge",
            "INSTALLER_LINE=stable", "RECOVERY_LINE=stable",
        ]
        path.write_text("\n".join(rows) + "\n")
        return path

    def flavour(self, value=None):
        path = self.root / "flavour"
        if value is None:
            path.unlink(missing_ok=True)
        else:
            path.write_text(value + "\n")
        return path

    def dmi(self, vendor, product):
        """A fake /sys/class/dmi/id tree for the shared T2 detector."""
        path = self.root / "dmi"
        path.mkdir(exist_ok=True)
        (path / "sys_vendor").write_text(vendor + "\n")
        (path / "product_name").write_text(product + "\n")
        return path

    def sysfs(self, *devices):
        """A fake /sys tree whose PCI devices carry the real sysfs text: each
        attribute is 0x-prefixed hex followed by a newline (vendor "0x14e4\n",
        class "0x028000\n"), exactly as the kernel prints it."""
        sys_root = self.root / "sys"
        (sys_root / "class/tty").mkdir(parents=True, exist_ok=True)
        devices_dir = sys_root / "bus/pci/devices"
        devices_dir.mkdir(parents=True, exist_ok=True)
        for name, (vendor, device_class) in enumerate(devices, start=1):
            device = devices_dir / f"0000:00:{name:02x}.0"
            device.mkdir()
            (device / "vendor").write_text(f"{vendor}\n")
            (device / "class").write_text(f"{device_class}\n")
        return sys_root

    def tool(self, dry_run=False):
        return refresh.Refresh(self.boot, self.esp, self.info, self.assets, self.arch, dry_run, self.efivars, self.root / "dkms", self.root / "COMPONENTS",
                               self.root / "MEDIUM_VARIANT", self.root / "cmdline.d",
                               flavour_file=self.root / "flavour",
                               build_variant=self.root / "BUILD_VARIANT")

    @contextlib.contextmanager
    def run_env(self, updates):
        """Apply environment overrides for one tool run, restoring the previous
        state afterwards. A variable that was ABSENT before the run is deleted
        again on exit -- never restored to '' -- while a variable that was set
        (even to '') gets its exact previous value back."""
        absent = object()
        saved = {}
        for key, value in updates.items():
            saved[key] = os.environ.get(key, absent)
            os.environ[key] = value
        try:
            yield
        finally:
            for key, value in saved.items():
                if value is absent:
                    os.environ.pop(key, None)
                else:
                    os.environ[key] = value

    def run(self, initialize=False, dry_run=False, event=None):
        tool = self.tool(dry_run)
        # The flavour travels ONLY through the marker file Refresh.flavour()
        # reads (flavour_file); NCZ_FLAVOUR is not a tool seam and setting it
        # would mask a broken file wiring behind an env var the code ignores.
        (self.root / "flavour").write_text(self.flavour_env + "\n")
        updates = {
            "PATH": str(self.tools) + os.pathsep + os.environ.get("PATH", ""),
            "NCZ_KERNEL_LINES_FILE": str(self.lines_file()),
        }
        with self.run_env(updates):
            tool.run(event=event, initialize=initialize)

    # The flavour default follows the operator matrix (desktop -> next,
    # server -> stable); the fixture kernel map comes from the real contract.
    flavour_env = "desktop"


# The sha256 bodies adopt() removes for the Preview 4 refresh paths
# (packaging/ncz-boot-refresh/pr4.sha256). The adoption fixture must be one of
# these or adopt() treats it as operator-edited and leaves it in place.
KNOWN_REFRESH_BODIES = frozenset(parts[1]
                                for row in (SOURCE / "pr4.sha256").read_text().splitlines()
                                if row.startswith("/usr/local/sbin/ncz-refind-refresh")
                                for parts in [row.split()]
                                if len(parts) >= 2)


class EspRefreshTests(unittest.TestCase):
    def setUp(self):
        self.work = tempfile.TemporaryDirectory(dir=REPO)
        self.addCleanup(self.work.cleanup)
        self.root = Path(self.work.name)
        self.quiet = patch.object(refresh, "log")
        self.quiet.start()
        self.addCleanup(self.quiet.stop)

    def test_fresh_and_upgrade_both_architectures(self):
        for arch in ("arm64", "amd64"):
            with self.subTest(arch=arch):
                f = Fixture(self.root / arch, arch, flavour="server")
                dv = f.default_versions[("next", arch)]
                f.kernel(dv, b"old")
                f.run(initialize=True, dry_run=True)
                self.assertFalse(f.tool().config.exists())
                self.assertFalse((f.boot / "vmlinuz").exists())
                f.run(initialize=True)
                self.assertTrue(f.log.exists())
                default, pairs = config_pairs(f.tool())
                self.assertEqual(default, (b"old", b"old initrd"))
                self.assertIn("NCZ-OS Rescue", pairs)
                self.assertIn("NCZ-OS Rescue Partition", pairs)
                self.assertIn("RESCUE known-rescue", pairs)
                f.kernel(dv, b"new")
                f.run()
                default, pairs = config_pairs(f.tool())
                self.assertEqual(default, (b"new", b"new initrd"))
                self.assertEqual(pairs["Previous kernel"], (b"old", b"old initrd"))
                before = {p: p.stat().st_mtime_ns for p in f.esp.rglob("*") if p.is_file()}
                f.run()
                self.assertEqual(before, {p: p.stat().st_mtime_ns for p in f.esp.rglob("*") if p.is_file()})

    def test_amd64_hardware_boot_options(self):
        cases = (
            ("Apple Inc.", "MacBookPro16,1", "0", {"mce=nobootlog"}),
            ("ASUSTeK COMPUTER INC.", "ROG Zephyrus M15 GU502LV_GU502LV", "4",
             {"pcie_ports=native", "console=ttyS0,115200"}),
            ("Generic", "PC", "0", set()),
        )
        for index, (vendor, product, uart, flags) in enumerate(cases):
            with self.subTest(product=product):
                f = Fixture(self.root / str(index), "amd64")
                shutil.copy(REPO / "assets/refind/ncz-t2-detect.sh", f.assets)
                dmi = f.root / "dmi"
                dmi.mkdir()
                (dmi / "sys_vendor").write_text(vendor)
                (dmi / "product_name").write_text(product)
                serial = f.root / "sys/class/tty/ttyS0/type"
                serial.parent.mkdir(parents=True)
                serial.write_text(uart)
                version = f.default_versions[("next", "amd64")]
                stable = f.default_versions[("stable", "amd64")]
                with patch.dict(os.environ, NCZ_DMI_ROOT=str(dmi), NCZ_SYSFS_ROOT=str(f.root / "sys"),
                                NCZ_SERIAL_CONSOLE="auto"):
                    f.kernel(stable, b"stable payload")
                    for payload in (b"old", b"new"):
                        f.kernel(version, payload)
                        f.run(initialize=payload == b"old")
                        menu = refresh.entries(f.tool().active_menu().read_text())
                        options = [refresh.field(entry, "options").split() for entry in menu]
                        quirk_flags = {"mce=nobootlog", "pcie_ports=native", "console=ttyS0,115200"}
                        self.assertEqual(set(options[0]) & quirk_flags, flags)
                        self.assertIn("nouveau.runpm=0", options[0])
                        rescue = next(opts for entry, opts in zip(menu, options) if entry[1] == "NCZ-OS Rescue")
                        self.assertFalse(set(rescue) & {"nouveau.runpm=0", "pcie_ports=native", "mce=nobootlog"})
                        self.assertEqual("module_blacklist=amdgpu" in " ".join(rescue), "mce=nobootlog" not in flags)

    BROADCOM_WIFI = ("0x14e4", "0x028000")

    def t2_iommu_fixture(self, name, dmi, *devices, arch="amd64"):
        f = Fixture(self.root / name, arch)
        shutil.copy(REPO / "assets/refind/ncz-t2-detect.sh", f.assets)
        f.dmi(*dmi)
        return f, f.sysfs(*devices)

    def iommu_run(self, f, sysfs, edits=None):
        """One full refresh with the T2 detector and the PCI scan pointed at the
        fixture trees; `edits` rewrites option lines on the active menu first."""
        env = {"NCZ_DMI_ROOT": str(f.root / "dmi"), "NCZ_SYSFS_ROOT": str(sysfs)}
        with f.run_env(env):
            f.kernel(f.default_versions[("stable", "amd64")], b"stable payload")
            f.kernel(f.default_versions[("next", "amd64")], b"next payload")
            f.run(initialize=True)
            if edits:
                menu = f.tool().active_menu()
                menu.write_text(edits(menu.read_text()))
            f.run()
        return f.tool().active_menu().read_text()

    def test_t2_mac_with_broadcom_wifi_disables_the_intel_iommu(self):
        # 2026-11-25: the Intel IOMMU is default-on again (it broke the NPU), but a
        # T2 Mac with Broadcom PCIe wifi crashes its wifi firmware under DMA
        # remapping, so that combination -- and only it -- gets intel_iommu=off.
        f, sysfs = self.t2_iommu_fixture(
            "iommu-t2-brcm", ("Apple Inc.", "MacBookPro16,1"), self.BROADCOM_WIFI,
            ("0x8086", "0x060000"))
        options = [refresh.field(entry, "options").split()
                   for entry in refresh.entries(self.iommu_run(f, sysfs))]
        titles = {f"entry{index}": words for index, words in enumerate(options)}
        self.assertTrue(titles)  # the menu carries the whole entry set
        for name, words in titles.items():
            self.assertEqual(words.count("intel_iommu=off"), 1, name)
            self.assertNotIn("intel_iommu=on", words, name)
        text = f.tool().active_menu().read_text()
        for title in ("(Default)", "Stable", "Rescue", "Previous kernel"):
            self.assertIn(title, text)

    def test_t2_mac_without_broadcom_wifi_keeps_the_iommu_enabled(self):
        f, sysfs = self.t2_iommu_fixture(
            "iommu-t2-intel", ("Apple Inc.", "MacBookPro16,1"), ("0x8086", "0x028000"))
        options = [refresh.field(entry, "options") for entry in refresh.entries(self.iommu_run(f, sysfs))]
        self.assertTrue(options)
        for opts in options:
            self.assertNotIn("intel_iommu", opts)

    def test_non_t2_host_with_broadcom_wifi_keeps_the_iommu_enabled(self):
        f, sysfs = self.t2_iommu_fixture(
            "iommu-intel-brcm", ("Intel Corporation", "NUC12WSHi7"), self.BROADCOM_WIFI)
        options = [refresh.field(entry, "options") for entry in refresh.entries(self.iommu_run(f, sysfs))]
        self.assertTrue(options)
        for opts in options:
            self.assertNotIn("intel_iommu", opts)

    def test_operator_intel_iommu_choice_is_kept(self):
        def edit(text):
            # An operator-supplied value on the default entry must survive verbatim.
            selection = re.search(r'^default_selection "([^"]+)"$', text, re.M)[1]
            head, _, tail = text.partition(f'menuentry "{selection}" {{\n')
            tail = re.sub(r'options "([^"\n]*)"', lambda m: 'options "' + m[1].replace(
                "intel_iommu=off", "intel_iommu=on") + '"', tail, count=1)
            return head + f'menuentry "{selection}" {{\n' + tail

        f, sysfs = self.t2_iommu_fixture(
            "iommu-operator", ("Apple Inc.", "MacBookPro16,1"), self.BROADCOM_WIFI)
        config = self.iommu_run(f, sysfs, edit)
        entries = refresh.entries(config)
        selection = re.search(r'^default_selection "([^"]+)"$', config, re.M)[1]
        chosen = [entry for entry in entries if entry[1] == selection]
        self.assertEqual(len(chosen), 1)
        words = refresh.field(chosen[0], "options").split()
        self.assertEqual(words.count("intel_iommu=on"), 1)
        self.assertNotIn("intel_iommu=off", words)
        # An operator value survives: the word is never rewritten or duplicated.
        # The default entry's base options (`options`) also seed the other
        # kernel-line entry, so that one inherits the same choice -- consistent,
        # never contradictory; every remaining entry gets intel_iommu=off once.
        inherited = {selection, f"NCZ-OS {f.default_versions[('stable', 'amd64')]} (Stable)"}
        for entry in entries:
            words = refresh.field(entry, "options").split()
            self.assertLessEqual(words.count("intel_iommu=on") + words.count("intel_iommu=off"), 1,
                                 entry[1])
            if entry[1] in inherited:
                self.assertIn("intel_iommu=on", words, entry[1])
        self.assertTrue([entry for entry in entries if entry[1] not in inherited])
        for entry in entries:
            if entry[1] not in inherited:
                self.assertEqual(refresh.field(entry, "options").split().count("intel_iommu=off"), 1,
                                 entry[1])

    def test_second_run_does_not_duplicate_the_iommu_word(self):
        f, sysfs = self.t2_iommu_fixture(
            "iommu-idempotent", ("Apple Inc.", "MacBookPro16,1"), self.BROADCOM_WIFI)
        first = self.iommu_run(f, sysfs)
        menu = f.tool().active_menu()
        stamp = menu.stat().st_mtime_ns
        with f.run_env({"NCZ_DMI_ROOT": str(f.root / "dmi"), "NCZ_SYSFS_ROOT": str(sysfs)}):
            f.run()
        self.assertEqual(f.tool().active_menu().read_text(), first)
        for entry in refresh.entries(first):
            self.assertLessEqual(refresh.field(entry, "options").split().count("intel_iommu=off"), 1,
                                 entry[1])
        self.assertEqual(menu.stat().st_mtime_ns, stamp)

    def test_missing_pci_tree_keeps_the_iommu_enabled(self):
        # A sysfs root without bus/pci/devices is fail-closed: no Broadcom
        # evidence, no intel_iommu word -- even on T2 hardware.
        f, _ = self.t2_iommu_fixture("iommu-nopci", ("Apple Inc.", "MacBookPro16,1"))
        empty = f.root / "sys-empty"
        empty.mkdir()
        options = [refresh.field(entry, "options") for entry in refresh.entries(self.iommu_run(f, empty))]
        self.assertTrue(options)
        for opts in options:
            self.assertNotIn("intel_iommu", opts)

    def test_arm64_default_options(self):
        f = Fixture(self.root / "sky1", "arm64", flavour="server")
        version = f.default_versions[("next", "arm64")]
        stable = f.default_versions[("stable", "arm64")]
        f.kernel(stable, stable.encode())
        f.kernel(version, version.encode())
        tool = f.tool()
        f.run(initialize=not tool.config.exists())
        menu = refresh.entries(tool.active_menu().read_text())
        # Server flavour boots the stable line by default (DEFAULT_LINE_server);
        # the 7.4 kernel is the extra "Edge" entry, never the default.
        self.assertIn(stable, menu[0][1])
        self.assertNotIn(version, menu[0][1])
        self.assertFalse(any("panthor" in entry[1].lower() for entry in menu))
        options = refresh.field(menu[0], "options")
        self.assertIn("console=ttyAMA0,115200 console=tty0", options)
        self.assertIn("sky1_pcie_native=off pcie_pnp_en", options)
        self.assertIn("sky1.gpu=vendor", options)
        self.assertNotIn("sky1.gpu=mesa", options)

    def test_headless_install_and_update(self):
        for arch in ("arm64", "amd64"):
            with self.subTest(arch=arch):
                f = Fixture(self.root / arch, arch, flavour="server")
                (f.root / "COMPONENTS").write_text("rescue-partition\n")
                (f.root / "MEDIUM_VARIANT").write_text("server\n")
                version = f.default_versions[("next", arch)]
                stable = f.default_versions[("stable", arch)]
                f.kernel(stable, b"stable first")
                f.kernel(version, b"first")
                f.run(initialize=True)
                f.kernel(version, b"second")
                f.run()
                config = f.tool().active_menu().read_text()
                self.assertRegex(config, r'default_selection "[^"]+ Console \(Magnetar Server\) \[B\]"')
                self.assertIn("consoleblank=300", config)
                self.assertNotIn("(Default)", config)
                self.assertIn("NCZ-OS Rescue Partition", config)
                self.assertTrue(all("Magnetar Server" in entry[1] for entry in refresh.entries(config)))

    def test_rescue_partition_update_requires_current_disk_evidence(self):
        for mode in ("uppercase", "missing", "invalid", "mismatch", "probe-error"):
            with self.subTest(mode=mode):
                f = Fixture(self.root / mode, "amd64")
                version = f.default_versions[("next", "amd64")]
                f.kernel(version, b"first")
                f.run(initialize=True)
                self.assertIn("NCZ-OS Rescue Partition", f.tool().active_menu().read_text())
                marker = f.root / "RESCUE_READY"
                if mode == "missing":
                    marker.unlink()
                elif mode == "invalid":
                    marker.write_text("PARTUUID=invalid\n")
                elif mode == "mismatch":
                    marker.write_text(marker.read_text().replace("0002", "0003"))
                elif mode == "probe-error":
                    probe = f.tools / "lsblk"
                    f.stub("lsblk", 'if [ "$2" = PARTUUID,FSTYPE,LABEL ]; then exit 7; fi\n' + probe.read_text())
                else:
                    marker.write_text(marker.read_text().upper())
                f.kernel(version, b"updated")
                with patch.object(refresh, "log") as logged:
                    f.run()
                config = f.tool().active_menu().read_text()
                self.assertEqual(config_pairs(f.tool())[0][0], b"updated")
                self.assertIn('menuentry "NCZ-OS Rescue"', config)
                self.assertEqual("NCZ-OS Rescue Partition" in config, mode == "uppercase")
                if mode not in ("uppercase", "missing"):
                    self.assertIn("omitting rescue partition", str(logged.call_args_list))

    def test_rescue_partition_requires_matching_readiness_marker(self):
        for mode, expect in (("label", True), ("none", False)):
            with self.subTest(mode=mode):
                f = Fixture(self.root / f"rescue-{mode}", "amd64")
                if not expect:
                    (f.root / "RESCUE_READY").unlink()
                (f.root / "COMPONENTS").write_text("rescue-partition\n")
                f.kernel("7.4.0-rc3-t2-ncz", b"kernel")
                f.run(initialize=True)
                config = f.tool().active_menu().read_text()
                self.assertEqual("NCZ-OS Rescue Partition" in config, expect)
                if expect:
                    self.assertIn("root=PARTUUID=aaaaaaaa-bbbb-cccc-dddd-000000000002", config)

    SPLASH = "quiet loglevel=3 vt.global_cursor_default=0 systemd.show_status=false rd.systemd.show_status=false"

    def splash_fixture(self, name, arch, components, content=None):
        f = Fixture(self.root / name, arch)
        if content is not None:
            (f.root / "cmdline.d").mkdir()
            (f.root / "cmdline.d" / "10-splash.conf").write_text(content)
        (f.root / "COMPONENTS").write_text(components)
        return f

    def options_by_title(self, f):
        return {entry[1]: refresh.field(entry, "options")
                for entry in refresh.entries(f.tool().active_menu().read_text())}

    def test_desktop_default_entry_carries_the_splash_options(self):
        # 2026-11-22 KVM gate: the refresh dropped cmdline.d/10-splash.conf that the old 70-bootloader.sh put on the
        # default entry, so the desktop booted with console noise instead of the quiet splash
        for arch, version in (("amd64", "7.4.0-rc3-t2-ncz"), ("arm64", "7.4.0-sky1-ncz")):
            with self.subTest(arch=arch):
                f = self.splash_fixture(f"splash-{arch}", arch, "desktop\n", self.SPLASH + "\n")
                f.kernel(version, b"first")
                f.run(initialize=True)
                by = self.options_by_title(f)
                default = next(opts for title, opts in by.items() if "(Default)" in title)
                self.assertIn(self.SPLASH, default)
                for title, opts in by.items():
                    # On a fresh install the Previous entry duplicates the default pair.
                    if "(Default)" not in title and "Previous kernel" not in title:
                        self.assertNotIn("show_status=false", opts, title)
                f.kernel(version, b"second")
                f.run()
                again = self.options_by_title(f)
                default = next(opts for title, opts in again.items() if "(Default)" in title)
                self.assertIn(self.SPLASH, default)
                # A later refresh reuses the existing default entry, so its splash flags
                # must not leak into the Console or Rescue entries. The Previous kernel entry
                # is the preserved old default, so it keeps its original options.
                for title, opts in again.items():
                    if "(Default)" not in title and "Previous kernel" not in title:
                        self.assertNotIn("show_status=false", opts, title)
                        self.assertNotIn("quiet", opts.split(), title)

    def test_splash_options_are_not_added_without_a_good_file_or_on_a_headless_install(self):
        cases = (("headless", "rescue-partition\n", self.SPLASH + "\n"),
                 ("no-file", "desktop\n", None),
                 ("odd-file", "desktop\n", "quiet; echo pwned\n"))
        for name, components, content in cases:
            with self.subTest(case=name):
                f = self.splash_fixture(f"nosplash-{name}", "amd64", components, content)
                f.kernel("7.4.0-rc3-t2-ncz", b"kernel")
                f.run(initialize=True)
                for title, opts in self.options_by_title(f).items():
                    self.assertNotIn("show_status=false", opts, title)
                    self.assertNotIn("pwned", opts, title)

    def test_splash_file_with_bad_encoding_is_ignored(self):
        f = self.splash_fixture("splash-binary", "amd64", "desktop\n")
        (f.root / "cmdline.d").mkdir(exist_ok=True)
        (f.root / "cmdline.d" / "10-splash.conf").write_bytes(b"\xff\xfe\x00bad\x01")
        f.kernel("7.4.0-rc3-t2-ncz", b"kernel")
        f.run(initialize=True)
        for title, opts in self.options_by_title(f).items():
            self.assertNotIn("show_status=false", opts, title)

    def test_new_release_and_newest_selection(self):
        # Server flavour: with both contract kernels installed the stable line
        # is the default and the next line is the extra "Edge" entry.
        f = Fixture(self.root / "version", "amd64", flavour="server")
        version = f.default_versions[("next", "amd64")]
        stable = f.default_versions[("stable", "amd64")]
        f.kernel(stable, b"stable rc")
        f.kernel(version, b"rc")
        f.run(initialize=True)
        f.kernel(version, b"final")
        f.run()
        default, pairs = config_pairs(f.tool())
        self.assertEqual(default[0], b"stable rc")
        edge = next(title for title in pairs if "(Edge)" in title)
        self.assertEqual(pairs[edge][0], b"final")
        self.assertEqual(os.readlink(f.boot / "vmlinuz"), f"vmlinuz-{stable}")
        # An image without the contract default kernel (a preview release)
        # keeps the highest installed release as its default, and an in-place
        # update of that release keeps the outgoing pair as Previous.
        g = Fixture(self.root / "version-preview", "amd64", flavour="server")
        g.kernel(version, b"rc")
        g.run(initialize=True)
        g.kernel(version, b"final")
        g.run()
        default, pairs = config_pairs(g.tool())
        self.assertEqual(default[0], b"final")
        self.assertEqual(pairs["Previous kernel"][0], b"rc")
        self.assertEqual(os.readlink(g.boot / "vmlinuz"), f"vmlinuz-{version}")

    # --- rescue entries boot the RECOVERY kernel (first hardware install, 2026-11-24: on a desktop install both
    # Rescue and Rescue Partition booted the 7.4 default pair while the rescue partition carries the 7.3.5 module tree) ---
    def test_rescue_entries_use_the_recovery_kernel_on_both_flavours_and_arches(self):
        for arch in ("amd64", "arm64"):
            for flavour in ("desktop", "server"):
                with self.subTest(arch=arch, flavour=flavour):
                    f = Fixture(self.root / f"rec-{arch}-{flavour}", arch, flavour=flavour)
                    f.kernel(f.default_versions[("stable", arch)], b"recovery 7.3.5")
                    f.kernel(f.default_versions[("next", arch)], b"edge 7.4")
                    f.run(initialize=True)
                    default, pairs = config_pairs(f.tool())
                    self.assertEqual(pairs["NCZ-OS Rescue"][0], b"recovery 7.3.5")
                    self.assertEqual(pairs["NCZ-OS Rescue Partition"][0], b"recovery 7.3.5")
                    self.assertEqual(default[0], b"edge 7.4" if flavour == "desktop" else b"recovery 7.3.5")
                    self.assertEqual(pairs["Previous kernel"][0], default[0], "Previous kernel keeps the default pair")

    def test_a_carried_rescue_on_the_default_pair_moves_to_the_recovery_kernel(self):
        f = Fixture(self.root / "rec-migrate", "amd64", flavour="desktop")
        stable = f.default_versions[("stable", "amd64")]
        nxt = f.default_versions[("next", "amd64")]
        f.kernel(stable, b"recovery old")
        f.kernel(nxt, b"default old")
        f.run(initialize=True)
        tool = f.tool()
        menu = tool.active_menu()
        text = menu.read_text()
        # re-create what 1.1.6 wrote: both rescue stanzas on the DEFAULT pair, with an operator edit in the options
        default_loader = next(refresh.field(e, "loader") for e in refresh.entries(text) if "(Default)" in e[1])
        default_initrd = next(refresh.field(e, "initrd") for e in refresh.entries(text) if "(Default)" in e[1])
        for entry in refresh.entries(text):
            if entry[1] in ("NCZ-OS Rescue", "NCZ-OS Rescue Partition"):
                edited = re.sub(r"loader \S+", f"loader {default_loader}", entry[0])
                edited = re.sub(r"initrd \S+", f"initrd {default_initrd}", edited)
                if entry[1] == "NCZ-OS Rescue":
                    edited = edited.replace('options "', 'options "operator_edit=1 ', 1)
                text = text.replace(entry[0], edited)
        menu.write_text(text)
        f.run()
        default, pairs = config_pairs(f.tool())
        self.assertEqual(default[0], b"default old")
        self.assertEqual(pairs["NCZ-OS Rescue"][0], b"recovery old")
        self.assertEqual(pairs["NCZ-OS Rescue Partition"][0], b"recovery old")
        new_text = f.tool().active_menu().read_text()
        self.assertIn("operator_edit=1", new_text, "the operator's rescue options survive the rebuild")
        rescue_entry = next(e for e in refresh.entries(new_text) if e[1] == "NCZ-OS Rescue")
        self.assertIn("operator_edit=1", refresh.field(rescue_entry, "options"))
        self.assertEqual(rescue_entry[0].count("operator_edit=1"), 1)
        self.assertEqual(len([e for e in refresh.entries(new_text) if e[1] == "NCZ-OS Rescue"]), 1, "no duplicate stanza")
        # a second run changes nothing
        before = {pth: pth.stat().st_mtime_ns for pth in f.esp.rglob("*") if pth.is_file()}
        f.run()
        self.assertEqual(before, {pth: pth.stat().st_mtime_ns for pth in f.esp.rglob("*") if pth.is_file()})

    def test_rescue_falls_back_to_the_default_pair_without_the_recovery_kernel(self):
        f = Fixture(self.root / "rec-missing", "amd64", flavour="desktop")
        f.kernel(f.default_versions[("next", "amd64")], b"only 7.4")
        f.run(initialize=True)
        default, pairs = config_pairs(f.tool())
        self.assertEqual(pairs["NCZ-OS Rescue"][0], b"only 7.4")

    # --- upgrade from an earlier preview: kernels of the old release pair are installed, then the contract pair ---
    PARTITION_ID = "PARTUUID=aaaaaaaa-bbbb-cccc-dddd-000000000002\n"

    @staticmethod
    def rescue_titles(f):
        return sorted(e[1] for e in refresh.entries(f.tool().active_menu().read_text()) if "rescue" in e[1].lower())

    def previous_release(self, name, arch, flavour):
        f = Fixture(self.root / name, arch, flavour=flavour)
        suffix = "t2-ncz" if arch == "amd64" else "sky1-ncz"
        old = {"stable": f"7.3.8-{suffix}", "next": f"7.4.0-rc6-{suffix}"}
        contract = f.default_versions
        f.kernel(old["stable"], b"old stable")
        f.kernel(old["next"], b"old next")
        (f.root / "RESCUE_READY").write_text(self.PARTITION_ID + f"KVER={old['stable']}\nDEV=/dev/fake3\n")
        f.default_versions = {(line, arch): old[line] for line in ("stable", "next")}
        for line in ("stable", "next"):
            other = "arm64" if arch == "amd64" else "amd64"
            f.default_versions[(line, other)] = contract[(line, other)]
        f.run(initialize=True)
        f.default_versions = contract
        return f, old

    def test_upgrade_from_an_earlier_release_moves_the_default_and_keeps_every_rescue_entry(self):
        for arch in ("amd64", "arm64"):
            for flavour, line in (("desktop", "next"), ("server", "stable")):
                with self.subTest(arch=arch, flavour=flavour):
                    f, old = self.previous_release(f"up-{arch}-{flavour}", arch, flavour)
                    default, pairs = config_pairs(f.tool())
                    self.assertEqual(default[0], f"old {line}".encode())
                    self.assertEqual(pairs["NCZ-OS Rescue Partition"][0], b"old stable")
                    titles = self.rescue_titles(f)
                    # The writer runs with the new contract before a new kernel is there.
                    f.run()
                    default, pairs = config_pairs(f.tool())
                    self.assertEqual(default[0], f"old {line}".encode(), "the default stays on its line")
                    self.assertEqual(self.rescue_titles(f), titles)
                    f.kernel(f.default_versions[("stable", arch)], b"new stable")
                    f.run()
                    self.assertEqual(self.rescue_titles(f), titles)
                    f.kernel(f.default_versions[("next", arch)], b"new next")
                    f.run()
                    default, pairs = config_pairs(f.tool())
                    self.assertEqual(default[0], f"new {line}".encode())
                    self.assertEqual(pairs["Previous kernel"][0], f"old {line}".encode())
                    self.assertEqual(pairs["NCZ-OS Rescue"][0], b"new stable")
                    self.assertEqual(pairs["NCZ-OS Rescue Partition"][0], b"old stable")
                    self.assertEqual(self.rescue_titles(f), titles)
                    # Removing the old kernel package leaves the partition entry on its ESP pair.
                    release = old["stable"]
                    (f.boot / f"vmlinuz-{release}").unlink()
                    (f.boot / f"initrd.img-{release}").unlink()
                    if arch == "amd64":
                        (f.info / f"linux-image-{release}.list").unlink()
                        (f.info / f"linux-image-{release}.md5sums").unlink()
                    else:
                        listing = f.info / "linux-image-cixmini.list"
                        listing.write_text(listing.read_text().replace(f"/boot/vmlinuz-{release}\n", ""))
                    f.run()
                    self.assertEqual(config_pairs(f.tool())[1]["NCZ-OS Rescue Partition"][0], b"old stable")

    def test_rescue_partition_entry_returns_to_the_kernel_of_its_modules(self):
        f, old = self.previous_release("part-return", "amd64", "desktop")
        stable = f.default_versions[("stable", "amd64")]
        f.kernel(stable, b"new stable")
        marker = f.root / "RESCUE_READY"
        recorded = marker.read_text()
        # An earlier writer moved the entry to the recovery kernel.
        marker.write_text(self.PARTITION_ID)
        f.run()
        self.assertEqual(config_pairs(f.tool())[1]["NCZ-OS Rescue Partition"][0], b"new stable")
        marker.write_text(recorded)
        f.run()
        self.assertEqual(config_pairs(f.tool())[1]["NCZ-OS Rescue Partition"][0], b"old stable")
        before = {p: p.stat().st_mtime_ns for p in f.esp.rglob("*") if p.is_file()}
        f.run()
        self.assertEqual(before, {p: p.stat().st_mtime_ns for p in f.esp.rglob("*") if p.is_file()})

    def test_interim_default_follows_the_series_of_the_current_default(self):
        versions = ["7.40.0-t2-ncz", "7.4.0-rc7-t2-ncz", "7.4.0-rc6-t2-ncz", "7.3.9-t2-ncz", "7.3.8-t2-ncz"]
        def entry(title):
            return refresh.entries(refresh.stanza(title, "/a", "/b", "root=x"))[0]
        for title, expected in (("NCZ-OS 7.3.8-t2-ncz (Default) [A]", "7.3.9-t2-ncz"),
                                ("NCZ-OS 7.4.0-rc6-t2-ncz (Default) [B]", "7.4.0-rc7-t2-ncz"),
                                ("NCZ-OS 7.3.8-t2-ncz Console [A]", "7.3.9-t2-ncz"),
                                ("NCZ-OS 6.1.0-t2-ncz (Default) [A]", "7.40.0-t2-ncz"),
                                ("Something else", "7.40.0-t2-ncz")):
            with self.subTest(title=title):
                self.assertEqual(refresh.Refresh.interim_default(entry(title), versions), expected)
        self.assertEqual(refresh.Refresh.interim_default(None, versions), versions[0])

    # --- graphical installed menu (first hardware install, 2026-11-24: no icons/ or themes/ on the ESP, so rEFInd
    # forced textonly; the installed refind.conf also lacked `resolution max` / `use_graphics_for`) ---
    @staticmethod
    def add_graphics(f):
        icons = f.assets / "icons"
        icons.mkdir(parents=True, exist_ok=True)
        for name in ("boot_linux.png", "os_linux.png", "func_about.png"):
            (icons / name).write_bytes(b"png " + name.encode())
        theme = f.assets / "themes" / "cygnus"
        theme.mkdir(parents=True, exist_ok=True)
        (theme / "theme.conf").write_text("banner themes/cygnus/background-1920x1080.png\nbanner_scale fillscreen\n")
        for name in ("background-1920x1080.png", "os_ncz.png", "selection_big.png", "selection_small.png"):
            (theme / name).write_bytes(b"png " + name.encode())

    def test_graphical_preamble_icons_and_theme_on_both_architectures(self):
        for arch in ("amd64", "arm64"):
            with self.subTest(arch=arch):
                f = Fixture(self.root / f"gfx-{arch}", arch)
                self.add_graphics(f)
                f.kernel(f.default_versions[("stable", arch)], b"gfx stable")
                f.kernel(f.default_versions[("next", arch)], b"gfx kernel")
                f.run(initialize=True)
                tool = f.tool()
                menu = tool.active_menu().read_text().splitlines()
                self.assertIn("resolution max", menu)
                self.assertIn("use_graphics_for linux,grub", menu)
                self.assertFalse([line for line in menu if line.strip().startswith("textonly")])
                self.assertEqual([line for line in menu if line.startswith("resolution")], ["resolution max"])
                self.assertTrue((f.esp / "EFI/BOOT/icons/boot_linux.png").is_file())
                self.assertTrue((f.esp / "EFI/BOOT/themes/cygnus/theme.conf").is_file())
                self.assertTrue((f.esp / "EFI/BOOT/themes/cygnus/background-1920x1080.png").is_file())
                self.assertEqual(tool.config.read_text(),
                                 "include ncz/a/menu.conf\ninclude ncz/b/menu.conf\n\ninclude themes/cygnus/theme.conf\n")
                # the entries the operator relies on are all still there
                titles = [entry[1] for entry in refresh.entries(tool.active_menu().read_text())]
                for wanted in ("(Default)", "(Stable)", "Previous kernel", "NCZ-OS Rescue", "NCZ-OS Rescue Partition"):
                    self.assertTrue(any(wanted in title for title in titles) or wanted == "NCZ-OS Rescue Partition", (wanted, titles))
                before = {p: p.stat().st_mtime_ns for p in f.esp.rglob("*") if p.is_file()}
                f.run()
                self.assertEqual(before, {p: p.stat().st_mtime_ns for p in f.esp.rglob("*") if p.is_file()},
                                 "a second refresh rewrites nothing")

    @staticmethod
    def drawn_tools(menu, clears_defaults):
        """The tools rEFInd 0.14.2 draws for this menu. Its built-in list has 12 slots; the arm64 binary clears
        them before reading `showtools`, the x64 binary overwrites only the slots the line names."""
        slots = ["shell", "memtest", "gdisk", "apple_recovery", "windows_recovery", "mok_tool",
                 "about", "hidden_tags", "shutdown", "reboot", "firmware", "fwupdate"]
        lines = [line for line in menu.splitlines() if line.startswith("showtools")]
        assert len(lines) == 1, lines
        names = lines[0].split(None, 1)[1].split(",")
        slots = names + ([] if clears_defaults else slots[len(names):])
        # these four need no extra file on the ESP, so they are always drawn
        return [name for name in slots if name in ("about", "shutdown", "reboot", "firmware")]

    def test_the_tool_row_shows_each_tool_once(self):
        wanted = ["reboot", "shutdown", "firmware"]
        for arch in ("amd64", "arm64"):
            with self.subTest(arch=arch):
                f = Fixture(self.root / f"tools-{arch}", arch)
                self.add_graphics(f)
                f.kernel(f.default_versions[("stable", arch)], b"tools stable")
                f.kernel(f.default_versions[("next", arch)], b"tools kernel")
                f.run(initialize=True)
                fresh = f.tool().active_menu().read_text()
                self.assertEqual(self.drawn_tools(fresh, arch == "arm64"), wanted)
                if arch == "arm64":
                    self.assertIn("showtools reboot,shutdown,firmware\n", fresh)
                    continue
                # a menu written by an earlier version is corrected in place, once
                menu = f.tool().active_menu()
                old = re.sub(r"(?m)^showtools .*$", "showtools reboot,shutdown,firmware", fresh)
                self.assertEqual(self.drawn_tools(old, False), wanted + ["about", "shutdown", "reboot", "firmware"])
                menu.write_text(old)
                f.run()
                self.assertEqual(self.drawn_tools(f.tool().active_menu().read_text(), False), wanted)
                before = {p: p.stat().st_mtime_ns for p in f.esp.rglob("*") if p.is_file()}
                f.run()
                self.assertEqual(before, {p: p.stat().st_mtime_ns for p in f.esp.rglob("*") if p.is_file()},
                                 "a second refresh rewrites nothing")

    def test_an_operator_tool_row_keeps_its_choice(self):
        tool = Fixture(self.root / "tools-operator", "amd64").tool()
        self.assertEqual(tool.with_tool_row("timeout 3\nshowtools about\nscanfor manual\n"),
                         "timeout 3\nshowtools about" + ",gptsync" * 11 + "\nscanfor manual\n")
        for kept in ("#showtools reboot\n", "showtools\n", "showtools " + ",".join(["about"] * 12) + "\n", "timeout 3\n"):
            self.assertEqual(tool.with_tool_row(kept), kept)

    def test_every_ncz_entry_names_the_branded_icon(self):
        """Operator 2026-11-25: the installed menu showed the stock penguin
        because no NCZ entry named an `icon`, so rEFInd guessed the OS from the
        loader path. Every generated NCZ entry must name the branded file, at a
        path rEFInd resolves to a file that is really on the ESP."""
        for arch in ("amd64", "arm64"):
            with self.subTest(arch=arch):
                f = Fixture(self.root / f"icon-{arch}", arch)
                self.add_graphics(f)
                f.kernel(f.default_versions[("stable", arch)], b"icon stable")
                f.kernel(f.default_versions[("next", arch)], b"icon kernel")
                # A rescue image makes the extra RESCUE <suffix> entry appear.
                f.rescue.write_bytes(b"icon rescue")
                (f.esp / "initrd.img-known-rescue").write_bytes(b"icon rescue initrd")
                f.run(initialize=True)
                tool = f.tool()
                icon = tool.icon()
                self.assertEqual(icon, "/EFI/BOOT/themes/cygnus/os_ncz.png")
                # the file the entry names must exist on the ESP (relative to the
                # ESP root: an absolute icon path is ESP-root absolute)
                self.assertTrue((f.esp / icon.lstrip("/")).is_file())
                menu = tool.active_menu().read_text()
                entries = refresh.entries(menu)
                self.assertEqual(len(entries), 7, [e[1] for e in entries])
                for entry in entries:
                    self.assertEqual(refresh.field(entry, "icon"), icon, entry[1])
                    self.assertNotRegex(refresh.field(entry, "icon"),
                                        r"(^|/)icons/os_[a-z0-9]+\.png$", entry[1])
                # and a second refresh keeps them (no churn, no drift)
                before = {p: p.stat().st_mtime_ns for p in f.esp.rglob("*") if p.is_file()}
                f.run()
                self.assertEqual(before, {p: p.stat().st_mtime_ns for p in f.esp.rglob("*") if p.is_file()})
                for entry in refresh.entries(tool.active_menu().read_text()):
                    self.assertEqual(refresh.field(entry, "icon"), icon, entry[1])

    def test_branded_icon_falls_back_to_the_carried_value_without_the_theme_icon(self):
        # Without themes/cygnus/os_ncz.png nothing is staged, so self.icon() is
        # empty: an installed text/plain menu must keep whatever icon it had and
        # must never name a file that is not on the ESP.
        f = Fixture(self.root / "icon-fallback", "amd64")
        f.kernel(f.default_versions[("next", "amd64")], b"plain icon")
        f.run(initialize=True)
        tool = f.tool()
        self.assertEqual(tool.icon(), "")
        menu = tool.active_menu().read_text()
        self.assertNotIn("    icon ", menu)
        custom = f.esp / "EFI/BOOT/custom.png"
        custom.write_bytes(b"custom icon")
        # an operator-staged icon on the default entry survives a refresh
        for entry in refresh.entries(menu):
            if "(Default)" in entry[1]:
                edited = re.sub(r"(loader \S+\n)", r"\1    icon /EFI/BOOT/custom.png\n", entry[0], count=1)
                menu = menu.replace(entry[0], edited)
        tool.active_menu().write_text(menu)
        f.run()
        default = next(e for e in refresh.entries(tool.active_menu().read_text()) if "(Default)" in e[1])
        self.assertEqual(refresh.field(default, "icon"), "/EFI/BOOT/custom.png")

    def test_carried_rescue_icons_preserve_existing_files_without_branding(self):
        f = Fixture(self.root / "rescue-icons", "amd64")
        f.kernel(f.default_versions[("next", "amd64")], b"plain")
        f.run(initialize=True)
        tool = f.tool()
        (f.esp / "EFI/BOOT/rescue.png").write_bytes(b"rescue icon")
        menu = tool.active_menu().read_text()
        for entry in refresh.entries(menu):
            if entry[1] in ("NCZ-OS Rescue", "NCZ-OS Rescue Partition"):
                path = "/EFI/BOOT/rescue.png" if entry[1] == "NCZ-OS Rescue" else "/EFI/BOOT/missing.png"
                menu = menu.replace(entry[0], re.sub(r"(initrd \S+\n)", rf"\1    icon {path}\n", entry[0], count=1))
        rescue = next(e for e in refresh.entries(menu) if e[1] == "NCZ-OS Rescue")
        manual = rescue[0].replace('"NCZ-OS Rescue"', '"Manual entry"')
        menu += manual + "\n"
        tool.active_menu().write_text(menu)
        f.run()
        entries = {entry[1]: entry for entry in refresh.entries(tool.active_menu().read_text())}
        self.assertEqual(refresh.field(entries["NCZ-OS Rescue"], "icon"), "/EFI/BOOT/rescue.png")
        self.assertEqual(refresh.field(entries["NCZ-OS Rescue Partition"], "icon"), "")
        self.assertEqual(entries["Manual entry"][0], manual)
        before = tool.active_menu().read_text()
        f.run()
        self.assertEqual(tool.active_menu().read_text(), before)
        self.add_graphics(f)
        f.run()
        entries = {entry[1]: entry for entry in refresh.entries(tool.active_menu().read_text())}
        for title in ("NCZ-OS Rescue", "NCZ-OS Rescue Partition"):
            self.assertEqual(refresh.field(entries[title], "icon"), tool.icon())
        self.assertEqual(entries["Manual entry"][0], manual)

    def test_missing_carried_default_icon_is_dropped(self):
        f = Fixture(self.root / "missing-default-icon", "amd64")
        f.kernel(f.default_versions[("next", "amd64")], b"plain")
        f.run(initialize=True)
        tool = f.tool()
        menu = tool.active_menu().read_text()
        default = next(e for e in refresh.entries(menu) if "(Default)" in e[1])
        edited = re.sub(r"(loader \S+\n)", r"\1    icon /EFI/BOOT/missing.png\n", default[0], count=1)
        tool.active_menu().write_text(menu.replace(default[0], edited))
        f.run()
        default = next(e for e in refresh.entries(tool.active_menu().read_text()) if "(Default)" in e[1])
        self.assertEqual(refresh.field(default, "icon"), "")

    def test_without_graphics_assets_the_menu_is_unchanged(self):
        f = Fixture(self.root / "nogfx", "amd64")
        f.kernel(f.default_versions[("next", "amd64")], b"plain")
        f.run(initialize=True)
        tool = f.tool()
        menu = tool.active_menu().read_text()
        self.assertNotIn("resolution", menu)
        self.assertNotIn("use_graphics_for", menu)
        self.assertEqual(tool.config.read_text(), "include ncz/a/menu.conf\ninclude ncz/b/menu.conf\n")
        self.assertFalse((f.esp / "EFI/BOOT/icons").exists())
        self.assertFalse((f.esp / "EFI/BOOT/themes").exists())

    def test_an_installed_text_menu_is_upgraded_in_place(self):
        f = Fixture(self.root / "upgrade-gfx", "amd64")
        version = f.default_versions[("next", "amd64")]
        f.kernel(version, b"upgrade")
        f.run(initialize=True)                      # a menu written by the version that shipped no graphics
        tool = f.tool()
        self.assertEqual(tool.config.read_text(), "include ncz/a/menu.conf\ninclude ncz/b/menu.conf\n")
        menu = tool.active_menu()
        menu.write_text(menu.read_text().replace("timeout 10\n", "timeout 10\ntextonly\nresolution 1920 1080\n", 1))
        self.add_graphics(f)                        # the package upgrade now ships icons and the theme
        f.run()
        tool = f.tool()
        text = tool.active_menu().read_text().splitlines()
        self.assertEqual([line for line in text if line.startswith("resolution")], ["resolution max"])
        self.assertFalse([line for line in text if line.strip() == "textonly"])
        self.assertIn("use_graphics_for linux,grub", text)
        self.assertTrue((f.esp / "EFI/BOOT/icons/boot_linux.png").is_file())
        self.assertIn("include themes/cygnus/theme.conf", tool.config.read_text())
        self.assertEqual(tool.config.read_text().count("include ncz/"), 2)
        # an unthemed pointer from the previous version is accepted, not rejected as legacy
        tool.config.write_text(tool.plain_pointer)
        f.run()
        self.assertIn("include themes/cygnus/theme.conf", f.tool().config.read_text())

    def test_a_foreign_pointer_is_still_refused(self):
        f = Fixture(self.root / "foreign", "amd64")
        f.kernel(f.default_versions[("next", "amd64")], b"foreign")
        f.run(initialize=True)
        tool = f.tool()
        tool.config.write_text("timeout 5\nmenuentry hand-written {}\n")
        self.add_graphics(f)
        with self.assertRaises(ValueError):
            tool.run()

    def test_directives_pointer_and_rescue_bytes_across_both_switches(self):
        f = Fixture(self.root / "slots", "amd64", flavour="server")
        version = f.default_versions[("next", "amd64")]
        stable = f.default_versions[("stable", "amd64")]
        f.kernel(stable, b"stable known")
        f.kernel(version, b"known good")
        f.run(initialize=True)
        tool = f.tool()
        pointer = tool.config.read_bytes()
        stamp = tool.config.stat().st_mtime_ns
        with tool.active_menu().open("a") as menu:
            menu.write("spoof_osx_version 10.9\n")
        def rescues():
            return [entry[0].encode() for entry in refresh.entries(tool.active_menu().read_text())
                    if entry[1] in {"NCZ-OS Rescue", "NCZ-OS Rescue Partition"}]
        expected = rescues()
        self.assertEqual(len(expected), 2)
        # Server flavour: the stable default pair never moves; the updated
        # next-line payloads land in the extra "Edge" entry across the switches.
        for slot, kernel in (("b", b"second"), ("a", b"third")):
            f.kernel(version, kernel)
            f.run()
            self.assertEqual(tool.active_menu(), tool.menu(slot))
            self.assertIn("spoof_osx_version 10.9", tool.active_menu().read_text().splitlines())
            self.assertEqual(rescues(), expected)
            self.assertEqual(tool.config.read_bytes(), pointer)
            self.assertEqual(tool.config.stat().st_mtime_ns, stamp)
            default, pairs = config_pairs(tool)
            self.assertEqual(default[0], b"stable known")
            edge = next(title for title in pairs if "(Edge)" in title)
            self.assertEqual(pairs[edge][0], kernel)
            self.assertEqual(pairs["Previous kernel"][0], b"stable known")
            self.assertEqual(pairs["NCZ-OS Rescue"][0], b"stable known")

    def test_pointer_parses_both_slots(self):
        f = Fixture(self.root / "parse", "amd64", flavour="server")
        version = f.default_versions[("next", "amd64")]
        stable = f.default_versions[("stable", "amd64")]
        f.kernel(stable, b"stable parse")
        tool = f.tool()
        for slot, payload in (("a", b"first"), ("b", b"second"), ("a", b"third")):
            f.kernel(version, payload)
            f.run(initialize=not tool.config.exists())
            vacant = next(tool.menu(name) for name in tool.slots if name != slot)
            self.assertEqual(vacant.read_text(), tool.vacant)
            titles, messages = parse_refind(tool.config)
            self.assertEqual(messages, [])
            self.assertEqual(titles, [entry[1] for entry in refresh.entries(tool.menu(slot).read_text())])
        vacant.write_text("include nested.conf\n")
        self.assertEqual(parse_refind(tool.config), (titles, []))
        vacant.write_text("")
        self.assertEqual(parse_refind(tool.config), (titles, []))
        vacant.unlink()
        self.assertEqual(parse_refind(tool.config)[1], ["Configuration file 'menu.conf' missing!"])
        f.run()
        self.assertEqual(vacant.read_text(), tool.vacant)

    def test_tight_esp_retry_after_kill(self):
        f = Fixture(self.root / "tight", "amd64", flavour="server")
        version = f.default_versions[("next", "amd64")]
        stable = f.default_versions[("stable", "amd64")]
        f.kernel(stable, b"stable tight")
        f.kernel(version, b"old")
        self.add_graphics(f)
        nested = f.assets / "themes/cygnus/nested"
        nested.mkdir()
        (nested / "extra.png").write_bytes(b"x" * 5000)
        f.run(initialize=True)
        (f.esp / "EFI/BOOT/icons/subdir").mkdir()
        tool = f.tool()
        block = 4096

        def blocks_used():
            return sum((path.stat().st_size + block - 1) // block
                       for path in f.esp.rglob("*") if path.is_file())

        graphics = [path for path in f.esp.rglob("*") if path.is_file()
                    and ("icons" in path.parts or "themes" in path.parts)]
        self.assertIn(f.esp / "EFI/BOOT/themes/cygnus/nested/extra.png", graphics)
        self.assertEqual(set(graphics), {dest for dest, _ in tool.graphics_assets()})
        retry_blocks = sum((size + block - 1) // block + 2
                           for size in (len(b"new"), len(b"new initrd"),
                                        len(tool.active_menu().read_bytes()) + 1024, len(tool.vacant)))
        capacity = blocks_used() + retry_blocks

        def statvfs(_path):
            free = capacity - blocks_used()
            return os.statvfs_result((block, block, capacity, free, free, 1, 0, 0, 0, 255))

        f.kernel(version, b"new")
        rename = Path.rename

        def kill_after_first_payload(source, dest):
            published = rename(source, dest)
            # Kill right after the first PUBLISHED payload (esp/ncz/<gen>/...),
            # before its byte-identical sibling lands. The asset placements
            # (icons/, themes/) and the menu renames are not that point.
            if Path(dest).parent.parent.name == "ncz":
                os.kill(os.getpid(), signal.SIGKILL)
            return published

        def edge_payload():
            _, pairs = config_pairs(tool)
            edge = next(title for title in pairs if "(Edge)" in title)
            return pairs[edge][0]

        with patch.object(refresh.os, "statvfs", side_effect=statvfs):
            pid = os.fork()
            if pid == 0:
                try:
                    with patch.object(Path, "rename", kill_after_first_payload):
                        f.run()
                finally:
                    os._exit(1)
            self.assertEqual(os.waitstatus_to_exitcode(os.waitpid(pid, 0)[1]), -signal.SIGKILL)
            self.assertLess(statvfs(f.esp).f_bavail, retry_blocks)
            self.assertTrue(list(f.esp.rglob("*.ncz-stage")))
            self.assertEqual(config_pairs(tool)[0][0], b"stable tight")
            self.assertEqual(edge_payload(), b"old")
            f.run()
            # The retry still runs on a tight ESP: the killed run's generation
            # is still allocated, so the recovery only fits once the stale
            # generation is pruned. The free space stays under the derived
            # retry budget, not under a hard-coded constant.
            self.assertLess(statvfs(f.esp).f_bavail, retry_blocks)
        self.assertEqual(config_pairs(tool)[0][0], b"stable tight")
        self.assertEqual(edge_payload(), b"new")
        self.assertFalse(list(f.esp.rglob("*.ncz-stage")))

    def test_staging_error_cleans_temps(self):
        f = Fixture(self.root / "cleanup", "amd64", flavour="server")
        version = f.default_versions[("next", "amd64")]
        f.kernel(f.default_versions[("stable", "amd64")], b"stable cleanup")
        f.kernel(version, b"new")
        with patch.object(refresh, "flush", side_effect=OSError("flush failed")):
            with self.assertRaisesRegex(OSError, "flush failed"):
                f.run(initialize=True)
        self.assertFalse(list(f.esp.rglob("*.ncz-stage")))

    def test_removed_dkms_package_does_not_block_refresh(self):
        f = Fixture(self.root / "removed-dkms", "amd64", flavour="server")
        version = f.default_versions[("next", "amd64")]
        stable = f.default_versions[("stable", "amd64")]
        f.kernel(stable, b"stable dkms")
        f.kernel(version, b"new")
        (f.info / "dkms.list").touch()
        f.stub("dpkg-query", f"""case "$2:$3" in
            '-f=${{Status}}:dkms') echo 'deinstall ok config-files' ;;
            '-f=${{db:Status-Status}}:linux-image-{version}') echo installed ;;
            '-f=${{db:Status-Status}}:linux-image-{stable}') echo installed ;;
            *) exit 1 ;;
        esac""")
        original_which = shutil.which
        with patch.object(shutil, "which", side_effect=lambda name: None if name == "dkms" else original_which(name)):
            f.run(initialize=True)
        # Server flavour: the stable line is the default even though the next
        # line is the newer release; the removed dkms package must not block it.
        self.assertEqual(config_pairs(f.tool())[0][0], b"stable dkms")

    def test_initramfs_only_update_keeps_outgoing_pair(self):
        f = Fixture(self.root / "initramfs", "arm64", flavour="server")
        version = f.default_versions[("next", "arm64")]
        stable = f.default_versions[("stable", "arm64")]
        # Server boots the stable line: rebuild the DEFAULT line's initramfs
        # so the outgoing pair is kept as Previous.
        f.kernel(stable, b"same kernel")
        f.kernel(version, b"edge payload")
        f.run(initialize=True)
        (f.boot / f"initrd.img-{stable}").write_bytes(b"rebuilt initrd")
        f.run()
        default, pairs = config_pairs(f.tool())
        self.assertEqual(default, (b"same kernel", b"rebuilt initrd"))
        self.assertEqual(pairs["Previous kernel"], (b"same kernel", b"same kernel initrd"))

    def test_legacy_menu_stays_bootable(self):
        f = Fixture(self.root / "legacy", "amd64")
        tool = f.tool()
        tool.config.parent.mkdir(parents=True)
        old_menu = 'menuentry "Current" {\n}\nspoof_osx_version 10.9\n'
        tool.config.write_text(old_menu)
        with self.assertRaisesRegex(ValueError, "supervised ESP migration"):
            f.run()
        self.assertEqual(tool.config.read_text(), old_menu)

    def test_full_hash_and_dkms_fail_before_menu_change(self):
        f = Fixture(self.root / "failure", "arm64", flavour="server")
        version = f.default_versions[("next", "arm64")]
        stable = f.default_versions[("stable", "arm64")]
        f.kernel(stable, b"stable failure")
        f.kernel(version, b"old")
        f.run(initialize=True)
        before = f.tool().config.read_bytes()
        f.kernel(version, b"new")
        with patch.object(refresh.os, "statvfs", return_value=os.statvfs_result((4096, 4096, 1, 0, 0, 1, 0, 0, 0, 255))):
            with self.assertRaisesRegex(ValueError, "insufficient free space"):
                f.run()
        (f.tools / "dkms").unlink()
        (f.info / "display-dkms.list").touch()
        f.stub("dpkg-query", """case "$2:$3" in
            '-f=${Status}:display-dkms') echo 'install ok installed' ;;
            '-f=${db:Status-Status}:linux-image-cixmini') echo installed ;;
            *) exit 1 ;;
        esac""")
        original_which = shutil.which
        with patch.object(refresh.shutil, "which", side_effect=lambda name: None if name == "dkms" else original_which(name)):
            with self.assertRaisesRegex(ValueError, "dkms command missing"):
                f.run()
        f.dkms_ready(False)
        with self.assertRaisesRegex(ValueError, "DKMS not installed"):
            f.run()
        dkms_conf = f.root / "dkms/unbuilt/1/source/dkms.conf"
        dkms_conf.parent.mkdir(parents=True)
        dkms_conf.write_text('AUTOINSTALL="yes"\n')
        f.stub("dkms", 'if [ "$#" = 1 ]; then echo "unbuilt/1: added"; fi')
        with self.assertRaisesRegex(ValueError, "DKMS not installed.*unbuilt"):
            f.run()
        f.dkms_ready(True)
        (f.boot / "vmlinuz").unlink()
        (f.boot / "vmlinuz").write_bytes(b"old")
        with self.assertRaisesRegex(ValueError, "does not match the packaged"):
            f.run()
        # Server boots the stable line: the symlink must carry the stable
        # bytes, and tampering the stable package kernel must fail the gate.
        (f.boot / "vmlinuz").write_bytes(b"stable failure")
        (f.boot / f"vmlinuz-{stable}").write_bytes(b"tampered")
        with self.assertRaisesRegex(ValueError, "does not match the installed package"):
            f.run()
        self.assertEqual(f.tool().config.read_bytes(), before)

    def test_dkms_status_tokens(self):
        f = Fixture(self.root / "dkms-status", "amd64")
        config = f.root / "dkms/name/1.0/source/dkms.conf"
        config.parent.mkdir(parents=True)
        config.write_text('AUTOINSTALL="yes"\n')
        version = "6.12.0"
        statuses = {
            "installed": True,
            "installed (Original modules exist)": True,
            "installed (WARNING! Diff between built and installed module!)": True,
            "installed, signed": True,
            "built": False,
            "added": False,
            "broken": False,
            "": False,
        }
        fixture_path = str(f.tools) + os.pathsep + os.environ["PATH"]
        for state, ready in statuses.items():
            with self.subTest(state=state), patch.dict(os.environ, PATH=fixture_path):
                line = f"name/1.0, {version}, x86_64: {state}"
                with patch.object(refresh, "command", return_value=line):
                    if ready:
                        f.tool().check_dkms(version)
                    else:
                        with self.assertRaisesRegex(ValueError, "DKMS not installed.*name"):
                            f.tool().check_dkms(version)
                if ready:
                    config.unlink()
                    with patch.object(refresh, "command", side_effect=[line, ""]):
                        with self.assertRaisesRegex(ValueError, "DKMS not installed.*name"):
                            f.tool().check_dkms(version)
                    config.write_text('AUTOINSTALL="yes"\n')

    def test_efi_repair_preserves_present_and_protected_entries(self):
        f = Fixture(self.root / "efi-repair", "amd64", flavour="server")
        version = f.default_versions[("next", "amd64")]
        f.kernel(f.default_versions[("stable", "amd64")], b"stable efi")
        f.kernel(version, b"kernel")
        listing = f.root / "efi-listing"
        actions = f.root / "efi-actions"
        stale = "aaaaaaaa-bbbb-cccc-dddd-111111111111"
        protected = "aaaaaaaa-bbbb-cccc-dddd-222222222222"
        listing.write_text(
            "BootOrder: 0001,0002,0003,0004,0005,0006\nBootNext: 0003\n"
            "Boot0001* NCZ-OS\t"
            r"PciRoot(0)/HD(1,GPT,abcd-1234,10,20)/File(\EFI\BOOT\BOOTX64.EFI)" + "\n"
            f"Boot0002* NCZ-OS HD(1,GPT,{stale},10,20)/File(path)\n"
            f"Boot0003* NCZ-OS HD(1,GPT,{protected},10,20)/File(path)\n"
            f"Boot0004* Other HD(1,GPT,{stale},10,20)/File(path)\n"
            f"Boot0005* NCZ-OS Rescue\tHD(1,GPT,{stale},10,20)/File(path)\n"
            f"Boot0006* NCZ-OS Recovery HD(1,GPT,{stale},10,20)/File(path)\n"
        )
        f.stub("efibootmgr", f"""
if [ "$1" = -v ]; then cat '{listing}'; else printf '%s\n' "$*" >> '{actions}'; fi
""")
        f.run(initialize=True)
        self.assertFalse(actions.exists())

    def test_efi_repair_creates_entry_when_only_rescue_label_matches_loader(self):
        f = Fixture(self.root / "efi-rescue-label", "amd64", flavour="server")
        version = f.default_versions[("next", "amd64")]
        f.kernel(f.default_versions[("stable", "amd64")], b"stable efi")
        f.kernel(version, b"kernel")
        f.log.write_text(
            r"Boot0001* NCZ-OS Rescue HD(1,GPT,abcd-1234,10,20)/File(\EFI\BOOT\BOOTX64.EFI)" + "\n"
        )
        f.run(initialize=True)
        self.assertIn("Boot0001 NCZ-OS HD(", f.log.read_text())

    def test_adoption_keeps_edited_files(self):
        known = "/usr/local/sbin/ncz-refind-refresh"
        # The fixture models a shipped Preview 4 artifact: its bytes must stay
        # identical to a revision listed in pr4.sha256 (a1a471eb..., revision
        # ceae9800ad0e). Adoption removes only listed byte matches, so any edit
        # to the fixture turns the "known" file below into an unknown one.
        old = FIXTURE_REFRESH.read_bytes()
        # Precondition 1: the fixture must hash to the pinned shipped revision.
        # Fail here, naming the expected and actual hashes, the moment a rename
        # sweep or a comment tweak drifts it off the shipped bytes.
        old_hash = hashlib.sha256(old).hexdigest()
        self.assertEqual(
            old_hash,
            FIXTURE_REFRESH_SHA256,
            f"{FIXTURE_REFRESH.relative_to(REPO)} hashes to {old_hash}, not the "
            f"pinned shipped revision {FIXTURE_REFRESH_SHA256}; the fixture must "
            "stay byte-identical to the Preview 4 pr4.sha256 artifact "
            "(revision ceae9800ad0e). Restore it, do not edit it.",
        )
        # Precondition 2: that exact hash must be listed for `known` in
        # pr4.sha256 -- the table adopt() consults. If the shipped record ever
        # drops the row, fail with the pin pointed out rather than as a
        # confusing "known file was not removed" assertion below.
        table = (SOURCE / "pr4.sha256").read_text().splitlines()
        listed = any(
            len(line.split()) >= 2 and line.split()[0] == known and line.split()[1] == old_hash
            for line in table
            if line and not line.lstrip().startswith("#")
        )
        self.assertTrue(
            listed,
            f"fixture {known} sha256 {old_hash} is not listed in pr4.sha256; "
            "the fixture must stay byte-identical to a shipped Preview 4 revision",
        )
        known_file = self.root / known.lstrip("/")
        known_file.parent.mkdir(parents=True)
        known_file.write_bytes(old)
        edited = self.root / "usr/local/sbin/ncz-refind-refresh-amd64"
        edited.write_bytes(b"edited")
        env = dict(os.environ, NCZ_ADOPT_ROOT=str(self.root), NCZ_ADOPT_TABLE=str(SOURCE / "pr4.sha256"))
        subprocess.run([SOURCE / "adopt", "local"], env=env, check=True)
        self.assertFalse(known_file.exists())
        self.assertEqual(edited.read_bytes(), b"edited")
        note = self.root / "var/lib/ncz/esp-refresh-drift"
        self.assertIn("/usr/local/sbin/ncz-refind-refresh-amd64", note.read_text())
        wrapper = self.root / "usr/lib/cixmini/cixmini-update-bootloader"
        wrapper.parent.mkdir(parents=True)
        wrapper.write_bytes(b"edited package path")
        subprocess.run([SOURCE / "adopt", "save"], env=env, check=True)
        saved = self.root / "var/lib/ncz/esp-refresh-adoption" / wrapper.relative_to(self.root)
        self.assertEqual(saved.read_bytes(), b"edited package path")
        wrapper.unlink()
        subprocess.run([SOURCE / "adopt", "restore"], env=env, check=True)
        self.assertEqual(wrapper.read_bytes(), b"edited package path")
        self.assertFalse(saved.exists())
        self.assertIn("/usr/lib/cixmini/cixmini-update-bootloader", note.read_text())

    def test_adoption_keeps_saved_copy_when_restore_verification_fails(self):
        path = Path("usr/lib/cixmini/cixmini-update-bootloader")
        saved = self.root / "var/lib/ncz/esp-refresh-adoption" / path
        saved.parent.mkdir(parents=True)
        saved.write_bytes(b"edited package path")
        fixture_bin = self.root / "bin"
        fixture_bin.mkdir()
        cp = fixture_bin / "cp"
        cp.write_text('#!/bin/sh\nprintf interrupted > "$4"\n')
        cp.chmod(0o755)
        env = dict(os.environ, NCZ_ADOPT_ROOT=str(self.root),
                   NCZ_ADOPT_TABLE=str(SOURCE / "pr4.sha256"),
                   PATH=str(fixture_bin) + os.pathsep + os.environ["PATH"])
        result = subprocess.run([SOURCE / "adopt", "restore"], env=env)
        self.assertEqual(result.returncode, 1)
        self.assertEqual(saved.read_bytes(), b"edited package path")

    def test_adoption_continues_after_checksum_read_failure(self):
        paths = ("usr/local/sbin/first", "usr/local/sbin/second")
        for path in paths:
            file = self.root / path
            file.parent.mkdir(parents=True, exist_ok=True)
            file.write_bytes(path.encode())
        table = self.root / "table"
        table.write_text("".join(f"/{path} {refresh.digest(self.root / path)} fixture\n" for path in paths))
        fixture_bin = self.root / "bin"
        fixture_bin.mkdir()
        hash_script = fixture_bin / "sha256sum"
        hash_script.write_text(
            f"#!/bin/sh\nif [ \"$(cat)\" = {paths[0]} ]; then exit 1; fi\n"
            f"exec {shutil.which('sha256sum')} < {shlex.quote(str(self.root / paths[1]))}\n"
        )
        hash_script.chmod(0o755)
        env = dict(os.environ, NCZ_ADOPT_ROOT=str(self.root), NCZ_ADOPT_TABLE=str(table),
                   PATH=str(fixture_bin) + os.pathsep + os.environ["PATH"])
        subprocess.run([SOURCE / "adopt", "local"], env=env, check=True)
        self.assertTrue((self.root / paths[0]).is_file())
        self.assertFalse((self.root / paths[1]).exists())
        self.assertEqual((self.root / "var/lib/ncz/esp-refresh-drift").read_text(),
                         f"/{paths[0]} unreadable\n")

    def test_kernel_lines_fallback_resolves_the_checkout_contract(self):
        # Without NCZ_KERNEL_LINES_FILE and without an installed copy, the tool
        # must find assets/kernel/KERNEL-LINES at the REPO ROOT (not under
        # packaging/), so a checkout run never fails at startup.
        env = {k: v for k, v in os.environ.items() if k != "NCZ_KERNEL_LINES_FILE"}
        real_is_file = Path.is_file

        def no_installed_copy(path):
            if str(path) == "/usr/share/ncz-boot-refresh/KERNEL-LINES":
                return False
            return real_is_file(path)

        with patch.dict(os.environ, env, clear=True), \
                patch.object(Path, "is_file", no_installed_copy):
            path = refresh.kernel_lines_path()
        self.assertEqual(path, REAL_LINES)
        lines = refresh.KernelLines(path)
        for arch in ("amd64", "arm64"):
            self.assertNotEqual(lines.kver("stable", arch), lines.kver("next", arch))

    def test_arm64_publish_persists_the_kernel_ledgers(self):
        # record_published() must receive the staged-kernel map bound in run()
        # and durably persist it: the published baseline is what lets a later
        # in-place same-KVER upgrade be adopted instead of failing the gate.
        f = Fixture(self.root / "ledger", "arm64", flavour="server")
        version = f.default_versions[("next", "arm64")]
        stable = f.default_versions[("stable", "arm64")]
        f.kernel(stable, b"stable payload")
        f.kernel(version, b"first")
        f.run(initialize=True)
        published = f.info / "ncz-boot-refresh.published"
        expected = f.info / "ncz-boot-refresh.kernels"
        self.assertTrue(published.is_file())
        self.assertTrue(expected.is_file())

        def rows(path):
            return dict(line.split(" ", 1) for line in path.read_text().splitlines())

        self.assertEqual(rows(published)[version], refresh.digest(f.boot / f"vmlinuz-{version}"))
        self.assertEqual(rows(published)[stable], refresh.digest(f.boot / f"vmlinuz-{stable}"))
        # An in-place same-KVER upgrade is adopted against the published baseline
        # and the new bytes become the durable expectation.
        f.kernel(version, b"second")
        f.run()
        self.assertEqual(rows(published)[version], refresh.digest(f.boot / f"vmlinuz-{version}"))
        self.assertEqual(rows(expected)[version], refresh.digest(f.boot / f"vmlinuz-{version}"))

    def test_server_extra_entry_is_not_duplicated(self):
        # The branded server extra title ends "(Magnetar Server)", not "(Edge)":
        # the retention loop must still drop the old extra stanza when it was
        # rebuilt, or every refresh appends another duplicate and keeps its
        # payloads referenced on the ESP.
        f = Fixture(self.root / "server-extra", "amd64", flavour="server")
        (f.root / "MEDIUM_VARIANT").write_text("server\n")
        stable = f.default_versions[("stable", "amd64")]
        version = f.default_versions[("next", "amd64")]
        f.kernel(stable, b"stable payload")
        f.kernel(version, b"edge payload")
        f.run(initialize=True)
        f.run()
        config = f.tool().active_menu().read_text()
        extras = [entry for entry in refresh.entries(config) if "(Edge)" in entry[1]]
        self.assertEqual(len(extras), 1)
        self.assertEqual(extras[0][1], f"NCZ-OS {version} (Edge) (Magnetar Server)")
        # The dropped stanza's payloads must not linger as referenced files.
        pairs = config_pairs(f.tool())[1]
        self.assertEqual(pairs[extras[0][1]][0], b"edge payload")
        generations = {path for path in (f.esp / "ncz").iterdir() if path.is_dir()}
        f.run()
        config = f.tool().active_menu().read_text()
        self.assertEqual(len([entry for entry in refresh.entries(config) if "(Edge)" in entry[1]]), 1)
        self.assertEqual({path for path in (f.esp / "ncz").iterdir() if path.is_dir()}, generations)

    def corrupt_default_field(self, tool, field_name):
        """Drop one field line from the active menu's default stanza."""
        menu = tool.active_menu()
        text = menu.read_text()
        selection = re.search(r'^default_selection "([^"]+)"$', text, re.MULTILINE)[1]
        for entry in refresh.entries(text):
            if entry[1] == selection:
                stripped = "\n".join(line for line in entry[0].splitlines()
                                     if not line.strip().startswith(field_name))
                text = text.replace(entry[0], stripped)
        menu.write_text(text)

    def test_malformed_default_is_rebuilt_not_promoted(self):
        # A default entry whose initrd reference is gone is malformed
        # (old_triple is None): it must be rebuilt from the staged pair with
        # full fresh flags, not promoted to Previous (which crashes on the
        # incomplete pair) and not rebuilt without the headless/quirk flags.
        for arch in ("arm64", "amd64"):
            with self.subTest(arch=arch):
                f = Fixture(self.root / f"malformed-{arch}", arch, flavour="server")
                (f.root / "COMPONENTS").write_text("rescue-partition\n")
                (f.root / "MEDIUM_VARIANT").write_text("server\n")
                stable = f.default_versions[("stable", arch)]
                f.kernel(stable, b"stable payload")
                f.kernel(f.default_versions[("next", arch)], b"edge payload")
                f.run(initialize=True)
                self.corrupt_default_field(f.tool(), "initrd")
                f.run()
                tool = f.tool()
                self.assertEqual(config_pairs(tool)[0], (b"stable payload", b"stable payload initrd"))
                config = tool.active_menu().read_text()
                selection = re.search(r'^default_selection "([^"]+)"$', config, re.MULTILINE)[1]
                options = self.options_by_title(f)[selection]
                self.assertIn("root=PARTUUID=", options)
                self.assertIn("systemd.unit=multi-user.target", options)
                self.assertIn("consoleblank=300", options)
                if arch == "amd64":
                    self.assertIn("nouveau.runpm=0", options)

    def test_malformed_default_options_do_not_leak_into_previous(self):
        # A default with an empty options field must not be promoted to a
        # "Previous kernel" entry without root= (unbootable).
        f = Fixture(self.root / "empty-options", "amd64", flavour="desktop")
        lines = refresh.KernelLines(REAL_LINES)
        version = lines.kver("next", "amd64")
        f.kernel(lines.kver("stable", "amd64"), b"stable payload")
        f.kernel(version, b"first")
        tool = self.run_with_flavour(f, "desktop", initialize=True)
        self.corrupt_default_field(tool, "options")
        f.kernel(version, b"second")
        tool = self.run_with_flavour(f, "desktop")
        menu = refresh.entries(tool.active_menu().read_text())
        previous = next(entry for entry in menu if entry[1].startswith("Previous kernel"))
        self.assertTrue(any(arg.startswith("root=")
                            for arg in refresh.field(previous, "options").split()))
        default = next(entry for entry in menu if "(Default)" in entry[1])
        self.assertTrue(any(arg.startswith("root=")
                            for arg in refresh.field(default, "options").split()))

    def test_extra_event_rebuilds_a_stale_default_pair(self):
        # A newer default payload installed in /boot before publication must
        # not leave the menu titled with the new version while an extra-line
        # event keeps loading the older pair.
        f = Fixture(self.root / "stale-pair", "amd64", flavour="desktop")
        lines = refresh.KernelLines(REAL_LINES)
        version = lines.kver("next", "amd64")
        extra = lines.kver("stable", "amd64")
        f.kernel(extra, b"stable payload")
        f.kernel(version, b"first")
        self.run_with_flavour(f, "desktop", initialize=True)
        f.kernel(version, b"second")
        tool = self.run_with_flavour(f, "desktop", event=extra)
        default, pairs = config_pairs(tool)
        self.assertEqual(default[0], b"second")
        self.assertEqual(pairs["Previous kernel"][0], b"first")
        self.assertEqual(os.readlink(f.boot / "vmlinuz"), f"vmlinuz-{version}")

    def test_extra_event_rebuilds_when_only_the_initrd_changed(self):
        # The version match covers the WHOLE pair: an in-place initrd update
        # with an unchanged kernel is still a mismatch, so an extra-line
        # event must republish the default entry with the new initrd instead
        # of keeping the old one under the new title.
        f = Fixture(self.root / "stale-initrd", "amd64", flavour="desktop")
        lines = refresh.KernelLines(REAL_LINES)
        version = lines.kver("next", "amd64")
        extra = lines.kver("stable", "amd64")
        f.kernel(extra, b"stable payload")
        f.kernel(version, b"kernel")
        self.run_with_flavour(f, "desktop", initialize=True)
        (f.boot / f"initrd.img-{version}").write_bytes(b"kernel initrd updated")
        tool = self.run_with_flavour(f, "desktop", event=extra)
        default, pairs = config_pairs(tool)
        self.assertEqual(default, (b"kernel", b"kernel initrd updated"))
        self.assertEqual(pairs["Previous kernel"], (b"kernel", b"kernel initrd"))

    def test_splash_flag_order_is_stable_across_refreshes(self):
        # Splash flags are appended on every run: the first post-install
        # refresh must not flip their position (which rewrites the menu and
        # switches slots even when nothing else changed).
        f = self.splash_fixture("splash-order", "amd64", "desktop\n", self.SPLASH + "\n")
        version = "7.4.0-rc3-t2-ncz"
        f.kernel(version, b"first")
        f.run(initialize=True)
        first = self.options_by_title(f)
        first_default = next(opts for title, opts in first.items() if "(Default)" in title)
        self.assertTrue(first_default.endswith(self.SPLASH))
        # The first post-install refresh with 10-splash.conf present and no
        # other change must be a no-op: same slot, identical menu bytes, no
        # rewrite (prepend-on-install vs append-on-refresh used to flip here).
        menu = f.tool().active_menu()
        before_bytes = menu.read_bytes()
        before_stamp = menu.stat().st_mtime_ns
        f.run()
        self.assertEqual(f.tool().active_menu(), menu)
        self.assertEqual(menu.read_bytes(), before_bytes)
        self.assertEqual(menu.stat().st_mtime_ns, before_stamp)
        f.kernel(version, b"second")
        f.run()
        second_default = next(opts for title, opts in self.options_by_title(f).items()
                              if "(Default)" in title)
        self.assertEqual(first_default, second_default)
        menu = f.tool().active_menu()
        stamp = menu.stat().st_mtime_ns
        f.run()
        self.assertEqual(menu.stat().st_mtime_ns, stamp)

    def test_splash_strip_preserves_quoted_kernel_args(self):
        # Invariant: whitespace-quoted kernel args survive a refresh. The
        # splash re-append strips the splash flags from the preserved default
        # options; shlex round-tripping the whole line used to drop the quotes
        # (foo="bar baz" -> foo=bar baz), splitting one argument into several
        # and rewriting the menu on every run with 10-splash.conf present.
        f = self.splash_fixture("splash-quoted", "amd64", "desktop\n", self.SPLASH + "\n")
        version = f.default_versions[("next", "amd64")]
        f.kernel(version, b"first")
        f.run(initialize=True)
        # An operator-added quoted argument on the default entry.
        menu = f.tool().active_menu()
        text = menu.read_text()
        selection = re.search(r'^default_selection "([^"]+)"$', text, re.MULTILINE)[1]
        default = next(entry for entry in refresh.entries(text) if entry[1] == selection)
        line = next(row for row in default[0].splitlines() if row.strip().startswith("options "))
        text = text.replace(line, line[:-1] + ' foo="bar baz" note="quiet loglevel=3"'
                            ' deep="one quiet three" tag=x#y root=UUID=after keep=1"')
        menu.write_text(text)
        f.run()
        opts = next(opts for title, opts in self.options_by_title(f).items() if "(Default)" in title)
        self.assertIn('foo="bar baz"', opts)
        # A quoted argument spanning several words -- even splash words -- is
        # ONE argument: it must survive whole, not lose its quotes and have
        # its inner words stripped as if they were separate splash flags.
        self.assertIn('note="quiet loglevel=3"', opts)
        # Three words: a lexer that only enters quote state at a token start
        # splits deep="one quiet three" into three tokens and strips the bare
        # middle word as a splash flag, mangling the argument.
        self.assertIn('deep="one quiet three"', opts)
        # '#' is argument text, not a comment: truncating the line there used
        # to drop every later argument, including the root= after it.
        self.assertIn('tag=x#y', opts)
        self.assertIn('root=UUID=after', opts)
        self.assertTrue(opts.endswith(self.SPLASH))
        # With the quotes intact the next refresh is a no-op again.
        menu = f.tool().active_menu()
        before_bytes = menu.read_bytes()
        before_stamp = menu.stat().st_mtime_ns
        f.run()
        self.assertEqual(f.tool().active_menu(), menu)
        self.assertEqual(menu.read_bytes(), before_bytes)
        self.assertEqual(menu.stat().st_mtime_ns, before_stamp)

    def test_splash_strip_dedups_a_quoted_splash_flag(self):
        # A quoted spelling of a single splash flag ("quiet") is the same
        # argument as the plain flag: the strip drops it by decoded value so
        # the appended splash block carries it exactly once.
        f = self.splash_fixture("splash-quoted-flag", "amd64", "desktop\n", self.SPLASH + "\n")
        version = f.default_versions[("next", "amd64")]
        f.kernel(version, b"first")
        f.run(initialize=True)
        menu = f.tool().active_menu()
        text = menu.read_text()
        selection = re.search(r'^default_selection "([^"]+)"$', text, re.MULTILINE)[1]
        default = next(entry for entry in refresh.entries(text) if entry[1] == selection)
        line = next(row for row in default[0].splitlines() if row.strip().startswith("options "))
        text = text.replace(line, line[:-1] + ' "quiet" extra=1"')
        menu.write_text(text)
        f.run()
        opts = next(opts for title, opts in self.options_by_title(f).items() if "(Default)" in title)
        self.assertNotIn('"quiet"', opts)
        self.assertEqual(opts.split().count("quiet"), 1)
        self.assertIn("extra=1", opts.split())
        self.assertTrue(opts.endswith(self.SPLASH))

    def test_flavour_marker_with_bad_encoding_falls_back_to_desktop(self):
        f = Fixture(self.root / "flavour-binary", "amd64")
        version = f.default_versions[("next", "amd64")]
        f.kernel(version, b"kernel")
        (f.root / "flavour").write_bytes(b"\xff\xfe\x00bad")
        tool = f.tool()
        self.assertEqual(tool.flavour(), "desktop")
        updates = {"PATH": str(f.tools) + os.pathsep + os.environ.get("PATH", ""),
                   "NCZ_KERNEL_LINES_FILE": str(f.lines_file())}
        with f.run_env(updates):
            tool.run(initialize=True)
        self.assertIn(version, tool.active_menu().read_text())

    def test_flavour_marker_is_read_as_utf8_regardless_of_locale(self):
        # The marker contract is UTF-8. On a host whose preferred encoding
        # decodes arbitrary bytes (e.g. latin-1), invalid UTF-8 must still
        # fall back through the decode-error path -- not be accepted as a
        # garbage flavour value that merely happens to be unknown.
        f = Fixture(self.root / "flavour-locale", "amd64")
        (f.root / "flavour").write_bytes(b"\xff\xfe\x00bad")
        real_text_encoding = io.text_encoding

        def latin1_default(encoding, stacklevel=2):
            # Only the locale default changes; an explicit encoding (the
            # UTF-8 contract) must keep its meaning.
            if encoding is None:
                return "latin-1"
            return real_text_encoding(encoding, stacklevel)

        with patch("io.text_encoding", side_effect=latin1_default):
            with patch.object(refresh, "log") as logged:
                self.assertEqual(f.tool().flavour(), "desktop")
        logged.assert_not_called()

    def test_arm64_md5_record_is_verified_before_adoption(self):
        # An md5-only package record must still gate adoption: matching bytes
        # are adopted, an in-place upgrade with an updated record is adopted,
        # and bytes that fail the record are rejected instead of self-adopted.
        f = Fixture(self.root / "md5-record", "arm64", flavour="server")
        stable = f.default_versions[("stable", "arm64")]
        f.kernel(stable, b"stable payload")
        (f.root / "kernel-sha256").unlink()
        kernel = f.boot / f"vmlinuz-{stable}"
        md5sums = f.info / "linux-image-cixmini.md5sums"
        md5sums.write_text(f"{refresh.digest(kernel, 'md5')}  boot/{kernel.name}\n")
        f.run(initialize=True)

        def ledger():
            return dict(line.split(" ", 1) for line in
                        (f.info / "ncz-boot-refresh.kernels").read_text().splitlines())

        self.assertEqual(ledger()[stable], refresh.digest(kernel))
        kernel.write_bytes(b"upgraded")
        (f.boot / f"initrd.img-{stable}").write_bytes(b"upgraded initrd")
        md5sums.write_text(f"{refresh.digest(kernel, 'md5')}  boot/{kernel.name}\n")
        f.run()
        self.assertEqual(ledger()[stable], refresh.digest(kernel))
        kernel.write_bytes(b"tampered")
        with self.assertRaisesRegex(ValueError, "does not match the installed package"):
            f.run()

    def test_arm64_tampered_kernel_is_not_adopted(self):
        # With an authoritative SHA-256 record and an unchanged manifest,
        # corrupted /boot bytes must fail the refresh, not be adopted into the
        # ledger and published to the ESP.
        f = Fixture(self.root / "tamper", "arm64", flavour="server")
        stable = f.default_versions[("stable", "arm64")]
        f.kernel(stable, b"stable payload")
        f.run(initialize=True)
        (f.boot / f"vmlinuz-{stable}").write_bytes(b"tampered")
        with self.assertRaisesRegex(ValueError, "does not match the installed package"):
            f.run()
        rows = dict(line.split(" ", 1) for line in
                    (f.info / "ncz-boot-refresh.kernels").read_text().splitlines())
        self.assertNotEqual(rows[stable], refresh.digest(f.boot / f"vmlinuz-{stable}"))

    def test_arm64_upgrade_after_failed_refresh_is_adopted(self):
        # A refresh that fails after adopting an upgrade leaves the ledger
        # ahead of the published baseline; a further genuine package upgrade
        # (updated kernel-sha256) must still be adopted, not rejected forever.
        f = Fixture(self.root / "failed-refresh", "arm64", flavour="server")
        stable = f.default_versions[("stable", "arm64")]
        f.kernel(stable, b"first")
        f.run(initialize=True)
        f.kernel(stable, b"second")
        with (patch.object(refresh.os, "statvfs",
                           return_value=os.statvfs_result((4096, 4096, 1, 0, 0, 1, 0, 0, 0, 255))),
              self.assertRaisesRegex(ValueError, "insufficient free space")):
            f.run()
        f.kernel(stable, b"third")
        f.run()
        rows = dict(line.split(" ", 1) for line in
                    (f.info / "ncz-boot-refresh.kernels").read_text().splitlines())
        self.assertEqual(rows[stable], refresh.digest(f.boot / f"vmlinuz-{stable}"))
        self.assertEqual(config_pairs(f.tool())[0][0], b"third")

    def test_arm64_md5_upgrade_after_failed_refresh_is_adopted(self):
        # The MD5-only upgrade path must not depend on the published baseline:
        # after a failed refresh leaves the ledger ahead of the baseline, a
        # further genuine upgrade (updated .md5sums) is still adopted because
        # the bytes verify against the changed package manifest.
        f = Fixture(self.root / "md5-failed-refresh", "arm64", flavour="server")
        stable = f.default_versions[("stable", "arm64")]
        f.kernel(stable, b"first")
        (f.root / "kernel-sha256").unlink()
        kernel = f.boot / f"vmlinuz-{stable}"
        md5sums = f.info / "linux-image-cixmini.md5sums"

        def record(payload):
            kernel.write_bytes(payload)
            (f.boot / f"initrd.img-{stable}").write_bytes(payload + b" initrd")
            md5sums.write_text(f"{refresh.digest(kernel, 'md5')}  boot/{kernel.name}\n")

        record(b"first")
        f.run(initialize=True)
        record(b"second")
        with (patch.object(refresh.os, "statvfs",
                           return_value=os.statvfs_result((4096, 4096, 1, 0, 0, 1, 0, 0, 0, 255))),
              self.assertRaisesRegex(ValueError, "insufficient free space")):
            f.run()
        record(b"third")
        f.run()
        rows = dict(line.split(" ", 1) for line in
                    (f.info / "ncz-boot-refresh.kernels").read_text().splitlines())
        self.assertEqual(rows[stable], refresh.digest(kernel))
        self.assertEqual(config_pairs(f.tool())[0][0], b"third")

    def test_arm64_md5_tamper_after_failed_refresh_is_rejected(self):
        # Once the ledger is ahead of the baseline, bytes that change WITHOUT a
        # matching manifest update are corruption: they must not be adopted.
        f = Fixture(self.root / "md5-tamper", "arm64", flavour="server")
        stable = f.default_versions[("stable", "arm64")]
        f.kernel(stable, b"first")
        (f.root / "kernel-sha256").unlink()
        kernel = f.boot / f"vmlinuz-{stable}"
        md5sums = f.info / "linux-image-cixmini.md5sums"
        md5sums.write_text(f"{refresh.digest(kernel, 'md5')}  boot/{kernel.name}\n")
        f.run(initialize=True)
        kernel.write_bytes(b"second")
        (f.boot / f"initrd.img-{stable}").write_bytes(b"second initrd")
        md5sums.write_text(f"{refresh.digest(kernel, 'md5')}  boot/{kernel.name}\n")
        with (patch.object(refresh.os, "statvfs",
                           return_value=os.statvfs_result((4096, 4096, 1, 0, 0, 1, 0, 0, 0, 255))),
              self.assertRaisesRegex(ValueError, "insufficient free space")):
            f.run()
        # Tamper the bytes but leave the manifest describing the adopted bytes.
        kernel.write_bytes(b"tampered")
        with self.assertRaisesRegex(ValueError, "does not match the installed package"):
            f.run()

    def test_arm64_uninstalled_package_is_not_adopted(self):
        # The cixmini file list is only honoured while dpkg reports the package
        # installed; an absent/uninstalled package must not have its listed
        # kernels adopted into the ledger.
        f = Fixture(self.root / "uninstalled", "arm64", flavour="server")
        stable = f.default_versions[("stable", "arm64")]
        f.kernel(stable, b"payload")
        (f.root / "kernel-sha256").unlink()
        f.stub("dpkg-query", "exit 1")
        tool = f.tool()
        updates = {"PATH": str(f.tools) + os.pathsep + os.environ.get("PATH", ""),
                   "NCZ_KERNEL_LINES_FILE": str(f.lines_file())}
        with f.run_env(updates):
            result = tool.arm64_kernels({})
        self.assertEqual(result, {})
        self.assertFalse((f.info / "ncz-boot-refresh.kernels").exists())

    def test_extra_event_keeps_identical_default_payload(self):
        # An extra-line event with an unchanged default pair keeps the default
        # entry's loader/initrd references byte-for-byte (no spurious rebuild).
        f = Fixture(self.root / "extra-identical", "amd64", flavour="desktop")
        lines = refresh.KernelLines(REAL_LINES)
        version = lines.kver("next", "amd64")
        extra = lines.kver("stable", "amd64")
        f.kernel(extra, b"stable payload")
        f.kernel(version, b"default payload")
        tool = self.run_with_flavour(f, "desktop", initialize=True)

        def default_refs():
            config = tool.active_menu().read_text()
            selection = re.search(r'^default_selection "([^"]+)"$', config, re.MULTILINE)[1]
            entry = next(e for e in refresh.entries(config) if e[1] == selection)
            return refresh.field(entry, "loader"), refresh.field(entry, "initrd")

        before = default_refs()
        tool = self.run_with_flavour(f, "desktop", event=extra)
        self.assertEqual(default_refs(), before)
        self.assertEqual(config_pairs(tool)[0][0], b"default payload")

    def test_fixture_records_every_arm64_kernel(self):
        # The fixture must model the package records faithfully: one cixmini
        # list carries every installed kernel and kernel-sha256 keeps a row
        # per install (last row wins for an in-place update).
        f = Fixture(self.root / "fixture-records", "arm64")
        stable = f.default_versions[("stable", "arm64")]
        version = f.default_versions[("next", "arm64")]
        f.kernel(stable, b"stable payload")
        f.kernel(version, b"next payload")
        listing = (f.info / "linux-image-cixmini.list").read_text().splitlines()
        self.assertEqual(listing, [f"/boot/vmlinuz-{stable}", f"/boot/vmlinuz-{version}"])
        rows = (f.root / "kernel-sha256").read_text().splitlines()
        self.assertEqual(len(rows), 2)
        self.assertEqual(rows[0].split()[0], refresh.digest(f.boot / f"vmlinuz-{stable}"))
        self.assertEqual(rows[1].split()[0], refresh.digest(f.boot / f"vmlinuz-{version}"))
        f.kernel(version, b"updated payload")
        rows = (f.root / "kernel-sha256").read_text().splitlines()
        self.assertEqual(len(rows), 3)
        self.assertEqual(rows[-1].split()[0], refresh.digest(f.boot / f"vmlinuz-{version}"))
        self.assertEqual((f.info / "linux-image-cixmini.list").read_text().splitlines(), listing)

    def test_flavour_file_is_hermetic(self):
        # Fixture.tool() must read the fixture flavour marker, never the host
        # /etc/ncz/flavour: a server fixture boots the stable line by default.
        f = Fixture(self.root / "hermetic", "amd64", flavour="server")
        stable = f.default_versions[("stable", "amd64")]
        version = f.default_versions[("next", "amd64")]
        f.kernel(stable, b"stable payload")
        f.kernel(version, b"next payload")
        f.run(initialize=True)
        selection = re.search(r'^default_selection "([^"]+)"$',
                              f.tool().active_menu().read_text(), re.MULTILINE)[1]
        self.assertIn(stable, selection)
        self.assertNotIn(version, selection)

    def test_flavour_falls_back_to_build_variant_when_marker_absent(self):
        # A host whose /etc/ncz/flavour was never written must still get its image
        # flavour from BUILD_VARIANT instead of silently defaulting to desktop.
        f = Fixture(self.root / "variant-fallback", "amd64", flavour="server")
        marker = f.root / "flavour"
        marker.unlink(missing_ok=True)
        for variant, want in (("server", "server"), ("headless", "server"),
                              ("desktop", "desktop"), ("junk", "desktop")):
            (f.root / "BUILD_VARIANT").write_text(variant + "\n")
            self.assertEqual(f.tool().flavour(), want, variant)
        (f.root / "BUILD_VARIANT").unlink()
        self.assertEqual(f.tool().flavour(), "desktop")
        # an existing marker always wins over BUILD_VARIANT
        (f.root / "BUILD_VARIANT").write_text("desktop\n")
        marker.write_text("server\n")
        self.assertEqual(f.tool().flavour(), "server")

    def test_run_does_not_override_flavour_through_env(self):
        # Refresh.flavour() reads only flavour_file; NCZ_FLAVOUR is not a tool
        # seam. The fixture must drive the flavour through the marker file
        # alone: an env override the code ignores would mask a broken file
        # wiring (and leak host state into the run). Observe the environment
        # at the exact moment the tool reads the flavour.
        f = Fixture(self.root / "flavour-env", "amd64", flavour="server")
        stable = f.default_versions[("stable", "amd64")]
        f.kernel(stable, b"stable payload")
        f.kernel(f.default_versions[("next", "amd64")], b"next payload")
        seen = {}
        original = refresh.Refresh.flavour

        def spy(tool):
            seen["env"] = os.environ.get("NCZ_FLAVOUR")
            seen["flavour"] = original(tool)
            return seen["flavour"]

        # The host environment may itself carry NCZ_FLAVOUR; the run must see
        # it absent (not inherit a host value), and the host value is restored
        # afterwards so the test neither fails on nor leaks host state.
        host_flavour = os.environ.pop("NCZ_FLAVOUR", None)
        try:
            with patch.object(refresh.Refresh, "flavour", spy):
                f.run(initialize=True)
        finally:
            if host_flavour is not None:
                os.environ["NCZ_FLAVOUR"] = host_flavour
        self.assertIsNone(seen["env"])
        # The marker file alone still selects the server flavour.
        self.assertEqual(seen["flavour"], "server")
        selection = re.search(r'^default_selection "([^"]+)"$',
                              f.tool().active_menu().read_text(), re.MULTILINE)[1]
        self.assertIn(stable, selection)

    def test_flavour_default_matrix(self):
        # The operator matrix end to end: with both contract kernels installed,
        # server boots the stable line by default (DEFAULT_LINE_server=stable)
        # and desktop boots the next line (DEFAULT_LINE_desktop=next); the other
        # line is the flavour's extra entry, never the default.
        for arch in ("amd64", "arm64"):
            for flavour, default_line, extra_label in (
                    ("server", "stable", "Edge"), ("desktop", "next", "Stable")):
                with self.subTest(arch=arch, flavour=flavour):
                    f = Fixture(self.root / f"matrix-{arch}-{flavour}", arch, flavour=flavour)
                    stable = f.default_versions[("stable", arch)]
                    version = f.default_versions[("next", arch)]
                    f.kernel(stable, b"stable payload")
                    f.kernel(version, b"next payload")
                    f.run(initialize=True)
                    tool = f.tool()
                    default, pairs = config_pairs(tool)
                    kver = stable if default_line == "stable" else version
                    payload = b"stable payload" if default_line == "stable" else b"next payload"
                    self.assertEqual(default[0], payload)
                    selection = re.search(r'^default_selection "([^"]+)"$',
                                          tool.active_menu().read_text(), re.MULTILINE)[1]
                    self.assertIn(kver, selection)
                    extra = next(title for title in pairs if f"({extra_label})" in title)
                    other = version if default_line == "stable" else stable
                    self.assertIn(other, extra)
                    self.assertEqual(pairs[extra][0],
                                     b"next payload" if default_line == "stable" else b"stable payload")

    def test_run_restores_unset_environment(self):
        # A variable that was unset before the run must be unset again after
        # it, not restored to the empty string -- through BOTH fixture run
        # paths. A variable that was set (even to '') keeps its exact value.
        # Probe NCZ_KERNEL_LINES_FILE, which both paths really set.
        f = Fixture(self.root / "env-restore", "amd64")
        f.kernel(f.default_versions[("next", "amd64")], b"kernel")
        saved = os.environ.pop("NCZ_KERNEL_LINES_FILE", None)
        try:
            f.run(initialize=True)
            self.assertNotIn("NCZ_KERNEL_LINES_FILE", os.environ)
            self.run_with_flavour(f, "desktop")
            self.assertNotIn("NCZ_KERNEL_LINES_FILE", os.environ)
            os.environ["NCZ_KERNEL_LINES_FILE"] = ""
            f.run()
            self.assertEqual(os.environ.get("NCZ_KERNEL_LINES_FILE"), "")
        finally:
            os.environ.pop("NCZ_KERNEL_LINES_FILE", None)
            if saved is not None:
                os.environ["NCZ_KERNEL_LINES_FILE"] = saved

    def test_extra_event_retags_identical_bytes_under_a_new_version(self):
        # The keep-default guard requires an explicit VERSION match, not only
        # digest equality: two releases shipping byte-identical kernel+initrd
        # payloads must still move the default entry to the new release's tag.
        # Keeping the old references would title the entry with the new
        # version while loading the older release's generation.
        f = Fixture(self.root / "retag", "amd64", flavour="desktop")
        lines = refresh.KernelLines(REAL_LINES)
        extra = lines.kver("stable", "amd64")
        # Neither release may be the contract default, which would win by itself.
        contract = lines.kver("next", "amd64")
        series = re.match(r"\d+\.\d+", contract)[0]
        older, newer = f"{series}.0-rc1-t2-ncz", f"{series}.99-t2-ncz"
        self.assertNotIn(contract, (older, newer))
        f.kernel(extra, b"stable payload")
        f.kernel(older, b"same payload")
        self.run_with_flavour(f, "desktop", initialize=True)
        f.kernel(newer, b"same payload")
        tool = self.run_with_flavour(f, "desktop", event=extra)
        menu = tool.active_menu().read_text()
        selection = re.search(r'^default_selection "([^"]+)"$', menu, re.MULTILINE)[1]
        self.assertIn(newer, selection)
        default = next(entry for entry in refresh.entries(menu) if entry[1] == selection)
        self.assertIn(f"/ncz/{newer}-", refresh.field(default, "loader"))
        self.assertIn(f"/ncz/{newer}-", refresh.field(default, "initrd"))

    def run_with_flavour(self, f, flavour, initialize=False, event=None):
        # These tests exercise the operator matrix: write the fixture flavour
        # marker and run the tool, which reads it through flavour_file.
        (f.root / "flavour").write_text(flavour + "\n")
        tool = f.tool()
        updates = {
            "PATH": str(f.tools) + os.pathsep + os.environ.get("PATH", ""),
            "NCZ_KERNEL_LINES_FILE": str(f.lines_file()),
        }
        with f.run_env(updates):
            tool.run(event=event, initialize=initialize)
        return tool

    def test_default_line_event_keeps_the_extra_entry(self):
        # A package event for the DEFAULT line refreshes that line and must still
        # rebuild the flavour's extra entry (Stable/Edge) -- the extra stanza is
        # never dropped without a replacement.
        for flavour, label in (("desktop", "Stable"), ("server", "Edge")):
            with self.subTest(flavour=flavour):
                f = Fixture(self.root / flavour, "amd64", flavour=flavour)
                lines = refresh.KernelLines(REAL_LINES)
                default_kver = lines.kver(lines.default_line(flavour), "amd64")
                extra_kver = lines.kver(lines.extra_line(flavour), "amd64")
                f.kernel(extra_kver, b"extra payload")
                f.kernel(default_kver, b"default first")
                tool = self.run_with_flavour(f, flavour, initialize=True)
                text = tool.active_menu().read_text()
                before = next(e for e in refresh.entries(text) if f"({label})" in e[1])
                before_pair = (refresh.field(before, "loader"), refresh.field(before, "initrd"))
                # Refresh the default line through a package event (--kernel).
                f.kernel(default_kver, b"default second")
                tool = self.run_with_flavour(f, flavour, event=default_kver)
                text = tool.active_menu().read_text()
                menu = refresh.entries(text)
                default = next(e for e in menu if f"NCZ-OS {default_kver}" in e[1])
                extra = next(e for e in menu if f"({label})" in e[1])
                loader = f.esp / refresh.field(default, "loader").lstrip("/")
                self.assertEqual(loader.read_bytes(), b"default second")
                self.assertEqual((refresh.field(extra, "loader"), refresh.field(extra, "initrd")),
                                 before_pair)
                selection = re.search(r'^default_selection "([^"]+)"$', text, re.M)[1]
                self.assertIn(f"NCZ-OS {default_kver}", selection)

    def test_extra_event_rebuilds_a_malformed_default(self):
        # An extra-line event with a default entry missing its options field must
        # not crash on the assumed shape: the default is rebuilt from its staged
        # pair with fresh options, and the extra entry is still refreshed.
        f = Fixture(self.root / "malformed", "amd64", flavour="desktop")
        lines = refresh.KernelLines(REAL_LINES)
        default_kver = lines.kver("next", "amd64")
        extra_kver = lines.kver("stable", "amd64")
        f.kernel(extra_kver, b"stable first")
        f.kernel(default_kver, b"next first")
        tool = self.run_with_flavour(f, "desktop", initialize=True)
        # Strip the options line out of the default stanza in both menus.
        for slot in tool.slots:
            menu = tool.menu(slot)
            text = menu.read_text()
            for entry in refresh.entries(text):
                if "(Default)" in entry[1]:
                    stripped = "\n".join(line for line in entry[0].splitlines()
                                         if not line.strip().startswith("options"))
                    text = text.replace(entry[0], stripped)
            menu.write_text(text)
        f.kernel(extra_kver, b"stable second")
        tool = self.run_with_flavour(f, "desktop", event=extra_kver)
        text = tool.active_menu().read_text()
        menu = refresh.entries(text)
        default = next(e for e in menu if f"NCZ-OS {default_kver}" in e[1])
        self.assertTrue(any(arg.startswith("root=")
                            for arg in refresh.field(default, "options").split()))
        extra = next(e for e in menu if "(Stable)" in e[1])
        loader = f.esp / refresh.field(extra, "loader").lstrip("/")
        self.assertEqual(loader.read_bytes(), b"stable second")


if __name__ == "__main__":
    unittest.main(verbosity=2)
