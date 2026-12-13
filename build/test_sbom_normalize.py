import json, os, sys, tempfile, unittest
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from sbom_normalize import normalize_kernel_spdx


class NormalizeKernel(unittest.TestCase):
    def run_case(self, version):
        doc = {'packages': [
            {'name': 'linux-kernel', 'versionInfo': version, 'externalRefs': [
                {'referenceLocator': f'cpe:2.3:o:linux:linux_kernel:{version}:*:*:*:*:*:*:*'},
                {'referenceLocator': f'pkg:generic/linux-kernel@{version}'}]},
            {'name': 'libkrb5-3', 'versionInfo': '1.22.1-3-t2-ncz', 'externalRefs': []}]}
        with tempfile.TemporaryDirectory() as d:
            src, dst = os.path.join(d, 's.json'), os.path.join(d, 'd.json')
            json.dump(doc, open(src, 'w'))
            m = normalize_kernel_spdx(src, dst)
            return m, json.load(open(dst)), json.load(open(src))

    def test_strips_local_suffix_in_scan_copy_only(self):
        m, out, src = self.run_case('7.3.5-t2-ncz')
        k = out['packages'][0]
        self.assertEqual(k['versionInfo'], '7.3.5')
        self.assertTrue(k['externalRefs'][0]['referenceLocator'].startswith('cpe:2.3:o:linux:linux_kernel:7.3.5:'))
        self.assertEqual(k['externalRefs'][1]['referenceLocator'], 'pkg:generic/linux-kernel@7.3.5')
        self.assertEqual(m, {'7.3.5': '7.3.5-t2-ncz'})
        self.assertEqual(src['packages'][0]['versionInfo'], '7.3.5-t2-ncz')

    def test_keeps_rc_and_leaves_other_packages(self):
        m, out, _ = self.run_case('7.4.0-rc4-t2-ncz')
        self.assertEqual(out['packages'][0]['versionInfo'], '7.4.0-rc4')
        self.assertEqual(out['packages'][1]['versionInfo'], '1.22.1-3-t2-ncz')

    def test_plain_version_untouched(self):
        m, out, _ = self.run_case('7.3.5')
        self.assertEqual(m, {})
        self.assertEqual(out['packages'][0]['versionInfo'], '7.3.5')


if __name__ == '__main__':
    unittest.main()
