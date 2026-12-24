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


# Verbatim pfctl -si from cruzwall (pfSense 26.07.2), incl. trailing spaces.
INFO = '''Status: Enabled for 18 days 07:07:37          Debug: Urgent

Interface Stats for igc2              IPv4             IPv6
  Bytes In                    522029374415        118530999
  Bytes Out                   804750516486              224
  Packets In
    Passed                       566347865             9364
    Blocked                         595596           455546
  Packets Out
    Passed                       816065158                3
    Blocked                            282                0

State Table                          Total             Rate
  current entries                     1383               
  searches                      2419769409         1530.7/s
  inserts                         17310477           11.0/s
  removals                        17309099           10.9/s
Counters
  match                           18774669           11.9/s
  bad-offset                             0            0.0/s
  fragment                               1            0.0/s
  short                                  0            0.0/s
  normalize                              4            0.0/s
  memory                                 0            0.0/s
  bad-timestamp                          0            0.0/s
  congestion                             0            0.0/s
  ip-option                             68            0.0/s
  proto-cksum                            0            0.0/s
  state-mismatch                    166034            0.1/s
  state-insert                           5            0.0/s
  state-limit                            0            0.0/s
  src-limit                              0            0.0/s
  synproxy                               0            0.0/s
  map-failed                             2            0.0/s
  translate                              0            0.0/s
'''
COUNTER_COUNT = 17


LIMITS = """  states        hard limit   389000
src-nodes     hard limit   389000
frags         hard limit     5000
table-entries hard limit  2000000
anchors       hard limit      512
eth-anchors   hard limit        0
"""

MBUFS = """10777/9428/20205 mbufs in use (current/cache/total)
3174/5862/9036/1000000 mbuf clusters in use (current/cache/total/max)
79/1771 mbuf+clusters out of packet secondary zone in use (current/cache)
0/450/450/524288 4k (page size) jumbo clusters in use (current/cache/total/max)
0/0/0/524288 9k jumbo clusters in use (current/cache/total/max)
0/0/0/19994 16k jumbo clusters in use (current/cache/total/max)
9042K/15881K/24923K bytes allocated to network (current/cache/total)
0/7/0 requests for mbufs denied (mbufs/clusters/mbuf+clusters)
0/0/0 requests for mbufs delayed (mbufs/clusters/mbuf+clusters)
"""

# Fake pfctl/netstat dispatch on their arguments; fake nc prints the "socket"
# file, which the tests create as a regular file holding dpinger's reply line.
FAKE_PFCTL = """#!/bin/sh
case "$1" in
-vvsI) cat "$PF_FIXTURE" ;;
-si) cat "$PF_INFO_FIXTURE" ;;
-sm) cat "$PF_LIMITS_FIXTURE" ;;
*) exit 9 ;;
esac
"""
FAKE_NETSTAT = '#!/bin/sh\n[ "$1" = "-m" ] || exit 9\ncat "$MBUF_FIXTURE"\n'
FAKE_NC = '#!/bin/sh\n[ "$1" = "-U" ] || exit 9\nfor last; do :; done\ncat "$last"\n'


class CollectorTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name)
        self.directory = self.root / 'textfile'
        self.directory.mkdir()
        self.raw = self.root / 'raw'
        self.raw.write_text(fixture())
        self.info = self.root / 'info'
        self.info.write_text(INFO)
        self.limits = self.root / 'limits'
        self.limits.write_text(LIMITS)
        self.mbufs = self.root / 'mbufs'
        self.mbufs.write_text(MBUFS)
        self.dpinger = self.root / 'run'
        self.dpinger.mkdir()
        self.mock = self.tool('pfctl', FAKE_PFCTL)
        self.env = dict(os.environ, PFCTL=str(self.mock),
                        NETSTAT=str(self.tool('netstat', FAKE_NETSTAT)),
                        NC=str(self.tool('nc', FAKE_NC)),
                        DPINGER_DIR=str(self.dpinger),
                        TEXTFILE_DIR=str(self.directory), PF_FIXTURE=str(self.raw),
                        PF_INFO_FIXTURE=str(self.info),
                        PF_LIMITS_FIXTURE=str(self.limits),
                        MBUF_FIXTURE=str(self.mbufs))

    def tool(self, name, body):
        path = self.root / name
        path.write_text(body)
        path.chmod(0o700)
        return path

    def metrics(self, name='pf_firewall.prom'):
        return (self.directory / name).read_text()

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

    def test_state_table_counters_limits_and_mbufs(self):
        result = self.run_collector()
        self.assertEqual(result.returncode, 0, result.stderr)
        text = self.metrics()
        for line in ('node_pf_state_entries 1383',
                     'node_pf_state_searches_total 2419769409',
                     'node_pf_state_inserts_total 17310477',
                     'node_pf_state_removals_total 17309099',
                     'node_pf_counters_total{counter="state-mismatch"} 166034',
                     'node_pf_counters_total{counter="translate"} 0',
                     'node_pf_counters_total{counter="map-failed"} 2',
                     'node_pf_limit{limit="states"} 389000',
                     'node_pf_limit{limit="eth-anchors"} 0',
                     'node_mbuf_clusters{state="current"} 3174',
                     'node_mbuf_clusters{state="total"} 9036',
                     'node_mbuf_clusters_max 1000000',
                     'node_mbuf_requests_denied_total{type="clusters"} 7'):
            self.assertIn(line + '\n', text)
        self.assertEqual(sum(l.startswith('node_pf_counters_total{') for l in text.splitlines()), COUNTER_COUNT)
        self.assertNotIn('Bytes In', text)

    def test_each_source_must_parse(self):
        self.assertEqual(self.run_collector().returncode, 0)
        previous = (self.directory / 'pf_firewall.prom').read_bytes()
        cases = [(self.info, INFO.replace('  state-mismatch', '  renamed-mismatch')),
                 (self.info, INFO.replace('  current entries', '  current things')),
                 (self.info, INFO.replace('166034', '16x034')),
                 (self.info, INFO + '  match  1  0.0/s\n'),
                 (self.limits, LIMITS.replace('states ', 'statez ')),
                 (self.limits, LIMITS + 'garbage\n'),
                 (self.mbufs, MBUFS.replace('/1000000 mbuf clusters', ' mbuf clusters')),
                 (self.mbufs, MBUFS.replace('requests for mbufs denied', 'requests refused'))]
        for path, content in cases:
            with self.subTest(file=path.name, content=content[-60:]):
                original = path.read_text()
                path.write_text(content)
                self.assertNotEqual(self.run_collector().returncode, 0)
                self.assertEqual((self.directory / 'pf_firewall.prom').read_bytes(), previous)
                self.assertIn('node_pf_collection_success 0', self.metrics('pf_firewall_status.prom'))
                path.write_text(original)

    def test_command_failures(self):
        for var, body in (('NETSTAT', '#!/bin/sh\nexit 1\n'),
                          ('PFCTL', FAKE_PFCTL.replace('-si) cat "$PF_INFO_FIXTURE"', '-si) exit 1')),
                          ('PFCTL', FAKE_PFCTL.replace('-sm) cat "$PF_LIMITS_FIXTURE"', '-sm) exit 1'))):
            with self.subTest(var=var, body=body[-40:]):
                env = dict(self.env)
                env[var] = str(self.tool('broken', body))
                result = subprocess.run(['sh', str(SCRIPT)], env=env, capture_output=True, text=True)
                self.assertNotEqual(result.returncode, 0)
                self.assertFalse((self.directory / 'pf_firewall.prom').exists())

    def sock(self, name, reply):
        (self.dpinger / name).write_text(reply)

    def test_gateways(self):
        self.sock('dpinger_WAN_DHCP~203.0.113.7~1.1.1.1.sock', 'WAN_DHCP 12345 678 3\n')
        self.sock('dpinger_WAN_DHCP6~a1b2c3d4~2606:4700:4700::1111.sock', 'WAN_DHCP6 9000 100 0\n')
        self.sock('dpinger_STARTING~10.0.0.1~10.0.0.2.sock', 'STARTING 0 0 0\n')
        self.sock('dpinger_DEAD~10.0.0.1~10.0.0.3.sock', '')
        self.sock('dpinger_OTHER~10.0.0.1~10.0.0.4.sock', 'MISMATCH 1 1 1\n')
        self.sock('dpinger_bad"name~1~2.sock', 'x 1 1 1\n')
        self.sock('not_dpinger.sock', 'x 1 1 1\n')
        result = self.run_collector()
        self.assertEqual(result.returncode, 0, result.stderr)
        text = self.metrics('pf_gateways.prom')
        wan = 'gateway="WAN_DHCP",monitor="1.1.1.1"'
        wan6 = 'gateway="WAN_DHCP6",monitor="2606:4700:4700::1111"'
        for line in ('node_pf_gateway_monitors_found 5',
                     f'node_pf_gateway_monitor_ready{{{wan}}} 1',
                     f'node_pf_gateway_rtt_seconds{{{wan}}} 0.012345',
                     f'node_pf_gateway_rtt_stddev_seconds{{{wan}}} 0.000678',
                     f'node_pf_gateway_loss_ratio{{{wan}}} 0.03',
                     f'node_pf_gateway_rtt_seconds{{{wan6}}} 0.009000',
                     'node_pf_gateway_monitor_ready{gateway="STARTING",monitor="10.0.0.2"} 0',
                     'node_pf_gateway_monitor_ready{gateway="DEAD",monitor="10.0.0.3"} 0',
                     'node_pf_gateway_monitor_ready{gateway="OTHER",monitor="10.0.0.4"} 0'):
            self.assertIn(line + '\n', text)
        self.assertNotIn('rtt_seconds{gateway="STARTING"', text)
        self.assertNotIn('bad', text)
        self.assertIn('node_pf_gateway_collection_unixtime_seconds ', text)
        self.assertEqual((self.directory / 'pf_gateways.prom').stat().st_mode & 0o777, 0o644)
        # Families must be contiguous for the Prometheus text format.
        names = [l.split('{')[0].split(' ')[0] for l in text.splitlines() if not l.startswith('#')]
        self.assertEqual(names, sorted(names, key=names.index))
        self.assertEqual(len(set(names)), len([n for i, n in enumerate(names) if i == 0 or names[i - 1] != n]))

    def test_gateways_published_when_pf_fails(self):
        self.sock('dpinger_WAN_DHCP~203.0.113.7~1.1.1.1.sock', 'WAN_DHCP 12345 678 3\n')
        self.mock.write_text('#!/bin/sh\nexit 1\n')
        self.assertNotEqual(self.run_collector().returncode, 0)
        self.assertIn('node_pf_gateway_loss_ratio{gateway="WAN_DHCP",monitor="1.1.1.1"} 0.03', self.metrics('pf_gateways.prom'))

    def test_no_gateways(self):
        self.assertEqual(self.run_collector().returncode, 0)
        text = self.metrics('pf_gateways.prom')
        self.assertIn('node_pf_gateway_monitors_found 0\n', text)
        self.assertNotIn('node_pf_gateway_monitor_ready{', text)

    def test_counter_reset_is_not_accumulated(self):
        self.assertEqual(self.run_collector().returncode, 0)
        self.raw.write_text(fixture().replace('533630', '2'))
        self.assertEqual(self.run_collector().returncode, 0)
        self.assertIn('node_pf_blocked_packets_total{device="igc3",direction="in",ip_version="4"} 2\n', (self.directory / 'pf_firewall.prom').read_text())


if __name__ == '__main__':
    unittest.main()
