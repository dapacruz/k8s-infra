"""Offline tests: python3 -m unittest discover -s scripts/pfsense -v."""
import os
from pathlib import Path
import subprocess
import tempfile
import unittest

SCRIPT = Path(__file__).with_name('pf-textfile-collector.sh')

# Packet/byte values from the supplied pfctl -vvsI sample, in order:
# In4 Pass/Block, Out4 Pass/Block, In6 Pass/Block, Out6 Pass/Block.
SAMPLE = {
    'all': [(0, 0)] * 8,
    'igc2': [(563625399, 519607782511), (587132, 445618653),
             (812116064, 802051908975), (282, 19720), (9273, 584256),
             (451480, 116968261), (3, 224), (0, 0)],
    'igc2.1000': [(930237, 525761180), (10119, 1507295),
                  (2409196, 2934150801), (0, 0), (638, 37128),
                  (29382, 2845886), (0, 0), (0, 0)],
    'igc3': [(635727886, 785795730048), (533630, 39725709),
             (384863200, 346161373980), (1188, 79207),
             (900395, 122453720), (0, 0), (0, 0), (0, 0)],
    'pfsync0 (skip)': [(0, 0)] * 8,
}


def fixture():
    lines = []
    for interface, values in SAMPLE.items():
        lines.extend([interface, '        Cleared:     Sat Dec  5 09:24:36 2026',
                      '        References:  37'])
        keys = [f'{direction}{version}/{action}:'
                for version in (4, 6) for direction in ('In', 'Out')
                for action in ('Pass', 'Block')]
        for key, (packets, size) in zip(keys, values):
            lines.append(f'        {key:<12}[ Packets: {packets:<18} Bytes: {size:<18} ]')
    return '\n'.join(lines) + '\n'


class CollectorTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name)
        self.directory = self.root / 'textfile'
        self.directory.mkdir()
        self.raw = self.root / 'raw'
        self.raw.write_text(fixture())
        self.mock = self.root / 'pfctl'
        self.mock.write_text('#!/bin/sh\n[ "$1" = "-vvsI" ] || exit 9\ncat "$PF_FIXTURE"\n')
        self.mock.chmod(0o700)
        self.env = dict(os.environ, PFCTL=str(self.mock),
                        TEXTFILE_DIR=str(self.directory), PF_FIXTURE=str(self.raw))

    def run_collector(self):
        return subprocess.run(['sh', str(SCRIPT)], env=self.env,
                              capture_output=True, text=True)

    def test_success_matches_sample_and_excludes_groups(self):
        result = self.run_collector()
        self.assertEqual(result.returncode, 0, result.stderr)
        text = (self.directory / 'pf_firewall.prom').read_text()
        self.assertIn('node_pf_blocked_packets_total{device="igc3",direction="in",ip_version="4"} 533630', text)
        self.assertIn('node_pf_blocked_packets_total{device="igc2",direction="in",ip_version="6"} 451480', text)
        self.assertIn('node_pf_blocked_bytes_total{device="igc2.1000",direction="in",ip_version="4"} 1507295', text)
        self.assertNotIn('device="all"', text)
        self.assertEqual(sum(l.startswith('node_pf_blocked_packets_total{') for l in text.splitlines()), 12)
        self.assertIn('node_pf_collection_success 1', (self.directory / 'pf_firewall_status.prom').read_text())
        self.assertEqual((self.directory / 'pf_firewall.prom').stat().st_mode & 0o777, 0o644)
        self.assertFalse(list(self.directory.glob('.pf-collector.*')))

    def test_bad_output_preserves_previous_counters(self):
        self.assertEqual(self.run_collector().returncode, 0)
        previous = (self.directory / 'pf_firewall.prom').read_bytes()
        for invalid in ('', fixture().replace('533630', 'invalid'),
                        fixture().replace('igc3\n', 'renamed\n'),
                        fixture() + 'igc3\n  In4/Block: [ Packets: 5 Bytes: 6 ]\n'):
            with self.subTest(invalid=invalid[:30]):
                self.raw.write_text(invalid)
                self.assertNotEqual(self.run_collector().returncode, 0)
                self.assertEqual((self.directory / 'pf_firewall.prom').read_bytes(), previous)
                self.assertIn('node_pf_collection_success 0', (self.directory / 'pf_firewall_status.prom').read_text())

    def test_pfctl_failure(self):
        self.mock.write_text('#!/bin/sh\nexit 1\n')
        self.assertNotEqual(self.run_collector().returncode, 0)
        self.assertFalse((self.directory / 'pf_firewall.prom').exists())
        self.assertIn('node_pf_collection_success 0', (self.directory / 'pf_firewall_status.prom').read_text())

    def test_counter_reset_is_not_accumulated(self):
        self.assertEqual(self.run_collector().returncode, 0)
        self.raw.write_text(fixture().replace('533630', '2'))
        self.assertEqual(self.run_collector().returncode, 0)
        self.assertIn('node_pf_blocked_packets_total{device="igc3",direction="in",ip_version="4"} 2\n', (self.directory / 'pf_firewall.prom').read_text())


if __name__ == '__main__':
    unittest.main()
