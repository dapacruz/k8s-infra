# PF / mbuf / gateway textfile collector

`pf-textfile-collector.sh` reads `pfctl -vvsI`, `pfctl -si`, `pfctl -sm`,
`netstat -m` and the dpinger gateway-monitor status sockets without changing
rules, clearing counters, or enabling/disabling PF. It is based on the output
supplied from pfSense 26.07.2-RELEASE. Only base-system sh/awk/nc are required.

## Metrics

| File | Metric | Source |
| --- | --- | --- |
| `pf_firewall.prom` | `node_pf_blocked_packets_total`, `node_pf_blocked_bytes_total` | `pfctl -vvsI` |
| | `node_pf_state_entries`, `node_pf_state_{searches,inserts,removals}_total` | `pfctl -si` State Table |
| | `node_pf_counters_total{counter}` (match, state-mismatch, memory, ...) | `pfctl -si` Counters |
| | `node_pf_limit{limit}` (states, src-nodes, frags, ...) | `pfctl -sm` |
| | `node_mbuf_clusters{state=current\|cache\|total}`, `node_mbuf_clusters_max`, `node_mbuf_requests_denied_total{type}` | `netstat -m` |
| | `node_pf_collection_last_success_unixtime_seconds` | |
| `pf_firewall_status.prom` | `node_pf_collection_success` | |
| `pf_gateways.prom` | `node_pf_gateway_rtt_seconds`, `node_pf_gateway_rtt_stddev_seconds`, `node_pf_gateway_loss_ratio` `{gateway,monitor}` | dpinger sockets |
| | `node_pf_gateway_monitor_ready{gateway,monitor}`, `node_pf_gateway_monitors_found`, `node_pf_gateway_collection_unixtime_seconds` | |

Naming: base units (seconds, ratio 0–1), `_total` for cumulative counters. The
`node_pf_` prefix marks this collector (gateways included); mbufs use `node_mbuf_`
because they are kernel, not PF, state. `node_pfsense_*` is avoided: that prefix
belongs to the pfSense Node Exporter package.

PF/mbuf sources are all-or-nothing: if any command fails or its format changes,
the previous `pf_firewall.prom` is retained and the success gauge set to 0.

Gateways are collected first and independently, so a pfctl failure does not hide
gateway data. pfSense runs one dpinger per gateway with a socket
`/var/run/dpinger_<gateway>~<srcip>~<monitor>.sock`; connecting returns one line
`<gateway> <rtt_usec> <stddev_usec> <loss_pct>`. The gateway and monitor labels come
from the socket name (srcip is not exported: it may be an md5 and changes with
DHCP). A socket that cannot be read, names a different gateway, or answers
`<gateway> 0 0 0` (dpinger starting up, treated as not ready by pfSense too)
gets `monitor_ready 0` and no latency/loss samples. A stale socket left by a
deleted gateway also shows as not ready; remove it if dpinger is not running for it.

It exports blocked packet and byte counters for **igc2 (LAN), igc2.1000 (Guest),
and igc3 (WAN)**, separated by in/out and IPv4/IPv6. Interface groups (`all`,
`vlan`, etc.) are deliberately excluded. Change the explicit interface list in
the script if assignments change. All eight Pass/Block input rows must be present
for each selected interface or collection fails rather than publishing zeros.

## Install on pfSense

Review the script, then copy it from this repository to the firewall using your
normal secure file-transfer workflow. For example, from your workstation at the
repository root, if this account has access to `/root`:

```sh
scp scripts/pfsense/pf-textfile-collector.sh admin@cruzwall.cruznet.io:/root/pf-textfile-collector.sh
```

