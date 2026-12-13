#!/usr/bin/env python3
"""Capture and compare filesystem trees without following symlinks."""
import argparse
from collections import Counter
import fnmatch
import hashlib
import json
import os
from pathlib import Path
import re
import stat
import subprocess
import sys


def emit(obj, out):
    out.write(json.dumps(obj, sort_keys=True, ensure_ascii=True, separators=(',', ':')) + '\n')


def files(root):
    def walk(directory, prefix=''):
        with os.scandir(directory) as entries:
            names = sorted(e.name for e in entries)
        for name in names:
            path = directory / name
            rel = prefix + '/' + name
            st = path.lstat()
            kind = ('file' if stat.S_ISREG(st.st_mode) else
                    'directory' if stat.S_ISDIR(st.st_mode) else
                    'symlink' if stat.S_ISLNK(st.st_mode) else
                    'fifo' if stat.S_ISFIFO(st.st_mode) else
                    'socket' if stat.S_ISSOCK(st.st_mode) else
                    'block' if stat.S_ISBLK(st.st_mode) else
                    'char' if stat.S_ISCHR(st.st_mode) else 'other')
            record = dict(section='file', path=rel, type=kind,
                          mode=stat.S_IMODE(st.st_mode), uid=st.st_uid, gid=st.st_gid,
                          size=st.st_size if kind == 'file' else None)
            if kind == 'file':
                digest = hashlib.sha256()
                with path.open('rb') as stream:
                    for chunk in iter(lambda: stream.read(1024 * 1024), b''):
                        digest.update(chunk)
                record['sha256'] = digest.hexdigest()
            elif kind == 'symlink':
                record['target'] = os.readlink(path)
            elif kind in ('block', 'char'):
                record['device'] = [os.major(st.st_rdev), os.minor(st.st_rdev)]
            yield record
            if kind == 'directory':
                yield from walk(path, rel)
    yield from walk(root)


def packages(root, entries):
    status = root / 'var/lib/dpkg/status'
    paths = {e['path']: e['type'] for e in entries}
    if paths.get('/var/lib/dpkg/status') != 'file':
        return
    for paragraph in status.read_text(encoding='utf-8').split('\n\n'):
        fields = {}
        for line in paragraph.splitlines():
            if line and not line[0].isspace() and ':' in line:
                key, value = line.split(':', 1)
                fields[key] = value.strip()
        if 'Package' in fields:
            yield dict(section='package', package=fields['Package'],
                       architecture=fields.get('Architecture', ''),
                       version=fields.get('Version', ''), status=fields.get('Status', ''))


def units(root, entries):
    for entry in entries:
        path = entry['path']
        if entry['type'] != 'symlink' or not path.startswith('/etc/systemd/system/'):
            continue
        relative = path[len('/etc/systemd/system/'):]
        parts = relative.split('/')
        if (len(parts) == 2 and parts[0].endswith(('.wants', '.requires'))) or (len(parts) == 1 and entry['target'] == '/dev/null'):
            yield dict(section='unit', path=path, state='masked' if entry['target'] == '/dev/null' else 'enabled', target=entry['target'])
    # systemd reads the first matching rule in lexically ordered preset files;
    # a same-named file in /etc overrides /run, /usr/local and /usr/lib.
    preset_files = {}
    paths = {e['path']: e['type'] for e in entries}
    for directory in ('etc/systemd/system-preset', 'run/systemd/system-preset',
                      'usr/local/lib/systemd/system-preset', 'usr/lib/systemd/system-preset', 'lib/systemd/system-preset'):
        base = root / directory
        if paths.get('/' + directory) == 'directory':
            for p in sorted(base.glob('*.preset')):
                preset_files.setdefault(p.name, p)
    rules = []
    for p in (preset_files[n] for n in sorted(preset_files)):
        if p.is_symlink() and os.readlink(p) == '/dev/null':
            continue
        if p.is_symlink() or not p.is_file():
            continue
        for line in p.read_text(encoding='utf-8').splitlines():
            words = line.split()
            if len(words) == 2 and words[0] in ('enable', 'disable'):
                rules.append(words)
    for entry in entries:
        path = entry['path']
        if path.startswith('/usr/lib/systemd/system/') and path.count('/') == 5 and entry['type'] in ('file', 'symlink'):
            name = path.rsplit('/', 1)[1]
            for action, pattern in rules:
                if fnmatch.fnmatchcase(name, pattern):
                    yield dict(section='preset', path=path, state=action)
                    break


