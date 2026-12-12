<!-- FOR AI AGENTS - Human readability is a side effect, not a goal -->
<!-- Managed by agent: opencode | Last updated: 2026-12-12 -->

# AGENTS.md (cicd-buildkit)

Per-tenant BuildKit builders in the platform-owned `tekton-builders` namespace.
The tenant list is the registry in `../tenant-platform/values/tenants.yaml`; this
component renders a builder only for entries with `buildkit.enabled: true`.

## Setup (deploy & teardown)

| Task | Command |
|------|---------|
| Apply | `helmfile -l stage=buildkit apply` (after `tenant-platform`) |
| Offline render | `helm template buildkit charts/buildkit -f ../tenant-platform/values/tenants.yaml` |
| Lint | `helm lint charts/buildkit -f ../tenant-platform/values/tenants.yaml` |
| Teardown | `helmfile destroy` (deletes builders and their cache PVCs) |

## Key files

| Path | Notes |
|------|-------|
| `helmfile.yaml` | release `buildkit`; layers the tenant registry + `values/buildkit-values.yaml` |
| `charts/buildkit/templates/deployment.yaml` | one `buildkitd` per tenant; `hostUsers: false` + `privileged: true`, pinned image, cache PVC, CI node |
| `charts/buildkit/templates/configmap.yaml` | `buildkitd.toml`; 30-day `exec.cachemount` GC policy |
| `charts/buildkit/templates/admission-policy.yaml` | `ValidatingAdmissionPolicy` that narrows `tekton-builders` to the pinned pod |
| `charts/buildkit/templates/networkpolicy.yaml` | namespace default-deny + per-tenant CNP (gRPC from that tenant only) |
| `charts/buildkit/templates/pvc.yaml` | per-tenant cache PVC (not tenant storage) |
| `charts/buildkit/values.yaml` | image pin, port, nodeSelector, GC, quota, defaults |

## Conventions & rules

- **The registry is the only tenant list.** Never add a tenant name here.
- `tekton-builders` must **not** be labeled `home.cluster/managed=true`: the
  `tenant-platform` pruner deletes managed namespaces that are not in the
  registry.
- The namespace is PSA `privileged` only because buildkitd needs it. Every pod
  is constrained by `cicd-buildkit-pod`; do not weaken or remove it.
- The builder image is pinned by tag **and** digest in `values.yaml` and again
  in the VAP expression. Bump both together; the VAP rejects any other image.
- No ServiceAccount token, no RBAC, no API/LAN egress. Keep the CNP additive:
  the namespace default-deny plus one per-tenant allow.
- One replica with `Recreate` because the cache PVC is `ReadWriteOnce`.
- The builder cache PVC does not count against the tenant quota; keep it that
  way (do not move it into the tenant namespace).

## Security

- No real secrets here. The builder mounts no credentials.
- `hostUsers: false` is the control that makes `privileged: true` acceptable:
  root is only root inside the pod user namespace.
- gRPC is plain TCP in-cluster; the only reachable peer is the tenant
  namespace (and a `RUN` container on localhost). Documented in the ADR.

## Checklist

- [ ] `helm template` renders for the registry (and for an empty registry: it must `fail` with a clear message)
- [ ] The VAP image string matches `values.yaml`
- [ ] No `home.cluster/managed=true` label on `tekton-builders`
- [ ] CNP allows only the matching tenant namespace
- [ ] No real secrets added

## When stuck

- Builder CrashLoopBackOff with idmap/mount errors: check the node kernel and
  filesystem support (Linux 6.3+, xfs/ext4/tmpfs).
- Cache misses: check the PVC exists and the GC policy in the ConfigMap.
- See `developer/pipelines/charts/buildkit-build/README.md` for task-side
  troubleshooting.
