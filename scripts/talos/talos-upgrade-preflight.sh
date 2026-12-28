#!/usr/bin/env bash
# Talos upgrade preflight: etcd backup, readable machine-config capture,
# and readiness / application / storage baseline collection.
#
# Usage: scripts/talos/talos-upgrade-preflight.sh [output-dir]
# Requires: talosctl, kubectl, and working Talos and Kubernetes access.
#
# The output contains cluster private keys, so it goes outside this public repo
# by default. Never commit it.

set -Eeuo pipefail
umask 077

OUT_DIR="${1:-$HOME/backups/talos/talos-preflight-$(date +%Y%m%d-%H%M%S)}"
mkdir -p "$OUT_DIR"
chmod 700 "$OUT_DIR"

DEFAULT_ETCD_NODE="172.31.1.50"
DEFAULT_NODES="172.31.1.50 172.31.1.51 172.31.1.52"

require() {
  command -v "$1" >/dev/null 2>&1 || {
    echo "Missing required command: $1" >&2
    exit 1
  }
}

run_to_file() {
  local file="$1"
  shift

  printf '+ '
  printf '%q ' "$@"
  printf '> %q\n' "$file"

  "$@" > "$file"
}

run_health_to_file() {
  local file="$1"
  shift

  printf '+ '
  printf '%q ' "$@"
  printf '> %q (stdout and stderr)\n' "$file"

  "$@" > "$file" 2>&1
}

safe_name() {
  printf '%s' "$1" | tr -c 'A-Za-z0-9._-' '_'
}

require talosctl
require kubectl

read -r -p "Control-plane node for etcd snapshot [$DEFAULT_ETCD_NODE]: " ETCD_NODE
ETCD_NODE="${ETCD_NODE:-$DEFAULT_ETCD_NODE}"

read -r -p "Nodes to validate (space-separated) [$DEFAULT_NODES]: " NODES_RAW
NODES_RAW="${NODES_RAW:-$DEFAULT_NODES}"

# Explicitly split the prompt input on spaces/tabs.
IFS=$' \t' read -r -a NODES <<< "$NODES_RAW"

[[ ${#NODES[@]} -gt 0 ]] || {
  echo "No nodes supplied." >&2
  exit 1
}

# ${ARR[@]+...} below keeps empty arrays working in the bash 3.2 that ships with macOS.
TALOS_ARGS=()
KUBE_ARGS=()

[[ -n "${TALOSCONFIG:-}" ]] && TALOS_ARGS=(--talosconfig "$TALOSCONFIG")
[[ -n "${KUBECONFIG:-}" ]] && KUBE_ARGS=(--kubeconfig "$KUBECONFIG")

cat > "$OUT_DIR/README.txt" <<EOF
Talos preflight captured: $(date '+%Y-%m-%dT%H:%M:%S%z')
Etcd snapshot node: $ETCD_NODE
Nodes validated: ${NODES[*]}
Talos API endpoints: read from active talosconfig context

SECURITY:
This directory contains an etcd snapshot and rendered machine configs.
It can contain certificates, private keys, tokens, and encryption secrets.
Do not commit, upload, or share this directory.
EOF

echo "Saving sensitive preflight artifacts to: $OUT_DIR"

printf '+ talosctl '
printf '%q ' ${TALOS_ARGS[@]+"${TALOS_ARGS[@]}"} -n "$ETCD_NODE" \
  etcd snapshot "$OUT_DIR/etcd.snapshot"
printf '\n'

talosctl ${TALOS_ARGS[@]+"${TALOS_ARGS[@]}"} \
  -n "$ETCD_NODE" \
  etcd snapshot "$OUT_DIR/etcd.snapshot"

[[ -s "$OUT_DIR/etcd.snapshot" ]] || {
  echo "etcd snapshot missing or empty." >&2
  exit 1
}

# One command and one readable config file per node.
for node in "${NODES[@]}"; do
  node_file="$(safe_name "$node")"

  run_to_file "$OUT_DIR/machineconfig-$node_file.yaml" \
    talosctl ${TALOS_ARGS[@]+"${TALOS_ARGS[@]}"} \
    -n "$node" \
    get machineconfig v1alpha1 \
    -o jsonpath='{.spec}'
done

run_health_to_file "$OUT_DIR/talos-health.txt" \
  talosctl ${TALOS_ARGS[@]+"${TALOS_ARGS[@]}"} \
  health \
  --wait-timeout 2m

run_to_file "$OUT_DIR/etcd-members.txt" \
  talosctl ${TALOS_ARGS[@]+"${TALOS_ARGS[@]}"} \
  -n "$ETCD_NODE" \
  etcd members

run_to_file "$OUT_DIR/kube-apiserver-readyz.txt" \
  kubectl ${KUBE_ARGS[@]+"${KUBE_ARGS[@]}"} \
  get --raw='/readyz?verbose'

run_to_file "$OUT_DIR/kubernetes-nodes.txt" \
  kubectl ${KUBE_ARGS[@]+"${KUBE_ARGS[@]}"} \
  get nodes -o wide

run_to_file "$OUT_DIR/kubernetes-pods.txt" \
  kubectl ${KUBE_ARGS[@]+"${KUBE_ARGS[@]}"} \
  get pods -A -o wide

run_to_file "$OUT_DIR/kubernetes-events.txt" \
  kubectl ${KUBE_ARGS[@]+"${KUBE_ARGS[@]}"} \
  get events -A --sort-by=.lastTimestamp

run_to_file "$OUT_DIR/kubernetes-storage.txt" \
  kubectl ${KUBE_ARGS[@]+"${KUBE_ARGS[@]}"} \
  get pvc,pv -A

echo
echo "Preflight complete. Review these files before proceeding:"
printf '  %s\n' \
  "$OUT_DIR/etcd.snapshot" \
  "$OUT_DIR/machineconfig-*.yaml" \
  "$OUT_DIR/talos-health.txt" \
  "$OUT_DIR/etcd-members.txt" \
  "$OUT_DIR/kube-apiserver-readyz.txt" \
  "$OUT_DIR/kubernetes-nodes.txt" \
  "$OUT_DIR/kubernetes-pods.txt" \
  "$OUT_DIR/kubernetes-storage.txt"
