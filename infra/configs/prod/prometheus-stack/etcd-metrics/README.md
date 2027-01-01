# Production etcd metrics

Prometheus scrapes the three control-plane node IPs on TCP 12381, with mutual TLS.
A control-plane-only DaemonSet listens on the node IP and proxies only an exact
`GET /metrics` to `http://127.0.0.1:2381/metrics`. Host networking is needed to
reach node loopback. The proxy has no etcd credentials, Kubernetes API token,
capabilities or host filesystem mounts. The plain HTTP metrics port is local to
that node (including other host-network processes). No Ingress or external load
balancer is created. Leave etcd client/peer listeners and scheduler/controller
listeners unchanged. Do not allow inbound 12381 from the Internet.

## Before merge: operator workstation, one control-plane member at a time

1. Confirm all three voting members are healthy and take a fresh etcd backup from
   one node: `talosctl -n 172.31.1.50 etcd snapshot ./etcd-pre-metrics.db`. It holds
   cluster Secrets: keep it somewhere safe, outside Git.
   Keep the authoritative Talos machine configs in their normal secure location,
   outside Git. Record the prior value (or absence) of `listen-metrics-urls`.
2. Inspect listeners: `talosctl -n 172.31.1.50,172.31.1.51,172.31.1.52 netstat -ltp`.
   Check **each** node: 12381 must be free; 2381 must be free or already owned by
   etcd on **127.0.0.1 only**. Do not overwrite a listener or change an existing
   non-loopback configuration without resolving who uses it. If the intended
   loopback HTTP configuration is already present, skip patching that node.
3. For a missing listener, add `assets/talos/etcd-metrics/machine_config_patch.yaml`
   to the source of truth for control-plane machine configs. It is **not applied
   by Flux**. Use the matching talosctl for your cluster.

   **Each node needs a reboot.** etcd reads its arguments only at start and Talos
   never restarts it on a configuration change, so until the reboot the patch is
   stored but port 2381 stays closed. Plan a maintenance window:

   - Check live replica counts in the Longhorn UI; they can differ from Git. Apps
     whose only replica is on the node are down until it returns. Check that recent
     Longhorn backups succeeded.
   - Vault has no auto-unseal configured. Have the unseal keys ready and unseal it
     after its pod restarts.

   Do one node at a time, followers first and the etcd leader last. Replace NODE
   with **one** IP. Review the dry-run locally (machine-config output can be
   sensitive). Don't loop over the nodes.

   ```sh
   NODE=172.31.1.51
   PATCH=assets/talos/etcd-metrics/machine_config_patch.yaml
   talosctl -n "$NODE" patch machineconfig --patch-file "$PATCH" --dry-run
   # After reviewing, during the maintenance window:
   talosctl -n "$NODE" patch machineconfig --patch-file "$PATCH"
   # Only if NODE is the current leader:
   talosctl -n "$NODE" etcd forfeit-leadership
   talosctl -n "$NODE" reboot --drain
   ```

   `--drain` cordons the node, evicts its pods, reboots, waits, then uncordons. If
   the drain fails or is interrupted, the node is **not** rebooted and stays
   cordoned.

   Longhorn blocks the drain while the node holds a volume's last replica, even if
   the volume is detached. Evicted apps may already be using that replica from
   another node, so don't reboot under them. Instead:

   1. `flux suspend kustomization apps`, then scale the affected apps to 0.
   2. In the Longhorn UI, confirm their volumes are Detached and that no other
      attached volume has its only replica on this node.
   3. `talosctl -n "$NODE" reboot --wait` (no `--drain`), then check etcd.
   4. `kubectl uncordon` the node, scale the apps back and
      `flux resume kustomization apps`.

   Before touching the next node, all of these must hold:

   ```sh
   talosctl -n "$NODE" netstat -ltp   # etcd on 127.0.0.1:2381
   talosctl -n 172.31.1.50,172.31.1.51,172.31.1.52 etcd status
   kubectl get nodes                  # all Ready, none SchedulingDisabled
   kubectl get pods -A --field-selector=status.phase!=Running,status.phase!=Succeeded
   ```

   All members report the same leader, no errors and caught-up applied indexes;
   Vault is unsealed; every attached Longhorn volume is Healthy again. Volumes stay
   Degraded until they rebuild, and their only good copy may be on the next node, so
   wait for the rebuilds. Stop on any loss of health.

