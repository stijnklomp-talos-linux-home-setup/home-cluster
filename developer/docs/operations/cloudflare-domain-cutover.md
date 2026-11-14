# Cloudflare domain cutover — `settleman.uk`

This runbook moves the public edge from the `*.sslip.io` LAN hostnames to
`*.settleman.uk` behind an outbound-only Cloudflare Tunnel. It covers the
Cloudflare-side setup, the cluster apply order, the external systems that
embed the hostnames, verification and rollback.

The code changes are already in this repo; this page is the operational part.

## Target architecture

```
Client (browser / kubectl / GitHub)
        |
        v
Cloudflare edge  — public TLS (Universal SSL), WAF/DNS
        |
        v
Cloudflare Tunnel (outbound-only QUIC)
        |
        v
cloudflared  (namespace cloudflared, 2 replicas)
        |
        | HTTPS + SNI, origin certs from Let's Encrypt
        v
Istio Gateway `istio-internal` (namespace istio-ingress)
        |
        +-- HTTPS terminate: argocd / tekton / pipelines-as-code
        +-- TLS passthrough: login / kubectl (Pinniped)
```

There is no router port-forward and no inbound firewall rule. The home IP is
never published. LAN clients can keep using the same hostnames by pointing
`*.settleman.uk` at the MetalLB address in their local resolver; the origin
certificates are public, so no home CA import is needed for these hosts.

| Public host | Gateway listener | Backend | Public TLS |
|---|---|---|---|
| `argocd.settleman.uk` | `https-argocd` | ArgoCD | Cloudflare edge |
| `tekton.settleman.uk` | `https-tekton` | Tekton Dashboard / oauth2-proxy | Cloudflare edge |
| `pipelines-as-code.settleman.uk` | `https-pac` | PaC controller | Cloudflare edge |
| `login.settleman.uk` | `tls-login` | Pinniped Supervisor | Cloudflare edge |
| `kubectl.settleman.uk` | `tls-kubectl` | Pinniped impersonation proxy | Cloudflare edge |

