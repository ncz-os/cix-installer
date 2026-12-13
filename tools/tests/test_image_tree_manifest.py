import importlib.util
import io
import json
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest import mock

TOOL = Path(__file__).resolve().parents[1] / 'image-tree-manifest.py'
spec = importlib.util.spec_from_file_location('manifest', TOOL)
manifest = importlib.util.module_from_spec(spec)
spec.loader.exec_module(manifest)


class ManifestTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(dir=Path.cwd())
        self.base = Path(self.temp.name)
        self.root = self.base / 'root'
        self.root.mkdir()
        self.addCleanup(self.temp.cleanup)

    def write(self, path, data):
        p = self.root / path
        p.parent.mkdir(parents=True, exist_ok=True)
        p.write_text(data)
        return p

    def snap(self):
        out = io.StringIO()
        manifest.snapshot(self.root, out)
        return out.getvalue()

    def records(self, text):
        path = self.base / 'manifest'
        path.write_text(text)
        return manifest.load(path)

    def changes(self, before, after, rules=()):
        return manifest.compare(self.records(before), self.records(after), rules)

    def test_identical_and_deterministic(self):
        self.write('etc/a', 'abc')
        one = self.snap()
        self.assertEqual(one, self.snap())
        self.assertEqual([], self.changes(one, self.snap()))

    def test_content_mode_link_and_added_removed(self):
        p = self.write('etc/a', 'one')
        link = self.root / 'etc/link'
        link.symlink_to('a')
        before = self.snap()
        p.write_text('two')
        p.chmod(0o600)
        link.unlink()
        link.symlink_to('elsewhere')
        self.write('etc/new', 'new')
        changes = self.changes(before, self.snap())
        by_name = {c['name']: c for c in changes}
        self.assertIn('sha256', by_name['/etc/a']['fields'])
        self.assertIn('mode', by_name['/etc/a']['fields'])
        self.assertIn('target', by_name['/etc/link']['fields'])
        self.assertEqual('added', by_name['/etc/new']['change'])
        self.assertEqual('removed', self.changes(self.snap(), before)[-1]['change'])

    def test_package_and_unit_changes(self):
        p = self.write('var/lib/dpkg/status', 'Package: example\nVersion: 1\nArchitecture: all\nStatus: install ok installed\n')
        self.write('etc/systemd/system/multi-user.target.wants/.keep', '')
        before = self.snap()
        p.write_text(p.read_text().replace('Version: 1', 'Version: 2'))
        (self.root / 'etc/systemd/system/multi-user.target.wants/example.service').symlink_to('/usr/lib/systemd/system/example.service')
        changes = self.changes(before, self.snap())
        self.assertTrue(any(c['section'] == 'package' and 'version' in c['fields'] for c in changes))
        self.assertTrue(any(c['section'] == 'unit' and c['change'] == 'added' for c in changes))

    def diff(self, before, after, rules=None, output='json'):
        a, b = (self.base / n for n in ('a', 'b'))
        a.write_text(before)
        b.write_text(after)
        allow = TOOL.with_name('image-tree-allowlist.txt')
        if rules is not None:
            allow = self.base / 'allow'
            allow.write_text(rules)
        return subprocess.run(
            [sys.executable, str(TOOL), 'diff', str(a), str(b),
             '--allow', str(allow), '--format', output], capture_output=True, text=True)

    def report(self, before, status=0, rules=None):
        result = self.diff(before, self.snap(), rules)
        self.assertEqual(status, result.returncode, result.stderr or result.stdout)
        return json.loads(result.stdout)

    def test_fstab_and_hosts(self):
        self.write('etc/hostname', 'oldname\n')
        self.write('etc/hosts', '127.0.0.1 localhost\n127.0.1.1 oldname\n')
        self.write('etc/fstab', 'UUID=a / btrfs subvol=@ 0 1\n/dev/sda1 /boot vfat defaults 0 2\n')
        before = self.snap()
        self.write('etc/hostname', 'newname\n')
        self.assertEqual('/etc/hosts', self.report(before, 1)['changes'][0]['name'])
        self.write('etc/hosts', '127.0.0.1 localhost\n127.0.1.1 newname\n')
        self.write('etc/fstab', 'UUID=bbbb / btrfs subvol=@ 0 1\n/dev/vda1 /boot vfat defaults 0 2\n')
        self.assertEqual([], self.report(before)['changes'])
        self.write('etc/hosts', '127.0.0.1 localhost\n127.0.1.1 newname alias\n')
        self.write('etc/fstab', 'UUID=bbbb / btrfs subvol=@other 0 1\ntmpfs /run tmpfs defaults 0 0\n')
        self.assertEqual({'/etc/fstab', '/etc/hosts'},
                         {c['name'] for c in self.report(before, 1)['changes']})

    def test_refind(self):
        paths = ('etc/refind-local.conf', 'boot/efi/EFI/BOOT/entries/boot.conf')
        for path in paths:
            self.write(path, 'volume "First disk"\noptions "root=PARTUUID=old quiet"\n')
        before = self.snap()
        for path in paths:
            self.write(path, 'volume "Other disk"\noptions "root=PARTUUID=new quiet"\n')
        self.assertEqual([], self.report(before)['changes'])
        self.write(paths[1], 'volume "Other disk"\noptions "root=PARTUUID=new debug"\n')
        self.assertEqual('/' + paths[1], self.report(before, 1)['changes'][0]['name'])

    def test_unexpected_log_and_cache_files(self):
        self.write('var/log/.keep', '')
        self.write('var/cache/new-thing/.keep', '')
        paths = ('var/log/evil-new-file', 'var/cache/new-thing/blob',
                 'var/log/unknown/evil.log')
        self.write('var/log/unknown/.keep', '')
        before = self.snap()
        for path in (*paths, 'var/log/service.log'):
            self.write(path, 'new')
        self.assertEqual({'/' + p for p in paths},
                         {c['name'] for c in self.report(before, 1)['changes']})

    def test_rules_only_apply_to_files(self):
        self.write('var/lib/dpkg/status', '')
        self.write('etc/systemd/system/multi-user.target.wants/.keep', '')
        before = self.snap()
        self.write('var/lib/dpkg/status', 'Package: extra\nArchitecture: all\nVersion: 1\n')
        (self.root / 'etc/systemd/system/multi-user.target.wants/example.service').symlink_to('/example')
        for section in ('per-install', 'expected'):
            with self.subTest(section=section):
                rules = f'[{section}]\n*\tper-install-state\tFixture\n'
                self.assertEqual({'package', 'unit'},
                                 {c['section'] for c in self.report(before, 1, rules)['changes']})

    def test_suppressed_entries_and_counts(self):
        self.write('etc/ssh/.keep', '')
        before = self.snap()
        for path in ('machine-id', 'adjtime', 'hostid', 'ssh/ssh_host_a', 'ssh/ssh_host_b'):
            self.write('etc/' + path, 'new')
        report = self.report(before)['suppressed']
        self.assertEqual(5, report['total'])
        self.assertEqual([1, 1, 1, 2], [rule['count'] for rule in report['rules']])
        self.assertEqual({'/etc/machine-id', '/etc/adjtime', '/etc/hostid',
                          '/etc/ssh/ssh_host_a', '/etc/ssh/ssh_host_b'},
                         {c['name'] for c in report['entries']})
        result = self.diff(before, self.snap(), output='text')
        self.assertIn('suppressed (total 5)', result.stdout)
        self.assertIn('/etc/machine-id (count 1)', result.stdout)

    def assert_per_install_entry(self, path):
        self.write(str(Path(path).parent / '.keep'), '')
        before = self.snap()
        self.write(path, 'installer state')
        entry, = self.report(before)['suppressed']['entries']
        self.assertEqual('/' + path, entry['name'])
        self.assertEqual('per-install-state', entry['category'])

    def test_networkmanager_allowlist_entry(self):
        self.assert_per_install_entry('etc/NetworkManager/system-connections/test.nmconnection')

    def test_netplan_allowlist_entry(self):
        self.assert_per_install_entry('etc/netplan/01-ncz-networkmanager.yaml')

    def test_netplan_installer_nic_allowlist_entry(self):
        self.assert_per_install_entry('etc/netplan/02-ncz-installer-nic.yaml')

    def test_netplan_nm_profile_allowlist_entry(self):
        self.assert_per_install_entry('etc/netplan/NM-example.yaml')

    def test_networkmanager_state_allowlist_entry(self):
        self.assert_per_install_entry('var/lib/NetworkManager/state')

    def test_ncz_sshd_allowlist_entry(self):
        self.assert_per_install_entry('etc/ssh/sshd_config.d/10-ncz.conf')

    def test_sshd_config_allowlist_entry(self):
        self.assert_per_install_entry('etc/ssh/sshd_config.d/10-ncz-fleet.conf')

    def test_ncz_allowlist_entry(self):
        self.assert_per_install_entry('var/lib/ncz/test-state')

    def test_user_data_exclusion(self):
        self.write('home/.keep', '')
        before = self.snap()
        self.write('home/first/data', 'private')
        report = self.report(before)
        self.assertEqual([], report['changes'])
        entry = next(c for c in report['suppressed']['entries'] if c['name'] == '/home/first/data')
        self.assertEqual('excluded', entry['classification'])

    def test_accounts(self):
        system = {
            'passwd': 'root:x:0:0:root:/root:/bin/sh\n',
            'shadow': 'root:!:1::::::\n',
            'group': 'root:x:0:\nsudo:x:27:\n',
            'gshadow': 'root:!::\nsudo:!::\n',
            'subuid': '', 'subgid': '',
        }
        user = {
            'passwd': 'first:x:1000:1000::/home/first:/bin/sh\n',
            'shadow': 'first:!:1::::::\n',
            'group': 'first:x:1000:\n',
            'gshadow': 'first:!::\n',
            'subuid': 'first:100000:65536\n', 'subgid': '1000:100000:65536\n',
        }
        for name, value in system.items():
            self.write('etc/' + name, value)
        before = self.snap()
        for name, value in system.items():
            if name in ('group', 'gshadow'):
                value = value.rstrip('\n') + 'first\n'
            self.write('etc/' + name, value + user[name])
        self.assertEqual([], self.report(before)['changes'])
        p = self.root / 'etc/passwd'
        self.write('etc/passwd', p.read_text() + 'daemon:x:123:123::/:/bin/false\n')
        self.assertEqual('/etc/passwd', self.report(before, 1)['changes'][0]['name'])

    def test_readme_states_fresh_image_enforcement(self):
        readme = TOOL.with_name('README.md').read_text()
        for phrase in ('ENFORCEMENT TEST', 'minus package-owned files', 'must be EMPTY',
                       'fails the build', 'report-only', 'NVRAM'):
            with self.subTest(phrase=phrase):
                self.assertIn(phrase, readme)

    def test_allowlist_requires_category(self):
        before = self.snap()
        for fields in ('Example', 'unknown\tExample'):
            with self.subTest(fields=fields):
                result = self.diff(before, before, '[per-install]\n/etc/example\t' + fields)
                self.assertEqual(2, result.returncode)
                self.assertIn(':2:', result.stderr)
                self.assertIn('category', result.stderr)
        result = self.diff(before, before, '[per-install]\n/etc/example\tper-install-state\tExample')
        self.assertEqual(0, result.returncode, result.stderr)

    def test_invalid_exclude_path_is_rejected(self):
        before = self.snap()
        result = self.diff(before, before, '[exclude]\n/home/private\tuser-data\tInvalid nested path\n')
        self.assertEqual(2, result.returncode)
        self.assertIn(':2:', result.stderr)
        self.assertIn('exclusion requires a root-level path', result.stderr)

    def test_large_file_is_streamed(self):
        p = self.root / 'large'
        with p.open('wb') as f:
            f.write(b'x' * (3 * 1024 * 1024 + 1))
        real_open = Path.open
        reads = []
        class Reader:
            def __init__(self, stream): self.stream = stream
            def __enter__(self): return self
            def __exit__(self, *args): self.stream.close()
            def read(self, size=-1):
                reads.append(size)
                return self.stream.read(size)
        def checked_open(path, *args, **kwargs):
            stream = real_open(path, *args, **kwargs)
            return Reader(stream) if path == p else stream
        with mock.patch.object(Path, 'open', checked_open):
            self.snap()
        self.assertGreater(len(reads), 3)
        self.assertTrue(all(n == 1024 * 1024 for n in reads))

    def test_symlink_not_traversed_and_presets(self):
        self.write('usr/lib/systemd/system/example.service', '')
        self.write('usr/lib/systemd/system-preset/90-default.preset', 'enable example.service\n')
        (self.root / 'external').symlink_to('/nonexistent')
        records = [json.loads(line) for line in self.snap().splitlines()]
        self.assertTrue(any(r['section'] == 'preset' and r['state'] == 'enable' for r in records))
        self.assertFalse(any(r.get('path', '').startswith('/external/') for r in records))


if __name__ == '__main__':
    unittest.main()
