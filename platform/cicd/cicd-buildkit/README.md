# cicd-buildkit

Per-tenant **BuildKit** builders for the shared Tekton catalog. One
`buildkitd` Deployment per tenant in the platform-owned `tekton-builders`
namespace, used by `buildkit-build-v1` to build Dockerfiles with real BuildKit
features (`# syntax=`, `RUN --mount=type=cache`, `--target`, local export).

Tenant namespaces stay Pod Security `restricted`. The builder is the only
privileged workload, and it is confined to a pod user namespace
(`hostUsers: false`). Decision and alternatives:
[buildkit-builder-adr.md](../../../developer/docs/architecture-decision-log/home/buildkit-builder-adr.md).
Tenancy contract: [tenancy spec](../../../developer/docs/cicd/pipelines/tenancy/spec.md).

## Tenants

The tenant list is **not** in this component. It is the registry in
`../tenant-platform/values/tenants.yaml`; a tenant opts in with:

```yaml
    buildkit:
      enabled: true
      cacheSize: 100Gi
      resources:
        requests: {cpu: "1", memory: 2Gi}
        limits: {cpu: "4", memory: 12Gi}
```

`cacheSize` and `resources` are optional (defaults in
`charts/buildkit/values.yaml`). Enabling `buildkit` also makes
`tenant-platform` render the tenant's egress allowance to its builder.

## Deploy

Apply **after** `tenant-platform` (so the egress rule exists) and before the
`developer/pipelines` `buildkit-build` task is used:

```sh
cd platform/cicd/tenant-platform && helmfile -l stage=tenancy apply
cd ../cicd-buildkit && helmfile -l stage=buildkit apply
```

Offline validation:

```sh
helm lint charts/buildkit -f ../tenant-platform/values/tenants.yaml
helm template buildkit charts/buildkit -f ../tenant-platform/values/tenants.yaml
```

## What it renders

Per enabled tenant, in `tekton-builders`:

| Object | Notes |
|---|---|
| `Deployment buildkit-<namespace>` | 1 replica, `Recreate`, `hostUsers: false`, `privileged: true`, pinned `moby/buildkit` image, CI-node nodeSelector |
| `Service buildkit-<namespace>` | ClusterIP, TCP 1234 |
| `PersistentVolumeClaim buildkit-<namespace>-cache` | Longhorn, RWO, `cacheSize` (default 100Gi); BuildKit root + cache mounts |
| `ConfigMap buildkit-<namespace>-config` | `buildkitd.toml`; 30-day `exec.cachemount` GC policy |
| `ServiceAccount buildkit-<namespace>` | no RBAC, `automountServiceAccountToken: false` |
| `CiliumNetworkPolicy buildkit-<namespace>` | ingress from that tenant namespace only (plus host probes); DNS + internet egress; RFC1918/link-local denied; no API server |

Plus, once per release:

| Object | Notes |
|---|---|
| `Namespace tekton-builders` | PSA `privileged` (required by buildkitd); **not** `home.cluster/managed=true` (the tenant-platform pruner would delete it) |
| `ValidatingAdmissionPolicy cicd-buildkit-pod` + binding | every pod must be the pinned image, `hostUsers: false`, no host namespaces/hostPath, no token, one container, `buildkit-*` SA |
| `ResourceQuota` / `LimitRange` | bound the namespace; raise when adding tenants |

## Storage

The cache PVC is platform storage, not tenant storage: it does not count
against the tenant's `requests.storage` quota. It holds the BuildKit content
store and `RUN --mount=type=cache` data (Cargo registry, target dir, xwin).
The GC policy keeps cache mounts for 30 days (the stock policy prunes them
after 48h) and bounds the store below the volume size.

Removing a tenant from the registry (or setting `buildkit.enabled: false`) makes
Helm delete the builder and its PVC. That is a cache loss, not data loss; the
next build is cold.

## Security

- The builder has **no** ServiceAccount token and **no** API egress.
- It cannot reach the LAN (`192.168.0.0/16`, `172.16.0.0/12`,
  `169.254.0.0/16` denied) or the Kubernetes API.
- Only the matching tenant namespace may open gRPC; the selector includes
  `home.cluster/tenant=<owner>`, so tenant A cannot reach tenant B's builder.
- gRPC is plain TCP inside the cluster. A `RUN` container in the builder can
  call `127.0.0.1:1234`; it is the tenant's own code on the tenant's own
  builder, with no credentials mounted. mTLS is a possible follow-up.

## Verification

Live checks after apply:

```sh
kubectl -n tekton-builders get pods,pvc,svc
kubectl -n tekton-builders exec deploy/buildkit-lost-video-game -- \
  buildctl --addr unix:///run/buildkit/buildkitd.sock debug workers
```

The worker should report the `overlayfs` snapshotter. Then run the synthetic
build in `../developer/pipelines/charts/buildkit-build/usage-examples/` or the
real release PipelineRun.