DEFAULT_ALLOWLIST = Path(__file__).with_name('image-tree-allowlist.txt')
CATEGORIES = {'per-install-state', 'runtime-churn', 'user-data'}
PROFILES = {'fstab', 'hosts', 'refind', 'accounts'}
TOKEN = r'"[^"\n]*"|[^\s"#]+'
DISK_ID = re.compile(r'\b((?:PARTUUID|UUID|LABEL)=)(' + TOKEN + r')')


def account_ids(read):
    passwd = read('/etc/passwd') or ''
    accounts = [line.split(':') for line in passwd.splitlines()]
    regular = [row for row in accounts if len(row) == 7 and row[2].isdecimal()
               and int(row[2]) >= 1000 and int(row[2]) != 65534]
    if not regular:
        return set(), set()
    user = min(regular, key=lambda row: int(row[2]))
    names = {user[0], user[2]}
    shared_gid = any(row is not user and len(row) == 7 and row[3] == user[3]
                     for row in accounts)
    groups = set()
    for line in (read('/etc/group') or '').splitlines():
        row = line.split(':')
        if (len(row) == 4 and row[0] == user[0] and row[2] == user[3]
                and row[2].isdecimal() and int(row[2]) >= 1000 and not shared_gid
                and set(row[3].split(',')) <= {'', user[0]}):
            groups.add(row[0])
    return names, groups


def system_accounts(path, content, users, groups):
    database = path.rsplit('/', 1)[-1]
    rows = []
    for line in content.splitlines(keepends=True):
        row = line.rstrip('\n').split(':')
        if database in ('group', 'gshadow') and len(row) == 4:
            member_fields = (3,) if database == 'group' else (2, 3)
            for index in member_fields:
                row[index] = ','.join(name for name in row[index].split(',') if name not in users)
            if row[0] in groups and not any(row[index] for index in member_fields):
                continue
            rows.append(':'.join(row) + ('\n' if line.endswith('\n') else ''))
        elif row[0] not in users:
            rows.append(line)
    return ''.join(rows)


def normalise(profile, path, content, hostname, users, groups):
    if profile == 'accounts':
        return system_accounts(path, content, users, groups)
    if profile == 'hosts':
        if not hostname:
            return content
        name = re.compile(r'(?<![\w.-])' + re.escape(hostname) + r'(?![\w-])', re.IGNORECASE)
        lines = []
        for line in content.splitlines(keepends=True):
            body, marker, comment = line.partition('#')
            address = re.match(r'[ \t]*\S+[ \t]+', body)
            if address:
                body = body[:address.end()] + name.sub('<hostname>', body[address.end():])
            lines.append(body + marker + comment)
        return ''.join(lines)
    if profile == 'fstab':
        # Only the source column is per-install. Keep targets, options and comments.
        return re.sub(r'^([ \t]*)([^ \t#\n]+)', lambda m: m[1] + (
            '<device>' if m[2].startswith('/dev/') else
            DISK_ID.sub(r'\1<id>', m[2], count=1) if DISK_ID.match(m[2]) else m[2]),
            content, flags=re.MULTILINE)
    content = DISK_ID.sub(r'\1<id>', content)
    return re.sub(r'^(\s*volume[ \t]+)(' + TOKEN + r')', r'\1<volume>',
                  content, flags=re.MULTILINE | re.IGNORECASE)


