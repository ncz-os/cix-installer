#!/usr/bin/env python3
"""Require a commit-body reason for each changed image allowlist entry."""

import argparse
from collections import Counter
import re
import subprocess
import sys

ALLOWLIST = 'tools/image-tree-allowlist.txt'


def git(*args):
    return subprocess.check_output(['git', *args], text=True).strip('\n')


def entries(lines):
    section = ''
    result = Counter()
    for line in lines:
        line = line.strip()
        if line.startswith('['):
            section = line
        elif line and not line.startswith('#'):
            result[section, line] += 1
    return result


def changed_paths(diff):
    old, new = [], []
    in_hunk = False
    for line in diff.splitlines():
        if line.startswith('@@ '):
            in_hunk = True
        elif in_hunk and line[:1] in {' ', '-', '+'}:
            if line[0] != '+':
                old.append(line[1:])
            if line[0] != '-':
                new.append(line[1:])
    old_entries, new_entries = entries(old), entries(new)
    return {line.split('\t', 1)[0].strip()
            for _, line in (old_entries - new_entries) | (new_entries - old_entries)}


def main():
    parser = argparse.ArgumentParser(description=__doc__, epilog='make lint requires ALLOWLIST_RANGE to be set to the range to review.')
    parser.add_argument('range', help='A..B or A...B')
    revision_range = parser.parse_args().range
    match = re.fullmatch(r'([^.\s][^\s]*?)\.(\.?\.)([^.\s][^\s]*)', revision_range)
    if not match or any(ref.startswith('-') for ref in (match[1], match[3])):
        parser.error('expected A..B or A...B (make lint reads it from ALLOWLIST_RANGE, e.g. make lint ALLOWLIST_RANGE=BASE..HEAD)')
    try:
        if match[2] == '..':
            revision_range = f"{git('merge-base', match[1], match[3])}..{match[3]}"
        diff = git('diff', '--no-ext-diff', '--no-textconv', '--no-renames', '--text',
                   '--unified=2147483647', revision_range, '--', ALLOWLIST)
        paths = changed_paths(diff)
        if not paths:
            print('Image allowlist check: no entry changes.')
            return 0
        bodies = git('log', '--format=%b', revision_range, '--')
        documented = set()
        for line in bodies.splitlines():
            match = re.fullmatch(r'allowlist change: (.+?):[ \t]+(\S.*)', line)
            if match:
                documented.add(match[1])
        missing = sorted(paths - documented)
        for path in missing:
            print(f'Missing commit-body reason for {path} (allowlist change: {path}: <reason>)')
        if missing:
            return 1
        print(f'Image allowlist check: {len(paths)} changed paths documented.')
        return 0
    except (OSError, subprocess.CalledProcessError) as exc:
        print(f'Image allowlist check: {exc}', file=sys.stderr)
        return 2


if __name__ == '__main__':
    sys.exit(main())