In a root shell on **pfSense** (root's login shell is tcsh, so loops are wrapped in `sh -c`):

```sh
ls -ld /var/tmp/node_exporter
ls -l /var/run/dpinger_*.sock
sh -c 'for s in /var/run/dpinger_*.sock; do /usr/bin/nc -U -w 3 "$s" < /dev/null; done'
install -o root -g wheel -m 0755 /root/pf-textfile-collector.sh /usr/local/sbin/pf-textfile-collector.sh
/usr/local/sbin/pf-textfile-collector.sh
```

Use the existing Node Exporter textfile directory. Before running as root, confirm
it is a real, trusted directory owned by root and not writable by untrusted users
or groups. Do not blindly change its permissions: other package collectors may
also use it. Node Exporter must be able to traverse/read it. The script publishes
0644 metric files via atomic rename in the same directory, leaving other
collectors files untouched. Temporary files do not have a `.prom` suffix.

Verify in Grafana Explore after the next scrape:

```promql
node_pf_collection_success{job="pfsense"}
node_pf_blocked_packets_total{job="pfsense",device="igc3"}
node_pf_state_entries{job="pfsense"}
node_mbuf_clusters_max{job="pfsense"}
node_pf_gateway_monitor_ready{job="pfsense"}
```

The `nc` loop above should print one `<gateway> <usec> <usec> <pct>` line per
gateway; compare with Status > Gateways (pfSense shows ms = usec / 1000).

Expect success `1` and four WAN counter series (in/out, IPv4/IPv6). These are
cumulative packets, not new connections. The script also exports blocked bytes.

## Schedule every minute

Using the pfSense Cron package UI **if already installed** (Services → Cron),
create a task with all five time fields set to `*`, user `root`, and command:

```sh
/usr/bin/lockf -t 0 /var/run/pf-textfile-collector.lock /usr/local/sbin/pf-textfile-collector.sh
```

The lock prevents overlapping scheduled runs. Do not hand-edit the generated
`/etc/crontab`: pfSense can overwrite it. If the Cron UI is not available, choose
and review a supported scheduling method before proceeding. The script must run
with permission to read `/dev/pf`; root is the straightforward option.

Keep the script in Git. Custom files under `/usr/local/sbin` are not guaranteed to
be included in pfSense config.xml backups or survive upgrades/reinstallation.
Verify/reinstall it after upgrades. Verify the textfile directory exists after a
reboot, especially if RAM disks are enabled; do not assume `/var/tmp` persists.
A saved cron entry alone does not back up the executable.

## Kubernetes deployment

Install and schedule the script **before pushing the dashboard/rule changes**.
Flux does not install scripts on the firewall. The new collection-health alert
fires after 10 minutes if collection is missing, failing, or more than 3 minutes
stale. Existing exporter/collector alerts continue to apply.

The Grafana dashboard adds inbound/outbound blocked packets/sec and bytes/sec
panels split by interface/IP family (using the interface selector), gateway
latency/loss/monitor status, PF state table utilization and insert/removal rates,
PF counter rates (excluding `match`), and mbuf cluster utilization/denials.
Alerts: state table >80% (warning) / >95% (critical), PF `memory` drops, mbuf
clusters >80%, mbuf requests denied, gateway 100% loss (critical), loss >10%,
RTT >150 ms, and gateway monitoring unavailable/stale. Wait at least several minutes
for enough collection samples to form rates. The panel minimum interval is one
minute, matching collection frequency, not the 30-second Prometheus scrape.
Stale data is hidden after 3 minutes so a stopped task is not graphed as zero
blocked traffic. Gateway panels use the gateway file's own timestamp.

On command/parse failure, the previous counter file and last-success timestamp
are retained and a separate success gauge is set to zero. If the script cannot
write any files, the last-success timestamp still ages and triggers the alert.
PF counter resets are passed through, not accumulated locally; Prometheus rate()
handles observed decreases, though increments lost between collections cannot be
recovered. Counters do not require firewall logging to be enabled.

## Offline tests

```sh
PYTHONDONTWRITEBYTECODE=1 python3 -m unittest discover -s scripts/pfsense -v
sh -n scripts/pfsense/pf-textfile-collector.sh
```

Tests use a fake pfctl and temporary directory; they never contact a firewall.
Fake pfctl/netstat/nc and regular files standing in for dpinger sockets are used.
They cover supplied WAN/LAN/Guest values, `pfctl -si`/`-sm`/`netstat -m` parsing,
exclusions, invalid/missing/duplicate input, command failures, retained last-good
data, counter resets, and dpinger replies (valid, starting, empty, mismatched,
bad socket names, none). The `pfctl -si` fixture is a verbatim capture
from cruzwall; still confirm one real run before scheduling. These tests
run on the development host; validate one real execution on pfSense before
scheduling it.

## Rollback

Remove/disable the scheduled task first. Then remove only the three collector
files `pf_firewall.prom`, `pf_firewall_status.prom` and `pf_gateways.prom` from the textfile directory
and remove the installed collector script if no longer wanted. Also revert the
PF-specific dashboard panels, `PfSensePFCounterCollectionFailed` and
`PfSenseGatewayMonitorUnavailable` rules (plus the other new PF/mbuf/gateway
rules), or the missing-data alerts will fire. Do not remove other textfile collector files.
