# Agent guide

Flux deploys `main` to prod. Make every cluster change through a PR; agent cluster access is read-only.
Exception: Agent Zero (`agent-zero-sa`) may delete app pods to restart them, only when the user asks.

## Cluster access

`kubectl`/`flux` in the sandbox -> `http://host.docker.internal:8001` -> `kubectl proxy` on the user's host -> API server.
The token stays on the host; the sandbox kubeconfig holds no credentials. If access fails, ask the user to fix the
proxy, never for a token or kubeconfig.

### Verify access (start here)

1. `kubectl auth whoami` must return `system:serviceaccount:ai-agents:agent-sa`. Repeat whenever the proxy restarts.
   - Any other user: stop and tell the user. The proxy may be running as admin.
   - `Unauthorized`: the token was revoked. Tell the user.
   - `kubectl` or its kubeconfig missing: do the setup below.
   - Connection refused or 502: ask the user to start the proxy (`kubeproxy` on their host).
   - `Forbidden` or 403 here: likely the sandbox firewall. Read the full message with
     `curl -sS http://host.docker.internal:8001/version`. For `Blocked by network policy`, ask the user to run
     `sbx policy allow network --sandbox <sandbox-name> localhost:8001` on their host, using the name in `$SANDBOX_NAME`.
     For `Approval required`, ask them to review it with `sbx policy approval ls`. For any other block, report the message.
2. `kubectl get nodes` and `flux get kustomizations -A` both return data.
3. `kubectl auth can-i get secrets -A` and `kubectl auth can-i create pods -A` both return `no`.
   If either returns `yes`, stop and tell the user.

### Set up a new sandbox

Run from the repo root with the proxy up. Installs `kubectl` at the server's version and `flux` at the deployed version.

```bash
(
set -e
FV=$(sed -n 's/.*app.kubernetes.io\/version: v//p' clusters/prod/flux-system/gotk-components.yaml | head -1)
KV=$(curl -fsS http://host.docker.internal:8001/version | sed -n 's/.*"gitVersion": "\([^"]*\)".*/\1/p')
ARCH=$(uname -m | sed 's/aarch64/arm64/;s/x86_64/amd64/')
BIN="${BIN:-$HOME/.local/bin}"
mkdir -p "$BIN"
cd "$(mktemp -d)"

curl -fsSLO "https://dl.k8s.io/release/$KV/bin/linux/$ARCH/kubectl"
echo "$(curl -fsSL "https://dl.k8s.io/release/$KV/bin/linux/$ARCH/kubectl.sha256")  kubectl" | sha256sum -c
install -m 755 kubectl "$BIN/kubectl"

URL="https://github.com/fluxcd/flux2/releases/download/v$FV"
curl -fsSLO "$URL/flux_${FV}_linux_$ARCH.tar.gz"
curl -fsSLO "$URL/flux_${FV}_checksums.txt"
sha256sum -c --ignore-missing "flux_${FV}_checksums.txt"
tar -xzf "flux_${FV}_linux_$ARCH.tar.gz" flux
install -m 755 flux "$BIN/flux"

"$BIN/kubectl" config set-cluster lab --server=http://host.docker.internal:8001
"$BIN/kubectl" config set-context agent --cluster=lab --namespace=ai-agents
"$BIN/kubectl" config use-context agent
)
```

Put `~/.local/bin` on PATH if it isn't, then verify access as above.

### Limits

- The default namespace is `ai-agents`, so pass `-n <namespace>` or `-A`; otherwise app resources look missing.
- Permissions are defined in `infra/configs/base/ai-agents/cluster-role.yaml`. `Forbidden` on anything it omits
  (Secrets, ConfigMaps, exec, port-forward, CRDs, PVs, cert-manager, external-secrets, Traefik) is by design.
- Need a ConfigMap's contents? Ask the user to paste them.
- `flux reconcile` is a write. Wait for Flux to poll instead (every minute).
- Pod logs may contain secrets. Redact any you find.

## Verify a rollout after merge

Flux `Ready` alone isn't success: the Flux Kustomizations set no `wait` or `healthChecks`, so a crash-looping pod
still shows `Ready`. Report success only when all of these hold:

1. `flux get kustomizations -A`: the affected Kustomization is Ready and its revision contains the merge commit.
2. `flux get helmreleases -A`, if a chart changed: Ready at the expected version.
3. `kubectl rollout status <kind>/<name> -n <namespace>` completes for each affected workload.
4. The pods are new, Ready, on the expected image, and their restart counts aren't climbing.
5. Recent events and pod logs show no errors.
