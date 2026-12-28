#!/usr/bin/env bash
# Create a Talos recovery archive in ~/backups/talos: client configs, machine
# configs from every control-plane node, a secrets bundle and an etcd snapshot.
#
# Usage: scripts/talos/talos-recovery-backup.sh
# Requires: talosctl, yq, zip, shasum, and working Talos access.
#
# The archive contains cluster private keys. Never commit it. This repo is public.
set -euo pipefail
umask 077

CONTROL_PLANES=(172.31.1.50 172.31.1.51 172.31.1.52)
ETCD_NODE=172.31.1.50
BACKUP_ROOT="$HOME/backups/talos"
STAMP="$(date -u +%Y%m%dT%H%M%SZ)"
WORKDIR="$BACKUP_ROOT/cruznet-talos-backup-$STAMP"
ARCHIVE="$BACKUP_ROOT/cruznet-talos-backup-$STAMP.zip"

for cmd in talosctl yq zip shasum; do
  command -v "$cmd" >/dev/null 2>&1 || {
    echo "Required command not found: $cmd" >&2
    exit 1
  }
done

mkdir -p "$WORKDIR/machineconfigs"
chmod 700 "$WORKDIR"

# Client credentials. Preserve permissions and do not fail if a separate kubeconfig is in use.
cp -p "$HOME/.talos/config" "$WORKDIR/talosconfig"
if [ -f "$HOME/.kube/config" ]; then
  cp -p "$HOME/.kube/config" "$WORKDIR/kubeconfig"
fi

# Save each running MachineConfig twice:
# - wrapped resource: useful for provenance/version metadata
# - rendered config: directly usable for credential recovery
for ip in "${CONTROL_PLANES[@]}"; do
  raw="$WORKDIR/machineconfigs/machineconfig-$ip.resource.yaml"
  rendered="$WORKDIR/machineconfigs/machineconfig-$ip.yaml"

  echo "Backing up MachineConfig from $ip"
  talosctl -n "$ip" get mc v1alpha1 -o yaml > "$raw"
  yq -r '.spec' "$raw" > "$rendered"

  test "$(yq -r 'select(.machine) | .machine.type' "$rendered")" = "controlplane" || {
    echo "Unexpected machine type in $rendered" >&2
    exit 1
  }
  test "$(yq -r 'select(.machine) | .machine.ca.crt // ""' "$rendered")" != "" || {
    echo "Missing Talos CA certificate in $rendered" >&2
    exit 1
  }
  test "$(yq -r 'select(.machine) | .machine.ca.key // ""' "$rendered")" != "" || {
    echo "Missing Talos CA private key in $rendered" >&2
    exit 1
  }
done

# Create a secrets bundle from the first verified control-plane configuration.
talosctl gen secrets \
  --from-controlplane-config "$WORKDIR/machineconfigs/machineconfig-$ETCD_NODE.yaml" \
  -o "$WORKDIR/secrets.yaml"

# Save a current etcd snapshot. This is cluster state, separate from machine config.
echo "Creating etcd snapshot from $ETCD_NODE"
talosctl -n "$ETCD_NODE" etcd snapshot "$WORKDIR/etcd.snapshot"

# Record certificate and cluster health context at backup time.
talosctl config info > "$WORKDIR/talosconfig-info.txt"
talosctl -n "$ETCD_NODE" get members > "$WORKDIR/talos-members.txt"
talosctl -n "$ETCD_NODE" etcd members > "$WORKDIR/etcd-members.txt"
talosctl -n "$ETCD_NODE" get KubernetesDynamicCerts -o yaml \
  > "$WORKDIR/kubernetes-dynamic-certs.yaml"

cat > "$WORKDIR/README.txt" <<EOF
Talos recovery archive created: $STAMP
Control-plane nodes: ${CONTROL_PLANES[*]}
Kubernetes API VIP: 172.31.1.40
Talos API endpoints: direct control-plane IPs only; never use the VIP.

Credential recovery:
1. Use a rendered machine config in machineconfigs/machineconfig-<IP>.yaml.
2. Generate secrets if needed:
   talosctl gen secrets --from-controlplane-config controlplane.yaml -o secrets.yaml
3. Generate a temporary Talos client config:
   talosctl gen config --with-secrets secrets.yaml --output-types talosconfig -o talosconfig cruznet https://172.31.1.40:6443
4. Configure direct control-plane endpoints in the recovered talosconfig.
5. Retrieve a fresh kubeconfig with:
   talosctl -n 172.31.1.50 kubeconfig
EOF

(
  cd "$WORKDIR"
  shasum -a 256 \
    talosconfig \
    machineconfigs/*.yaml \
    secrets.yaml \
    etcd.snapshot \
    README.txt \
    > SHA256SUMS
)

(
  cd "$BACKUP_ROOT"
  zip -qr "$(basename "$ARCHIVE")" "$(basename "$WORKDIR")"
)

chmod 600 "$ARCHIVE"
echo
printf 'Created recovery archive:\n%s\n' "$ARCHIVE"
printf 'Verify archive:\nshasum -a 256 "%s"\n' "$ARCHIVE"
printf 'Save it to the Bitwarden safe note called Talos. Check the upload, then remove the local directory AND the local ZIP:\n/bin/rm -rf "%s"*\n' "$WORKDIR"
