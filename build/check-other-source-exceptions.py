#!/usr/bin/env python3
"""check-other-source-exceptions.py -- consistency gate for manifests/other-source-exceptions.tsv.

Fails (rc 1) when a build/sbom-accepted-risk.tsv row whose reason names sid/forky has no ledger
row for the same (package, version), when a ledger row has no accepted-risk row left (stale:
remove it), or when review_by has passed. rc 2 = bad input."""
import argparse, datetime as dt, os, re, sys

def rows(path):
    out = []
    for l in open(path, encoding='utf-8'):
        if l.startswith('#') or not l.strip() or l.startswith(('package\t', 'package ')):
            continue
        out.append(l.rstrip('\n').split('\t'))
    return out

def main():
    root = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
    ap = argparse.ArgumentParser()
    # Real ledgers are private; fall back to the empty stubs in the repo.
    # Host configuration: NCZ_PRIVATE_LEDGER_DIR, else the first line of
    # ~/.config/ncz/private-ledger-dir, else none.
    priv = os.environ.get('NCZ_PRIVATE_LEDGER_DIR', '')
    explicit = 'NCZ_PRIVATE_LEDGER_DIR' in os.environ
    if not priv:
        conf = os.path.join(os.environ.get('XDG_CONFIG_HOME') or os.path.expanduser('~/.config'),
                            'ncz', 'private-ledger-dir')
        try:
            with open(conf, encoding='utf-8') as f:
                priv = f.readline().strip()
        except OSError:
            priv = ''
    def pick(name, stub):
        p = os.path.join(priv, name) if priv else ''
        if p and os.access(p, os.R_OK):
            return p
        if explicit:
            print(f'check-other-source-exceptions: NCZ_PRIVATE_LEDGER_DIR is set but {p} is unreadable', file=sys.stderr)
            sys.exit(2)
        print(f'check-other-source-exceptions: WARNING: private ledger {p or "(not configured)"} not found; using the empty public stub', file=sys.stderr)
        return os.path.join(root, stub)
    ap.add_argument('--ledger', default=pick('other-source-exceptions.tsv', 'manifests/other-source-exceptions.tsv'))
    ap.add_argument('--risk', default=pick('sbom-accepted-risk.tsv', 'build/sbom-accepted-risk.tsv'))
    ap.add_argument('--today', default=dt.date.today().isoformat())
    a = ap.parse_args()
    try:
        led = rows(a.ledger); risk = rows(a.risk)
    except OSError as e:
        print(f'check-other-source-exceptions: {e}', file=sys.stderr); return 2
    have = {}
    for r in led:
        if len(r) != 7:
            print(f'FAIL malformed ledger row: {r!r}'); return 2
        have[(r[0], r[1])] = r
    bad = 0
    need = set()
    for r in risk:
        if len(r) < 5 or not re.search(r'sid|forky|pinned archive|re-pin|substrate|testing', r[3], re.I):
            continue
        k = (r[0], r[1]); need.add(k)
        if k not in have:
            print(f'FAIL {k[0]} {k[1]} {r[2]}: accepted-risk row names an outside source but has no row in other-source-exceptions.tsv'); bad += 1
    for k, r in have.items():
        if k not in need:
            print(f'FAIL {k[0]} {k[1]}: stale ledger row, no accepted-risk row left'); bad += 1
        if r[6] < a.today:
            print(f'FAIL {k[0]} {k[1]}: review_by {r[6]} has passed'); bad += 1
    print(f'other-source-exceptions: {len(have)} rows, {bad} problem(s)')
    return 1 if bad else 0

if __name__ == '__main__':
    sys.exit(main())
