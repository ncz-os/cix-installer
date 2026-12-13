import contextlib
import io
import os
from pathlib import Path
import runpy
import subprocess
import sys
import textwrap
import unittest
from unittest.mock import patch

TOOL = Path(__file__).resolve().parents[1] / 'check-image-allowlist-change.py'


class AllowlistChangeTests(unittest.TestCase):
    def check(self, diff, body=''):
        args = [str(TOOL), 'base..head']
        with patch.object(sys, 'argv', args), \
             patch('subprocess.check_output', side_effect=['@@ -1 +1 @@\n' + diff if diff else '', body]), \
             contextlib.redirect_stdout(io.StringIO()) as out:
            with self.assertRaises(SystemExit) as result:
                runpy.run_path(str(TOOL), run_name='__main__')
        return result.exception.code, out.getvalue()

    def test_added_entry_needs_commit_body(self):
        diff = '+/etc/example\tper-install-state\tInstaller output\n'
        status, output = self.check(diff)
        self.assertEqual(1, status)
        self.assertIn('/etc/example', output)
        self.assertEqual(1, self.check(diff, 'allowlist change: /etc/example:   ')[0])
        self.assertEqual(0, self.check(diff, 'allowlist change: /etc/example: Installer output')[0])

    def test_removed_entry_needs_its_own_reason(self):
        diff = '-/etc/old\tuser-data\tOld entry\n+/etc/new\tuser-data\tNew entry\n'
        status, output = self.check(diff, 'allowlist change: /etc/new: Replacement')
        self.assertEqual(1, status)
        self.assertIn('/etc/old', output)
        self.assertNotIn('/etc/new', output)

    def test_three_dot_range_uses_merge_base_for_diff_and_log(self):
        diff = '@@ -1 +1 @@\n+/etc/example\tper-install-state\tExample\n'
        with patch.object(sys, 'argv', [str(TOOL), 'base...head']), \
             patch('subprocess.check_output', side_effect=[
                 'common-base', diff, 'allowlist change: /etc/example: Example'
             ]) as git, contextlib.redirect_stdout(io.StringIO()):
            with self.assertRaises(SystemExit) as result:
                runpy.run_path(str(TOOL), run_name='__main__')
        self.assertEqual(0, result.exception.code)
        self.assertEqual(['git', 'merge-base', 'base', 'head'], git.call_args_list[0].args[0])
        self.assertIn('common-base..head', git.call_args_list[1].args[0])
        self.assertIn('common-base..head', git.call_args_list[2].args[0])

    def test_untouched(self):
        self.assertEqual(0, self.check('')[0])


class AllowlistEntryPointTests(unittest.TestCase):
    def test_python_entry_point(self):
        self.assertTrue(TOOL.is_file())
        self.assertTrue(os.access(TOOL, os.X_OK))
        self.assertFalse(TOOL.with_suffix('.sh').exists())

    def run_ci(self, **variables):
        config = (TOOL.parents[1] / '.gitlab-ci.yml').read_text()
        script = config.split('\nimage-allowlist:\n', 1)[1].split('    - |\n', 1)[1]
        stubs = """
        git() {
            printf 'git %s\n' "$*" >&2
            case "$1" in
                fetch) return 0 ;;
                merge-base)
                    [ "${NO_BASE:-}" != 1 ] || return 1
                    printf 'merge-base-sha\n'
                    ;;
                *) return 1 ;;
            esac
        }
        make() { printf '%s\n' "$@"; }
        """
        return subprocess.run(
            ['sh', '-ec', textwrap.dedent(stubs) + textwrap.dedent(script)],
            env={'CI_DEFAULT_BRANCH': 'trunk', 'CI_COMMIT_SHA': 'commit-sha', **variables},
            capture_output=True, text=True, check=False)

    def assert_range(self, result, expected):
        self.assertEqual(0, result.returncode, result.stderr)
        self.assertEqual(['lint-image-allowlist', f'ALLOWLIST_RANGE={expected}'],
                         result.stdout.splitlines())

    def test_merge_request_range(self):
        result = self.run_ci(CI_PIPELINE_SOURCE='merge_request_event',
                             CI_MERGE_REQUEST_DIFF_BASE_SHA='mr-base')
        self.assert_range(result, 'mr-base..HEAD')
        self.assertEqual('', result.stderr)

    def test_default_branch_range(self):
        result = self.run_ci(CI_COMMIT_BRANCH='trunk', CI_COMMIT_BEFORE_SHA='before-sha')
        self.assert_range(result, 'before-sha..commit-sha')
        self.assertEqual('', result.stderr)

    def test_branch_ranges_fetch_default_ref(self):
        for branch, before in [('trunk', '0' * 40), ('feature', 'before-sha')]:
            with self.subTest(branch=branch):
                result = self.run_ci(CI_COMMIT_BRANCH=branch, CI_COMMIT_BEFORE_SHA=before)
                self.assert_range(result, 'merge-base-sha..HEAD')
                fetch, merge_base = result.stderr.splitlines()
                self.assertTrue(fetch.startswith('git fetch origin '))
                self.assertIn('trunk', fetch)
                self.assertEqual('git merge-base HEAD origin/trunk', merge_base)

    def test_missing_merge_base_fails(self):
        result = self.run_ci(CI_COMMIT_BRANCH='feature', NO_BASE='1')
        self.assertNotEqual(0, result.returncode)
        self.assertIn('cannot compute merge base', result.stderr)
        self.assertEqual('', result.stdout)
