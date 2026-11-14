# Kubernetes base layer

Day-0 components of the home cluster, deployed with helmfile before ArgoCD takes over. One component per directory; each is a self-contained helmfile project.

## Components

| Directory | What it does |
|-----------|--------------|
| `home-cilium` | Cluster CNI (Cilium) — policy-capable replacement for Flannel; required before MetalLB and for tenant `CiliumNetworkPolicy` enforcement |
| `home-metallb` | Bare-metal LoadBalancer (L2) — gives services IPs from a LAN address pool (`<lb-ip-range>`, set in `home-metallb/kustomizations/metallb-config/ipaddresspool.yaml`) |
| `home-cert-manager` | TLS certs; internal CA `home-issuer` for internal hosts + public Let's Encrypt `cloudflare-issuer` for `*.settleman.uk` |
| `home-longhorn` | Distributed storage, default StorageClass `longhorn` (Tekton workspaces, plans PVC, stateful services) |
| `home-istio` | Istio 1.31.3 control plane + ambient mTLS (no sidecars), Gateway API CRDs, the production edge `Gateway` `istio-internal`, and the ambient sandbox proof |
| `home-cloudflare-tunnel` | Outbound-only Cloudflare Tunnel connector; the public edge for `*.settleman.uk` (no port-forward, no inbound firewall rule) |

`ingress-nginx` was removed in the ticket #12 cutover (`home-ingress-nginx`
deleted from this repo). The Istio edge serves ArgoCD, Tekton Dashboard, PaC
and Pinniped on the same MetalLB address and the same hostnames; rollback is a
`git revert` of the cutover commit plus reinstall, documented in
`developer/docs/operations/istio-ambient-cutover.md`.

## Deploy

In this order. Cilium needs the Talos machine config patched to
`cluster.network.cni.name: none` first (see `home-cilium/README.md`); Istio
needs Cilium's `cni.exclusive: false`:

```sh
# prerequisite: patch every Talos node — see home-cilium/README.md
cd home-cilium && helmfile apply
cd home-metallb && helmfile apply
cd home-cert-manager && helmfile apply
cd home-longhorn && helmfile apply
cd home-istio && helmfile apply   # first run on a fresh cluster: --skip-diff-on-install
```

The edge Gateway is a separate step because its MetalLB address is an
environment value that must not be committed:

```sh
cd home-istio
EDGE_LB_IP=<lb-ip> helmfile -f helmfile-edge.yaml.gotmpl apply

cd ../home-cloudflare-tunnel
CLOUDFLARE_TUNNEL_ID=<uuid> helmfile -f helmfile.yaml.gotmpl apply
```

The public hostnames are `argocd.settleman.uk`, `tekton.settleman.uk`,
`pipelines-as-code.settleman.uk`, `login.settleman.uk` and
`kubectl.settleman.uk`. Cloudflare terminates public TLS and forwards them
through the tunnel to the Gateway. LAN clients with split-horizon DNS
(`*.settleman.uk` -> the MetalLB address) hit the same Gateway directly and
also get publicly trusted certificates. The `HTTPRoute`/`TLSRoute` objects
are owned by the components that own their namespaces
(`home-cluster-kubernetes-cicd`, `home-sso-auth-rbac`), not by this repo.

The full Cloudflare + cluster cutover sequence is in
`developer/docs/operations/cloudflare-domain-cutover.md`.

## Cleanup

Per directory, in reverse order. The Cloudflare Tunnel is destroyed first so
public traffic stops, then the edge Gateway so it releases the address while
the Gateway API CRDs still exist:

```sh
cd home-cloudflare-tunnel
helmfile -f helmfile.yaml.gotmpl destroy         # stop public traffic first

cd ../home-istio
helmfile -f helmfile-edge.yaml.gotmpl destroy   # releases <lb-ip>
```

Routine teardown of the Istio component keeps the Gateway API CRDs, because
every Gateway/HTTPRoute/TLSRoute in the cluster depends on them:

```sh
helmfile -l 'stage!=crds' destroy
```

A plain `helmfile destroy` (in `home-istio` or elsewhere) also uninstalls
`gateway-api-crds` and therefore deletes the CRDs cluster-wide, cascading every
gateway object. Reserve that for abandoning Istio entirely. `home-ingress-nginx`
no longer exists here; rollback restores it from the pre-cutover commit — see
`developer/docs/operations/istio-ambient-cutover.md`.
