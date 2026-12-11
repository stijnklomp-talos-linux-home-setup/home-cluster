<!-- FOR AI AGENTS - Human readability is a side effect, not a goal -->
<!-- Managed by agent: opencode | Last updated: 2026-12-11 | Last verified: 2026-12-11 -->

# AGENTS.md (home-cloudflare-tunnel)

Day-0 public edge: the outbound-only Cloudflare Tunnel connector for
`*.settleman.uk`. Cloudflare terminates public TLS and forwards each hostname
through the tunnel to the Istio edge Gateway. The Gateway still owns routing,
certificates and the route-namespace allow-list.

## Overview
Overview of this component — see `README.md` for prose.

## Setup (deploy & teardown)

| Task | Command |
|------|---------|
| Prerequisite | `home-istio` edge Gateway applied + `cloudflare-issuer` ready |
| Credentials | `kubectl -n cloudflared create secret generic cloudflared-credentials --from-file=credentials.json=$HOME/.cloudflared/<uuid>.json` |
| Apply | `CLOUDFLARE_TUNNEL_ID=<uuid> helmfile -f helmfile.yaml.gotmpl apply` (this dir) |
| Verify | `kubectl -n cloudflared rollout status deploy/cloudflared` then curl the public hosts |
| Cleanup | `helmfile -f helmfile.yaml.gotmpl destroy` **before** the edge Gateway; then delete the Cloudflare tunnel + DNS records |

## Commands
Full command table lives in the Setup section; offline validation:
`helm template cloudflared ./charts/cloudflared` and `helm lint` via the
alpine/helm container (see workspace root AGENTS.md).
`helmfile -f helmfile.yaml.gotmpl template` must render with the committed
all-zero tunnel UUID.

## Key files

| File | Notes |
|------|-------|
| `charts/cloudflared/values.yaml` | tunnel UUID default, image tag, `domain`, `httpHosts`, gateway Service, PDB, resources |
| `charts/cloudflared/templates/configmap.yaml` | locally-managed ingress rules; every host maps to the Gateway over HTTPS with `originServerName` |
| `charts/cloudflared/templates/deployment.yaml` | 2 replicas, restricted security context, `/ready` on 2000 (startup + readiness + liveness), hostname spread |
| `charts/cloudflared/templates/networkpolicy.yaml` | Cilium policy: DNS + Cloudflare 7844/443 + Gateway 443; probes on 2000 |
| `manifests/namespace.yaml` | presync hook; namespace with `pod-security.kubernetes.io/enforce: restricted` |
| `helmfile.yaml.gotmpl` | local tunnel UUID from `CLOUDFLARE_TUNNEL_ID`; `EDGE_HOST_SUFFIX` default `settleman.uk` |
| `secrets/cloudflared-credentials.example.yaml` | shape only; real JSON is created out of band and gitignored |
| `../../../developer/docs/operations/cloudflare-domain-cutover.md` | the manual Cloudflare + cluster cutover runbook |

## Conventions & rules

- Locally-managed tunnel: ingress rules live in this chart. If someone switches to a token-based (remotely-managed) tunnel, the config file is ignored — move the rules to the Cloudflare dashboard and record the change.
- The tunnel UUID is runtime data, not a secret, but the credentials JSON is. Never commit `secrets/*.yaml` except the example.
- Every public host must be HTTPS to the Gateway (`https://...:443`). The `login`/`kubectl` listeners are TLS passthrough; cloudflared is the TLS client, so the backend cert must cover the hostname.
- `httpHosts` must be a **subset** of the Gateway listeners: every tunnel host needs a listener, but not every listener needs a tunnel host. `lfs` is LAN-only by design and is absent from `httpHosts` — adding it there is how public access is enabled, and it requires a DNS record too. A host in DNS/tunnel with no listener returns 404; a listener with no tunnel rule is unreachable publicly.
- Do not add Cloudflare Access in front of `login` or `kubectl`: it breaks the Pinniped CLI's token exchange. Access for the web UIs is optional and needs bypasses for API/OIDC paths; see the runbook.
- The connector needs outbound 7844/TCP+UDP and DNS. Do not tighten the policy without testing a reconnect after a Cloudflare edge restart.
- No Service and no Kubernetes API token. Keep it that way.
- Destroy this release **before** the edge Gateway in a teardown.
- Cross-repo rules: workspace root `AGENTS.md`.

## Security
- No real credentials, tunnel secrets, or kubeconfigs may be committed; `*.example.yaml` + `.gitignore` are the only allowed pattern.
- The Cloudflare API token used by cert-manager is separate from the tunnel credentials and lives only in the `cert-manager` namespace.

## Checklist
- [ ] `helm lint` and `helm template` pass for `charts/cloudflared`
- [ ] `helmfile -f helmfile.yaml.gotmpl template` renders with the default zero UUID and with `CLOUDFLARE_TUNNEL_ID` set
- [ ] `httpHosts` is a subset of the Gateway listeners (five public hosts today: argocd, tekton, pipelines-as-code, login, kubectl); `lfs` is LAN-only and must stay out
- [ ] The namespace still enforces `restricted`; the pod has no API token
- [ ] The Cilium policy still allows DNS + 7844 TCP/UDP + ICMP echo + Gateway 443
- [ ] No real credentials added (only `*.example.yaml`)
- [ ] No placeholder replaced with a fabricated value

## When stuck
- `kubectl -n cloudflared logs deploy/cloudflared --tail=100`; look for `Registered tunnel connection` and `x509` errors.
- In Cloudflare: Networks -> Tunnels shows the connector status; DNS must be a proxied CNAME to `<uuid>.cfargotunnel.com`.
- Origin TLS: `curl --resolve argocd.settleman.uk:443:<lb-ip> https://argocd.settleman.uk/` from the LAN (replace `<lb-ip>` with the MetalLB address) separates Gateway/cert issues from tunnel issues.
- Full runbook: `developer/docs/operations/cloudflare-domain-cutover.md`.
