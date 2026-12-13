"""Scanner-input normalisation for the SBOM gate.

The custom kernel carries a local release suffix (for example 7.3.5-t2-ncz).
Scanners compare that string against stable-branch fix ranges and report
fixes from older branches as unfixed. Strip the local suffix from a scan copy
only; the stored SPDX file keeps the real version string.
"""
import json
import re

LOCAL_SUFFIX = re.compile(r'-t2-ncz$')


def normalize_kernel_spdx(src, dst):
    """Write a scan copy of the SPDX file at src to dst.

    Returns {normalised_version: original_version} for linux-kernel packages.
    """
    doc = json.load(open(src))
    mapping = {}
    for pkg in doc.get('packages', []):
        if pkg.get('name') != 'linux-kernel':
            continue
        orig = pkg.get('versionInfo', '')
        norm = LOCAL_SUFFIX.sub('', orig)
        if norm == orig:
            continue
        mapping[norm] = orig
        pkg['versionInfo'] = norm
        for ref in pkg.get('externalRefs', []):
            loc = ref.get('referenceLocator', '')
            ref['referenceLocator'] = loc.replace(orig, norm)
    with open(dst, 'w') as fh:
        json.dump(doc, fh)
    return mapping
