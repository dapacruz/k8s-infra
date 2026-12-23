# PF blocked-packet textfile collector

`pf-textfile-collector.sh` reads `pfctl -vvsI` without changing rules, clearing
counters, or enabling/disabling PF. It is based on the output supplied from
pfSense 26.07.2-RELEASE. No extra runtime beyond base sh/awk tools is required.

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

In a root shell on **pfSense**:

```sh
ls -ld /var/tmp/node_exporter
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
```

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

The Grafana dashboard adds inbound/outbound blocked-packets/sec panels split by
interface/IP family, using the interface selector. Wait at least several minutes
for enough collection samples to form rates. The panel minimum interval is one
minute, matching collection frequency, not the 30-second Prometheus scrape.
Stale data is hidden after 3 minutes so a stopped task is not graphed as zero
blocked traffic.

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
They cover supplied WAN/LAN/Guest values, exclusions, invalid/missing/duplicate
input, command failures, retained last-good data, and counter resets. These tests
run on the development host; validate one real execution on pfSense before
scheduling it.

## Rollback

Remove/disable the scheduled task first. Then remove only the two collector
files `pf_firewall.prom` and `pf_firewall_status.prom` from the textfile directory
and remove the installed collector script if no longer wanted. Also revert the
PF-specific dashboard panels and `PfSensePFCounterCollectionFailed` rule, or the
missing-data alert will fire. Do not remove other textfile collector files.
