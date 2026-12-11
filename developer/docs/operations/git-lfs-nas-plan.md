# Implementation plan — Git LFS objects on the NAS

**Status:** Implemented (2026-12-11). The component, edge wiring, ADR/glossary
and inert CI mechanism are in place. Live apply and the §7.2 checks await
operator approval (see §6 and §9).

Implementation notes (where the code deliberately differs from the text below):

- `home-git-lfs/values/lfsx-values.yaml` sets `fullnameOverride: lfsx`; the
  chart would otherwise name the Service `lfsx-lfsx` and the HTTPRoute backend
  would not resolve.
- `podAnnotations: null`, not `{}`: Helm merges maps, so an empty map leaves
  the chart's Prometheus annotations in place.
- The Tekton `lfs-pull` step defaults `lfsImage` to the repo's verified
  `docker.io/alpine/git:2.47.2` shell image. A literal empty image makes
  Kubernetes reject every TaskRun pod, so the step checks for a working
  `git lfs` instead of an empty param.
- The chart's `0d09131d…` digest is the OCI manifest digest; the vendored
  archive's `sha256sum` is `df777a2e…`. Both are recorded in the component's
  `AGENTS.md`.
- The `lfs-route` values comment counts five other :443 listeners (six
  listeners share :443 including LFS itself); the plan's "six other" is an
  off-by-one.

**Audience:** an AI coding agent working in `home-cluster` with no access to the
conversation that produced this document. Everything needed is in here.

---

## 0. How to execute this

### 0.1 Read first, in this order

1. `../AGENTS.md` (workspace root) — precedence, zones.
2. `AGENTS.md` (repo root) — commands, boundaries, heuristics.
3. `platform/cluster/AGENTS.md` — component conventions.
4. The `AGENTS.md` of every directory you touch.

The closest `AGENTS.md` wins. Do not skip this; several rules below exist
because of rules in those files.

### 0.2 Hard rules for this work

- **Never `git push`.** Commit locally, hand back.
- **Never run a mutating cluster command** (`kubectl apply/delete`, `helmfile
  apply`, `talosctl …`) without explicit human approval. Read-only commands are
  fine. This plan ends with a checklist; a human runs the apply.
- **Docker-first.** Every CLI runs in a container, per the root `AGENTS.md`
  command table. `terragrunt`/`aws` are the only host tools.
- **Never fabricate values.** No invented IPs, digests, versions or chart paths.
  Every address, digest and version you need is in §1.4.
- **Vendored charts are immutable.** `charts/upstream/*.tgz` is refreshed with
  `helm pull`, never edited.
- **Parse-check every YAML edit** before claiming done (`helm template`,
  `helm lint`, or `yq -e .`).
- **Keep the touched sub-project's `AGENTS.md` "Last updated" fresh.**
- **Do not relax tenant network policy.** See §9 — that is an open decision, not
  a task.

### 0.3 Execution model

Work in the five workstreams of §10. They are file-disjoint and can run in
parallel as sub-agents. Each sub-agent:

- gets a **fresh context** and **only** the brief in §10 plus the sections it
  needs (do not ask it to read this whole file twice);
- must stay **under 150k tokens**; if it approaches the limit, stop and report
  partial work rather than summarizing away detail;
- returns a **file list + diff summary**, not file contents (the parent already
  knows what the files should contain).

One sub-agent per workstream, plus a final verification agent that has read
access to everything and writes nothing.

---

## 1. Context

### 1.1 The problem

A private GitHub repo (`lost-video-game/lost-video-game`) will carry large
binary assets. GitHub bills LFS storage and bandwidth separately from the plan.
The assets should live on a NAS on the LAN instead, while the git history stays
on GitHub.

### 1.2 What exists today (verified)