Origin certificates (`edge-tls`, `supervisor-public-tls`,
`impersonation-proxy-tls-serving-cert`) are issued by the public
`cloudflare-issuer` (Let's Encrypt DNS-01) and verified by cloudflared on the
cluster-to-origin hop.

## What changed in code

| Area | Change |
|---|---|
| `home-cert-manager` | `cloudflare-issuer` enabled (Let's Encrypt DNS-01); needs `cloudflare-api-token-secret` |
| `home-istio` | edge hostnames `*.settleman.uk`; `edge-tls` from `cloudflare-issuer`; `EDGE_HOST_SUFFIX` defaults to `settleman.uk` |
| `home-cloudflare-tunnel` | new: locally-managed tunnel connector, ingress rules, restricted namespace, Cilium policy |
| `cicd-argocd` | `configs.cm.url` = `https://argocd.settleman.uk` |
| `cicd-tekton-operator` | dashboard logout URL = `https://tekton.settleman.uk` |
| `cicd-tekton-pipelines-as-code` | controller/dashboard URLs; gosmee relay removed; GitHub App webhook is direct |
| `terraform-cognito-federation` | Cognito callback URLs on `settleman.uk` |
| `home-cluster-internal` | Pinniped hosts/audience, public ACME certs, Tekton host (restricted repo) |

## Security notes

- The tunnel is **outbound-only**: no router port-forward, no inbound
  firewall rule, and the home IP is never published.
- Cloudflare terminates the public TLS at its edge, so Cloudflare can see the
  request metadata and, for the HTTP hostnames, the request bodies. This is
  inherent to a Cloudflare Tunnel. If you need end-to-end TLS to the cluster
  (for example for `kubectl`), use a TCP tunnel with `cloudflared access tcp`
  or Cloudflare WARP; that path is not configured here.
- The Cloudflare API token used by cert-manager is scoped to
  `settleman.uk` with only `Zone:DNS:Edit` + `Zone:Zone:Read`. It is stored
  only in the `cert-manager` namespace and never committed.
- The tunnel credentials JSON is a secret. It is mounted only into the
  `cloudflared` pods; those pods have no Kubernetes API token.
- `login`, `kubectl` and `pipelines-as-code` must not sit behind Cloudflare
  Access: the Pinniped CLI, `kubectl` and GitHub webhooks cannot complete an
  Access browser flow. Their own authentication (Cognito/Pinniped/HMAC) is
  the gate.

## Prerequisites

- Cloudflare zone `settleman.uk` active on Cloudflare nameservers.
- `cloudflared` CLI on the machine that will create the tunnel (v2026.11.0 or
  newer).
- Admin kubectl access (`../home-cluster-1-config/kubeconfig`).
- AWS SSO profile `testing` for the Cognito Terraform.
- GitHub App admin access (webhook URL change).
- IAM Identity Center console access (portal tile start URLs).
- A maintenance window: the hostname change is a hard cutover; logins and
  webhooks have a short gap while the external systems are updated.

## 1. Cloudflare zone settings

In the Cloudflare dashboard, zone `settleman.uk`:

| Setting | Value | Why |
|---|---|---|
| SSL/TLS → Overview → Encryption mode | **Full (strict)** (or Automatic) | Tunnel hostnames ignore the zone mode for the origin hop; cloudflared validates the origin independently |
| SSL/TLS → Edge Certificates → Always Use HTTPS | **On** | Plain HTTP at the edge redirects to HTTPS |
| SSL/TLS → Edge Certificates → Minimum TLS Version | **TLS 1.2** (1.3 if all clients support it) | |
| SSL/TLS → Edge Certificates → Universal SSL | **Active** | Covers the apex and first-level `*.settleman.uk` |
| Network → WebSockets | **On** | ArgoCD/Tekton UI and `kubectl` streaming |
| Network → HTTP/3 (QUIC) | optional, On | Faster clients; cloudflared's own QUIC is independent |
| Security → Bots → Bot Fight Mode | **Off** (or a skip rule for the API hosts) | Bot challenges break GitHub webhooks and CLI traffic |
| Security → WAF → Managed rules | optional | If enabled, add skip rules for `pipelines-as-code.settleman.uk` and `kubectl.settleman.uk`/`login.settleman.uk` if CLI/API calls are challenged |
| CAA (DNS) | optional | If you add one, allow `letsencrypt.org` for the origin issuer. Do not add one unless you also allow Cloudflare's edge CAs |

The tunnel does **not** depend on the zone SSL mode; the setting matters for
any future non-tunnel records.

## 2. cert-manager Cloudflare API token

1. Cloudflare dashboard → **My Profile → API Tokens → Create Token**.
2. Use the **Edit zone DNS** template, then scope it:
   - Permissions: `Zone → DNS → Edit`, `Zone → Zone → Read`
   - Zone resources: Include → Specific zone → `settleman.uk`
   - Client IP address filtering: leave empty unless the cluster has a fixed
     egress IP.
3. Create and copy the token (it is shown once).
4. Create the Secret in the cluster:

   ```sh
   kubectl -n cert-manager create secret generic cloudflare-api-token-secret \
     --from-literal=api-token='<cloudflare-api-token>'
   ```

Do not commit the token. The `cloudflare-issuer` ClusterIssuer references it
by name.

## 3. Create the tunnel (locally-managed)

Run these on a trusted machine with `cloudflared` installed:

```sh
cloudflared tunnel login                 # browser: pick the settleman.uk zone
cloudflared tunnel create home-cluster   # writes ~/.cloudflared/<UUID>.json
cloudflared tunnel list                  # note the UUID
```

Create the five proxied DNS records. The CLI does it in one step per host:

```sh
cloudflared tunnel route dns home-cluster argocd.settleman.uk
cloudflared tunnel route dns home-cluster tekton.settleman.uk
cloudflared tunnel route dns home-cluster pipelines-as-code.settleman.uk
cloudflared tunnel route dns home-cluster login.settleman.uk
cloudflared tunnel route dns home-cluster kubectl.settleman.uk
```

Each record is a **proxied CNAME** to `<UUID>.cfargotunnel.com`. If the CLI
complains that a record already exists, create it in the dashboard instead:
DNS → Records → Add record → CNAME, name = the host, target =
`<UUID>.cfargotunnel.com`, Proxy status = **Proxied**.

The tunnel's ingress rules are **not** configured in the dashboard: they live
in `platform/cluster/home-cloudflare-tunnel/charts/cloudflared/templates/configmap.yaml`
and are applied with the chart. This is a locally-managed tunnel; do not add
remote ingress rules in the dashboard.

Copy the credentials JSON into the cluster Secret (the namespace is created
by the chart's presync hook; create it first if you are applying by hand):

```sh
kubectl create namespace cloudflared --dry-run=client -o yaml | kubectl apply -f -
kubectl -n cloudflared create secret generic cloudflared-credentials \
  --from-file=credentials.json="$HOME/.cloudflared/<UUID>.json"
```

## 4. Optional: Cloudflare Access hardening

The apps already require Cognito/Pinniped authentication. Access is a second
gate; it is optional and **must not** be put on the machine-to-machine hosts.

| Host | Access? | Notes |
|---|---|---|
| `argocd.settleman.uk` | optional | If enabled, add **Bypass** policies for `/api/*` and `/auth/*`, or the ArgoCD CLI SSO and the OIDC callback break. The UI still requires an ArgoCD login |
| `tekton.settleman.uk` | optional | Bypass `/api/*` and `/oauth2/*` for the dashboard API and the oauth2-proxy callback |
| `pipelines-as-code.settleman.uk` | **no** | GitHub webhooks cannot present an Access session. The PaC webhook secret is the authentication boundary |
| `login.settleman.uk` | **no** | Access breaks the Pinniped CLI's token exchange and the Concierge's JWKS fetch |
| `kubectl.settleman.uk` | **no** | `kubectl` cannot complete an Access browser flow; Pinniped JWT is the auth |

If in doubt, skip Access. The app-native OIDC/Pinniped flows are the tested
path. Access is not part of the code changes.

## 5. Cluster apply order

Run from the `home-cluster` repo root. Expect a short login/webhook outage
while the hostnames change; do steps 5 and 6 back to back.

```sh
# 5.1 Public issuer. The token Secret from step 2 must exist first.
cd platform/cluster/home-cert-manager
helmfile apply
kubectl get clusterissuer cloudflare-issuer -o wide   # Ready=True

# 5.2 Edge Gateway: new hostnames + public origin certificate.
cd ../home-istio
EDGE_LB_IP=<lb-ip> helmfile -f helmfile-edge.yaml.gotmpl apply
kubectl -n istio-ingress wait --for=condition=Ready certificate/edge-tls --timeout=300s

# 5.3 Tunnel connector. The credentials Secret from step 3 must exist.
cd ../home-cloudflare-tunnel
CLOUDFLARE_TUNNEL_ID=<UUID> helmfile -f helmfile.yaml.gotmpl apply
kubectl -n cloudflared rollout status deploy/cloudflared --timeout=300s

# 5.4 ArgoCD URL/callback.
cd ../../cicd/cicd-argocd
helmfile -l stage=argocd apply

# 5.5 Tekton dashboard logout URL.
cd ../cicd-tekton-operator
helmfile -l stage=dashboard apply

# 5.6 PaC controller/dashboard URLs. If the old gosmee relay is still
#     installed, switch the GitHub App webhook (step 6.3) first, then:
cd ../cicd-tekton-pipelines-as-code
helmfile -l stage=expose-operator apply
helm uninstall gosmee-client -n default   # only if the old release exists
```

The internal SSO/RBAC repo (restricted) must be applied too. From the
workspace root (the directory that contains both `home-cluster` and
`home-cluster-internal`):

```sh
cd home-cluster-internal/kubernetes/sso-auth-rbac
helmfile -l stage=upstream apply            # Pinniped externalEndpoint
helmfile -l stage=expose-kubeconfig apply   # hosts, certs, TLSRoutes, JWTAuthenticator
helmfile -l stage=expose-tekton-dashboard apply
```

If the CredentialIssuer is not ready after the first pass, re-run
`helmfile -l stage=expose-kubeconfig apply` once (Pinniped watches the
serving Secret; the chart itself no longer has a CA lookup).

## 6. External systems

Run the commands in this section from the `home-cluster` repo root unless a
step says otherwise.

### 6.1 Cognito callback URLs (Terraform)

```sh
cd platform/infra/terraform-cognito-federation/prod/cognito
terragrunt init
terragrunt plan     # three callbacks + the public argocd-cli client
terragrunt apply
terragrunt output argocd_cli_client_id
```

The callback URLs are now:

- `https://login.settleman.uk/callback` (Pinniped client)
- `https://tekton.settleman.uk/oauth2/callback` (oauth2-proxy client)
- `https://argocd.settleman.uk/auth/callback` (confidential `argocd` UI client)
- `http://localhost:8085/auth/callback` (public `argocd-cli` client, used by `argocd login --sso`)

Put the `argocd_cli_client_id` output into the live
`secrets/argocd-secrets.yaml` under `configs.cm.oidc.config` as
`cliClientID`, then re-apply ArgoCD:

```sh
cd platform/cicd/cicd-argocd
helmfile -l stage=argocd apply
kubectl -n argo rollout restart deploy/argocd-server
```

### 6.2 IAM Identity Center portal tiles (console)

The IIC SAML applications are console-managed (`portal_options` is in
`ignore_changes`), so Terraform will not update them. In the IAM Identity
Center console, set the **Application start URL** for:

- the ArgoCD SAML app → `https://argocd.settleman.uk`
- the Tekton Dashboard SAML app → `https://tekton.settleman.uk`

Leave the SAML metadata/ACS URLs unchanged; only the start URL moves.

### 6.3 GitHub App webhook (PaC)

GitHub App → **General → Webhook URL**:

- Old: the gosmee relay (`https://hook.pipelinesascode.com/<channel>`)
- New: `https://pipelines-as-code.settleman.uk`

Keep the webhook secret unchanged (it is the PaC HMAC secret). After the
first delivery, check **Recent Deliveries** for a 2xx. The gosmee relay can
then be uninstalled (step 5.6).

### 6.4 Pinniped kubeconfig

The old kubeconfig embeds the old hostnames and the impersonation-proxy CA.
Regenerate it from the restricted repo:

```sh
pinniped get kubeconfig \
  --oidc-issuer https://login.settleman.uk \
  --oidc-request-audience kubectl.settleman.uk \
  --concierge-endpoint https://kubectl.settleman.uk \
  --concierge-authenticator-type jwt \
  --concierge-authenticator-name cognito \
  --concierge-mode ImpersonationProxy \
  > kubeconfig-pinniped-$(date +%Y-%m-%d).yaml
```

The CLI auto-discovers the small Let's Encrypt CA bundle advertised by the
Concierge. Do **not** pass the full system bundle as `--concierge-ca-bundle`:
the generated exec argument exceeds Linux's 128 KB per-argument limit and
`kubectl` fails with `argument list too long`. If Cloudflare ever changes its
edge CA to one that is not in the advertised chain, regenerate with a small
bundle containing that edge CA. The kubeconfig lives in
`home-cluster-internal/kubernetes/sso-auth-rbac/kubeconfigs/` (gitignored).

### 6.5 Clients and bookmarks

- `argocd login argocd.settleman.uk --sso`
- Browser bookmarks: `https://argocd.settleman.uk`, `https://tekton.settleman.uk`
- Any script or README using `*.sslip.io` must move to `*.settleman.uk`.
  The old hostnames are retired.

## 7. Verify

```sh
# Tunnel is connected and has two replicas.
kubectl -n cloudflared get pods
kubectl -n cloudflared logs deploy/cloudflared --tail=50 | grep "Registered tunnel connection"

# Public edge TLS (Cloudflare edge certificate).
curl -sS -o /dev/null -w '%{http_code}\n' https://argocd.settleman.uk/
curl -sS -o /dev/null -w '%{http_code}\n' https://tekton.settleman.uk/
curl -sS -o /dev/null -w '%{http_code}\n' https://pipelines-as-code.settleman.uk/

# Pinniped discovery advertises the public issuer.
curl -sS https://login.settleman.uk/.well-known/openid-configuration | jq -r .issuer
# https://login.settleman.uk

# Origin certificate (bypass Cloudflare DNS, hit the Gateway directly).
curl -sS -o /dev/null -w '%{http_code}\n' \
  --resolve argocd.settleman.uk:443:<lb-ip> https://argocd.settleman.uk/
# The origin certificate (direct to the MetalLB address, not Cloudflare):
openssl s_client -connect <lb-ip>:443 -servername argocd.settleman.uk </dev/null 2>/dev/null | openssl x509 -noout -issuer

# kubectl through the impersonation proxy (with the regenerated kubeconfig).
export KUBECONFIG=<path-to-regenerated-kubeconfig>
kubectl get nodes
kubectl auth whoami

# ArgoCD CLI SSO.
argocd login argocd.settleman.uk --sso
```

Expected: ArgoCD returns 200 (or a 303 to the Cognito hosted UI), Tekton
returns the oauth2-proxy login, PaC returns a discovery/401 response, the
tunnel logs show registered connections, and `kubectl` works with the new
kubeconfig. A 404 means the host is missing from either the tunnel ingress
list or the Gateway listeners; a 502/503 means the route is not accepted or
the backend is down; an `x509` error means the origin certificate is not
Ready or the hostname does not match its SANs.

## 8. Optional: LAN split-horizon

Add a DNS rewrite on your local resolver (router, Pi-hole, AdGuard Home):

```
*.settleman.uk -> <lb-ip>
```

The Gateway serves the same hostnames with the Let's Encrypt origin
certificates, so browsers and Go clients trust them without the home CA. If
the resolver also serves the cluster nodes, that is fine: both the public
edge certificate and the origin certificate chain to public roots.

## 9. Rollback

The hostname move is a git change. To roll back:

1. `git revert` the cutover commit in `home-cluster` (and the companion
   `home-cluster-internal` change).
2. Re-apply the affected components (`home-istio` edge, cert-manager, the
   three CI/CD components, the internal SSO/RBAC charts). The old commit
   restores the `home-issuer` certificates and the `*.sslip.io` hostnames.
3. Restore the Cognito callback URLs with `terragrunt apply` on the old
   commit, and update the IIC tile start URLs back in the console.
4. Point the GitHub App webhook back at the gosmee relay (re-apply the old
   PaC commit to restore the `gosmee-client` chart/release).
5. Delete the Cloudflare tunnel and its five DNS records (or leave the
   tunnel stopped; it is harmless but unused).

The old kubeconfig and the old `*.sslip.io` URLs start working again once the
old Gateway certificate is reissued. Keep the Cloudflare API token Secret if
you may retry the cutover; delete it if you are abandoning the domain.

## 10. Troubleshooting

| Symptom | Check |
|---|---|
| Tunnel `DOWN` in Cloudflare | `kubectl -n cloudflared logs deploy/cloudflared`; outbound UDP/TCP 7844 must be allowed; the Cilium policy allows DNS + 7844 + 443 + ICMP echo |
| `x509: certificate signed by unknown authority` | `kubectl -n istio-ingress get certificate edge-tls`; `kubectl -n pinniped-system get certificate`; `kubectl -n cert-manager describe challenge` |
| `x509: certificate is valid for ... not ...` | The origin certificate's SANs do not match the tunnel hostname; re-apply the edge Gateway with `EDGE_HOST_SUFFIX=settleman.uk` and the internal Pinniped charts with matching host values |
| 404 from Cloudflare | The host is missing from `httpHosts` in the tunnel chart or from the Gateway listeners; both lists must match |
| 502/503 | `kubectl -n istio-ingress get gtw,httproute,tlsroute -A`; every route must be `Accepted=True`/`ResolvedRefs=True` |
| GitHub webhook 403/challenge | Cloudflare Bot Fight Mode or WAF is challenging GitHub; add a skip rule for `pipelines-as-code.settleman.uk`; the HMAC secret is the gate |
| Pinniped CLI `certificate signed by unknown authority` | Regenerate the kubeconfig (no `--concierge-ca-bundle`); the Concierge advertises the small Let's Encrypt chain. If the edge CA differs, use a small bundle with that CA — never the full system bundle |
| `kubectl exec`/`port-forward` drops after ~100 s idle | Cloudflare's edge idle timeout. Keep the session active; watches reconnect automatically. For long idle streams, use an SSH/WARP path or a TCP tunnel (not configured here) |
| Let's Encrypt rate limit | Use the ACME staging URL temporarily in `cloudflare-issuer.yaml`; do not leave it in place |
| Cloudflare API token rejected | `kubectl -n cert-manager logs deploy/cert-manager --tail=200` and look for Cloudflare errors; the token needs `Zone:DNS:Edit` + `Zone:Zone:Read` on `settleman.uk` |
