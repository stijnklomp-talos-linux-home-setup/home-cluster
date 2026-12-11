# home-cloudflare-tunnel

Outbound-only Cloudflare Tunnel connector for the public edge. Cloudflare
terminates TLS for `*.settleman.uk`, then forwards each hostname through the
tunnel to the Istio edge Gateway. No router port-forward, no inbound firewall
rule, no public home IP.

```
Internet -> Cloudflare edge (public TLS) -> Tunnel -> cloudflared
        -> istio-internal-istio.istio-ingress:443 -> HTTPRoute/TLSRoute
```

The Gateway still owns routing, certificate selection and the namespace
allow-list. The connector only transports bytes.

## Public hosts

| Host | Path through the Gateway | Backend |
|------|--------------------------|---------|
| `argocd.settleman.uk` | `https-argocd` (HTTPS terminate) | ArgoCD |
| `tekton.settleman.uk` | `https-tekton` (HTTPS terminate) | Tekton Dashboard via oauth2-proxy |
| `pipelines-as-code.settleman.uk` | `https-pac` (HTTPS terminate) | PaC controller |
| `login.settleman.uk` | `tls-login` (TLS passthrough) | Pinniped Supervisor |
| `kubectl.settleman.uk` | `tls-kubectl` (TLS passthrough) | Pinniped impersonation proxy |

`httpHosts` must be a **subset** of the Gateway listeners: every tunnel host
needs a listener, but not every listener needs a tunnel host. `lfs` is
LAN-only by design and is absent from `httpHosts` — adding it there is how
public access is enabled, and it requires a DNS record too. Keep the list in
`charts/cloudflared/values.yaml` in sync with the public Gateway listeners in
`../home-istio/charts/edge-gateway/values.yaml`.

## Prerequisites

- `home-istio` edge Gateway applied (the origin).
- `home-cert-manager` with the public `cloudflare-issuer` ready: the Gateway
  and Pinniped serve Let's Encrypt certificates, and cloudflared verifies
  them against its system trust store.
- A locally-managed tunnel and its credentials JSON (see the runbook,
  `developer/docs/operations/cloudflare-domain-cutover.md`).
- DNS CNAMEs for the five public hosts pointing at
  `<tunnel-uuid>.cfargotunnel.com`, proxied. `lfs.settleman.uk` is deliberately
  absent: it is LAN-only.

## Deploy

```sh
kubectl -n cloudflared create secret generic cloudflared-credentials \
  --from-file=credentials.json="$HOME/.cloudflared/<tunnel-uuid>.json"

cd platform/cluster/home-cloudflare-tunnel
CLOUDFLARE_TUNNEL_ID=<tunnel-uuid> helmfile -f helmfile.yaml.gotmpl apply
```

`EDGE_HOST_SUFFIX` defaults to `settleman.uk`; override it only for a test
tunnel. The all-zero UUID committed in `helmfile.yaml.gotmpl` is a documentation
default so `helmfile -f helmfile.yaml.gotmpl template` works offline.

## Verify

```sh
kubectl -n cloudflared rollout status deploy/cloudflared
kubectl -n cloudflared get pods
kubectl -n cloudflared logs deploy/cloudflared --tail=50

# From a machine with public DNS:
curl -sS -o /dev/null -w '%{http_code}\n' https://argocd.settleman.uk/
curl -sS -o /dev/null -w '%{http_code}\n' https://pipelines-as-code.settleman.uk/
curl -sS https://login.settleman.uk/.well-known/openid-configuration | head
```

Each connector pod exposes `/ready` and `/metrics` on port 2000; there is no
Service because only kubelet probes need the port. Two replicas with a
PodDisruptionBudget and hostname topology spread keep the tunnel up during
rollouts and node drains. `/ready` returns 200 only while the tunnel has an
active edge connection; the startup probe allows up to three minutes for the
first connection.

## Security notes

- `cloudflared` runs as UID 65532, read-only root filesystem, no
  capabilities, no Kubernetes API token. The namespace enforces Pod Security
  `restricted`.
- The Cilium policy allows only DNS, the Cloudflare edge (7844 TCP/UDP,
  443/TCP), ICMP echo for the optional proxy, and the Gateway. Egress to the
  home LAN is not allowed.
- Cloudflare Access is deliberately **not** in front of `login` or `kubectl`:
  it would break the Pinniped CLI's back-channel token exchange. Both still
  require Cognito/Pinniped authentication. Optional Access rules for the web
  UIs are documented in the runbook.
- The tunnel is outbound-only; nothing in this component opens an inbound
  port.

## Cleanup

```sh
helmfile -f helmfile.yaml.gotmpl destroy
kubectl delete namespace cloudflared
```

Delete the tunnel in Cloudflare (Networks -> Tunnels) and its DNS records
afterwards. Destroy this release **before** the edge Gateway so the public
hosts stop resolving to a dead origin first.
