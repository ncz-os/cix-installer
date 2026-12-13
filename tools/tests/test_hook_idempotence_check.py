import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock
import importlib.util

TOOL = Path(__file__).resolve().parents[1] / 'hook-idempotence-check.py'
spec = importlib.util.spec_from_file_location('hook_check', TOOL)
hook_check = importlib.util.module_from_spec(spec)
spec.loader.exec_module(hook_check)


class HookCheckCliTests(unittest.TestCase):
    def test_help(self):
        result = subprocess.run([sys.executable, str(TOOL), '--help'], capture_output=True, text=True)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn('--dry-run', result.stdout)
        self.assertIn('--repo', result.stdout)
        self.assertNotIn('bubblewrap is required', result.stderr)

    def test_dry_run_never_prepares_or_runs_fixtures(self):
        with mock.patch.object(sys, 'argv', [str(TOOL), '--dry-run']), \
             mock.patch.object(hook_check, 'BWRAP', None), \
             mock.patch.object(hook_check, 'runtime', side_effect=AssertionError('runtime called')), \
             mock.patch.object(hook_check, 'measure', side_effect=AssertionError('measure called')), \
             mock.patch('sys.stdout', new_callable=__import__('io').StringIO) as output:
            hook_check.main()
        self.assertIn('post-install/15-mesa-sky1-pin.sh\tfixture:', output.getvalue())
        self.assertIn('post-install/22-display-fix.sh\tmoved to package', output.getvalue())
        self.assertIn('post-install/44-apple-vbt-spoof.sh\tnot run', output.getvalue())

    def test_alternate_repo_reports_missing_hook(self):
        with tempfile.TemporaryDirectory(dir=hook_check.REPO) as directory:
            repo = Path(directory)
            (repo / 'docs').mkdir()
            (repo / 'docs/UPGRADE-HOOK-INVENTORY.tsv').write_text(
                'hook_or_phase\npost-install/13-firmware-bom.sh\n'
            )
            result = subprocess.run(
                [sys.executable, str(TOOL), '--repo', str(repo), '--dry-run'],
                capture_output=True, text=True,
            )
        self.assertEqual(result.returncode, 2)
        self.assertIn('missing hook: post-install/13-firmware-bom.sh', result.stderr)

    def test_firmware_deadline_poll_count_does_not_change_stub_log(self):
        stub = hook_check.STUB.replace('/run/calls', 'calls')
        with tempfile.TemporaryDirectory(dir=hook_check.REPO) as directory:
            calls = Path(directory) / 'calls'
            logs = []
            for polls in (0, 2):
                subprocess.run(
                    ['bash', '-c', stub, 'apt-get', 'install', 'firmware-fixture'],
                    cwd=directory, check=True,
                )
                for _ in range(polls):
                    clock = subprocess.check_output(
                        ['bash', '-c', stub, 'date', '+%s'], cwd=directory, text=True,
                    )
                    self.assertEqual(clock, '1767225600\n')
                logs.append(calls.read_text())
                calls.unlink()
        self.assertEqual(logs, ['apt-get install firmware-fixture\n'] * 2)


if __name__ == '__main__':
    unittest.main()