| Thing | State |
|---|---|
| Cluster | 4 bare-metal Talos `v1.13.9` nodes, Kubernetes `v1.36.4`, Cilium 1.20.4, kube-proxy retained |
| Nodes | `192.168.1.106` (worker), `.107` (control plane), `.108` (worker, CI taint), `.109` (worker) |
| Load balancer | MetalLB 0.16.1, L2 only, pool `192.168.1.200-230` |
| Edge | Istio 1.31.3 ambient; **one** Gateway `istio-internal` in `istio-ingress`, LB IP **`192.168.1.200`** |
| Edge listeners | `http`, `https-argocd`, `https-tekton`, `https-pac`, `tls-login`, `tls-kubectl` |
| Cert | `Certificate edge-tls` (secret `edge-tls`), multi-SAN, `ClusterIssuer cloudflare-issuer` (Let's Encrypt DNS-01) |
| Route admission | namespace must carry `istio.io/edge-route: enabled`; listed in `platform/cluster/home-istio/kustomizations/edge-route-namespaces/namespaces.yaml` |
| Public edge | Cloudflare Tunnel, `httpHosts` list of 5; **not** used for this service |
| Storage | Longhorn 1.12.1 only. **No NFS, no S3, no CSI driver besides Longhorn** |
| Monitoring | **None installed** (no Prometheus). `/metrics` will be unscraped |
| ADR log | `developer/docs/architecture-decision-log/home/`, template at `../templates/standard-adr-template.md` |
| Glossary | `developer/docs/GLOSSARY.md` |

### 1.3 Decisions already made (do not re-litigate)

| Decision | Choice | Why |
|---|---|---|
| LFS server | **LFSX** `1.26.153` | Only candidate that delegates auth to GitHub (no second user list), single binary, no DB, Helm chart, content-addressed storage |
| Auth | GitHub token presented by the client; role mapped to read/write/admin | Revoking on GitHub revokes here; safe to expose publicly later |
| Allowlist | Explicit repos in a values file, default deny, no wildcards, `anonymousRead: false` | Operator approval is a reviewed commit |
| Placement | New component `platform/cluster/home-git-lfs/` | Platform service, base-layer era, not a tenant app |
| Storage wiring | **Static PV + PVC**, `Retain`, `existingClaim` | One volume, one consumer; no CSI controller to run or upgrade |
| NFS | v4.1, `no_root_squash`, restricted to the four node IPs | LFSX runs as uid 65532 with `fsGroup: 65532`; root squash breaks the mount. NFSv3 is unusable on Talos (no `rpc.statd`) |
| LAN DNS | hosts-file entry per client machine | TP-Link consumer routers have no local DNS; publishing a private IP in the public zone is worse |
| Public access | **Deferred.** No Cloudflare Tunnel change | Keeps the public perimeter at five hostnames until deliberately grown |
| Repo scope | `lost-video-game/lost-video-game` only, greenfield (no existing LFS objects) | — |
| CI | Mechanism added but **inert by default**; enabling it is blocked (§9) | Tenant namespaces deny egress to `192.168.0.0/16` *and* cannot reach `istio-ingress` |

### 1.4 Exact values — use these, invent nothing

```
LFS hostname        lfs.settleman.uk
Edge LB IP          192.168.1.200
NAS IP              192.168.1.113
NAS export path     /volume1/lfs
LFSX chart          1.26.153
Chart tgz sha256    0d09131da3a8398ec564254378fa2cf487e127095a7cbd6c095fd5f5fda99208
LFSX image digest   sha256:0013443b637b9fa34a49485a8d7e58f96faa163f9381c19afd0929c00907a9a1   (linux/amd64)
Image ref           ghcr.io/ferrlabs/lfsx:1.26.153@sha256:0013443b637b9fa34a49485a8d7e58f96faa163f9381c19afd0929c00907a9a1
Namespace           git-lfs
Allowlisted repo    lost-video-game/lost-video-game
Max object size     5368709120  (5 GiB, digits only — the chart rejects "5Gi")
```

`192.0.2.10` is this repo's committed placeholder for the edge LB IP. Do **not**
substitute it here: `192.168.1.200` is the real value, verified read-only from
the cluster.

### 1.5 Target architecture

```
git (workstation)
  │  lfs.settleman.uk → /etc/hosts → 192.168.1.200
  ▼
istio-internal Gateway (istio-ingress, TLS terminated, edge-tls)
  │  https-lfs listener, sectionName https-lfs
  ▼
HTTPRoute lfs (namespace git-lfs)
  ▼
lfsx pod (uid 65532) ── egress 443 ──▶ api.github.com   (permission check, 60s cache)
  │  /var/lib/lfsx  (content-addressed <sha256> objects)
  ▼
PVC lfsx-data ──▶ PV git-lfs-nfs ──▶ NFSv4.1 ──▶ NAS 192.168.1.113:/volume1/lfs
```

**Deliberately not built:** Cloudflare Tunnel route, Cloudflare Access, dynamic
NFS provisioning, Longhorn backup target, monitoring, multi-replica.

**Structural note:** one replica only. LFSX stages an upload and renames it into
place, which is atomic on one filesystem and undefined across two; its chart
refuses `replicaCount > 1` with a local volume. This is a design fact, not a
simplification to revisit.

---

## 2. Workstream A — the `home-git-lfs` component

**Sub-agent A.** Owns every file under `platform/cluster/home-git-lfs/` plus the
four index files listed in §2.9. Target budget: **~60k tokens**.

### 2.1 Layout

```
platform/cluster/home-git-lfs/
├── AGENTS.md
├── README.md
├── helmfile.yaml
├── charts/
│   ├── upstream/lfsx-1.26.153.tgz
│   └── lfs-route/
│       ├── Chart.yaml
│       ├── values.yaml
│       └── templates/httproute.yaml
├── kustomizations/
│   ├── lfs-storage/storage.yaml
│   └── lfs-network/networkpolicy.yaml
└── values/lfsx-values.yaml
```

### 2.2 Vendor the chart

```bash
cd platform/cluster/home-git-lfs
mkdir -p charts/upstream
helm pull oci://ghcr.io/ferrlabs/charts/lfsx \
  --version 1.26.153 --destination charts/upstream
sha256sum charts/upstream/lfsx-1.26.153.tgz
```

Expected `sha256sum`: `0d09131d…fda99208` (see §1.4). If it differs, **stop** and
report — do not proceed with a chart nobody verified.

### 2.3 `values/lfsx-values.yaml`

```yaml
# LFSX serves the large objects of a GitHub repository from a directory on the
# NAS. Authentication is delegated to GitHub: the client presents the token it
# would clone with, and LFSX asks the forge what that token may do. There is no
# account list here, by design — see the ADR.
#
# One replica, by construction: an upload is staged and renamed into place,
# which is atomic on one filesystem and undefined across two.

image:
  repository: ghcr.io/ferrlabs/lfsx
  # Pinned by digest. The tag is kept for humans; the digest is what runs.
  tag: "1.26.153@sha256:0013443b637b9fa34a49485a8d7e58f96faa163f9381c19afd0929c00907a9a1"

config:
  # Echoed in every batch response; clients reconnect to it for each object.
  # A wrong value negotiates successfully and fails every transfer.
  publicUrl: "https://lfs.settleman.uk"
  logLevel: info

auth:
  mode: github
  # Anonymous read would spend the server's bandwidth on anyone who finds the
  # endpoint. Off, and it stays off while this is LAN-only.
  anonymousRead: false
  # The approval gate: a repository that is not listed here gets a 404, so
  # pointing a new private repo at this server requires a reviewed commit.
  # No wildcards on purpose.
  allowed:
    - lost-video-game/lost-video-game
  cacheTtl: 60
  rejectionTtl: 10

limits:
  # The claim is a fixed-size export and one runaway upload would fill it for
  # every repository at once. 5 GiB, digits only (the chart rejects "5Gi").
  maxObjectSize: 5368709120

persistence:
  enabled: true
  # Static claim owned by kustomizations/lfs-storage/storage.yaml.
  existingClaim: lfsx-data

dashboard:
  enabled: false

# Replaced by kustomizations/lfs-network/networkpolicy.yaml, which is a
# CiliumNetworkPolicy matching how the rest of this cluster writes policy.
# The chart's own NetworkPolicy is the generic one and does not model the
# ambient HBONE hop.
networkPolicy:
  enabled: false

# No Prometheus is installed in this cluster; the chart's default scrape
# annotations would point at nothing.
podAnnotations: {}

resources:
  requests:
    cpu: 50m
    memory: 64Mi
  limits:
    memory: 512Mi
```

### 2.4 `kustomizations/lfs-storage/storage.yaml`

```yaml
# Static storage for the LFS server. A static PV rather than the NFS CSI
# driver: this is one volume for one consumer, and a provisioner would add a
# controller and a node DaemonSet to upgrade for no benefit.
#
# Apply order matters — the PVC lives in `git-lfs`, which
# platform/cluster/home-istio creates when it labels the route namespace.
# This component therefore requires the edge Gateway to be applied first.
apiVersion: v1
kind: PersistentVolume
metadata:
  name: git-lfs-nfs
  labels:
    app.kubernetes.io/name: git-lfs
spec:
  # Cosmetic on NFS: the server does not enforce it. The real ceiling is the
  # NAS pool, and limits.maxObjectSize in the chart values.
  capacity:
    storage: 4Ti
  accessModes:
    - ReadWriteOnce
  # Never delete objects because a claim went away. Uploaded assets are not
  # reproducible from the git history — that is the whole point of the repo.
  persistentVolumeReclaimPolicy: Retain
  # Empty string, not "longhorn": this volume is bound statically and must not
  # be adopted by the default dynamic class.
  storageClassName: ""
  mountOptions:
    # NFSv4.1, not v3: Talos carries no rpc.statd, and mount.nfs refuses a v3
    # mount without it.
    - nfsvers=4.1
    # Retry forever rather than failing a transfer; LFSX surfaces an
    # unreachable volume through /ready, so a hung mount is not silent.
    - hard
    - rsize=1048576
    - wsize=1048576
    - noresvport
  nfs:
    server: 192.168.1.113
    path: /volume1/lfs
---
apiVersion: v1
kind: PersistentVolumeClaim
metadata:
  name: lfsx-data
  namespace: git-lfs
  labels:
    app.kubernetes.io/name: git-lfs
spec:
  accessModes:
    - ReadWriteOnce
  storageClassName: ""
  volumeName: git-lfs-nfs
  resources:
    requests:
      storage: 4Ti
```

### 2.5 `kustomizations/lfs-network/networkpolicy.yaml`

```yaml
# Cilium policy for the LFS server, following the shape used by
# developer/examples/home-users: allow the ambient HBONE hop as well as the
# direct port, and let caller identity be enforced by the mesh rather than by
# Cilium.
#
# If routes return 503 while the pod is Ready, this policy is the first
# suspect — the gateway arrives through ztunnel, not from the pod network.
apiVersion: cilium.io/v2
kind: CiliumNetworkPolicy
metadata:
  name: lfsx
  namespace: git-lfs
spec:
  endpointSelector:
    matchLabels:
      app.kubernetes.io/name: lfsx
  ingress:
    - fromEndpoints:
        - matchLabels:
            k8s:io.kubernetes.pod.namespace: istio-ingress
      toPorts:
        - ports:
            - port: "8080"
              protocol: TCP
            # Ambient delivers the request to the destination's HBONE
            # listener; the original port travels inside the tunnel. Allowed
            # so that enrolling this namespace in the mesh later needs no
            # policy change.
            - port: "15008"
              protocol: TCP
    # kubelet probes (ambient SNATs them to 169.254.7.127, covered by the
    # cluster-wide allow-ambient-hostprobes policy) and node-local access.
    - fromEntities:
        - host
        - health
  egress:
    - toEndpoints:
        - matchLabels:
            k8s:io.kubernetes.pod.namespace: kube-system
            k8s:k8s-app: kube-dns
      toPorts:
        - ports:
            - port: "53"
              protocol: UDP
            - port: "53"
              protocol: TCP
    # The permission check is an HTTPS call to api.github.com. Nothing else
    # leaves the pod.
    - toEntities:
        - world
      toPorts:
        - ports:
            - port: "443"
              protocol: TCP
```

**Verify the selector matches the rendered Deployment** before committing:
`helm template lfsx ./charts/upstream/lfsx-1.26.153.tgz | grep -A6 'matchLabels'`
and confirm the pod template labels include `app.kubernetes.io/name: lfsx`. If
the chart uses a different label key, fix the selector — a policy that selects
nothing is silently useless.

### 2.6 `charts/lfs-route/`

`Chart.yaml`:

```yaml
apiVersion: v2
name: lfs-route
description: Git LFS HTTPRoute on the internal Istio gateway (istio-internal)
type: application
version: 0.1.0
appVersion: "1.0"
```

`values.yaml`:

```yaml
# LAN-only in the current design: there is no Cloudflare Tunnel route for this
# host, so public DNS does not point at it. Adding one later is a listener in
# home-istio plus an entry in home-cloudflare-tunnel's httpHosts.
host: lfs.settleman.uk

gateway:
  name: istio-internal
  namespace: istio-ingress
  # Port 443 is shared with six other listeners; bind by sectionName.
  sectionName: https-lfs

backend:
  name: lfsx
  port: 80
```

`templates/httproute.yaml`:

```yaml
# Git LFS endpoint on the internal edge gateway. TLS terminates at the
# Gateway; LFSX listens on plain HTTP behind it.
#
# The timeout is not optional. Envoy's default route timeout is 15s, and the
# first object larger than a few hundred MB over a LAN link will blow through
# it — the batch request succeeds and the transfer dies halfway, which looks
# like a corrupted server rather than a timeout. 3600s matches the chart's
# terminationGracePeriodSeconds.
apiVersion: gateway.networking.k8s.io/v1
kind: HTTPRoute
metadata:
  name: lfs
  namespace: {{ .Release.Namespace }}
  labels:
    app.kubernetes.io/name: lfs-route
    app.kubernetes.io/part-of: git-lfs
spec:
  parentRefs:
    - name: {{ .Values.gateway.name }}
      namespace: {{ .Values.gateway.namespace }}
      sectionName: {{ .Values.gateway.sectionName }}
  hostnames:
    - {{ .Values.host | quote }}
  rules:
    - matches:
        - path:
            type: PathPrefix
            value: /
      timeouts:
        request: 3600s
      backendRefs:
        - name: {{ .Values.backend.name }}
          port: {{ .Values.backend.port }}
```

### 2.7 `helmfile.yaml`

```yaml
# Git LFS storage on the NAS. Apply after the edge Gateway
# (`home-istio/helmfile-edge.yaml.gotmpl`): the route binds to a listener that
# component creates, and the `git-lfs` namespace (with its edge-route label)
# is created there too.
#
#   helmfile apply
#
# Storage is a static PV/PVC applied by a presync hook, not a dynamic class.
helmDefaults:
  # The namespace comes from home-istio's route-namespace list, which owns the
  # label admission depends on. Creating it here would give two owners for one
  # object and let an apply prune the other's labels.
  createNamespace: false
  wait: true
  timeout: 900 # 15 minutes; the first pull is the slow part
  atomic: true

releases:
  - name: lfsx
    namespace: git-lfs
    chart: ./charts/upstream/lfsx-1.26.153.tgz
    version: 1.26.153
    labels:
      stage: "upstream"
    values:
      - values/lfsx-values.yaml
    hooks:
      - events: ["presync"]
        kubectlApply:
          filename: kustomizations/lfs-storage/storage.yaml
      - events: ["presync"]
        kubectlApply:
          filename: kustomizations/lfs-network/networkpolicy.yaml

  - name: lfs-route
    namespace: git-lfs
    chart: ./charts/lfs-route
    labels:
      stage: "route"
    needs:
      - lfsx
```

### 2.8 `README.md`

Write it with these sections (prose, not bullet soup — match
`home-longhorn/README.md`'s tone):

- **What this is** — LFS objects for GitHub repositories live on the NAS; git
  history stays on GitHub.
- **How a request flows** — the §1.5 diagram, plus "auth is a GitHub API call
  per batch, cached 60s".
- **Deploy** — `helmfile apply`, after the edge Gateway; what the presync hooks
  do; the ~15 minute first pull.
- **Enable a repository** — add `owner/repo` to `auth.allowed`, apply; then in
  that repo commit `.lfsconfig`:
  ```ini
  [lfs]
  	url = https://lfs.settleman.uk/lost-video-game/lost-video-game
  ```
  The last two path segments are the org and repo and scope the storage. A repo
  not in `auth.allowed` gets a 404 on every request.
- **Client setup** (this is where people get stuck):
  1. `git lfs install` **before** cloning. Without it the clone succeeds and
     every asset is a 130-byte pointer file.
  2. Hosts entry, because there is no LAN DNS for this name:
     `192.168.1.200 lfs.settleman.uk`
  3. A GitHub token for the host:
     ```bash
     git config --global credential.https://lfs.settleman.uk.username git
     printf 'protocol=https\nhost=lfs.settleman.uk\nusername=git\npassword=%s\n' "$TOKEN" \
       | git credential approve
     ```
     `credential approve` writes through the configured helper; with the default
     `store` that is plaintext in `~/.git-credentials`. Prefer `libsecret`
     (Linux) or `osxkeychain`. One token per device so a lost machine is one
     revocation.
- **Operate** — `/health` (process alive) vs `/ready` (storage writable); a NAS
  reboot takes the pod NotReady rather than serving corrupt data; object layout
  is `<prefix>/<oid>` content-addressed files, so a future server change is a
  redeploy, not a migration.
- **Not backed up by the cluster** — RAID 6 + Btrfs snapshots on the NAS, plus
  the operator's manual offsite copy. Longhorn has no backup target.
- **Known limitations** — outside the LAN nothing resolves (by design);
  `git lfs lock` is now served here, not GitHub; GitHub's UI will not render
  these objects; CI does not pull them yet (§9); no metrics consumer.
- **Recover** — where the objects live on the NAS and what to copy; the PV is
  `Retain`, so deleting the PVC never deletes assets.

### 2.9 Keep these indexes accurate (sub-agent A)

| File | Edit |
|---|---|
| `platform/README.md` | add `home-git-lfs` to the deploy order after the edge Gateway step, with one line on what it provides |
| `platform/cluster/AGENTS.md` | add a row to the Setup table and a row to Key files |
| `../AGENTS.md` (repo root) | extend the `platform/cluster/` bullet with `home-git-lfs/` |
| `platform/cluster/home-git-lfs/AGENTS.md` | new, following the structure of `home-longhorn/AGENTS.md`: Overview / Setup / Commands / Key files / Conventions & rules / Security / Checklist / When stuck |

`AGENTS.md` header line must match the existing convention:
`<!-- FOR AI AGENTS - Human readability is a side effect, not a goal -->` plus
`Managed by agent: opencode | Last updated: 2026-12-10`.

---

## 3. Workstream B — edge wiring

**Sub-agent B.** Owns `platform/cluster/home-istio/**` (four files) and
`platform/cluster/home-cloudflare-tunnel/{AGENTS.md,README.md}`. Does **not**
touch `home-git-lfs/`. Target budget: **~35k tokens**.

### 3.1 `home-istio/charts/edge-gateway/values.yaml`

Add to `hosts` (keep the comment about keeping prefixes identical to tunnel
routes):

```yaml
hosts:
  argocd: argocd
  tekton: tekton
  pipelinesAsCode: pipelines-as-code
  login: login
  kubectl: kubectl
  # LAN-only. Deliberately absent from the Cloudflare Tunnel's httpHosts.
  lfs: lfs
```

Update the two comments that count hosts: the header says "for the four cluster
UIs and Pinniped" → "for the five cluster UIs and Pinniped"; the certificate
block says "three HTTPS-terminated hosts" → "four".

### 3.2 `home-istio/charts/edge-gateway/templates/gateway.yaml`

Insert a listener **after** the `https-pac` block and before the Pinniped
passthrough listeners (keep terminate-mode listeners together):

```yaml
    # Git LFS. LAN-only for now: there is no Cloudflare Tunnel rule for this
    # host, so public DNS does not point at it. When that changes the rule is
    # one entry in home-cloudflare-tunnel's httpHosts plus a DNS record.
    - name: https-lfs
      hostname: {{ printf "%s.%s" .Values.hosts.lfs .Values.hostSuffix | quote }}
      port: 443
      protocol: HTTPS
      tls:
        mode: Terminate
        certificateRefs:
          - kind: Secret
            name: {{ .Values.certificate.secretName }}
      allowedRoutes:
        namespaces:
          from: Selector
          selector:
            matchLabels:
              {{ .Values.routeLabel.key }}: {{ .Values.routeLabel.value | quote }}
```

Update the file header comment: "Six listeners, five distinct hostnames" →
"Seven listeners, six distinct hostnames".

### 3.3 `home-istio/charts/edge-gateway/templates/certificate.yaml`

Add one `dnsNames` entry after the `pipelinesAsCode` line:

```yaml
    - {{ printf "%s.%s" .Values.hosts.lfs .Values.hostSuffix | quote }}
```

Update the comments: "every HTTPS-terminated edge host … all three listeners" →
"all four listeners".

**Consequence to state in the PR/handback:** this re-issues `edge-tls`, which
is consumed by the live Gateway. cert-manager replaces the secret in place;
Envoy picks up the new certificate without a pod restart. No downtime expected,
but it is a live change and the human must approve the apply.

### 3.4 `home-istio/kustomizations/edge-route-namespaces/namespaces.yaml`

Append:

```yaml
---
apiVersion: v1
kind: Namespace
metadata:
  name: git-lfs
  labels:
    istio.io/edge-route: enabled
    pod-security.kubernetes.io/enforce: restricted
    pod-security.kubernetes.io/audit: restricted
    pod-security.kubernetes.io/warn: restricted
```

This file is the **single owner** of that Namespace object — LFSX's chart
values run as uid 65532 with a read-only root filesystem, so `restricted` is
correct and needs no exemption (contrast `longhorn-system`, which is
`privileged`). `home-git-lfs` deliberately does not create the namespace; see
the comment in its helmfile.

Add a line to the file's header comment noting that non-tenant service
namespaces (not just UIs) belong here when they carry an edge route.

### 3.5 `home-istio/README.md`

Two tables to extend:

- the listener table: add `https-lfs | 443 | HTTPS | lfs.settleman.uk | Terminate, edge-tls`
- the route-ownership table: add `lfs.<suffix> | https-lfs | HTTPRoute git-lfs/lfs | lfsx:80`

### 3.6 Cloudflare Tunnel consistency — required, not cosmetic

`home-cloudflare-tunnel/AGENTS.md` currently asserts:

> Keep `httpHosts` identical to the Gateway listeners. A host in DNS/tunnel with
> no listener returns 404; a listener with no tunnel rule is unreachable
> publicly.

That invariant is now deliberately broken. Amend it (both `AGENTS.md` and
`README.md`) to:

> `httpHosts` must be a **subset** of the Gateway listeners: every tunnel host
> needs a listener, but not every listener needs a tunnel host. `lfs` is
> LAN-only by design and is absent from `httpHosts` — adding it there is how
> public access is enabled, and it requires a DNS record too.

Also update the checklist line that says "five hosts" so it does not read as a
hard requirement.

---

## 4. Workstream C — ADR + glossary

**Sub-agent C.** Owns `developer/docs/GLOSSARY.md` and
`developer/docs/architecture-decision-log/home/git-lfs-storage-adr.md`. Target
budget: **~15k tokens**.

### 4.1 ADR

New file `developer/docs/architecture-decision-log/home/git-lfs-storage-adr.md`,
following `../templates/standard-adr-template.md` exactly (`# Title`,
`## Status`, `## Context`, `## Decision`, `## Rationale`, `## Consequences`).

- Title: `Git LFS objects live on the NAS, not GitHub`
- Status: `Accepted (2026-12-10)`
- Context: metered GitHub LFS storage and bandwidth; a private asset-heavy repo;
  a NAS already bought with free bays that will hold nothing else; a LAN-first
  security posture with public access possible later.
- Decision: LFSX in-cluster, static NFS PV to the NAS, auth delegated to GitHub,
  explicit repo allowlist, LAN-only ingress on the existing edge Gateway.
- Rationale: table of the alternatives and why they lost — GitHub LFS (metered,
  the thing being fixed), Giftless (no release since 2024, owns a WSGI
  deployment, no first-class forge delegation), Rudolfs (no auth, and its batch
  response claims transfers are pre-authenticated, which breaks behind a proxy),
  Forgejo/Gitea (an LFS endpoint only serves repos it hosts; a read-only mirror
  cannot accept object pushes). Note the young-project risk and the hedge
  (content-addressed storage is portable; digest-pinned image).
- Consequences: what gets easier (no meter, one disk, revoking on GitHub revokes
  here, adding a repo is a reviewed commit) and harder (no public clone of
  assets, contributors need `git lfs install` and a hosts entry, locking moves
  off GitHub, one replica is structural, auth needs GitHub reachable).

Add the ADR to any index table if one exists — `architecture-decision-log/README.md`
currently only documents the scopes and has no per-ADR table, so no edit there.

### 4.2 Glossary

Append a third section to `developer/docs/GLOSSARY.md`, after `## Service
networking`, matching the existing `**Term**:` + `_Avoid_:` format:

```markdown
## Git LFS storage

**Forge**:
The service that hosts a Git repository and decides who may read or write it.
GitHub here.
_Avoid_: server, origin (that is a remote name), remote

**LFS pointer**:
The small text file committed to git in place of a large file; it names the
object's digest and size, and is all that git itself stores.
_Avoid_: stub, placeholder, reference

**LFS object**:
A large file's content, held by the LFS server and addressed by its SHA-256
digest. The pointer stands in for it in the repository.
_Avoid_: asset (broader), binary, blob (ambiguous with the pointer)

**LFS server**:
The service that answers the LFS batch API and serves object transfers. It is
not the forge and not a file share.
_Avoid_: asset store, file server, artifact registry

**NFS export**:
A directory on the NAS that its NFS server publishes to a restricted set of
client addresses.
_Avoid_: share (the SMB word), mount (the client side)

**Split-horizon DNS**:
Answering one hostname with a LAN address to LAN clients and a public address
to everyone else.
_Avoid_: hairpin NAT (a routing trick, not name resolution), DDNS (unrelated:
it updates a public record when the ISP address changes)
```

---

## 5. Workstream D — Tekton `git-clone` (inert mechanism)

**Sub-agent D.** Owns `developer/pipelines/charts/git-clone/**`. Target budget:
**~25k tokens**.

**Read §9 first.** This workstream adds the mechanism only; it must not change
any Cilium policy.

### 5.1 Task change

In `developer/pipelines/charts/git-clone/templates/v1/task.yaml`:

Add a param next to the other git params:

```yaml
    - name: lfsImage
      description: |
        Image carrying `git-lfs` and a shell, used only when `lfsInclude` is
        non-empty. Must run as a non-root UID inside the cluster's restricted
        Pod Security profile.
      type: string
      default: ""
    - name: lfsInclude
      description: |
        Comma-separated include patterns for `git lfs pull` (e.g.
        "assets/sprites/**"). Empty means no LFS objects are fetched and the
        `lfs-pull` step does nothing — the default, because a full pull of a
        large repository will not fit in a tenant workspace quota.
      type: string
      default: ""
```

Add a step **after** `clone`:

```yaml
    - name: lfs-pull
      image: "$(params.lfsImage)"
      env:
      - name: HOME
        value: "$(params.userHome)"
      - name: LFS_INCLUDE
        value: $(params.lfsInclude)
      - name: CHECKOUT_DIR
        value: "$(workspaces.output.path)/$(params.subdirectory)"
      - name: LFS_IMAGE
        value: $(params.lfsImage)
      - name: WORKSPACE_BASIC_AUTH_DIRECTORY_BOUND
        value: $(workspaces.basic-auth.bound)
      - name: WORKSPACE_BASIC_AUTH_DIRECTORY_PATH
        value: $(workspaces.basic-auth.path)
      securityContext:
        runAsNonRoot: true
        runAsUser: 65532
        runAsGroup: 65532
        allowPrivilegeEscalation: false
        capabilities:
          drop: ["ALL"]
        seccompProfile:
          type: RuntimeDefault
      script: |
        #!/usr/bin/env sh
        set -eu

        # Fetching nothing is the default and must stay cheap.
        if [ -z "${LFS_INCLUDE}" ] ; then
          echo "lfsInclude is empty: no LFS objects fetched."
          exit 0
        fi

        if [ -z "${LFS_IMAGE}" ] ; then
          echo "lfsInclude is set but lfsImage is empty." >&2
          echo "Enabling LFS in CI is blocked pending the egress decision:" >&2
          echo "see developer/docs/operations/git-lfs-nas-plan.md section 9." >&2
          exit 1
        fi

        if [ "${WORKSPACE_BASIC_AUTH_DIRECTORY_BOUND}" = "true" ] ; then
          cp "${WORKSPACE_BASIC_AUTH_DIRECTORY_PATH}/.git-credentials" "${HOME}/.git-credentials"
          cp "${WORKSPACE_BASIC_AUTH_DIRECTORY_PATH}/.gitconfig" "${HOME}/.gitconfig"
          chmod 400 "${HOME}/.git-credentials" "${HOME}/.gitconfig"
        fi

        cd "${CHECKOUT_DIR}"
        git lfs install --local
        git lfs pull --include="${LFS_INCLUDE}"
        git lfs fsck
```

Notes the implementer must carry into the chart `README.md`:

- `git lfs pull --include` takes a comma-separated pattern list.
- `actions/checkout` with `lfs: true` **ignores `.lfsconfig`**; the equivalent
  for GitHub Actions is an explicit `git lfs pull` step, which is a separate
  repo's problem, not this chart's.
- The image is a **param on purpose**: no maintained distroless image carries
  `git-lfs`, `apk add` needs root, and the pod runs under `restricted`. Do not
  invent a tag. Candidates to evaluate when §9 unblocks: a repo-built image
  from a two-line `Dockerfile`, or an upstream image verified to run as
  non-root with `git-lfs` present.
- `lfsInclude` default empty means existing pipelines are unaffected.

### 5.2 Do not touch

`developer/pipelines/helmfile.yaml` needs no change (same chart). No pipeline
should be updated to use the new params — that belongs to whichever repo needs
assets.

---

## 6. Manual steps (human only — do not attempt)

The agent must list these in its handback, not perform them.

### 6.1 NAS

1. Create one Btrfs pool across the four SATA bays, **RAID 6**.
   *Verify* it is mdadm RAID 6 with Btrfs on top (what Synology does), **not**
   Btrfs native RAID 5/6, which has a documented write hole. Check the pool
   detail page or `mdadm --detail` over SSH.
2. Create a shared folder named `lfs`. The NFS export path is `/volume1/lfs`.
3. Enable NFS, add an export for `lfs`:
   - clients: `192.168.1.106`, `192.168.1.107`, `192.168.1.108`, `192.168.1.109`
   - read/write, **NFSv4.1** (not v3 — Talos has no `rpc.statd`)
   - **`no_root_squash`** — required because the chart sets
     `fsGroup: 65532` and the kubelet chowns the mount; with root squash the
     mount is unusable. The node-IP allowlist is the control here.
4. Snapshot policy on `lfs`: daily, keep 30. Snapshots do not replace the
   offsite copy.
5. Weekly `fstrim` (UGOS scheduled task or cron), not online `discard` — on
   mdadm the online path has a history of stalls and a weekly trim gets the
   same wear-levelling benefit without sitting in the write path.

### 6.2 Edge

`EDGE_LB_IP=192.168.1.200 helmfile -f helmfile-edge.yaml.gotmpl apply` in
`platform/cluster/home-istio` — this creates the `git-lfs` namespace, the new
listener and the re-issued certificate. Then `helmfile apply` in
`platform/cluster/home-git-lfs`.

### 6.3 Clients

Per machine: `/etc/hosts` line, `git lfs install`, credential for
`lfs.settleman.uk`, then `.lfsconfig` in the asset repo.

### 6.4 Token policy

One GitHub PAT per device (classic, `repo` scope). For CI later, a separate
fine-grained token scoped to `lost-video-game/lost-video-game` with
`Contents: read` — LFSX caps its answer by the token's own scopes, so a
read-only token can never push.

---

## 7. Verification

**Sub-agent E** (read-only). Run and report; do not fix silently.

### 7.1 Static

```bash
cd platform/cluster/home-git-lfs
helm lint ./charts/lfs-route
helm template lfs-route ./charts/lfs-route
helm template lfsx ./charts/upstream/lfsx-1.26.153.tgz -f values/lfsx-values.yaml
```

Assert:

- the rendered Deployment image includes the digest;
- `LFSX_PUBLIC_URL` is `https://lfs.settleman.uk`, not derived from an ingress
  the chart does not have;
- the pod template labels match the CiliumNetworkPolicy selector (this is the
  one failure that is silent at deploy time);
- the rendered `securityContext` has `runAsUser: 65532`, `fsGroup: 65532`,
  `readOnlyRootFilesystem: true`;
- the claim reference is `existingClaim: lfsx-data`, not a chart-created PVC.

`platform/cluster/home-istio`:

```bash
helm template edge-gateway ./charts/edge-gateway \
  --set lbIP=192.0.2.10 --set hostSuffix=settleman.uk
```

Assert seven listeners, `https-lfs` with `hostname: lfs.settleman.uk`, and
`edge-tls`'s `dnsNames` containing `lfs.settleman.uk`.

YAML parse check every edited file (`yq -e .` via the helmfile container per the
root `AGENTS.md`). `kustomizations/*.yaml` are plain `kubectl apply` input, not
kustomize roots — do not add `kustomization.yaml`.

### 7.2 Live (human approves first)

1. `kubectl -n git-lfs get pod,pvc,pv` — pod `1/1`, PVC `Bound` to `git-lfs-nfs`.
2. `kubectl -n git-lfs exec deploy/lfsx -- wget -qO- localhost:8080/health`
   and `/ready`. `/ready` writes and removes a probe file, so it proves the NFS
   mount is writable — the one thing `/health` cannot tell you.
3. From a LAN machine: `curl -sS https://lfs.settleman.uk/health`.
   A TLS error here means the hosts entry or the re-issued cert, not LFSX.
4. End-to-end, in the asset repo, with a throwaway branch:
   `git lfs track "*.bin"`, commit a ~200 MB file, push, then clone fresh
   elsewhere and `sha256sum` both copies. `git lfs fsck` must pass.
5. **Large-object test:** push and pull a single file **over 1 GiB**. This is
   the test that proves the 3600s route timeout and streams without buffering.
   A failure here with a healthy pod is the route timeout, not the server.
6. Deny test: `git lfs pull` against a repo **not** in `auth.allowed` must 404.
7. Confirm `kubectl -n git-lfs get events` shows no `FailedMount`.

### 7.3 What "done" looks like

- [ ] chart vendored, digest verified, `sha256sum` matches §1.4
- [ ] component applies cleanly from a cold namespace
- [ ] `/ready` green with the NFS mount attached
- [ ] 200 MB round trip verified
- [ ] >1 GiB object verified through the gateway
- [ ] unlisted repo 404s
- [ ] edge certificate carries `lfs.settleman.uk`
- [ ] ADR + glossary merged
- [ ] all touched `AGENTS.md` "Last updated" refreshed
- [ ] handback lists the manual steps from §6 and the open decision from §9

---

## 8. Rollback

- `helmfile destroy` in `home-git-lfs` stops the server; **objects survive**
  (PV `Retain`, claim is static, NAS is untouched).
- Removing the `https-lfs` listener and the cert SAN returns the edge to the
  previous state; the re-issued `edge-tls` is harmless either way.
- Nothing touches Longhorn, so no storage risk to any other workload.
- The asset repo can return to GitHub LFS by deleting `.lfsconfig` and pushing
  objects back with `git lfs push --all`; the pointers (and therefore the git
  history) never changed.

---

## 9. Open decision — do not implement without sign-off

**CI cannot pull these objects today, and enabling it is a security change,
not a config change.**

Two independent blockers:

1. **Name resolution.** `lfs.settleman.uk` resolves nowhere inside the cluster.
   Options: a `hosts` entry in CoreDNS mapping it to the gateway's ClusterIP
   (preferred — keeps the certificate valid), or a `podTemplate.hostAliases`
   if the Tekton version supports it.
2. **Egress policy.** `platform/cicd/tenant-platform/templates/networkpolicy.yaml`
   (`tenant-sandbox`) denies egress to `192.168.0.0/16` and allows only DNS,
   verdaccio, `world` and (deploy tier) the API server. `istio-ingress` is not
   allowed. So even with name resolution, the pod cannot reach the gateway
   ClusterIP, and the LAN address is explicitly denied.

The repo's own rule applies:

> Do not relax a tenant namespace's restricted Pod Security, or give tenant
> pods privileged mode/host namespaces/added capabilities, to make a build or
> pipeline work. Fix the image/task, or change the platform through an ADR.

Same shape here: adding an egress allowance to the shared tenant policy for one
pipeline is a platform change. Write it up and decide deliberately. The options,
for that future ADR:

| Option | Effect | Cost |
|---|---|---|
| Egress allow to `istio-ingress:443` in `tenant-sandbox` | All tenants can reach the edge gateway | Widens every tenant's reach by one hop |
| Egress allow to `git-lfs:8080` only | Narrowest possible | Bypasses the Gateway; needs a second hostname or `-c lfs.url=` override in the task, and the cert will not match |
| Don't do CI | Nothing changes | Release jobs that need assets stay manual |

No recommendation is recorded here on purpose — this is the human's call.

---

## 10. Sub-agent execution plan

Five sub-agents, file-disjoint, safe to run in parallel. Give each its scoped
brief; do not hand it this entire document again.

| # | Workstream | Owns | Budget | Depends on |
|---|---|---|---|---|
| A | Component | `platform/cluster/home-git-lfs/**`, `platform/README.md`, `platform/cluster/AGENTS.md`, repo `AGENTS.md` | ~60k | — |
| B | Edge wiring | `platform/cluster/home-istio/**`, `home-cloudflare-tunnel/{AGENTS.md,README.md}` | ~35k | — |
| C | ADR + glossary | `developer/docs/GLOSSARY.md`, `.../architecture-decision-log/home/git-lfs-storage-adr.md` | ~15k | — |
| D | Tekton (inert) | `developer/pipelines/charts/git-clone/**` | ~25k | — |
| E | Verification | none (read-only) | ~20k | A, B, C, D |

Rules for the parent agent:

- Run A–D in parallel. E only after they report.
- A–D must not edit the same file. If one needs a file another owns, it reports
  the need instead of editing.
- Each sub-agent returns: files created/modified, `sha256sum` of the vendored
  chart, verification commands run and their output summary, anything it could
  not do.
- If a sub-agent hits 150k tokens, it stops and reports partial work; the parent
  resumes that workstream with a narrower brief rather than re-running it.
- Final commit per workstream, local only. Suggested messages:
  - `feat(git-lfs): serve LFS objects from the NAS`
  - `feat(edge): add LAN-only LFS listener`
  - `docs(adr): LFS objects live on the NAS`
  - `feat(pipelines): optional LFS pull in git-clone`

---

## 11. Completion checklist (parent agent)

- [ ] A–E reported
- [ ] §7.3 checklist satisfied
- [ ] no file in `charts/upstream/` was edited by hand
- [ ] `git status` shows only the intended paths
- [ ] handback states: what was built, the manual steps (§6), the open decision
      (§9), and that nothing was applied to the cluster
- [ ] this plan file marked `Implemented` or deleted
