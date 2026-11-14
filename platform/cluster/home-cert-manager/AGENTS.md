<!-- FOR AI AGENTS - Human readability is a side effect, not a goal -->
<!-- Managed by agent: opencode | Last updated: 2026-11-14 | Last verified: 2026-11-14 -->

# AGENTS.md (home-cert-manager)

Day-0 base component: cert-manager + ClusterIssuers. `home-issuer` is the
internal CA for LAN-only services. `cloudflare-issuer` is the public Let's
Encrypt DNS-01 issuer for the `settleman.uk` edge (Gateway, Pinniped
supervisor and impersonation proxy).

## Overview
Overview of this component — see `README.md` for prose.

## Setup (deploy & teardown)

| Task | Command |
|------|---------|
| Apply | `helmfile apply` (this dir) |
| Public issuer secret | `kubectl -n cert-manager create secret generic cloudflare-api-token-secret --from-literal=api-token=<token>` (Zone:DNS Edit + Zone:Zone Read on settleman.uk) |
| Cleanup | `helmfile destroy` |

## Commands
Full command table lives in the Setup section; offline validation: `helm template <rel> ./charts/<name>` and `helm lint` via the alpine/helm container (see workspace root AGENTS.md).

## Key files

| File | Notes |
|------|-------|
| `charts/upstream/cert-manager-v1.21.1.tgz` | pinned; refresh via `helm pull jetstack/cert-manager --version <latest>` |
| `kustomizations/home-issuers/root-ca.yaml` | `home-root-ca` self-signed ClusterIssuer (internal root of trust) |
| `kustomizations/home-issuers/home-issuer.yaml` | intermediate issuer for LAN-only services |
| `kustomizations/home-issuers/cloudflare-issuer.yaml` | public Let's Encrypt DNS-01 issuer for `*.settleman.uk`; needs `cloudflare-api-token-secret` in `cert-manager` |
| `kustomizations/home-issuers/kustomization.yaml` | includes all three issuers; the Cloudflare issuer is no longer commented out |

## Conventions & rules

- `home-issuer` name is referenced by internal charts; renaming breaks them — ask first.
- The public edge certificates (`edge-tls`, `supervisor-public-tls`, `impersonation-proxy-tls-serving-cert`) use `cloudflare-issuer`. Do not switch them back to `home-issuer`: cloudflared validates them against its system trust store, and LAN clients get public trust for free.
- The `cloudflare-issuer` solver secret is namespaced to `cert-manager` (the default cluster resource namespace). It must exist before a public Certificate can issue.
- The API token must stay scoped to the `settleman.uk` zone with only DNS edit + zone read. Never commit it; never reuse a broad account token.
- `email` in the ACME issuer is optional; if you add it, use a real address (Let's Encrypt expiry notices).
- The internal root CA (`home-root-ca`) must still be distributed to devices that use internal-only hosts; it is **not** needed for the public edge.
- Rotating the root CA invalidates every internal certificate — never rotate casually. It does not affect ACME certificates.
- When enabling/changing the public issuer, tell the workspace (`home-cloudflare-tunnel`, the access guide, PaC webhook docs).
- Cross-repo rules: workspace root `AGENTS.md`.

## Security
- No real secrets, keys, or kubeconfigs may be committed; `*.example.yaml` + `.gitignore` are the only allowed pattern.
- The Cloudflare API token is a live credential. It lives only in the `cert-manager` namespace Secret; no manifest contains it.
- `<ingress-ip>`, `<your-github-org>`, `<region>`, `<user-pool-id>` are TODOs, not values to invent.

## Checklist
- [ ] helmfile chart paths / terragrunt sources resolve (no dangling `./charts/...`)
- [ ] `kubectl kustomize kustomizations/home-issuers` parses
- [ ] `cloudflare-issuer` is Ready once the token Secret exists (`kubectl get clusterissuer`)
- [ ] Public Certificates are Ready and renewing (`kubectl get certificate -n istio-ingress -n pinniped-system`)
- [ ] No real secrets added (only `*.example.yaml`)
- [ ] No placeholder replaced with a fabricated value

## Examples
`home-metallb` is the reference helmfile pattern; `home-istio` shows the edge Gateway and the presync namespace hook.

## When stuck
- `kubectl -n cert-manager get clusterissuer`; `kubectl -n cert-manager describe challenge`.
- Cloudflare solver failures: check the token permissions and that the zone is `settleman.uk`.
- Internal CA issues: `developer/docs/cicd/access/ca-trust.md`.
