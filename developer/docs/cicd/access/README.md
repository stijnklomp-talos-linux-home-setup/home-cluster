# Access

Everything is authenticated through AWS Cognito (OIDC) with a dedicated app
client per entry point. The public edge is `*.settleman.uk`, served through a
Cloudflare Tunnel; the same hostnames work on the LAN with split-horizon DNS.

## Web UIs

| Service | URL | Notes |
|---|---|---|
| ArgoCD | `https://argocd.settleman.uk` | native OIDC → Cognito (AWS SSO only); per-user RBAC (`rbac.csv`); **Login via Cognito → Continue with AWS SSO** |
| Tekton Dashboard | `https://tekton.settleman.uk` | via oauth2-proxy + Cognito; per-user RBAC (impersonation), write-mode; sign in with **Continue with AWS SSO** (IIC SAML) |
| Pipelines-as-Code | `https://pipelines-as-code.settleman.uk` | GitHub webhook endpoint + controller API; HMAC-validated, no browser login |
| Pinniped Supervisor | `https://login.settleman.uk` | OIDC issuer for `kubectl`; used by the Pinniped CLI and the Concierge JWKS fetch |
| Pinniped Concierge | `https://kubectl.settleman.uk` | impersonation proxy; requires a Pinniped ID token |

Cloudflare terminates public TLS at its edge with a publicly trusted
certificate. The origin certificates (Gateway `edge-tls`, Pinniped
`supervisor-public-tls`, `impersonation-proxy-tls-serving-cert`) come from
the Let's Encrypt `cloudflare-issuer`; cloudflared verifies them on the
cluster-to-origin hop. LAN clients that resolve `*.settleman.uk` to the
MetalLB address hit the same Gateway directly and also see public
certificates, so the home CA is not needed for these hosts.

`login` and `kubectl` deliberately have **no Cloudflare Access** in front:
Access would break the Pinniped CLI's back-channel token exchange and the
Concierge's JWKS fetch. Both still require Cognito/Pinniped authentication.
Optional Access hardening for the web UIs is described in
[the domain-cutover runbook](../../operations/cloudflare-domain-cutover.md).

## kubectl (Pinniped)

The Pinniped-flavored kubeconfig lives in `home-cluster-internal/kubernetes/sso-auth-rbac/kubeconfigs/` (restricted repo).

The supervisor (`login.settleman.uk`) and the concierge impersonation proxy
(`kubectl.settleman.uk`) are published through Gateway API `TLSRoute` objects
on the same gateway, with TLS **passthrough**. Cloudflare terminates the
public TLS in front of them; the Gateway only matches SNI and relays the
session.

Generate a kubeconfig with the Pinniped CLI (v0.47.0+). The Concierge
advertises a small Let's Encrypt CA bundle that covers both the Cloudflare
edge and the origin. It also works on the LAN split-horizon path. Do **not**
pass the full system bundle as `--concierge-ca-bundle`: the generated exec
argument exceeds Linux's 128 KB per-argument limit (`argument list too long`).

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

The CLI auto-discovers the advertised CA. If Cloudflare ever changes its edge
CA to one that is not in the advertised Let's Encrypt chain, regenerate with a
small bundle containing that edge CA; never use the full system bundle.

For a direct CLI login:

```sh
pinniped login oidc \
  --upstream-identity-provider-name=cognito \
  --request-audience=kubectl.settleman.uk \
  --scopes=offline_access,openid,pinniped:request-audience,username,groups
```

Your RBAC is derived from your Cognito email (see `home-sso-auth-rbac/charts/cluster-rbac/values.yaml`).

## LAN access (optional split-horizon)

Point `*.settleman.uk` at the MetalLB address in your local resolver (router,
Pi-hole, AdGuard Home, etc.). The Gateway serves the same hostnames with the
public ACME certificates, so browsers and the Pinniped CLI work without
internet access. The cluster nodes can use either path: both the public edge
certificate and the origin certificate chain to public roots, so the
Concierge's JWKS fetch validates in both cases.

The old `*.sslip.io` hostnames are retired. Update bookmarks, ArgoCD CLI
contexts and the Pinniped kubeconfig.

First time here (or after an internal CA rotation)? See
[Trusting the cluster certificate](ca-trust.md).