def add_normalised(root, entries, rules):
    paths = {e['path']: e['type'] for e in entries}

    def read(path):
        if paths.get(path) == 'file':
            data = (root / path.lstrip('/')).read_bytes()
            if b'\0' not in data:
                return data.decode('utf-8', errors='surrogateescape')
        return None

    profiles = [rule for rule in rules if rule[0] == 'normalise']
    if not profiles:
        return
    hostname = (read('/etc/hostname') or '').strip()
    users, groups = account_ids(read)
    for entry in entries:
        if entry['type'] != 'file':
            continue
        path = entry['path']
        for rule in profiles:
            if not matches(path, rule):
                continue
            # The ESP also holds binaries and assets. Compare those by their raw hash.
            if rule[4] == 'refind' and not path.lower().endswith('.conf'):
                continue
            content = read(path)
            if content is not None:
                value = normalise(rule[4], path, content, hostname, users, groups)
                entry.setdefault('normalised', {})[rule[4]] = hashlib.sha256(
                    value.encode('utf-8', errors='surrogateescape')).hexdigest()


def snapshot(root, out, rules=None):
    root = Path(root)
    if not root.is_dir() or root.is_symlink():
        raise ValueError('root must be a directory, not a symlink')
    entries = list(files(root))
    add_normalised(root, entries, allowlist(DEFAULT_ALLOWLIST) if rules is None else rules)
    records = entries + list(packages(root, entries)) + list(units(root, entries))
    records.sort(key=lambda r: (r['section'], r.get('path', ''), r.get('package', ''), r.get('architecture', '')))
    for record in records:
        emit(record, out)


def load(path):
    result = {}
    with open(path, encoding='utf-8') as stream:
        for number, line in enumerate(stream, 1):
            record = json.loads(line)
            section = record['section']
            if section == 'package':
                key = (section, record['package'], record['architecture'])
            elif section in ('file', 'unit', 'preset'):
                key = (section, record['path'])
            else:
                raise ValueError(f'{path}:{number}: unknown section')
            if key in result:
                raise ValueError(f'{path}:{number}: duplicate record')
            result[key] = record
    return result


def allowlist(path):
    rules = []
    if not path:
        return rules
    section = None
    with open(path, encoding='utf-8') as stream:
        for number, line in enumerate(stream, 1):
            line = line.strip()
            if not line or line.startswith('#'):
                continue
            if line in ('[per-install]', '[expected]', '[normalise]', '[exclude]'):
                section = line[1:-1]
                continue
            if not section or line.startswith('['):
                raise ValueError(f'{path}:{number}: invalid allowlist section')
            fields = [field.strip() for field in line.split('\t')]
            normalising = section == 'normalise'
            if len(fields) != (4 if normalising else 3) or not all(fields):
                raise ValueError(f'{path}:{number}: expected a tab-separated glob, category and reason'
                                 + (' with a profile after the glob' if normalising else ''))
            pattern, category, reason = fields[0], fields[-2], fields[-1]
            profile = fields[1] if normalising else ''
            if category not in CATEGORIES:
                raise ValueError(f'{path}:{number}: invalid owner category {category!r}')
            if normalising and profile not in PROFILES:
                raise ValueError(f'{path}:{number}: unknown profile {profile!r}')
            if section == 'exclude' and (category != 'user-data' or
                                         not re.fullmatch(r'/[\w.-]+', pattern) or
                                         pattern in ('/.', '/..')):
                raise ValueError(f'{path}:{number}: exclusion requires a root-level path and user-data category')
            rules.append((section, pattern, category, reason, profile))
    return rules


def matches(name, rule):
    section, pattern, _, _, _ = rule
    if section == 'exclude':
        return name == pattern or name.startswith(pattern + '/')
    # A terminal /* selects a dedicated subtree. Other components match one level.
    if not fnmatch.fnmatchcase(name, pattern):
        return False
    if pattern == '*' or pattern.endswith('/*'):
        return True
    parts, patterns = name.split('/'), pattern.split('/')
    return len(parts) == len(patterns) and all(
        fnmatch.fnmatchcase(part, glob) for part, glob in zip(parts, patterns))