## What GitOps installs

- Namespaced cert-manager bootstrap Issuer, CA and two short-lived leaf
  Certificates. The proxy mounts only its server Secret; the ServiceMonitor
  uses Secret selectors for the client certificate, key and CA. The CA signing
  key is never mounted by the proxy or Prometheus. `etcd-metrics.internal` is
  the verified TLS name, not a DNS record you must create. Trust is scoped to
  this dedicated CA: don't issue unrelated client certificates from it.
- The existing Helm chart owns the selectorless etcd Service, its three static
  endpoints, and the `kube-etcd` ServiceMonitor. Keep the endpoint list in sync
  when control-plane IPs change. During reconciliation etcd targets can be
  missing until cert-manager issues the certificates. No new Secret volume is
  added to the Prometheus StatefulSet. Reloader rolls the proxy on server-cert
  renewal. It also restarts Prometheus (a short scrape gap) at first rollout and
  on each client-cert renewal, about every 60 days, because the operator copies
  the client certificate into a Secret that Prometheus mounts. Plan CA replacement separately with an overlap of trust.

## After merge: prove the metrics are live

Using your authorized operator account:

```sh
kubectl -n flux-system get kustomizations infra-controllers infra-configs
kubectl -n prometheus-stack get helmrelease prometheus-stack
kubectl -n prometheus-stack get certificate etcd-metrics-ca etcd-metrics-server-tls etcd-metrics-client-tls
kubectl -n prometheus-stack rollout status ds/etcd-metrics-proxy --timeout=3m
kubectl -n prometheus-stack get pods -l app.kubernetes.io/name=etcd-metrics-proxy -o wide
kubectl -n kube-system get endpoints prometheus-stack-kube-prom-kube-etcd
```

Check Flux's applied revision against the merge commit, HelmRelease Ready at the
pinned version, Certificates Ready, and three Ready proxy pods (one per node,
expected image, stable restart counts). Inspect recent events and proxy logs.
TCP readiness tests only that nginx is listening; it is **not** a scrape test.

In Prometheus Targets, `kube-etcd/0` should now have **3/3 UP**. Run both instant
queries and check for **three distinct instances**, each returning `1`:

```promql
up{job="kube-etcd"}
```
```promql
etcd_server_has_leader{job="kube-etcd"}
```

A 502 indicates the proxy was reached: check that node's etcd loopback listener.
For certificate errors check Certificate readiness, validity, client auth and
serverName; don't disable verification. For a timeout check node-IP routing and
existing firewall rules for Prometheus to TCP 12381 only. If the pool stays
empty check operator events, the selectorless Service, static endpoints and
EndpointSlice mirroring before changing the etcd process. Existing kube-proxy,
kube-scheduler, kube-controller-manager, pfSense and Discord settings are unchanged.

## Rollback

Revert the GitOps changes via PR and wait for Flux; confirm the proxy DaemonSet
is gone and existing Prometheus jobs still scrape. A return to the original
empty etcd pool is expected. Generated cert-manager Secrets may outlive their
Certificates depending on controller settings; handle retirement under normal
PKI procedures, without displaying key material. If the loopback listener was
added for this integration, restore the previous Talos configuration explicitly
(one member at a time, with the same reboots and health gates). Omitting a key from a merge
patch may retain it: remove the added argument from the effective config if it
was originally absent. Never remove a pre-existing listener as part of rollback.
