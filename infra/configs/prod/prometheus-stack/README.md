# pfSense monitoring (production only)

Grafana dashboard: **pfSense / Cruzwall**, UID `pfsense-cruzwall`.
URL: https://grafana.cruznet.io/d/pfsense-cruzwall

The dashboard ConfigMap is generated from `pfsense-dashboard.json` and discovered
by Grafana's dashboard sidecar. Edit the JSON in Git, not the provisioned dashboard.
The datasource defaults to the stack's `prometheus` UID and can be selected in the UI.

## Discord prerequisite — before pushing/deploying

Create a webhook for the desired Discord channel under the server/channel
integration settings. Treat the entire webhook URL as a credential; do not paste
it in Git, chat, or shell history.

In the existing Vault KV v2 mount **secrets**, create/update the secret named
**monitoring**, with property **discord_webhook_url** containing the full native
Discord webhook URL (do not append `/slack`). Preserve any existing properties.
Use the Vault UI or your normal secure secret-entry workflow.

`discord-secret.yaml` uses `vault-backend` to synchronize that property into the
`prometheus-stack/pfsense-discord` Kubernetes Secret, key `webhook-url`.
Alertmanager mounts it at
`/etc/alertmanager/secrets/pfsense-discord/webhook-url`.

**The webhook must be in Vault before deployment.** If the Secret is missing,
the updated Alertmanager pod can remain Pending waiting for its volume. This
can affect all Alertmanager notifications, not just pfSense. For a staged rollout,
apply `discord-secret.yaml` in namespace `prometheus-stack` first and wait for
ExternalSecret Ready before deploying the controller changes.

## Routing and rules

Only alerts matching `job="pfsense"` AND `alertname=~"PfSense.*"` are routed to
Discord. Firing and resolved notifications are enabled. Other alerts retain the
chart's default null receiver; Watchdog remains discarded. Existing chart
inhibition rules are inherited. These changes do not enable Discord for the
whole Kubernetes cluster.

Rules in `pfsense-rules.yaml`:

- Exporter unavailable or absent for 5 minutes (critical).
- CPU busy above 90% for 15 minutes (warning).
- Writable ZFS filesystem below 10% available space for 15 minutes (warning).
- Reported WAN interface down for 5 minutes (critical).
- Exporter collector failing for 10 minutes (warning). The `os` collector is
  excluded: it always fails on pfSense (no `/var/run/os-release`).
- Custom PF counter collection failing/missing/stale for 10 minutes (warning).
- PF state table above 80% of hard limit for 10 minutes (warning), above 95% for
  2 minutes (critical); any PF `memory` drops in 10 minutes (warning).
- mbuf clusters above 80% of limit for 10 minutes; any denied mbuf requests (warning).
- Gateway (dpinger) 100% loss for 3 minutes (critical); loss above 10% for 10
  minutes or RTT above 150 ms for 15 minutes (warning); gateway monitoring
  unavailable/stale for 10 minutes (warning).

Blocked-packet, state-table, mbuf and gateway panels require the firewall-side script and scheduled task in
[`scripts/pfsense/README.md`](../../../../scripts/pfsense/README.md). Install it
before deploying the new collection-health rule. Flux cannot install it on pfSense.

Memory is displayed by FreeBSD category, without a Linux-style MemAvailable
assumption. No memory-pressure or bandwidth-saturation alerts are enabled.
Interface status is not a reachability probe; gateway latency/loss comes from
pfSense's own dpinger monitors, which run on the firewall itself. An external monitor is needed for reliable outage notification when the
firewall/WAN failure itself prevents Alertmanager from reaching Discord.

## Dashboard assumptions

- WAN/Untrust: `igc3`, subscribed 1,000,000,000 bit/s down and 280,000,000 bit/s up.
- LAN: `igc2`; Guest: `igc2.1000`.
- Other interfaces can be selected from the interface dropdown.
- Parent interface and VLAN counters may overlap; do not sum them.
- Disk panels/alerts use `fstype="zfs"`, excluding duplicate `nullfs` mounts and
  `/var/run` tmpfs. ZFS datasets share pool space: per-filesystem capacities are
  not additive and are not a pool-health measurement.
- ARC is shown separately; it may already be included in wired memory.
- Queries use the new `firewall="cruzwall"` label; history before the label change
  is intentionally excluded.

## Validation after Flux reconciliation

```sh
kubectl -n prometheus-stack wait --for=condition=Ready externalsecret/pfsense-discord --timeout=120s
kubectl -n prometheus-stack get prometheusrule pfsense
```

Check the dashboard and these Instant queries in Grafana Explore:

```promql
up{job="pfsense",firewall="cruzwall"}
node_scrape_collector_success{job="pfsense",firewall="cruzwall"}
ALERTS{alertname=~"PfSense.*"}
```

Expected: one healthy target, collector success values of 1, and no firing alerts
under normal conditions. Confirm the six rules are loaded in Prometheus's Rules
page (object existence alone does not prove selection or successful evaluation).
Check Alertmanager configuration/reload status and notification errors.

For an end-to-end Discord test without interrupting the firewall, temporarily add
a PrometheusRule alert named `PfSenseDiscordTest` with expression `vector(1)` and
labels `job: pfsense`, `firewall: cruzwall`, `severity: info`. Give its summary a
clear TEST prefix. Confirm delivery after the 30-second group wait, then remove
the test rule and confirm a resolved notification (allow the 5-minute group
interval). Do not leave the test alert enabled.

Before merging, render both production Kustomizations with Kustomize and validate
the rendered Helm values, alert rules with promtool, and Alertmanager config with
amtool using versions matching the stack. Local static checks do not replace
these or the live delivery test.

## Other production monitoring

[etcd metrics: prerequisites, rollout and rollback](etcd-metrics/README.md)

### kube-scheduler and kube-controller-manager metrics

Talos binds both to `127.0.0.1`, so Prometheus can't reach them on the node IPs.
`assets/talos/control-plane-metrics/machine_config_patch.yaml` opens them to the
node network. It is **not applied by Flux**. Do one control-plane node at a time:

```sh
NODE=172.31.1.51
PATCH=assets/talos/control-plane-metrics/machine_config_patch.yaml
talosctl -n "$NODE" patch machineconfig --patch-file "$PATCH" --dry-run
talosctl -n "$NODE" patch machineconfig --patch-file "$PATCH"
```

No reboot is needed: Talos restarts the two static pods on that node. Before the
next node, check that both pods are Ready and run with `--bind-address=0.0.0.0`.

The patch uses the `.cluster` fields that Talos 1.14 deprecates. If the dry-run
reports that the config is already set, the node uses `KubeSchedulerConfig` and
`KubeControllerManagerConfig` documents: set `extraArgs` there instead.

When done, `up{job=~"kube-scheduler|kube-controller-manager"}` shows six targets
at `1`. To roll back, remove both `bind-address` arguments the same way.

kube-proxy monitoring is disabled because Cilium replaces kube-proxy.