def compare(a, b, rules, suppressed=None):
    changes = []
    precedence = {'exclude': 0, 'normalise': 1, 'expected': 2, 'per-install': 3}
    rules = sorted(rules, key=lambda rule: precedence[rule[0]])
    for key in sorted(a.keys() | b.keys()):
        old, new = a.get(key), b.get(key)
        if old == new:
            continue
        section = key[0]
        name = key[1] if section != 'package' else key[1] + ':' + key[2]
        kind = 'added' if old is None else 'removed' if new is None else 'changed'
        before, after = old or {}, new or {}
        fields = sorted(k for k in before.keys() | after.keys()
                        if k != 'normalised' and before.get(k) != after.get(k))
        rule = next((rule for rule in rules if matches(name, rule)), None) if section == 'file' else None
        normalised_equal = False
        if rule and rule[0] == 'normalise':
            profile = rule[4]
            left = before.get('normalised', {}).get(profile)
            right = after.get('normalised', {}).get(profile)
            normalised_equal = bool(left and left == right)
            if left and right and not normalised_equal and 'sha256' not in fields:
                fields.append('normalised')
        if not fields:
            continue
        change = dict(section=section, name=name, change=kind, fields=fields,
                      old={k: v for k, v in old.items() if k != 'normalised'} if old else None,
                      new={k: v for k, v in new.items() if k != 'normalised'} if new else None,
                      classification='unexplained', reason='')
        if rule:
            action, pattern, category, reason, _ = rule
            if action != 'normalise' or (normalised_equal and set(fields) <= {'sha256', 'size'}):
                classification = 'excluded' if action == 'exclude' else action
                change.update(classification=classification, reason=reason, rule=pattern,
                              category=category)
                if suppressed is not None:
                    suppressed.append((rule, change))
        if change['classification'] == 'unexplained':
            changes.append(change)
    return changes


def report(a, b, rules):
    suppressed = []
    changes = compare(a, b, rules, suppressed)
    counts = Counter(rule for rule, _ in suppressed)
    return dict(changes=changes, suppressed=dict(
        total=len(suppressed), entries=[change for _, change in suppressed],
        rules=[dict(section=section, pattern=pattern, category=category, reason=reason,
                    profile=profile, count=count)
               for (section, pattern, category, reason, profile), count in counts.items()]))


def print_report(result):
    for change in result['changes']:
        detail = ', '.join(change['fields'])
        print(f"unexplained: {change['section']} {change['change']} {change['name']}: {detail}")
    suppressed = result['suppressed']
    print(f"suppressed (total {suppressed['total']})")
    for rule in suppressed['rules']:
        print(f"  [{rule['section']}] {rule['pattern']} (count {rule['count']}) "
              f"{rule['category']}: {rule['reason']}")
    for entry in suppressed['entries']:
        print(f"  {entry['classification']}: {entry['change']} {entry['name']}")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    sub = parser.add_subparsers(dest='command', required=True)
    snap = sub.add_parser('snapshot')
    snap.add_argument('root')
    snap.add_argument('--out')
    snap.add_argument('--allow', default=DEFAULT_ALLOWLIST)
    diff = sub.add_parser('diff')
    diff.add_argument('a')
    diff.add_argument('b')
    diff.add_argument('--allow')
    diff.add_argument('--format', choices=('text', 'json'), default='text')
    squash = sub.add_parser('squashfs-list')
    squash.add_argument('image')
    args = parser.parse_args()
    try:
        if args.command == 'snapshot':
            rules = allowlist(args.allow)
            if args.out:
                with open(args.out, 'w', encoding='utf-8', newline='\n') as out:
                    snapshot(args.root, out, rules)
            else:
                snapshot(args.root, sys.stdout, rules)
        elif args.command == 'diff':
            result = report(load(args.a), load(args.b), allowlist(args.allow))
            if args.format == 'json':
                json.dump(result, sys.stdout, sort_keys=True, ensure_ascii=True, indent=2)
                print()
            else:
                print_report(result)
            return int(bool(result['changes']))
        else:
            return subprocess.run(['unsquashfs', '-ll', args.image], check=False).returncode
    except (OSError, ValueError, KeyError, json.JSONDecodeError) as exc:
        print(f'error: {exc}', file=sys.stderr)
        return 2
    return 0


if __name__ == '__main__':
    sys.exit(main())
